import Foundation
import SchriftCore
import WatchConnectivity

/// The watch's copy of the document snapshot. It is the watch's WCSession
/// delegate: the iPhone sends a JSON file tagged `kind: snapshot`, which is
/// decoded, accepted only if it is newer than what is held, and written to
/// Application Support so it survives a relaunch. A cleared snapshot deletes
/// the file.
@MainActor
@Observable
final class WatchSnapshotStore: NSObject, WCSessionDelegate {
    private(set) var snapshot: WatchSnapshot?
    private let fileURL: URL
    private let session: WCSession?

    override init() {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        fileURL = directory.appendingPathComponent("watch-snapshot.json")
        session = WCSession.isSupported() ? WCSession.default : nil
        super.init()
        load()
        session?.delegate = self
        session?.activate()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
            let saved = try? WatchSnapshotCodec.decode(data)
        else { return }
        snapshot = saved
    }

    private func apply(_ incoming: WatchSnapshot) {
        guard let keep = watchSnapshotToKeep(current: snapshot, incoming: incoming), keep != snapshot else { return }
        snapshot = keep
        if keep.ownerUserID == nil {
            try? FileManager.default.removeItem(at: fileURL)
        } else {
            save(keep)
        }
    }

    private func save(_ snapshot: WatchSnapshot) {
        guard let data = try? WatchSnapshotCodec.encode(snapshot) else { return }
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: [.atomic, .completeFileProtection])
    }

    nonisolated func session(
        _ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {}

    nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
        guard let kind = file.metadata?["kind"] as? String, kind == "snapshot",
            let data = try? Data(contentsOf: file.fileURL),
            let incoming = try? WatchSnapshotCodec.decode(data)
        else { return }
        Task { @MainActor in self.apply(incoming) }
    }
}
