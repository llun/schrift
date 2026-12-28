import Foundation

private let watchSnapshotFilePrefix = "watch-snapshot-"

/// Deletes the snapshot files in `directory` no queued transfer needs. `didFinish` deletes each one
/// as its transfer ends; this catches a file left when the app was killed before that.
func removeLeftoverWatchSnapshots(in directory: URL, keeping names: Set<String>) {
    let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
    for file in files
    where file.lastPathComponent.hasPrefix(watchSnapshotFilePrefix) && !names.contains(file.lastPathComponent) {
        try? FileManager.default.removeItem(at: file)
    }
}

#if canImport(WatchConnectivity) && !targetEnvironment(macCatalyst)
    import WatchConnectivity

    /// Sends the document snapshot to the paired watch over WatchConnectivity.
    /// The newest snapshot asked for is kept as `pending` and sent once the session
    /// is activated and a watch with the app is paired, so a clear asked for before
    /// activation (or while no watch is reachable) is not lost. An unchanged
    /// snapshot (ignoring `syncedAt`) is skipped; a failed transfer, a reactivation
    /// or a watch change forgets what was sent so the next flush sends again.
    @MainActor
    final class WatchSyncService: NSObject, WCSessionDelegate {
        /// One instance for the app's life: `WCSession.default` has one delegate, and a
        /// second instance (a SwiftUI view re-init) would take it over.
        static let shared = WatchSyncService()

        /// Ticks received from the watch, persisted before the callback returns.
        nonisolated let pendingTicks = PendingWatchTickStore()
        /// Called on the main actor after a tick is persisted.
        var onTick: ((WatchTick) -> Void)?

        private let session: WCSession?
        private var pending: WatchSnapshot?
        private var lastSent: WatchSnapshot?
        /// The file of the newest transfer: only its failure means the watch may be stale
        /// (older transfers are cancelled on purpose when a newer one starts).
        private var lastTransferURL: URL?
        /// Failure resends since the last success or new content, capped so a failure that keeps
        /// happening (a full watch) does not resend the whole snapshot forever.
        private var failedResends = 0

        private override init() {
            session = WCSession.isSupported() ? WCSession.default : nil
            super.init()
            session?.delegate = self
            session?.activate()
        }

        func send(_ snapshot: WatchSnapshot) {
            // New content, above all a clear, gets its own tries.
            if lastSent?.hasSameContent(as: snapshot) != true { failedResends = 0 }
            pending = snapshot
            flush()
        }

        private func flush() {
            guard let snapshot = pending, let session, session.activationState == .activated,
                session.isPaired, session.isWatchAppInstalled
            else { return }
            if let lastSent, lastSent.hasSameContent(as: snapshot) {
                pending = nil
                return
            }
            guard let url = writeTemporary(snapshot) else { return }
            // One snapshot in flight at a time: a newer list supersedes the older
            // transfer rather than queueing behind it.
            for transfer in session.outstandingFileTransfers { transfer.cancel() }
            session.transferFile(url, metadata: ["kind": "snapshot"])
            lastTransferURL = url
            lastSent = snapshot
            pending = nil
        }

        private func writeTemporary(_ snapshot: WatchSnapshot) -> URL? {
            guard let data = try? WatchSnapshotCodec.encode(snapshot) else { return nil }
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(watchSnapshotFilePrefix)\(UUID().uuidString).json")
            do {
                try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                return url
            } catch {
                return nil
            }
        }

        /// Sends again whatever was last sent (or is waiting): used when delivery may
        /// not have happened.
        private func resend() {
            if pending == nil { pending = lastSent }
            lastSent = nil
            flush()
        }

        nonisolated func session(
            _ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
            error: Error?
        ) {
            Task { @MainActor in
                // Before the resend writes its own; what is still queued keeps its file.
                if let session = self.session, session.activationState == .activated {
                    removeLeftoverWatchSnapshots(
                        in: FileManager.default.temporaryDirectory,
                        keeping: Set(session.outstandingFileTransfers.map(\.file.fileURL.lastPathComponent)))
                }
                self.resend()
            }
        }

        nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

        nonisolated func sessionDidDeactivate(_ session: WCSession) {
            session.activate()
        }

        /// A new watch, or the watch app installed or removed: what it holds is unknown.
        nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
            Task { @MainActor in self.resend() }
        }

        nonisolated func session(
            _ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?
        ) {
            let url = fileTransfer.file.fileURL
            try? FileManager.default.removeItem(at: url)
            let failed = error != nil
            Task { @MainActor in
                guard url == self.lastTransferURL else { return }
                if !failed {
                    self.failedResends = 0
                } else if self.failedResends < 3 {
                    self.failedResends += 1
                    self.resend()
                }
            }
        }

        /// A tick the watch queued: persist it before returning (the app may be
        /// suspended right after), then let the applier drain it.
        nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
            guard let kind = userInfo["kind"] as? String, kind == "tick",
                let data = userInfo["tick"] as? Data,
                let tick = try? WatchTickCodec.decode(data)
            else { return }
            pendingTicks.append(tick)
            Task { @MainActor in self.onTick?(tick) }
        }
    }
#else
    /// WatchConnectivity is unavailable on the Mac; the service is a no-op there.
    @MainActor
    final class WatchSyncService {
        static let shared = WatchSyncService()
        nonisolated let pendingTicks = PendingWatchTickStore()
        var onTick: ((WatchTick) -> Void)?
        func send(_ snapshot: WatchSnapshot) {}
    }
#endif
