import SwiftUI

/// The compact shell's stack, which opens its path only once its first screen is on screen.
///
/// Folding an iPhone Duo swaps this in for the split view with a page already open, and iOS 27.1
/// then strands the page's toolbar: no Back, Edit, Share or Options, only blank circles. Pushing
/// the page after the swap keeps them.
struct CompactNavigationStack<Route: Hashable, Root: View>: View {
    @Binding var path: [Route]
    @ViewBuilder let root: Root
    @State private var hasAppeared = false

    var body: some View {
        // Constant, not gated in a closure: a stack that has not appeared must not write its empty
        // path back over the open page.
        NavigationStack(path: hasAppeared ? $path : .constant([])) {
            root.background { DidAppear { hasAppeared = true } }
        }
        .transaction(value: hasAppeared) { $0.disablesAnimations = true }
    }
}

/// Reports UIKit's `viewDidAppear`. SwiftUI's `onAppear` and `task` run before the swap has
/// finished, too early to push.
struct DidAppear: UIViewControllerRepresentable {
    let action: () -> Void

    func makeUIViewController(context: Context) -> Controller { Controller(action: action) }
    func updateUIViewController(_ controller: Controller, context: Context) {}

    final class Controller: UIViewController {
        private let action: () -> Void

        init(action: @escaping () -> Void) {
            self.action = action
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            action()
        }
    }
}
