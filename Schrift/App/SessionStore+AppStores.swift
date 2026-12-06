import Foundation

extension SessionStore {
    /// A store whose sign-out also clears the app's UIKit-bound stores (image cache, media drop
    /// staging, media playback), which the package cannot name. SchriftApp builds its store here.
    static func withAppStores(
        userDefaults: UserDefaults = .standard,
        keychain: KeychainStoring = KeychainStore(),
        cookieStorage: CookieStoring = HTTPCookieStorage.shared
    ) -> SessionStore {
        SessionStore(
            userDefaults: userDefaults, keychain: keychain, cookieStorage: cookieStorage,
            clearImageCache: { ImageCacheStore().removeAll() },
            clearMediaDropStaging: { NativeMediaDropPaste.removeStagingRoot() },
            endMediaPlayback: { NativeMediaPresenter.endSession() })
    }
}
