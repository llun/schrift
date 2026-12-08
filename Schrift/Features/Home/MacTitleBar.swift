import SwiftUI

#if targetEnvironment(macCatalyst)
    import UIKit
#endif

/// The Mac title bar: the app name after the window controls, in the row where the system draws
/// the sidebar's and the open document's navigation items. iPhone and iPad keep their own bars.
extension View {
    func macTitleBar() -> some View {
        #if targetEnvironment(macCatalyst)
            modifier(MacTitleBar())
        #else
            self
        #endif
    }
}

#if targetEnvironment(macCatalyst)
    private struct MacTitleBar: ViewModifier {
        @Environment(\.docsTheme) private var theme

        /// The title bar row the navigation items are carried into; the traffic lights sit centred in it.
        private let height: CGFloat = 52
        /// Clears the three window controls.
        private let titleLeading: CGFloat = 86

        func body(content: Content) -> some View {
            content
                .overlay(alignment: .top) {
                    HStack {
                        Text(appName)
                            .font(DocsFont.headline)
                            .foregroundStyle(theme.colors.textPrimary)
                            .padding(.leading, titleLeading)
                            .accessibilityHidden(true)
                        Spacer()
                    }
                    .frame(height: height)
                    .ignoresSafeArea(edges: .top)
                    .allowsHitTesting(false)
                }
                .onAppear { configureTitleBars(customRow: true) }
                .onDisappear { configureTitleBars(customRow: false) }
        }

        private var appName: String {
            Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
                ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Schrift"
        }

        /// The window title stays hidden while signed in: the app name is drawn above, beside the
        /// sidebar's own items. No toolbar is set, so the system carries the sidebar's and the
        /// open document's navigation items into the title bar row itself.
        private func configureTitleBars(customRow: Bool) {
            for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
                scene.titlebar?.titleVisibility = customRow ? .hidden : .visible
            }
        }
    }
#endif
