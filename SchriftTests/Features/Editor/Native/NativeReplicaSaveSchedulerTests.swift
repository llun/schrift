import XCTest

@testable import Schrift
@testable import SchriftCore

@MainActor
final class NativeReplicaSaveSchedulerTests: XCTestCase {
    func testFailedHandoverRearmsOneTimerAndEnqueuesWithoutNewKeystroke() async {
        let gate = SleepGate()
        var attempts = 0
        var failures: [Error] = []
        let scheduler = NativeReplicaSaveScheduler(
            interval: .seconds(10),
            sleep: { try await gate.sleep($0) },
            enqueue: {
                attempts += 1
                return attempts >= 2
            },
            onFailure: { failures.append($0) }
        )
        defer { scheduler.cancel() }

        scheduler.schedule()
        await waitUntil { gate.pendingCount == 1 }
        XCTAssertEqual(gate.durations, [.seconds(10)])
        XCTAssertTrue(scheduler.hasPendingSave)

        // First flush returns false (e.g. account unknown): stays pending and re-arms one interval.
        gate.releaseNext()
        await waitUntil { attempts == 1 && gate.pendingCount == 1 }
        XCTAssertTrue(scheduler.hasPendingSave)
        XCTAssertEqual(gate.durations, [.seconds(10), .seconds(10)], "must re-arm normal interval, no busy loop")
        XCTAssertEqual(gate.pendingCount, 1)

        // Second flush succeeds with no new keystroke.
        gate.releaseNext()
        await waitUntil { attempts == 2 && !scheduler.hasPendingSave }
        XCTAssertEqual(gate.pendingCount, 0)
        XCTAssertEqual(gate.durations.count, 2)
        XCTAssertTrue(failures.isEmpty)
    }

    /// The body is journaled per keystroke, the title is not: it must reach the draft after a
    /// short pause, and typing in the body meanwhile must not put that off.
    func testTitleEditFlushesAfterItsOwnPauseWhateverTheBodyTypes() async {
        let gate = SleepGate()
        var attempts = 0
        let scheduler = NativeReplicaSaveScheduler(
            interval: .seconds(10),
            sleep: { try await gate.sleep($0) },
            enqueue: {
                attempts += 1
                return true
            },
            onFailure: { XCTFail("unexpected failure: \($0)") }
        )
        defer { scheduler.cancel() }

        scheduler.scheduleTitle(from: UUID(), enqueue: nil)
        await waitUntil { gate.pendingCount == 2 }
        XCTAssertEqual(Set(gate.durations), [.seconds(10), .seconds(1)])

        scheduler.schedule()
        await waitUntil { gate.durations.count == 3 && gate.pendingCount == 2 }
        XCTAssertEqual(gate.durations.last, .seconds(10), "the body re-arms only its own timer")
        XCTAssertEqual(attempts, 0)

        // The body's first timer was cancelled, so the title's is the oldest one waiting.
        gate.releaseNext()
        await waitUntil { attempts == 1 && gate.pendingCount == 0 }
        XCTAssertFalse(scheduler.hasPendingSave)
    }

    /// Two pages share the scheduler: each title goes through its own page's hand-over, in the
    /// order typed, a refused one is kept, and the next body save is the scheduler's own again.
    func testEachSurfacesTitleIsHandedOverByThatSurface() {
        var calls: [String] = []
        var accepts = true
        let scheduler = NativeReplicaSaveScheduler(
            interval: .seconds(3600), sleep: neverSleep,
            enqueue: {
                calls.append("body")
                return true
            },
            onFailure: { XCTFail("unexpected failure: \($0)") }
        )
        defer { scheduler.cancel() }
        let handOver: (String) -> () -> Bool = { name in
            {
                calls.append(name)
                return accepts
            }
        }
        let (first, second) = (UUID(), UUID())

        scheduler.scheduleTitle(from: first, enqueue: handOver("first"))
        scheduler.scheduleTitle(from: first, enqueue: handOver("first"))
        XCTAssertEqual(calls, [], "one page's own typing keeps waiting for the pause")
        scheduler.scheduleTitle(from: second, enqueue: handOver("second"))
        XCTAssertEqual(calls, ["first"])

        accepts = false
        scheduler.flush()
        XCTAssertTrue(scheduler.hasPendingSave)
        accepts = true
        scheduler.flush()
        XCTAssertEqual(calls, ["first", "second", "second"])

        scheduler.schedule()
        scheduler.flush()
        XCTAssertEqual(calls.last, "body")
    }

    func testManualFlushFailureRearmsIntervalAndCancelClearsIt() async {
        let gate = SleepGate()
        var attempts = 0
        let scheduler = NativeReplicaSaveScheduler(
            interval: .seconds(10),
            sleep: { try await gate.sleep($0) },
            enqueue: {
                attempts += 1
                return false
            },
            onFailure: { XCTFail("unexpected failure: \($0)") }
        )
        defer { scheduler.cancel() }

        scheduler.schedule()
        await waitUntil { gate.pendingCount == 1 }

        scheduler.flush()
        XCTAssertEqual(attempts, 1)
        XCTAssertTrue(scheduler.hasPendingSave)
        await waitUntil { gate.durations.count == 2 && gate.pendingCount == 1 }
        XCTAssertEqual(gate.durations, [.seconds(10), .seconds(10)])

        scheduler.cancel()
        await waitUntil { gate.pendingCount == 0 }
        XCTAssertFalse(scheduler.hasPendingSave)
        gate.releaseAll()
        XCTAssertEqual(attempts, 1)
    }

    func testZeroIntervalFailedHandoverRearmsAtOneSecondFloor() async {
        let gate = SleepGate()
        var attempts = 0
        let scheduler = NativeReplicaSaveScheduler(
            interval: .zero,
            sleep: { try await gate.sleep($0) },
            enqueue: {
                attempts += 1
                return attempts >= 2
            },
            onFailure: { XCTFail("unexpected failure: \($0)") }
        )
        defer { scheduler.cancel() }

        scheduler.schedule()
        await waitUntil { gate.pendingCount == 1 }
        XCTAssertEqual(gate.durations, [.zero])

        // Failed hand-over with .zero interval must floor the re-arm at 1 s instead of busy-looping.
        gate.releaseNext()
        await waitUntil { attempts == 1 && gate.pendingCount == 1 }
        XCTAssertEqual(gate.durations, [.zero, .seconds(1)])
        XCTAssertTrue(scheduler.hasPendingSave)

        gate.releaseNext()
        await waitUntil { attempts == 2 && !scheduler.hasPendingSave }
        XCTAssertEqual(gate.pendingCount, 0)
    }
}
