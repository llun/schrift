import SwiftUI

#if targetEnvironment(macCatalyst)
    import UIKit
#endif

/// Where the Mac title bar's sidebar toggle lives: the sidebar column while it is open, the
/// detail's leading edge once it is collapsed (the sidebar's own toolbar items go with it).
enum MacSidebarToggleSlot: Equatable {
    case sidebar
    case detail
    case none
}

/// The Mac draws its own sidebar toggle beside the window buttons, so it is in the sidebar column
/// while that is open and in the detail once it is collapsed. iPhone and iPad keep the system one.
func macSidebarToggleSlot(isMac: Bool, sidebarVisible: Bool) -> MacSidebarToggleSlot {
    guard isMac else { return .none }
    return sidebarVisible ? .sidebar : .detail
}

/// The pages tree duplicates the sidebar's tree, so the Mac shows its toolbar button only once the
/// sidebar is collapsed. iPhone and iPad have no sidebar to duplicate.
func macShowsPagesTreeButton(isMac: Bool, sidebarVisible: Bool) -> Bool {
    !isMac || !sidebarVisible
}

/// The Mac sidebar's titlebar carries the toggle and the create action, not the app or section
/// name. iPhone and iPad keep their navigation titles.
func macSidebarNavigationTitle(_ title: String, isMac: Bool) -> String {
    isMac ? "" : title
}

/// The Mac window's smallest size: the sidebar at its narrowest beside a document as wide as the
/// editor's reading column, and as tall as the Settings sheet's own minimum. Narrower and the open
/// document is squeezed below a readable measure; shorter and its header and a screenful don't fit.
let macWindowMinimumSize = CGSize(
    width: MacSidebarWidth.minimum + DocsSpacing.readingColumnWidth, height: 520)

/// The title bar's words for the page's own editing status, so the two never disagree. Nil leaves
/// the sync caption. "Save" is the page's button; the title bar only says what it means.
func macTitleBarStatus(_ status: SaveStatusDisplay) -> L10nKey? {
    switch status {
    case .none: return nil
    case .save: return .editor_sync_edited_just_now
    case .saving: return .editor_saving
    case .saved: return .editor_saved
    case .savedOnDevice: return .editor_sync_saved_on_device
    case .retry: return .editor_save_failed
    }
}

/// The Mac title bar: the system's row, with the window title hidden so the open document's title
/// and sync state (a toolbar item) are the only title. iPhone and iPad keep their own bars.
extension View {
    func macTitleBar() -> some View {
        #if targetEnvironment(macCatalyst)
            modifier(MacTitleBar())
        #else
            self
        #endif
    }

    /// Removes the system sidebar toggle on the Mac, where the title bar draws its own beside the
    /// window buttons. iPhone and iPad keep the system one.
    @ViewBuilder func macRemovesSystemSidebarToggle() -> some View {
        #if targetEnvironment(macCatalyst)
            toolbar(removing: .sidebarToggle)
        #else
            self
        #endif
    }

    /// The Mac title bar's sidebar toggle, in the slot that is on screen.
    @ViewBuilder func macSidebarToggle(
        slot: MacSidebarToggleSlot, isVisible: Bool, action: @escaping () -> Void
    ) -> some View {
        #if targetEnvironment(macCatalyst)
            toolbar {
                if macSidebarToggleSlot(isMac: true, sidebarVisible: isVisible) == slot {
                    ToolbarItem(placement: .topBarLeading) {
                        MacSidebarToggleButton(action: action)
                    }
                    .macTitleBarItem()
                }
            }
        #else
            self
        #endif
    }
}

#if targetEnvironment(macCatalyst)
    private struct MacTitleBar: ViewModifier {
        func body(content: Content) -> some View {
            content
                .onAppear { configureWindow(hidingTitle: true) }
                .onDisappear { configureWindow(hidingTitle: false) }
        }

        /// The window title stays hidden: the document's title is a toolbar item of its own, and
        /// with no document open the title bar shows nothing. No toolbar is set, so the system
        /// carries the sidebar's and the open document's navigation items into the title bar row.
        /// The scene's own size restrictions are what stop the window being dragged narrower than
        /// the sidebar and a document.
        private func configureWindow(hidingTitle: Bool) {
            for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
                scene.titlebar?.titleVisibility = hidingTitle ? .hidden : .visible
                scene.sizeRestrictions?.minimumSize = macWindowMinimumSize
            }
        }
    }

    /// The Mac title bar's title: the open document's title over its sync state, from the same
    /// caption the document header uses. A leading item, since a principal one never reaches the
    /// Mac's toolbar. The item only exists in the document shell, so with no
    /// document open the title bar shows nothing.
    struct MacTitleBarTitle: View {
        @Environment(\.docsTheme) private var theme
        @Environment(LocalizationStore.self) private var loc

        let title: String
        let status: SaveStatusDisplay
        let hasUnsavedLocalContent: Bool
        let hasConflict: Bool
        let showsOfflineStatus: Bool
        let controlsOffline: Bool
        let saveState: EditorViewModel.SaveState
        let lastSyncedAt: Date?

        var body: some View {
            TimelineView(.periodic(from: .now, by: 60)) { context in
                let caption = syncCaption(
                    hasUnsavedLocalContent: hasUnsavedLocalContent,
                    hasConflict: hasConflict,
                    isOffline: showsOfflineStatus,
                    controlsOffline: controlsOffline,
                    saveState: saveState,
                    lastSyncedAt: lastSyncedAt,
                    now: context.date,
                    locale: loc.locale)
                VStack(alignment: .leading, spacing: 0) {
                    Text(loc.documentTitle(title))
                        .font(DocsFont.headline)
                        .foregroundStyle(theme.colors.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(macTitleBarStatus(status).map { loc[$0] } ?? resolved(caption.text))
                        .font(DocsFont.caption)
                        .foregroundStyle(theme.colors.textTertiary)
                        .lineLimit(1)
                }
                // At most 40% of the detail column; the cap keeps a long title off the buttons.
                .frame(maxWidth: 320, alignment: .leading)
                .accessibilityElement(children: .combine)
            }
        }

        private func resolved(_ text: SyncCaptionText) -> String {
            switch text {
            case .key(let key): return loc[key]
            case .syncedAgo(let ago): return loc.format(.editor_sync_ago, ago)
            }
        }
    }

    /// Keeps a title bar item as the app draws it. macOS turns an item that holds a `Menu` into one
    /// pull-down button of its own, which left Edit and Share out and could not be seen in light mode.
    struct MacTitleBarHost<Content: View>: UIViewControllerRepresentable {
        @Environment(\.docsTheme) private var theme
        @Environment(LocalizationStore.self) private var loc

        @ViewBuilder let content: Content

        func makeUIViewController(context: Context) -> UIHostingController<AnyView> {
            let host = UIHostingController(rootView: root)
            host.view.backgroundColor = .clear
            host.safeAreaRegions = []
            return host
        }

        func updateUIViewController(_ host: UIHostingController<AnyView>, context: Context) {
            host.rootView = root
        }

        func sizeThatFits(
            _ proposal: ProposedViewSize, uiViewController host: UIHostingController<AnyView>, context: Context
        ) -> CGSize? {
            host.sizeThatFits(in: UIView.layoutFittingExpandedSize)
        }

        /// The host starts without the title bar's environment, so what the buttons read is handed over.
        private var root: AnyView { AnyView(content.environment(\.docsTheme, theme).environment(loc)) }
    }

    /// The Mac title bar's sidebar toggle, in place of the system one so it sits beside the window
    /// buttons instead of at the sidebar's divider.
    struct MacSidebarToggleButton: View {
        @Environment(LocalizationStore.self) private var loc

        let action: () -> Void

        var body: some View {
            Button(action: action) {
                // shortcut: SF Symbol until the font is re-subset with a direction-neutral sidebar
                // glyph; `left_panel_close` would say "close" while the button opens the sidebar.
                Image(systemName: "sidebar.left")
                    .macTitleBarCircle()
            }
            .accessibilityLabel(loc[.mac_sidebar_toggle])
            .accessibilityInputLabels([loc[.mac_sidebar_toggle]])
            .help(loc[.mac_sidebar_toggle])
            .toolbarIconTint()
        }
    }
#endif
