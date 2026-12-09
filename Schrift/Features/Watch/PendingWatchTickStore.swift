import Foundation
import Synchronization

/// Ticks the watch sent that the iPhone has not applied yet. One JSON file in
/// Application Support, written from WatchConnectivity's delegate queue and
/// drained on the main actor, so every read-modify-write takes the same lock.
/// Each entry carries the server it was received for: a tick for another server
/// is never applied here.
final class PendingWatchTickStore: @unchecked Sendable {
    private struct Entry: Codable {
        let tick: WatchTick
        /// nil: received while no account was signed in; adopted by the next one.
        let serverOrigin: String?
    }

    private static let lock = Mutex(())

    private let fileURL: URL
    /// The server the signed-in session talks to; guarded by `lock`.
    private var serverOrigin: String?

    init(directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]) {
        fileURL = directory.appendingPathComponent("pending-watch-ticks.json")
    }

    /// Set by the signed-in container: a tick received now belongs to this server.
    func setServerOrigin(_ origin: String?) {
        Self.lock.withLock { _ in serverOrigin = origin }
    }

    /// The ticks for the current server. Another server's are dropped here.
    var ticks: [WatchTick] {
        Self.lock.withLock { _ in
            let entries = decode()
            guard let serverOrigin else { return entries.map(\.tick) }
            let kept = entries.compactMap { entry -> Entry? in
                guard let origin = entry.serverOrigin else {
                    return Entry(tick: entry.tick, serverOrigin: serverOrigin)
                }
                return origin == serverOrigin ? entry : nil
            }
            if kept.map(\.serverOrigin) != entries.map(\.serverOrigin) { encode(kept) }
            return kept.map(\.tick)
        }
    }

    func append(_ tick: WatchTick) {
        Self.lock.withLock { _ in
            var entries = decode()
            entries.removeAll { $0.tick.id == tick.id }
            entries.append(Entry(tick: tick, serverOrigin: serverOrigin))
            encode(entries)
        }
    }

    func remove(_ id: UUID) {
        Self.lock.withLock { _ in
            encode(decode().filter { $0.tick.id != id })
        }
    }

    func removeAll() {
        Self.lock.withLock { _ in try? FileManager.default.removeItem(at: fileURL) }
    }

    private func decode() -> [Entry] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return (try? decoder.decode([Entry].self, from: data)) ?? []
    }

    private func encode(_ entries: [Entry]) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        guard let data = try? encoder.encode(entries) else { return }
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Not `.complete`: a transfer can wake the app while the phone is locked.
        guard
            (try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]))
                != nil
        else { return }
        // Document text the iPhone keeps out of backups stays out of this file's too.
        var url = fileURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}
