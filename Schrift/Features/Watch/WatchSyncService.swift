import Foundation

#if canImport(WatchConnectivity) && !targetEnvironment(macCatalyst)
    import WatchConnectivity

    /// Sends the document snapshot to the paired watch over WatchConnectivity.
    /// The watch is read-only here: it receives a file and keeps the newest copy.
    /// Nothing is sent until the session is activated and a watch app is
    /// installed, and an unchanged snapshot (ignoring `syncedAt`) is skipped.
    @MainActor
    final class WatchSyncService: NSObject, WCSessionDelegate {
        private let session: WCSession?
        private var lastSent: WatchSnapshot?

        override init() {
            session = WCSession.isSupported() ? WCSession.default : nil
            super.init()
            session?.delegate = self
            session?.activate()
        }

        func send(_ snapshot: WatchSnapshot) {
            guard let session, session.activationState == .activated,
                session.isPaired, session.isWatchAppInstalled
            else { return }
            if let lastSent, lastSent.hasSameContent(as: snapshot) { return }
            // One snapshot in flight at a time: a newer list supersedes the older
            // transfer rather than queueing behind it.
            for transfer in session.outstandingFileTransfers { transfer.cancel() }
            guard let url = writeTemporary(snapshot) else { return }
            session.transferFile(url, metadata: ["kind": "snapshot"])
            lastSent = snapshot
        }

        private func writeTemporary(_ snapshot: WatchSnapshot) -> URL? {
            guard let data = try? WatchSnapshotCodec.encode(snapshot) else { return nil }
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("watch-snapshot-\(UUID().uuidString).json")
            do {
                try data.write(to: url, options: .atomic)
                return url
            } catch {
                return nil
            }
        }

        nonisolated func session(
            _ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
            error: Error?
        ) {}

        nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

        nonisolated func sessionDidDeactivate(_ session: WCSession) {
            session.activate()
        }

        nonisolated func session(
            _ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?
        ) {
            try? FileManager.default.removeItem(at: fileTransfer.file.fileURL)
        }
    }
#else
    /// WatchConnectivity is unavailable on the Mac; the service is a no-op there.
    @MainActor
    final class WatchSyncService {
        func send(_ snapshot: WatchSnapshot) {}
    }
#endif
