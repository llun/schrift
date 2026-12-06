import XCTest

@testable import Schrift
@testable import SchriftCore

/// The native editor's live gate: the server's Docs 6 collaboration socket and
/// the document's `abilities.update`.
final class NativeLiveCollaborationGateTests: XCTestCase {
    func testNativeLiveNeedsBothInputs() {
        XCTAssertTrue(nativeLiveCollaborationEligible(serverSupports: true, canUpdate: true))
        for missing in 0..<2 {
            var inputs = [true, true]
            inputs[missing] = false
            XCTAssertFalse(
                nativeLiveCollaborationEligible(serverSupports: inputs[0], canUpdate: inputs[1]),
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
