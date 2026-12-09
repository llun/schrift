import Foundation
import Synchronization

/// Ticks the watch sent that the iPhone has not applied yet. One blob in
/// UserDefaults, written from WatchConnectivity's delegate queue and drained on
/// the main actor, so every read-modify-write takes the same lock.
final class PendingWatchTickStore: @unchecked Sendable {
    private static let key = "dev.llun.Schrift.pendingWatchTicks"
    private static let lock = Mutex(())

    private let userDefaults: UserDefaults

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
    }

    var ticks: [WatchTick] {
        Self.lock.withLock { _ in decode() }
    }

    func append(_ tick: WatchTick) {
        Self.lock.withLock { _ in
            var ticks = decode()
            ticks.removeAll { $0.id == tick.id }
            ticks.append(tick)
            encode(ticks)
        }
    }

    func remove(_ id: UUID) {
        Self.lock.withLock { _ in
            encode(decode().filter { $0.id != id })
        }
    }

    func removeAll() {
        Self.lock.withLock { _ in userDefaults.removeObject(forKey: Self.key) }
    }

    private func decode() -> [WatchTick] {
        guard let data = userDefaults.data(forKey: Self.key) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return (try? decoder.decode([WatchTick].self, from: data)) ?? []
    }

    private func encode(_ ticks: [WatchTick]) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        guard let data = try? encoder.encode(ticks) else { return }
        userDefaults.set(data, forKey: Self.key)
    }
}
