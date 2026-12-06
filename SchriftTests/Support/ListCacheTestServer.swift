import Foundation

@testable import Schrift
@testable import SchriftCore

/// The server the list caches in tests are bound to (production binds each to its client's
/// `serverOrigin`). The tests that are about server scoping pass `serverOrigin:` themselves.
let listCacheTestServerOrigin = "https://docs.example.org"

extension DocumentCacheStore {
    convenience init(userDefaults: UserDefaults) {
        self.init(userDefaults: userDefaults, serverOrigin: listCacheTestServerOrigin)
    }
}

extension DocumentChildrenCacheStore {
    convenience init(userDefaults: UserDefaults, limit: Int = 100, now: @escaping () -> Date = Date.init) {
        self.init(userDefaults: userDefaults, serverOrigin: listCacheTestServerOrigin, limit: limit, now: now)
    }
}
