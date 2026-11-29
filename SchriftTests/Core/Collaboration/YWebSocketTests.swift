import XCTest

@testable import Schrift

@MainActor
final class YWebSocketTests: DocumentCollaborationManagerTestCase {
    // Read-only yhub capture, s4/ws-frames.json. These are server frames, not
    // generated with the implementation under test. The snapshot has a map marker.
    private let capturedStep1 = Data(base64Encoded: "AAAHAYG+zJYCAQ==")!
    private let capturedStep2 = Data(
        base64Encoded:
            "AAFqAQGBvsyWAgAIAShkb2MtNzJlYmUxYmItYjkyNy00OWQwLTk1NTQtODIzNTgyN2UyYzVhAXczYnJvYWRjYXN0OiBkb2MtNzJlYmUxYmItYjkyNy00OWQwLTk1NTQtODIzNTgyN2UyYzVhAA=="
    )!
    private let keepalive = Data(base64Encoded: "AQEA")!

    private func yhubManager(_ spy: ManagerSocketFactorySpy) -> DocumentCollaborationManager {
        DocumentCollaborationManager(
            serverBaseURL: baseURL, cookieProvider: { [] }, featureEnabled: { true }, isOffline: { false },
            socketFactory: spy.factory)
    }

    private func yhubConfig() -> ServerConfig {
        ServerConfig(
            releaseVersion: "6.0.0", collaborationWsUrl: "wss://untrusted.example/collaboration/ws/v1/team")
    }

    // MARK: - Native live transport

    func testNativeTransportDialsTheDocs6RoomWithoutTheManagerTrackingIt() async throws {
        let spy = ManagerSocketFactorySpy()
        let manager = yhubManager(spy)
        let transport = try XCTUnwrap(manager.nativeTransport(for: docID, config: yhubConfig()))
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
        XCTAssertNil(manager.nativeTransport(for: docID, config: yhubConfig()), "no socket while backgrounded")
    }

    func testNativeTransportStaysClosedWhileWorkingOffline() {
        let spy = ManagerSocketFactorySpy()
        let manager = makeManager(offline: true, spy: spy)
        XCTAssertNil(manager.nativeTransport(for: docID, config: ServerConfig(releaseVersion: "6.0.0")))
        XCTAssertTrue(spy.sockets.isEmpty)
    }

    // MARK: - Captured yhub handshake

    /// The captured server frames, replayed over the native transport: the step2 reaches the
    /// replica owner verbatim (so the snapshot applies), and the keepalive changes no content.
    func testCapturedHandshakeAppliesSnapshotAndKeepalive() async throws {
        let spy = ManagerSocketFactorySpy()
        let manager = yhubManager(spy)
        let transport = try XCTUnwrap(manager.nativeTransport(for: docID, config: yhubConfig()))
        defer { manager.suspend() }
        let updates = SyncUpdateRecorder()
        let session = DocumentCollaborationSession(
            documentName: docID.uuidString.lowercased(), transport: transport, wireProtocol: .yWebSocket,
            onSyncUpdate: { updates.append($0) },
            initialSyncStep1: { Data([0x00]) })
        session.start()
        await waitUntil { spy.sockets.count == 1 && spy.sockets[0].sentFrames.count == 1 }
        let socket = spy.sockets[0]
        XCTAssertEqual(socket.sentFrames[0], Data([0, 0, 1, 0]), "plain y-websocket, no room prefix")
        XCTAssertEqual(spy.requests[0].url?.path, "/collaboration/ws/v1/team/\(docID.uuidString.lowercased())")
        XCTAssertEqual(spy.requests[0].url?.host, baseURL.host)
        XCTAssertEqual(spy.requests[0].value(forHTTPHeaderField: "Origin"), "https://docs.example.org")
        XCTAssertTrue(updates.isEmpty, "nothing applied before the server's step2")

        socket.deliver(message: capturedStep1)
        socket.deliver(message: capturedStep2)
        await waitUntil { updates.count == 1 }
        let captured = try SyncMessage(decodingPayload: Data(capturedStep2.dropFirst())).data
        XCTAssertEqual(updates.last, captured, "the captured step2 reaches the replica owner verbatim")
        let expected = YDoc(clientID: 99)
        defer { expected.destroy() }
        try expected.applyUpdate(try YUpdateDecoder.decode(captured))
        let applied = YDoc(clientID: 99)
        defer { applied.destroy() }
        try applied.applyUpdate(try YUpdateDecoder.decode(try XCTUnwrap(updates.last)))
        XCTAssertEqual(try YStateEncoder.encodeStateAsUpdate(applied), try YStateEncoder.encodeStateAsUpdate(expected))

        // The keepalive is an empty awareness frame: it changes no content and the session stays live.
        socket.deliver(message: keepalive)
        socket.deliver(message: capturedStep1)
        await waitUntil { session.state == DocumentCollaborationSession.State.live }
        XCTAssertEqual(updates.count, 1, "the keepalive carried no update")
        XCTAssertTrue(session.peers.isEmpty)
        session.stop()
    }
}

@MainActor
private final class SyncUpdateRecorder {
    private(set) var received: [Data] = []
    var count: Int { received.count }
    var last: Data? { received.last }
    var isEmpty: Bool { received.isEmpty }
    func append(_ data: Data) { received.append(data) }
}
