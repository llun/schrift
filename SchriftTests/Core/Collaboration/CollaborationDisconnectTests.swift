import Foundation
import XCTest

@testable import Schrift
@testable import SchriftCore

private final class RedirectRequestCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var request: URLRequest?

    func set(_ request: URLRequest?) { lock.withLock { self.request = request } }
    var value: URLRequest? { lock.withLock { request } }
}

/// Close-code classification: only 1000 is the terminal permission-reset; every
/// other peer close is a reconnect candidate. Plus the text-frame rejection.
final class CollaborationDisconnectTests: XCTestCase {
    func testNormalClosureIsPermissionsReset() {
        XCTAssertEqual(CollaborationDisconnect.classify(closeCode: .normalClosure), .permissionsReset)
    }

    func testOtherCodesAreTransient() {
        for code: URLSessionWebSocketTask.CloseCode in [.goingAway, .abnormalClosure, .invalid, .internalServerError] {
            XCTAssertEqual(CollaborationDisconnect.classify(closeCode: code), .transient, "\(code)")
        }
    }

    func testWebSocketDataUnwrapsBinaryFrame() throws {
        XCTAssertEqual(try webSocketData(from: .data(Data([0x01, 0x02]))), Data([0x01, 0x02]))
    }

    func testWebSocketDataRejectsTextFrame() {
        assertThrows(WebSocketProtocolError.unexpectedTextFrame) { _ = try webSocketData(from: .string("oops")) }
    }

    /// URLSession's default limit of 1 MiB is under one update the editor writes itself (a 2 MiB
    /// paste): the receive failed, which read as a dropped connection, and every other reader of the
    /// page reconnected for ever.
    func testTheSocketTakesAnUpdateTheEditorCanWrite() throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let request = URLRequest(url: try XCTUnwrap(URL(string: "wss://docs.example.org/collaboration/ws/")))
        let task = URLSessionWebSocket.task(for: request, in: session)
        XCTAssertEqual(task.maximumMessageSize, URLSessionWebSocket.maximumMessageSize)
        XCTAssertGreaterThanOrEqual(task.maximumMessageSize, 4 * BlockNoteSubtreePayload.maxBytes)
        XCTAssertLessThanOrEqual(
            task.maximumMessageSize, 8 * 1024 * 1024, "decoded, an update costs 30 to 40 times its size")
        task.cancel()
    }

    /// A server or proxy that refuses one of our messages as too large closes with 1009, and would
    /// refuse it again on every new connection.
    func testA1009CloseIsAMessageTooLarge() {
        XCTAssertEqual(CollaborationDisconnect.classify(closeCode: .messageTooBig), .messageTooLarge)
    }

    /// What URLSession reports for a message over the limit (seen on a real socket: POSIX error 40).
    func testAnOversizedMessageIsToldFromADroppedConnection() {
        XCTAssertTrue(CollaborationDisconnect.isMessageTooLarge(POSIXError(.EMSGSIZE)))
        XCTAssertTrue(CollaborationDisconnect.isMessageTooLarge(NSError(domain: NSPOSIXErrorDomain, code: 40)))
        XCTAssertFalse(CollaborationDisconnect.isMessageTooLarge(POSIXError(.ECONNRESET)))
        XCTAssertFalse(CollaborationDisconnect.isMessageTooLarge(URLError(.networkConnectionLost)))
        XCTAssertFalse(CollaborationDisconnect.isMessageTooLarge(NSError(domain: NSURLErrorDomain, code: 40)))
    }

    func testWebSocketSessionDelegateRefusesUpgradeRedirects() {
        let initialURL = URL(string: "https://docs.example.org/collaboration/ws/")!
        let destinationURL = URL(string: "https://other.example/collaboration/ws/")!
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: initialURL)
        let response = HTTPURLResponse(url: initialURL, statusCode: 302, httpVersion: nil, headerFields: [:])!
        let request = URLRequest(url: destinationURL)
        let capture = RedirectRequestCapture()

        CollaborationWebSocketSessionDelegate().urlSession(
            session, task: task, willPerformHTTPRedirection: response, newRequest: request,
            completionHandler: { capture.set($0) })

        XCTAssertNil(capture.value)
    }
}
