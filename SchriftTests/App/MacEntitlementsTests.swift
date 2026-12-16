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
        // profile, whose application-identifier the data-protection Keychain requires on Mac. It
        // follows the bundle id, so a Debug build (dev.llun.Schrift.dev) never reads the
        // TestFlight build's saved sign-in; Release still resolves to dev.llun.Schrift.
        let expected: NSDictionary = [
            "com.apple.security.app-sandbox": true,
            "com.apple.security.network.client": true,
            "com.apple.security.files.user-selected.read-only": true,
            "keychain-access-groups": ["$(AppIdentifierPrefix)$(PRODUCT_BUNDLE_IDENTIFIER)"],
        ]
        XCTAssertEqual(plist, expected)
    }

    func testEntitlementsApplyToTheMacSDKOnly() throws {
        let project = try String(contentsOf: root.appendingPathComponent("project.yml"), encoding: .utf8)
        let lines = project.split(separator: "\n").filter { $0.contains("CODE_SIGN_ENTITLEMENTS") }
        XCTAssertEqual(lines.count, 1, "\(lines)")
        XCTAssertTrue(lines.allSatisfy { $0.contains("CODE_SIGN_ENTITLEMENTS[sdk=macosx*]") }, "\(lines)")
    }

    /// Debug builds are a separate app on the Mac (own container, Keychain and sign-in), while
    /// Release, which TestFlight ships, keeps the App Store id.
    func testDebugBuildsUseTheirOwnBundleIDAndReleaseKeepsTheAppStoreOne() throws {
        let project = try String(contentsOf: root.appendingPathComponent("project.yml"), encoding: .utf8)
        let ids = project.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("PRODUCT_BUNDLE_IDENTIFIER: dev.llun.Schrift") }
        XCTAssertTrue(ids.contains("PRODUCT_BUNDLE_IDENTIFIER: dev.llun.Schrift"), "\(ids)")
        XCTAssertTrue(ids.contains("PRODUCT_BUNDLE_IDENTIFIER: dev.llun.Schrift.dev"), "\(ids)")
        XCTAssertTrue(ids.contains("PRODUCT_BUNDLE_IDENTIFIER: dev.llun.Schrift.dev.watchkitapp"), "\(ids)")
    }
}
