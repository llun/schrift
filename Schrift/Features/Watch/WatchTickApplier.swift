import Foundation
import Observation

/// Drains the ticks the watch sent: each one is applied through the document's
/// replica (the same headless lease media uploads use), then the watch gets a
/// fresh snapshot once the save has updated the content cache.
@MainActor @Observable
final class WatchTickApplier {
    /// A tick older than this is dropped, so nothing stays pending forever.
    /// shortcut: a fixed age, not the server's clock; revisit if a tick must
    /// survive a long offline stretch.
    static let maxTickAge: TimeInterval = 24 * 60 * 60

    private let coordinator: DocumentSaveCoordinator
    private let store: PendingWatchTickStore
    private var draining = false
    /// Bumped after an applied tick's save settles, so the container can send
    /// the watch the new state.
    private(set) var appliedCount = 0
    /// How long an applied tick's save may take before the watch is told anyway
    /// (tests shorten it).
    var saveSettleTimeout: Duration = .seconds(30)

    init(coordinator: DocumentSaveCoordinator, store: PendingWatchTickStore) {
        self.coordinator = coordinator
        self.store = store
    }

    private var drainAgain = false

    /// Applies every stored tick in order. A tick that must wait (offline with no
    /// local copy, the document busy) holds back only later ticks of the same
    /// document, so their order is kept. A call while a drain runs makes it go
    /// round once more, so a tick that arrived meanwhile is not left waiting.
    func drain() async {
        guard !draining else {
            drainAgain = true
            return
        }
        draining = true
        defer { draining = false }
        repeat {
            drainAgain = false
            var waiting = Set<UUID>()
            for tick in store.ticks where !waiting.contains(tick.documentID) {
                // abs: a watch clock running ahead must not keep a tick forever.
                guard abs(Date().timeIntervalSince(tick.madeAt)) <= Self.maxTickAge else {
                    store.remove(tick.id)
                    continue
                }
                switch await coordinator.applyWatchTick(tick) {
                case .applied:
                    store.remove(tick.id)
                    await coordinator.awaitSaveSettled(
                        documentID: tick.documentID, timeout: saveSettleTimeout)
                    appliedCount += 1
                case .dropped:
                    store.remove(tick.id)
                case .retry:
                    waiting.insert(tick.documentID)
                }
            }
        } while drainAgain
    }
}
