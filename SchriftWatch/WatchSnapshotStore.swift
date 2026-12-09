import Foundation
import SchriftCore
import Synchronization
import WatchConnectivity

/// The watch's copy of the document snapshot. It is the watch's WCSession
/// delegate: the iPhone sends a JSON file tagged `kind: snapshot`, which is
/// decoded, checked with `watchSnapshotToKeep` against the copy on disk, and
/// saved before the callback returns (WatchConnectivity deletes the received
/// file then, and the app may be suspended right after). A cleared snapshot is
/// saved too: it holds no documents, and its time keeps a late transfer of the
/// signed-out account from being taken.
///
/// It also keeps the checklist ticks made here until a snapshot shows them:
/// each is saved beside the snapshot and sent as user info, and the pending
/// list is recomputed with `watchPendingTicks` whenever a snapshot is kept.
@MainActor
@Observable
final class WatchSnapshotStore: NSObject, WCSessionDelegate {
    private(set) var snapshot: WatchSnapshot?
    private(set) var pendingTicks: [WatchTick] = []
    private let session: WCSession?

    nonisolated private static var fileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("watch-snapshot.json")
    }

    nonisolated private static var pendingTicksURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("watch-pending-ticks.json")
    }

    override init() {
        session = WCSession.isSupported() ? WCSession.default : nil
        super.init()
        snapshot = Self.loadSaved()
        pendingTicks = Self.loadPendingTicks()
        if let snapshot { pendingTicks = watchPendingTicks(pendingTicks, against: snapshot) }
        session?.delegate = self
        session?.activate()
    }

    nonisolated private static func loadSaved() -> WatchSnapshot? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? WatchSnapshotCodec.decode(data)
    }

    nonisolated private static func loadPendingTicks() -> [WatchTick] {
        guard let data = try? Data(contentsOf: pendingTicksURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return (try? decoder.decode([WatchTick].self, from: data)) ?? []
    }

    nonisolated private static func savePendingTicks(_ ticks: [WatchTick]) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        guard let data = try? encoder.encode(ticks) else { return }
        var url = pendingTicksURL
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Not `.complete`: the watch may be locked when a transfer wakes the app.
        guard
            (try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]))
                != nil
        else { return }
        // Document text the iPhone keeps out of backups stays out of the watch's too.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    /// What a kept snapshot leaves behind: the snapshot and the ticks it still
    /// shows as pending.
    private struct Kept {
        let snapshot: WatchSnapshot
        let pending: [WatchTick]
    }

    /// Guards the pending file's read-modify-write: `keep` runs on the
    /// WatchConnectivity queue, `addTick` on the main actor.
    nonisolated private static let pendingLock = Mutex(())

    /// Runs on WatchConnectivity's serial delegate queue, so receipts never interleave.
    nonisolated private static func keep(_ incoming: WatchSnapshot) -> Kept? {
        let current = loadSaved()
        guard let keep = watchSnapshotToKeep(current: current, incoming: incoming), keep != current,
            let data = try? WatchSnapshotCodec.encode(keep)
        else { return nil }
        var url = fileURL
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Not `.complete`: the watch may be locked when a transfer wakes the app.
        guard
            (try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]))
                != nil
        else { return nil }
        // Document text the iPhone keeps out of backups stays out of the watch's too.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        let pending = pendingLock.withLock { _ in
            let pending = watchPendingTicks(loadPendingTicks(), against: keep)
            savePendingTicks(pending)
            return pending
        }
        return Kept(snapshot: keep, pending: pending)
    }

    /// Records a tick, replaces any earlier tick for the same item, and sends it.
    /// The system queues the transfer until the iPhone is reachable.
    func addTick(_ tick: WatchTick) {
        let current = snapshot
        pendingTicks = Self.pendingLock.withLock { _ in
            var ticks = Self.loadPendingTicks()
            ticks.removeAll {
                $0.documentID == tick.documentID && $0.ordinal == tick.ordinal && $0.text == tick.text
            }
            ticks.append(tick)
            let kept = current.map { watchPendingTicks(ticks, against: $0) } ?? ticks
            Self.savePendingTicks(kept)
            return kept
        }
        guard let session, let data = try? WatchTickCodec.encode(tick) else { return }
        _ = session.transferUserInfo(["kind": "tick", "tick": data])
    }

    nonisolated func session(
        _ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {}

    nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
        guard let kind = file.metadata?["kind"] as? String, kind == "snapshot",
            let data = try? Data(contentsOf: file.fileURL),
            let incoming = try? WatchSnapshotCodec.decode(data),
            let kept = Self.keep(incoming)
        else { return }
        Task { @MainActor in
            self.snapshot = kept.snapshot
            // Re-read and filter against this snapshot: a tap between `keep` and
            // now added a tick to the file, filtered only against the older one.
            self.pendingTicks = Self.pendingLock.withLock { _ in
                watchPendingTicks(Self.loadPendingTicks(), against: kept.snapshot)
            }
        }
    }
}
