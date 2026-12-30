import Foundation
import Observation

/// Debounces a native replica save: a trailing interval, capped by a total
/// deferral so a long burst still persists periodically. The journal is already
/// durable per keystroke; this only decides when to hand the captured outbox to
/// the coordinator.
///
/// A capture that cannot be prepared is not retried: the journal bytes stay on
/// disk, but nothing can send them until the refusal clears, so authoring is
/// frozen and the caller reports a truthful failure.
@MainActor @Observable
final class NativeReplicaSaveScheduler {
    /// Continuous typing keeps restarting the trailing debounce; cap the total
    /// deferral so a long burst still persists periodically.
    static let maxDeferral: TimeInterval = 30
    /// The pause after a title edit before it is flushed: unlike the body it has no journal, so
    /// until a flush writes the draft a crash loses it.
    static let titleInterval: Duration = .seconds(1)

    private let interval: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    /// Returns false when nobody could take the save (the account is unknown):
    /// the edits stay pending on this device.
    private let enqueue: () throws -> Bool
    private let onFailure: (Error) -> Void
    private var task: Task<Void, Never>?
    private var titleTask: Task<Void, Never>?
    /// Hands over for the surface whose title was edited: `enqueue` reads the first surface's.
    private var titleEnqueue: (() throws -> Bool)?
    private var titleSurface: UUID?
    private var dirtySince: Date?
    /// Durable journal bytes the coordinator has not been handed yet. The view
    /// reports them as saved on this device, never as synced.
    private(set) var hasPendingSave = false
    private(set) var isFrozen = false

    init(
        interval: Duration = .seconds(10),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        enqueue: @escaping () throws -> Bool,
        onFailure: @escaping (Error) -> Void
    ) {
        self.interval = interval
        self.sleep = sleep
        self.enqueue = enqueue
        self.onFailure = onFailure
    }

    /// Called after a command's bytes are durable. Never throws or enqueues
    /// synchronously: it runs inside the engine's durability callback, and a
    /// scheduling failure must not undo a persisted keystroke.
    func schedule() {
        guard !isFrozen else { return }
        hasPendingSave = true
        let now = Date()
        if dirtySince == nil { dirtySince = now }
        let overdue = dirtySince.map { now.timeIntervalSince($0) >= Self.maxDeferral } ?? false
        let delay: Duration = overdue ? .zero : interval
        arm(delay: delay)
    }

    /// A title edit: flushed after its own short pause, which typing in the body never postpones.
    /// `enqueue` is the edited surface's own hand-over, the one that knows the new title. Another
    /// surface's waiting title goes first: dropped, it would stay pending there and win later.
    func scheduleTitle(from surface: UUID, enqueue: (() throws -> Bool)?) {
        if titleEnqueue != nil, titleSurface != surface { flush() }
        schedule()
        guard !isFrozen else { return }
        titleEnqueue = enqueue
        titleSurface = surface
        titleTask?.cancel()
        let sleep = self.sleep
        let delay = min(interval, Self.titleInterval)
        titleTask = Task { [weak self] in
            do { try await sleep(delay) } catch { return }
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    private func arm(delay: Duration) {
        task?.cancel()
        let sleep = self.sleep
        task = Task { [weak self] in
            do { try await sleep(delay) } catch { return }
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    /// Hand the captured outbox to the coordinator now. A no-op when nothing
    /// has been scheduled since the last flush, so a close with no edits never
    /// enqueues an empty save.
    func flush() {
        task?.cancel()
        task = nil
        titleTask?.cancel()
        titleTask = nil
        dirtySince = nil
        guard hasPendingSave, !isFrozen else { return }
        hasPendingSave = false
        do {
            if try !(titleEnqueue ?? enqueue)() {
                hasPendingSave = true
                // Re-arm one normal interval (floored at 1 s so a zero interval never busy-loops)
                // so a failed hand-over retries without a keystroke.
                arm(delay: max(interval, .seconds(1)))
            } else {
                titleEnqueue = nil
            }
        } catch {
            isFrozen = true
            onFailure(error)
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        titleTask?.cancel()
        titleTask = nil
        dirtySince = nil
        hasPendingSave = false
        titleEnqueue = nil
    }
}
