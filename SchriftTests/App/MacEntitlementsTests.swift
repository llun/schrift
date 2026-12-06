import XCTest

/// The Mac sandbox stays exactly this narrow, and only the Mac build carries it: an iOS build
/// must not pick up the entitlements file.
final class MacEntitlementsTests: XCTestCase {
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    func testMacEntitlementsAreSandboxNetworkClientAndUserSelectedReadOnly() throws {
        let data = try Data(contentsOf: root.appendingPathComponent("Schrift/App/Schrift-Mac.entitlements"))
        let plist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Bool])
        XCTAssertEqual(
            plist,
            [
                "com.apple.security.app-sandbox": true,
                "com.apple.security.network.client": true,
                "com.apple.security.files.user-selected.read-only": true,
            ])
    }

    func testEntitlementsApplyToTheMacSDKOnly() throws {
        let project = try String(contentsOf: root.appendingPathComponent("project.yml"), encoding: .utf8)
        let lines = project.split(separator: "\n").filter { $0.contains("CODE_SIGN_ENTITLEMENTS") }
        XCTAssertEqual(lines.count, 1, "\(lines)")
        XCTAssertTrue(lines.allSatisfy { $0.contains("CODE_SIGN_ENTITLEMENTS[sdk=macosx*]") }, "\(lines)")
    }
}
