import SwiftUI
import XCTest

@testable import Schrift
@testable import SchriftCore

@MainActor
final class AppearanceStoreTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!
    override func setUp() async throws {
        suiteName = "AppearanceStoreTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }
    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
    }

    func testDefaultsToSystem() {
        XCTAssertEqual(AppearanceStore(userDefaults: defaults).selected, .system)
    }

    /// `.system` must be `nil` so `.preferredColorScheme(nil)` lets the OS decide; the others force a scheme.
    func testOnlyTheExplicitChoicesForceAColorScheme() {
        XCTAssertNil(AppAppearance.system.colorScheme)
        XCTAssertEqual(AppAppearance.light.colorScheme, .light)
        XCTAssertEqual(AppAppearance.dark.colorScheme, .dark)
    }

    func testPersistsSelection() {
        let store = AppearanceStore(userDefaults: defaults)
        store.selected = .dark
        XCTAssertEqual(AppearanceStore(userDefaults: defaults).selected, .dark)
    }
}
