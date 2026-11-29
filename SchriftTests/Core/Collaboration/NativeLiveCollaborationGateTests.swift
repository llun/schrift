import XCTest

@testable import Schrift

/// The native editor's live gate: the native editor on, the server's Docs 6
/// collaboration socket, and the document's `abilities.update`.
final class NativeLiveCollaborationGateTests: XCTestCase {
    func testNativeLiveNeedsAllThreeInputs() {
        XCTAssertTrue(
            nativeLiveCollaborationEligible(
                nativeEnabled: true, serverSupports: true, canUpdate: true))
        for missing in 0..<3 {
            var inputs = [true, true, true]
            inputs[missing] = false
            XCTAssertFalse(
                nativeLiveCollaborationEligible(
                    nativeEnabled: inputs[0], serverSupports: inputs[1], canUpdate: inputs[2]),
                "input \(missing) is required")
        }
    }

    func testNativeServerCapabilityIsADocs6SocketOnly() {
        XCTAssertTrue(
            ServerConfig(releaseVersion: "6.0.0", collaborationWsUrl: "wss://a.example/collaboration/ws/")
                .supportsNativeLiveCollaboration)
        XCTAssertFalse(ServerConfig(releaseVersion: "6.0.0").supportsNativeLiveCollaboration)
        XCTAssertFalse(
            ServerConfig(releaseVersion: "4.8.0", collaborationWsUrl: "wss://a.example/collaboration/ws/")
                .supportsNativeLiveCollaboration, "native typing is Docs 6 only")
    }
}
