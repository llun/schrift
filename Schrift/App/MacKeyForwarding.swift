import UIKit

/// On the Mac every custom title bar button is a window scene of its own. A key no view takes goes
/// from the window's scene to the application, which hands it back to AppKit, which offers it to
/// every scene in the window, and each does the same. With a page open that is five rounds, and
/// UIKit stops the app at more than four. This lets the first scene pass the key on, as before, and
/// stops the rounds inside it. SwiftUI owns the window, the scene and the application, so there is
/// no subclass to override; the method is added to the scene class instead.
@MainActor func passUnusedKeysOnOnce(from scene: AnyClass) {
    let selector = #selector(UIResponder.pressesBegan(_:with:))
    guard let method = class_getInstanceMethod(scene, selector) else { return }
    typealias PressesBegan = @convention(c) (UIResponder, Selector, NSSet, UIPressesEvent?) -> Void
    let inherited = unsafeBitCast(method_getImplementation(method), to: PressesBegan.self)
    var isPassingOn = false
    let once: @convention(block) (UIResponder, NSSet, UIPressesEvent?) -> Void = { scene, presses, event in
        guard !isPassingOn else { return }
        isPassingOn = true
        defer { isPassingOn = false }
        inherited(scene, selector, presses, event)
    }
    // Adds nothing if a later UIKit gives the scene its own version.
    class_addMethod(scene, selector, imp_implementationWithBlock(once), method_getTypeEncoding(method))
}
