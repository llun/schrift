import Foundation

/// Something that holds a socket the manager does not own (the native
/// editor's binding, PR09b) and follows the app's background and reconnect
/// edges through it.
@MainActor
protocol CollaborationLifecycleObserver: AnyObject {
    func collaborationSuspended()
    func collaborationResumed()
}

/// App-scoped owner of the live-collaboration inputs the native editor needs —
/// built once per authenticated server session and injected, alongside
/// `DocsAPIClient` and `DocumentSaveCoordinator`.
///
/// It dials the native editor's socket (`nativeTransport`), learns whether the
/// deployment runs the collaboration server, and holds our awareness. The
/// native editor's `NativeCollaborationBinding` owns its replica and session;
/// nothing here tracks a per-document socket.
///
/// Every app-dependent input is an injected closure, so the manager is testable
/// with a `FakeWebSocket` factory and holds no singletons.
@MainActor
@Observable
final class DocumentCollaborationManager {
    private struct WeakObserver {
        weak var observer: (any CollaborationLifecycleObserver)?
    }
    /// Native sockets follow `suspend`/`resume`/`reconnect` (PR09b).
    @ObservationIgnored private var lifecycleObservers: [WeakObserver] = []
    /// True between `suspend()` and `resume()` (app backgrounded). While set,
    /// `nativeTransport` returns nil: we don't open sockets in the background.
    private var isSuspended = false

    /// Whether the server advertises a collaboration WebSocket. Set by whoever
    /// owns the manager once `GET /config/` resolves (`ServerConfig
    /// .supportsLiveCollaboration`); a server fact, so a stored flag rather than
    /// a live closure. Defaults false, so nothing connects before it is known.
    var serverSupportsLiveCollaboration = false

    /// Our own awareness (`{name, color}`) broadcast to every session, learned once
    /// via `refreshLocalAwareness()`. nil until then (and if the current-user fetch
    /// fails), in which case sessions join as silent observers. The colour is
    /// derived by the App-layer provider — Core never reaches into the avatar
    /// palette — so this stays a plain value.
    private var localAwareness: LocalAwarenessState?
    /// Our name and color for the native editor's own socket (PR10).
    var localAwarenessState: LocalAwarenessState? { localAwareness }
    private var awarenessGeneration = 0

    /// The signed-in account may have changed (`SessionStore.signInGeneration`):
    /// forget who we were until `refreshLocalAwareness` learns the new one, and
    /// drop any answer still in flight for the previous account.
    func forgetLocalAwareness() {
        awarenessGeneration += 1
        localAwareness = nil
    }

    private let serverBaseURL: URL
    private let cookieProvider: @Sendable () -> [HTTPCookie]
    private let featureEnabled: @MainActor () -> Bool
    private let isOffline: @MainActor () -> Bool
    private let serverConfigProvider: @Sendable () async -> ServerConfig?
    private let localStateProvider: @Sendable () async -> LocalAwarenessState?
    private let socketFactory: WebSocketFactory

    init(
        serverBaseURL: URL,
        cookieProvider: @escaping @Sendable () -> [HTTPCookie],
        featureEnabled: @escaping @MainActor () -> Bool,
        isOffline: @escaping @MainActor () -> Bool,
        serverConfigProvider: @escaping @Sendable () async -> ServerConfig?,
        localStateProvider: @escaping @Sendable () async -> LocalAwarenessState? = { nil },
        socketFactory: @escaping WebSocketFactory
    ) {
        self.serverBaseURL = serverBaseURL
        self.cookieProvider = cookieProvider
        self.featureEnabled = featureEnabled
        self.isOffline = isOffline
        self.serverConfigProvider = serverConfigProvider
        self.localStateProvider = localStateProvider
        self.socketFactory = socketFactory
    }

    /// Learns whether this deployment runs the collaboration server (from
    /// `GET /config/`), so the view doesn't reach past its view model to do
    /// networking. Best-effort — a failed fetch leaves live collaboration off.
    func refreshServerSupport() async {
        let config = await serverConfigProvider()
        serverSupportsLiveCollaboration = config?.supportsLiveCollaboration ?? false
    }

    /// Learns our own awareness (display name + colour) once, so new sessions
    /// announce our presence. Best-effort — a failed fetch leaves sessions as
    /// silent observers (they still track peers). Runs at launch, but a document
    /// can open *before* it resolves (the fetch races navigation), so a change
    /// is picked up by the next native session built. Idempotent — no work when
    /// the value is unchanged.
    func refreshLocalAwareness() async {
        let generation = awarenessGeneration
        let resolved = await localStateProvider()
        // A sign-in change meanwhile: this answer may be the previous account's.
        guard generation == awarenessGeneration, resolved != localAwareness else { return }
        localAwareness = resolved
    }

    /// The current gate result, in the roadmap's fixed order.
    var availability: LiveCollaborationAvailability {
        liveCollaborationAvailability(
            featureEnabled: featureEnabled(), isOffline: isOffline(),
            serverSupports: serverSupportsLiveCollaboration, provenUnavailable: false)
    }

    /// scenePhase background: no socket may be opened while backgrounded.
    func suspend() {
        isSuspended = true
        notifyObservers(suspended: true)
    }

    /// scenePhase foreground: a no-op unless we were suspended (a brief `.inactive`
    /// blip never suspended).
    func resume() {
        guard isSuspended else { return }
        isSuspended = false
        notifyObservers(suspended: false)
    }

    /// Reconnect trigger, shared with draft sync: on the `ConnectivityMonitor`
    /// false→true edge. Ignored while suspended — the app is backgrounded and must
    /// not reopen sockets.
    func reconnect() {
        guard !isSuspended else { return }
        notifyObservers(suspended: false)
    }

    /// PR09a: a socket for a native replica. `NativeCollaborationBinding` owns
    /// the replica and the session; this manager only dials, so nothing here
    /// tracks it. The URL and framing follow `config` (y-websocket for Docs 6,
    /// Hocuspocus before), origin-pinned like every socket. Nil while suspended,
    /// switched off or working offline, or when the URL cannot be pinned.
    func nativeTransport(for documentID: UUID, config: ServerConfig) -> CollaborationTransport? {
        guard !isSuspended, featureEnabled(), !isOffline(),
            let request = CollaborationEndpoint.webSocketRequest(
                serverBaseURL: serverBaseURL, documentID: documentID, cookies: cookieProvider(), config: config)
        else { return nil }
        return CollaborationTransport(
            socket: socketFactory(request), wireProtocol: CollaborationWireProtocol(config: config),
            documentName: documentID.uuidString.lowercased())
    }

    /// Registers an observer (weakly; once) for the background and reconnect edges.
    func addLifecycleObserver(_ observer: any CollaborationLifecycleObserver) {
        lifecycleObservers.removeAll { $0.observer == nil }
        guard !lifecycleObservers.contains(where: { $0.observer === observer }) else { return }
        lifecycleObservers.append(WeakObserver(observer: observer))
    }

    private func notifyObservers(suspended: Bool) {
        for entry in lifecycleObservers {
            if suspended { entry.observer?.collaborationSuspended() } else { entry.observer?.collaborationResumed() }
        }
    }
}

extension DocumentCollaborationManager {
    /// A manager that never opens a socket — for `#Preview`s (and any view test)
    /// that only needs the environment value present. Gated off (`featureEnabled`
    /// false), so `nativeTransport` always returns nil and the socket factory is
    /// never invoked.
    static func inert() -> DocumentCollaborationManager {
        DocumentCollaborationManager(
            serverBaseURL: URL(string: "https://example.com/api/v1.0/")!,
            cookieProvider: { [] },
            featureEnabled: { false },
            isOffline: { true },
            serverConfigProvider: { nil },
            socketFactory: URLSessionWebSocket.factory())
    }
}
