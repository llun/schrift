import SwiftUI

#if targetEnvironment(macCatalyst)
    import UIKit
#endif

/// On the Mac, the system tab bar and window title are laid out in the space the split view's
/// full-height sidebar leaves free, so on Home they sat over the document column but on Shared
/// and Profile over the whole window. The Mac draws its own row instead: the app name after the
/// window controls and the tab switcher centred in the window, the same on every tab. An empty
/// unified toolbar keeps the title bar one height whatever the tab holds. iPhone and iPad keep
/// the system tab bar.
extension View {
    func macTitleBar(selection: Binding<AppTab>, labels: [(AppTab, String)]) -> some View {
        #if targetEnvironment(macCatalyst)
            modifier(MacTitleBar(selection: selection, labels: labels))
        #else
            self
        #endif
    }

    /// Applied to each tab's root: the Mac's own switcher replaces the system tab bar.
    @ViewBuilder func hidingSystemTabBarOnMac() -> some View {
        #if targetEnvironment(macCatalyst)
            toolbar(.hidden, for: .tabBar)
        #else
            self
        #endif
    }
}

#if targetEnvironment(macCatalyst)
    private struct MacTitleBar: ViewModifier {
        @Binding var selection: AppTab
        let labels: [(AppTab, String)]
        @Environment(\.docsTheme) private var theme

        /// The unified title bar's height; the traffic lights sit centred in it.
        private let height: CGFloat = 52
        /// Clears the three window controls.
        private let titleLeading: CGFloat = 86

        func body(content: Content) -> some View {
            content
                .overlay(alignment: .top) {
                    ZStack {
                        Picker(selection: $selection) {
                            ForEach(labels, id: \.0) { Text($0.1).tag($0.0) }
                        } label: {
                            EmptyView()
                        }
                        .pickerStyle(.segmented)
                        .fixedSize()
                        HStack {
                            Text(appName)
                                .font(DocsFont.headline)
                                .foregroundStyle(theme.colors.textPrimary)
                                .padding(.leading, titleLeading)
                                .accessibilityHidden(true)
                            Spacer()
                        }
                    }
                    .frame(height: height)
                    .ignoresSafeArea(edges: .top)
                }
                .onAppear { configureTitleBars(customRow: true) }
                .onDisappear { configureTitleBars(customRow: false) }
        }

        private var appName: String {
            Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
                ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Schrift"
        }

        /// Signed out, the window goes back to the system title.
        private func configureTitleBars(customRow: Bool) {
            for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
                guard let titlebar = scene.titlebar else { continue }
                titlebar.titleVisibility = customRow ? .hidden : .visible
                titlebar.toolbar = customRow ? NSToolbar(identifier: "schrift.main") : nil
                titlebar.toolbarStyle = customRow ? .unified : .automatic
            }
        }
    }
#endif
