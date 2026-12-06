import Foundation
import XCTest

/// `UserDefaults` whose values live in this object only, never in `cfprefsd`.
///
/// A test that keeps state in defaults across awaits can lose it to the simulator's
/// preferences daemon: on one CI run cfprefsd stopped persisting suite domains ("Couldn't
/// write values … Path not accessible", tens of thousands of times from mid-shard on), and
/// `NativeEditorAcceptanceTests` then read its replica-ownership marker as gone while the
/// replica was still on disk. The typed getters and setters of `UserDefaults` route through
/// `object(forKey:)` and `set(_:forKey:)`, which is what `InMemoryUserDefaultsTests` checks.
/// Only the accessors overridden here stay in memory: `register(defaults:)`, `value(forKey:)`,
/// `persistentDomain(forName:)` and KVO still reach the real suite, and the app uses none of them.
final class InMemoryUserDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    /// The suite name only satisfies `UserDefaults`; nothing is ever written under it.
    init() {
        super.init(suiteName: "InMemoryUserDefaults.\(UUID().uuidString)")!
    }

    override func object(forKey defaultName: String) -> Any? {
        lock.withLock { values[defaultName] }
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        // Real defaults refuse a non-property-list value; fail the test rather than accept it.
        if let value, !PropertyListSerialization.propertyList(value, isValidFor: .binary) {
            XCTFail("InMemoryUserDefaults: \(defaultName) is not a property-list value")
            return
        }
        lock.withLock { values[defaultName] = value }
    }

    override func removeObject(forKey defaultName: String) {
        lock.withLock { values[defaultName] = nil }
    }

    override func dictionaryRepresentation() -> [String: Any] {
        lock.withLock { values }
    }

    override func removePersistentDomain(forName domainName: String) {
        lock.withLock { values.removeAll() }
    }
}
