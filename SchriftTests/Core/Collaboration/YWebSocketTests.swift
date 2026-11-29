import XCTest

@testable import Schrift

@MainActor
final class YWebSocketTests: DocumentCollaborationManagerTestCase {
    private func yhubManager(_ spy: ManagerSocketFactorySpy, enabled: Bool = true) async -> DocumentCollaborationManager
    {
        let config = ServerConfig(
            releaseVersion: "6.0.0", collaborationWsUrl: "wss://untrusted.example/collaboration/ws/v1/team")
        let manager = DocumentCollaborationManager(
            serverBaseURL: baseURL, cookieProvider: { [] }, featureEnabled: { true }, isOffline: { false },
            serverConfigProvider: { config },
            localStateProvider: { LocalAwarenessState(name: "A\"da", color: "#123456") },
            socketFactory: spy.factory)
        await manager.refreshServerSupport()
        await manager.refreshLocalAwareness()
        // Pin the manager seam so each test controls availability explicitly.
        manager.serverSupportsLiveCollaboration = enabled
        return manager
    }

    // MARK: - Native live transport (PR09a)

    func testNativeTransportDialsTheDocs6RoomWithoutTheManagerTrackingIt() async throws {
        let spy = ManagerSocketFactorySpy()
        let manager = await yhubManager(spy, enabled: false)
        let config = ServerConfig(
            releaseVersion: "6.0.0", collaborationWsUrl: "wss://untrusted.example/collaboration/ws/v1/team")
        let transport = try XCTUnwrap(manager.nativeTransport(for: docID, config: config))
        XCTAssertEqual(
            spy.requests.last?.url?.absoluteString,
            "wss://docs.example.org/collaboration/ws/v1/team/\(docID.uuidString.lowercased())")
        let session = DocumentCollaborationSession(
            documentName: docID.uuidString.lowercased(), transport: transport, wireProtocol: .yWebSocket,
            initialSyncStep1: { Data([0x00]) })
        session.start()
        await waitUntil { spy.sockets.last?.sentFrames.isEmpty == false }
        XCTAssertEqual(spy.sockets.last?.sentFrames.first?.first, 0, "y-websocket framing, no document prefix")
        session.stop()
        manager.suspend()
        XCTAssertNil(manager.nativeTransport(for: docID, config: config), "no socket while backgrounded")
    }

    func testNativeTransportStaysClosedWhileWorkingOffline() {
        let spy = ManagerSocketFactorySpy()
        let manager = makeManager(offline: true, spy: spy)
        XCTAssertNil(manager.nativeTransport(for: docID, config: ServerConfig(releaseVersion: "6.0.0")))
        XCTAssertTrue(spy.sockets.isEmpty)
    }
}
