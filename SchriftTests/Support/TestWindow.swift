import UIKit

/// A test window without the iOS 26 deprecations of `UIWindow()` and `UIWindow(frame:)`.
///
/// With no `frame` it is the host scene's window, at the scene's bounds — for tests that
/// need a key window or a first responder. With a `frame` it is detached from the scene
/// again, as `UIWindow(frame:)` was, so it gets no safe-area insets and no scene resizes
/// and its geometry is exactly the frame.
@MainActor
func makeTestWindow(frame: CGRect? = nil) -> UIWindow {
    // The unit-test host is the app itself, so it always has a connected scene.
    let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first!
    let window = UIWindow(windowScene: scene)
    if let frame {
        window.windowScene = nil
        window.frame = frame
    }
    return window
}
