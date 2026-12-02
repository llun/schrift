import UIKit
import XCTest

/// A new test window, without the iOS 26 deprecations of `UIWindow()` and `UIWindow(frame:)`.
///
/// With no `frame` the window belongs to the host scene and has the scene's bounds — for
/// tests that need a key window or a first responder. With a `frame` it is detached from the
/// scene again, as a `UIWindow(frame:)` window was, so its geometry is exactly the frame with
/// no safe-area insets.
@MainActor
func makeTestWindow(frame: CGRect? = nil) throws -> UIWindow {
    let scene = try XCTUnwrap(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
        "the unit-test host app has a connected window scene")
    let window = UIWindow(windowScene: scene)
    if let frame {
        window.windowScene = nil
        window.frame = frame
    }
    return window
}
