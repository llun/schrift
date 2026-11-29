import XCTest

@testable import Schrift

/// Records every socket the manager builds, and the request used, so tests can
/// inspect handshakes and reconnects. Lock-guarded because the factory is
/// `@Sendable`.
final class ManagerSocketFactorySpy: @unchecked Sendable {
    private let lock = NSLock()
    private var _sockets: [FakeWebSocket] = []
    private var _requests: [URLRequest] = []

    var factory: WebSocketFactory {
        { request in
            let socket = FakeWebSocket()
            self.lock.withLock {
                self._sockets.append(socket)
                self._requests.append(request)
            }
            return socket
        }
    }

    var sockets: [FakeWebSocket] { lock.withLock { _sockets } }
    var requests: [URLRequest] { lock.withLock { _requests } }
}

/// Shared manager builders for the `DocumentCollaborationManager…Tests` classes.
/// Holds no tests.
@MainActor
class DocumentCollaborationManagerTestCase: XCTestCase {
    let baseURL = URL(string: "https://docs.example.org/api/v1.0/")!
    let docID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!

    func makeManager(
        feature: Bool = true, offline: Bool = false, server: Bool = true,
        cookies: [HTTPCookie] = [], config: ServerConfig? = nil, spy: ManagerSocketFactorySpy
    ) -> DocumentCollaborationManager {
        let manager = DocumentCollaborationManager(
            serverBaseURL: baseURL,
            cookieProvider: { cookies },
            featureEnabled: { feature },
            isOffline: { offline },
            serverConfigProvider: { config },
            socketFactory: spy.factory)
        manager.serverSupportsLiveCollaboration = server
        return manager
    }
}
