import Foundation

/// The live-collaboration session for one document.
///
/// **Pure transport/state machine — its owner owns the replica.** This
/// class never decodes or applies a CRDT itself; it carries the real Yjs sync
/// protocol over the wire and hands its owner everything it needs to do so.
/// It joins the selected collaboration room, sends SyncStep1 with the state vector the
/// owner supplies (`initialSyncStep1` — the real replica's state once one
/// exists, else the signal-only one-byte empty vector), answers a peer's own
/// SyncStep1 with a SyncStep2 diff the owner computes (`onStateRequest`; nil for a
/// reader, which sends nothing), and
/// signals initial sync completion (`onInitialSync`) on the first inbound
/// SyncStep2. Inbound sync bytes (`.step2`/`.update`) are handed to the owner
/// via `onSyncUpdate`, and `broadcast(update:)` sends the owner's own local
/// edits (encoded upstream by B6) out to the room. `onRemoteChange` also still
/// fires on every inbound sync frame, as a change-signal fallback independent of
/// whether the replica integrates it. Presence tracks peers' awareness into
/// `peers`; writers announce flat `{name, color}` on Hocuspocus, nested `user`
/// on y-websocket. Readers never announce awareness or broadcast local edits.
/// Disconnects are classified into terminal vs. reconnect-eligible states so the
/// owner can decide whether to retry.
///
/// `@MainActor @Observable` like every view-adjacent store: a screen observes
/// `state`/`peers`, and `onRemoteChange` is delivered on the main actor.
@MainActor
@Observable
public final class DocumentCollaborationSession {
    /// The largest presence message decoded: the socket's limit before it took whole updates. A full
    /// room (`AwarenessLimits.maxPeers` states of `maxStateBytes`) is about half of it.
    static let maxAwarenessPayloadBytes = 1 << 20

    public enum State: Equatable, Sendable {
        /// The socket is being established and the handshake sent.
        case connecting
        /// Handshake sent; the session is live and listening for peer signals.
        case live
        /// A transient disconnect; the manager may reconnect (a fresh session).
        case reconnecting
        /// Terminal — the session ended and this instance will not reconnect.
        case ended(EndReason)
    }

    public enum EndReason: Equatable, Sendable {
        /// A server close with 1000 ends this session instance; the manager rebuilds it on
        /// the next resume or reconnect, retaining the stored abilities until PR09 refetches them.
        case permissionsReset
        /// We closed the socket ourselves (suspend / teardown).
        case closed
    }

    public private(set) var state: State = .connecting

    /// Other collaborators currently in the room, from their awareness state.
    /// Observed by the presence UI; never includes us (`clientID`).
    private(set) var peers: [CollaborationPeer] = []
    /// Each peer's last awareness clock, so a replayed or reordered entry is
    /// stale rather than a fresh state (see `updatedPeers`).
    private var peerClocks: [UInt: UInt] = [:]

    /// The room UUID (lowercase v4), which is also the Hocuspocus `documentName`.
    private let documentName: String
    private let transport: CollaborationTransport
    private let wireProtocol: CollaborationWireProtocol
    private let canUpdate: Bool
    /// A fresh random client id for this session — never persisted (reuse risks
    /// duplicate ids = silent corruption), 32-bit to match yjs's clientID range.
    private let clientID: UInt
    /// Our awareness id: a peer entry carrying it is our own echo.
    public var awarenessClientID: UInt { clientID }
    /// Our awareness state (name and color: flat on Hocuspocus, nested under `user` on
    /// y-websocket) broadcast to peers, or nil to join as an observer (always for a reader).
    /// Only its cursor changes (`updateLocalCursor`, PR10).
    private var localState: LocalAwarenessState?
    /// Our awareness went out once: a cursor change is sent at once from then on.
    private var announced = false
    /// y-protocols awareness clock: every publish must carry a higher one, or peers
    /// ignore it (an equal clock does not refresh their 30 s outdated timer).
    private var awarenessClock: UInt = 0
    /// How often we re-publish our state. y-protocols renews every 15 s and peers drop a
    /// state that has not been renewed for 30 s, so one announce keeps us visible 30 s only.
    private let awarenessRenewInterval: Duration
    private var renewalTask: Task<Void, Never>?
    /// Fired on the main actor when a peer's change signal (a sync update)
    /// arrives. Signal-only: the payload is not applied, only noted.
    private let onRemoteChange: @MainActor () -> Void
    /// Fired on the main actor with the raw Yjs update bytes (`SyncMessage.data`)
    /// for an inbound `.step2`/`.update` sync frame. A peer's `.step1` (a
    /// request for our state) carries no content of its own and is routed to
    /// `onStateRequest` instead.
    private let onSyncUpdate: @MainActor (Data) -> Void
    /// Produces the state vector for the initial SyncStep1 handshake. Defaults
    /// to the signal-only empty state vector (`Data([0x00])`), so a caller with
    /// no replica wired keeps today's behavior; C2 passes the real replica's
    /// state vector instead so the peer's step2 reply is an actual diff. Async
    /// so a native replica, which lives on its own actor (PR09a), can answer.
    private let initialSyncStep1: @MainActor () async -> Data
    /// Called on the main actor with a peer's step1 state-vector payload
    /// (`SyncMessage.data`) when they request our state. A non-nil return is
    /// sent back as a `.sync` `.step2` frame carrying the diff; `nil` (the
    /// default — no replica wired) sends nothing, matching today's read-only
    /// behavior.
    private let onStateRequest: @MainActor (Data) -> Data?
    /// Fired on the main actor exactly once, on the first inbound `.step2`
    /// frame — the reply to our own SyncStep1, i.e. the peer has sent us
    /// everything we were missing. Runs *after* `onSyncUpdate` has delivered
    /// that frame's bytes, so the manager can integrate them before marking
    /// the initial sync applied.
    private let onInitialSync: @MainActor () -> Void
    /// When set, every inbound step2/update goes here with its step instead
    /// of `onSyncUpdate` (the native binding tells a step2 from an update, PR09a).
    private let onSync: (@MainActor (SyncMessage) -> Void)?
    /// Fired once when the socket ends, with why (the native binding's
    /// reconnect, PR09b; the manager rebuilds sessions itself).
    private let onDisconnect: (@MainActor (CollaborationDisconnect) -> Void)?
    /// When set, every decoded awareness batch goes here instead of `peers`
    /// (the native controller owns presence, PR10).
    private let onAwareness: (@MainActor ([AwarenessEntry]) -> Void)?
    /// Checked before every awareness frame (announce, renewal, query reply,
    /// cursor): the native binding's open and account still hold (PR10).
    private let isCurrent: @MainActor () -> Bool
    /// Latches `onInitialSync` to a single firing per session.
    private var didInitialSync = false
    private var pumpTask: Task<Void, Never>?

    public init(
        documentName: String,
        transport: CollaborationTransport,
        clientID: UInt = UInt(UInt32.random(in: 1..<UInt32.max)),
        localState: LocalAwarenessState? = nil,
        awarenessRenewInterval: Duration = .seconds(15),
        wireProtocol: CollaborationWireProtocol = .hocuspocus,
        canUpdate: Bool = true,
        onRemoteChange: @escaping @MainActor () -> Void = {},
        onSyncUpdate: @escaping @MainActor (Data) -> Void = { _ in },
        initialSyncStep1: @escaping @MainActor () async -> Data = { Data([0x00]) },
        onStateRequest: @escaping @MainActor (Data) -> Data? = { _ in nil },
        onInitialSync: @escaping @MainActor () -> Void = {},
        onSync: (@MainActor (SyncMessage) -> Void)? = nil,
        onDisconnect: (@MainActor (CollaborationDisconnect) -> Void)? = nil,
        onAwareness: (@MainActor ([AwarenessEntry]) -> Void)? = nil,
        isCurrent: @escaping @MainActor () -> Bool = { true }
    ) {
        self.documentName = documentName
        self.transport = transport
        self.clientID = clientID
        self.localState = canUpdate ? localState : nil
        self.awarenessRenewInterval = awarenessRenewInterval
        self.wireProtocol = wireProtocol
        self.canUpdate = canUpdate
        self.onRemoteChange = onRemoteChange
        self.onSyncUpdate = onSyncUpdate
        self.initialSyncStep1 = initialSyncStep1
        self.onStateRequest = onStateRequest
        self.onInitialSync = onInitialSync
        self.onSync = onSync
        self.onDisconnect = onDisconnect
        self.onAwareness = onAwareness
        self.isCurrent = isCurrent
    }

    /// Resumes the socket, sends the handshake, and pumps inbound events.
    /// Idempotent. Always end with `stop()` — the manager owns the lifecycle and
    /// the pump only unwinds once the transport disconnects.
    public func start() {
        guard pumpTask == nil else { return }
        let transport = self.transport
        let documentName = self.documentName
        let initialSyncStep1 = self.initialSyncStep1
        pumpTask = Task { [weak self] in
            let events = await transport.start()
            // SyncStep1 with our state vector (the signal-only default is the
            // one-byte empty vector, `Data([0x00])`, so the peer replies with
            // its full update — which we treat as a change signal until a real
            // replica is wired in via `initialSyncStep1`).
            let payload = SyncMessage(step: .step1, data: await initialSyncStep1()).encodedPayload()
            let frame = HocuspocusMessage(documentName: documentName, type: .sync, payload: payload)
            // A send failure means the socket is already broken; the pump's
            // disconnect event reclassifies the state, so ignore it here.
            try? await transport.send(frame)
            // Announce our presence, so peers show our avatar, then keep renewing it.
            if let frame = self?.nextAwarenessFrame() {
                try? await transport.send(frame)
                self?.startAwarenessRenewal()
            }
            self?.markLiveIfConnecting()
            // Weak per iteration so a session dropped without stop() does not keep
            // itself alive; the loop unwinds on the next event or the disconnect.
            for await event in events {
                guard let self else { break }
                self.handle(event)
            }
            self?.renewalTask?.cancel()
        }
    }

    /// Our awareness entry with a fresh clock, or nil for an observer (always for a reader).
    private func nextAwarenessFrame() -> HocuspocusMessage? {
        guard let localState, isCurrent() else { return nil }
        awarenessClock += 1
        let payload = AwarenessCodec.encodePayload([
            AwarenessEntry(
                clientID: clientID, clock: awarenessClock, stateJSON: localState.json(wireProtocol: wireProtocol))
        ])
        return HocuspocusMessage(documentName: documentName, type: .awareness, payload: payload)
    }

    /// Publishes our cursor with a fresh clock once we have announced, and
    /// carries it in every renewal. Nothing for an observer (always a reader).
    public func updateLocalCursor(_ cursor: AwarenessCursor?) {
        guard localState != nil, localState?.cursor != cursor else { return }
        localState?.cursor = cursor
        guard announced, renewalTask?.isCancelled == false, let frame = nextAwarenessFrame() else { return }
        let transport = self.transport
        // Out-of-order sends are harmless: peers keep the highest clock.
        Task { try? await transport.send(frame) }
    }

    private func startAwarenessRenewal() {
        announced = true
        let interval = awarenessRenewInterval
        let transport = self.transport
        renewalTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let frame = self?.nextAwarenessFrame() else { return }
                try? await transport.send(frame)
            }
        }
    }

    /// Closes the socket ourselves (1001). The pump then observes `.selfClosed`
    /// and settles into `.ended(.closed)`, which unwinds the pump.
    public func stop() {
        renewalTask?.cancel()
        let transport = self.transport
        Task { await transport.close() }
    }

    /// Broadcasts a local Yjs update to the room as an unsolicited `.sync`
    /// `.update` frame (the write side of C2: our own edits, encoded upstream
    /// into `update`, reach the other peers). A send failure is tolerated the
    /// same way the handshake's is — the pump's disconnect event reclassifies
    /// the state, so there is nothing more to do here.
    func broadcast(update: Data) async {
        await send(SyncMessage(step: .update, data: update))
    }

    /// Sends one y-sync message as a `.sync` frame. A step2 or an update carries
    /// content, so a reader sends neither; a step1 (asking for state) is always
    /// allowed. Failures are tolerated like every other send here.
    public func send(_ sync: SyncMessage) async {
        guard canUpdate || sync.step == .step1 else { return }
        let frame = HocuspocusMessage(documentName: documentName, type: .sync, payload: sync.encodedPayload())
        try? await transport.send(frame)
    }

    /// Best-effort transition to `.live` after the handshake is sent: there is no
    /// distinct socket-open event, and a real failure surfaces as the pump's
    /// disconnect.
    private func markLiveIfConnecting() {
        if state == .connecting || state == .reconnecting { state = .live }
    }

    /// Replies to a peer's `.step1` state-vector request with a `.step2` diff.
    /// `handle` is synchronous (called inline from the event pump loop), so —
    /// like `stop()` — the actual send is an unstructured `Task`; a failure is
    /// tolerated the same way every other send here is, via the pump's
    /// disconnect event.
    private func sendStep2(_ data: Data) {
        // Through `send`, so a reader never answers with content.
        Task { await send(SyncMessage(step: .step2, data: data)) }
    }

    private func handle(_ event: CollaborationEvent) {
        switch event {
        case .message(let message):
            guard message.documentName == documentName else { return }
            // Type 4 is Hocuspocus-only; it is not a y-websocket sync reply.
            if wireProtocol == .yWebSocket && ![0, 1, 3].contains(message.type) { return }
            switch message.knownType {
            case .sync, .syncReply:
                // A `Sync`(0) frame (a peer's own edit / SyncStep1) or a
                // `SyncReply`(4) frame (a real Hocuspocus server's answer to our
                // Sync+SyncStep1 handshake, carrying the initial document). Both
                // wrap a y-sync payload whose *subtype* — step1/step2/update —
                // decides the behavior, so they are handled identically on receive
                // (y-provider 3.4.4 does the same). We only ever *send* `Sync`(0);
                // `SyncReply` is server-originated.
                // A peer touched the document — a change signal (not applied here).
                if state == .connecting || state == .reconnecting { state = .live }
                onRemoteChange()
                // A malformed payload is tolerated (onRemoteChange already fired,
                // so the fallback refresh still happens).
                guard let sync = try? SyncMessage(decodingPayload: message.payload) else { return }
                switch sync.step {
                case .step1:
                    // A peer requesting our state; reply with a diff only if the
                    // caller can produce one (a replica is wired in) — nil keeps
                    // today's read-only behavior of sending nothing back.
                    if let reply = onStateRequest(sync.data) {
                        sendStep2(reply)
                    }
                case .step2:
                    // Deliver the bytes first so the manager integrates them, THEN
                    // signal "initial sync applied" — never the other order.
                    if let onSync { onSync(sync) } else { onSyncUpdate(sync.data) }
                    if !didInitialSync {
                        didInitialSync = true
                        onInitialSync()
                    }
                case .update:
                    if let onSync { onSync(sync) } else { onSyncUpdate(sync.data) }
                }
            case .awareness:
                // Peers' presence: fold it into `peers` (never including us). The whole payload is decoded
                // here, on the main actor, before any per-entry cap applies.
                guard message.payload.count <= Self.maxAwarenessPayloadBytes,
                    let entries = try? AwarenessCodec.decodePayload(message.payload)
                else { return }
                // An owner of presence (the native controller, bounded and expiring)
                // takes the batch instead: `peers` is unbounded and re-sorted per frame.
                if let onAwareness {
                    onAwareness(entries)
                } else {
                    let folded = updatedPeers(
                        peers, clocks: peerClocks, applying: entries, excludingLocalClientID: clientID,
                        wireProtocol: wireProtocol)
                    peers = folded.peers
                    peerClocks = folded.clocks
                }
            case .queryAwareness where wireProtocol == .yWebSocket:
                guard let frame = nextAwarenessFrame() else { return }  // readers never publish, even on query
                let transport = self.transport
                Task { try? await transport.send(frame) }
            default:
                return  // unknown / other types are tolerated
            }
        case .disconnected(let reason):
            // The socket is gone, so our knowledge of who is present is stale —
            // drop it. On reconnect the manager builds a fresh session that
            // repopulates `peers` from the new room's awareness.
            peers = []
            peerClocks = [:]
            renewalTask?.cancel()
            switch reason {
            case .permissionsReset: state = .ended(.permissionsReset)
            case .selfClosed: state = .ended(.closed)
            case .transient, .messageTooLarge: state = .reconnecting
            }
            onDisconnect?(reason)
        }
    }
}
