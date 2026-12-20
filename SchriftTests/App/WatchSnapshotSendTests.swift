import XCTest

@testable import Schrift
@testable import SchriftCore

/// The background send's order: what was typed a moment before the app was locked
/// only reaches the watch if the save drain is awaited first, and the account
/// guards have to be asked again afterwards because signing out can land during it.
@MainActor
final class WatchSnapshotSendTests: DocumentSaveCoordinatorTestCase {
    private let owner = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
    private let token = 7

    /// Order of what happened, on the main actor.
    @MainActor
    private final class Events {
        var recorded: [String] = []
    }

    private func provider(_ events: Events) -> BackgroundTaskProvider {
        BackgroundTaskProvider(
            begin: { name in
                events.recorded.append("begin \(name)")
                return self.token
            },
            end: { token in events.recorded.append("end \(token)") })
    }

    private var snapshot: WatchSnapshot {
        WatchSnapshot(ownerUserID: owner, syncedAt: Date(timeIntervalSince1970: 1_000), pinned: [], recent: [])
    }

    func testTheDrainIsAwaitedBeforeTheSnapshotIsBuiltAndSent() async {
        let events = Events()
        await sendWatchSnapshotWhenDrained(
            afterDraining: {
                Task { @MainActor in events.recorded.append("drained") }
            },
            backgroundTasks: provider(events),
            snapshot: {
                events.recorded.append("built")
                return self.snapshot
            },
            send: { _ in events.recorded.append("sent") }
        ).value

        XCTAssertEqual(
            events.recorded, ["begin SchriftWatchSnapshot", "drained", "built", "sent", "end \(token)"],
            "the body the drain handed over must be in the snapshot, and the assertion must be ended")
    }

    /// The account can change while the drain runs, so the guards are asked after it,
    /// not before: a refused snapshot is never built and never delivered.
    func testAGuardThatRefusesAfterTheDrainSendsNothing() async {
        let events = Events()
        await sendWatchSnapshotWhenDrained(
            afterDraining: {
                Task { @MainActor in events.recorded.append("drained") }
            },
            backgroundTasks: provider(events),
            snapshot: {
                events.recorded.append("asked")
                return nil
            },
            send: { _ in events.recorded.append("sent") }
        ).value

        XCTAssertEqual(
            events.recorded, ["begin SchriftWatchSnapshot", "drained", "asked", "end \(token)"],
            "a sign-out during the drain must leave the watch alone, and still end the assertion")
    }

    /// The cache the snapshot reads changes only when the save lands, not when it is handed over.
    func testWaitingForTheSavesOnTheWireEndsWithTheirBodyCached() async {
        let gate = MockURLProtocol.ResponseGate()
        stubSavePipeline(log: RequestRecorder(), releasedBy: gate)
        let (coordinator, _, contentCache) = makeCoordinator()
        coordinator.enqueue(documentID: documentID, title: "Doc", markdown: "# Typed before locking")
        await waitUntil { MockURLProtocol.deferredDeliveryCount >= 1 }
        var returned = false
        var cachedAfterWait: String?
        let wait = Task {
            await coordinator.awaitSavesOnTheWire()
            returned = true
            cachedAfterWait = contentCache.content(for: self.documentID)?.markdown
        }

        await waitAndConfirmNever { returned }
        gate.open()
        await wait.value

        XCTAssertEqual(cachedAfterWait, "# Typed before locking")
    }

    func testABodyCachedInTheBackgroundIsSentAtOnce() async {
        let (coordinator, _, _) = makeCoordinator()
        var sends = 0
        let follow = Task {
            await followContentCacheWrites(
                of: coordinator, coalescing: .seconds(60), isActive: { false }, send: { sends += 1 })
        }
        // Polled with the write: the follower may not have started yet.
        await waitUntil {
            coordinator.noteContentCached()
            return sends > 0
        }
        follow.cancel()
    }

    func testATypingRunsWritesAreSentOnce() async {
        let (coordinator, _, _) = makeCoordinator()
        var sends = 0
        let follow = Task {
            await followContentCacheWrites(
                of: coordinator, coalescing: .milliseconds(200), isActive: { true }, send: { sends += 1 })
        }
        for _ in 0..<3 {
            await Task.yield()
            coordinator.noteContentCached()
        }
        await waitUntil { sends > 0 }
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(sends, 1, "writes inside the window share one send")
        follow.cancel()
    }
}
