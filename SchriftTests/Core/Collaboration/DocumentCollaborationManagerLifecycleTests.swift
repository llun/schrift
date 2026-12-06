import XCTest

@testable import Schrift
@testable import SchriftCore

@MainActor
private final class LifecycleObserverSpy: CollaborationLifecycleObserver {
    private(set) var suspendedCount = 0
    private(set) var resumedCount = 0

    func collaborationSuspended() { suspendedCount += 1 }
    func collaborationResumed() { resumedCount += 1 }
}

@MainActor
final class DocumentCollaborationManagerLifecycleTests: DocumentCollaborationManagerTestCase {
    /// The inert preview manager is gated off and offline, so it never dials.
    func testInertManagerNeverDials() {
        let manager = DocumentCollaborationManager.inert()
        XCTAssertNil(manager.nativeTransport(for: docID, config: ServerConfig(releaseVersion: "6.0.0")))
    }

    func testNativeTransportIsNilWhenFeatureDisabled() {
        let spy = ManagerSocketFactorySpy()
        let manager = makeManager(feature: false, spy: spy)
        XCTAssertNil(manager.nativeTransport(for: docID, config: ServerConfig(releaseVersion: "6.0.0")))
        XCTAssertTrue(spy.sockets.isEmpty)
    }

    func testNativeTransportIsNilWhileOffline() {
        let spy = ManagerSocketFactorySpy()
        let manager = makeManager(offline: true, spy: spy)
        XCTAssertNil(manager.nativeTransport(for: docID, config: ServerConfig(releaseVersion: "6.0.0")))
        XCTAssertTrue(spy.sockets.isEmpty)
    }

    func testNativeTransportIsNilWhileSuspended() {
        let spy = ManagerSocketFactorySpy()
        let manager = makeManager(spy: spy)
        manager.suspend()
        XCTAssertNil(manager.nativeTransport(for: docID, config: ServerConfig(releaseVersion: "6.0.0")))
        XCTAssertTrue(spy.sockets.isEmpty)
    }

    func testNativeTransportDialsOriginPinnedURLWithCookieHeader() throws {
        let spy = ManagerSocketFactorySpy()
        let cookie = HTTPCookie(properties: [
            .domain: "docs.example.org", .path: "/", .name: "sessionid", .value: "abc",
        ])!
        let manager = makeManager(cookies: [cookie], spy: spy)
        let config = ServerConfig(
            releaseVersion: "6.0.0", collaborationWsUrl: "wss://untrusted.example/collaboration/ws/v1/team")
        XCTAssertNotNil(manager.nativeTransport(for: docID, config: config))
        let request = try XCTUnwrap(spy.requests.last)
        XCTAssertEqual(
            request.url?.absoluteString,
            "wss://docs.example.org/collaboration/ws/v1/team/\(docID.uuidString.lowercased())")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), "https://docs.example.org")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "sessionid=abc")
    }

    func testSuspendNotifiesObserversOnceAndResumeOnlyAfterSuspend() {
        let spy = ManagerSocketFactorySpy()
        let manager = makeManager(spy: spy)
        let observer = LifecycleObserverSpy()
        manager.addLifecycleObserver(observer)

        manager.resume()
        XCTAssertEqual(observer.suspendedCount, 0)
        XCTAssertEqual(observer.resumedCount, 0, "resume before any suspend is a no-op")

        manager.suspend()
        XCTAssertEqual(observer.suspendedCount, 1)
        XCTAssertEqual(observer.resumedCount, 0)

        manager.resume()
        XCTAssertEqual(observer.resumedCount, 1)
    }

    func testReconnectIsIgnoredWhileSuspended() {
        let spy = ManagerSocketFactorySpy()
        let manager = makeManager(spy: spy)
        let observer = LifecycleObserverSpy()
        manager.addLifecycleObserver(observer)
        manager.suspend()

        manager.reconnect()

        XCTAssertEqual(observer.resumedCount, 0, "reconnect must not resume while backgrounded")
        XCTAssertNil(manager.nativeTransport(for: docID, config: ServerConfig(releaseVersion: "6.0.0")))
    }
}
