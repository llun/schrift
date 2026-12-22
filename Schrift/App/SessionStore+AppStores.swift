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
            // The disk cache is scanned on every load, so it must go as well as the decoded
            // thumbnails the attachment cards keep in memory: both are the leaving account's.
            clearImageCache: {
                ImageCacheStore().removeAll()
                AttachmentThumbnailCache.clear()
            },
            clearMediaDropStaging: { NativeMediaDropPaste.removeStagingRoot() },
            endMediaPlayback: { NativeMediaPresenter.endSession() })
    }
}
