import XCTest

/// The Mac sandbox stays exactly this narrow, and only the Mac build carries it: an iOS build
/// must not pick up the entitlements file.
final class MacEntitlementsTests: XCTestCase {
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    func testMacEntitlementsAreSandboxNetworkClientUserSelectedReadOnlyAndOwnKeychainGroup() throws {
        let data = try Data(contentsOf: root.appendingPathComponent("Schrift/App/Schrift-Mac.entitlements"))
        let plist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? NSDictionary)
        // The keychain group (this app's own, shared with nothing) makes automatic signing embed a
        // profile, whose application-identifier the data-protection Keychain requires on Mac.
        let expected: NSDictionary = [
            "com.apple.security.app-sandbox": true,
            "com.apple.security.network.client": true,
            "com.apple.security.files.user-selected.read-only": true,
            "keychain-access-groups": ["$(AppIdentifierPrefix)dev.llun.Schrift"],
        ]
        XCTAssertEqual(plist, expected)
    }

    func testEntitlementsApplyToTheMacSDKOnly() throws {
        let project = try String(contentsOf: root.appendingPathComponent("project.yml"), encoding: .utf8)
        let lines = project.split(separator: "\n").filter { $0.contains("CODE_SIGN_ENTITLEMENTS") }
        XCTAssertEqual(lines.count, 1, "\(lines)")
        XCTAssertTrue(lines.allSatisfy { $0.contains("CODE_SIGN_ENTITLEMENTS[sdk=macosx*]") }, "\(lines)")
    }
}
