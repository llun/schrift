import SwiftUI
import UIKit

/// The File menu's document actions: the rows the Mac "…" menu lists for the open document, the
/// wording its pin row reads, and the one closure that runs them.
struct MacDocumentMenuActions {
    let rows: [OptionsAction]
    /// Pin or Unpin, whichever the document's state reads.
    let pinTitle: L10nKey
    let run: @MainActor (OptionsAction.Kind) -> Void
}

/// Whether the File menu offers `kind`: the Mac "…" menu's own rows decide, so both surfaces
/// disable the same things (nothing open, a local document's absent server copy, Share offline).
func macOffersDocumentAction(_ kind: OptionsAction.Kind, of actions: MacDocumentMenuActions?) -> Bool {
    actions?.rows.contains { $0.kind == kind && $0.isEnabled } ?? false
}

/// A menu command runs only while its screen publishes it and no sheet covers the window: the
/// screens behind a sheet keep publishing, so both halves are needed.
func macMenuCommandEnabled(published: Bool, sheetCoversWindow: Bool) -> Bool {
    published && !sheetCoversWindow
}

/// The commands that swap, search or reload the page behind the document are off while anything
/// is over it: a window-level sheet, an editor inside it, or one of its own presentations.
func macDocumentCovered(
    sheetCoversWindow: Bool, editorCoversDocument: Bool?, documentPresentsOverPage: Bool?
) -> Bool {
    sheetCoversWindow || editorCoversDocument == true || documentPresentsOverPage == true
}

/// What the menu bar can run, published by the screen that owns each action through
/// `focusedSceneValue`. Nil when that screen is not on screen or cannot run it now.
extension FocusedValues {
    @Entry var newDocument: (() -> Void)?
    @Entry var searchDocuments: (() -> Void)?
    @Entry var findInDocument: (() -> Void)?
    /// The outline sheet's find, while it is up: ⌘G and ⇧⌘G in the Edit menu (B4).
    @Entry var findNextInDocument: (() -> Void)?
    @Entry var findPreviousInDocument: (() -> Void)?
    @Entry var openSettings: (() -> Void)?
    /// The split view's document trail: Back (⌘[) and Forward (⌘]) in the View menu.
    @Entry var historyBack: (() -> Void)?
    @Entry var historyForward: (() -> Void)?
    /// The open document is being edited, so the Format marks apply.
    @Entry var canFormatDocument: Bool?
    /// Its caret is also somewhere marks and links apply, which a code block is not.
    @Entry var canMarkDocument: Bool?
    /// The caret block's type, for the Format menu's checkmark and for what it offers there.
    @Entry var documentCaretStyle: NativeInputCoordinator.CaretStyle?
    @Entry var documentActions: MacDocumentMenuActions?
    /// A table, column, media or source editor, or the outline, is over the document.
    @Entry var editorCoversDocument: Bool?
    /// The document's own Share, Move, Version history or delete alert, or its Pages drawer, is
    /// over it.
    @Entry var documentPresentsOverPage: Bool?
    @Entry var toggleSidebar: (() -> Void)?
    /// View > Reload, and ⌘R on iPad: the same load as the screen's pull to refresh.
    @Entry var reloadScreen: (() -> Void)?
    /// A sheet covers the window (Settings, re-login): the screens behind it keep publishing, so
    /// their commands are held here instead.
    @Entry var sheetCoversWindow: Bool?
}

/// The reload command's action: only the screen on screen owns it, and only while no load
/// of its own is in flight.
func reloadAction(
    isOnScreen: Bool, isLoading: Bool, reload: @escaping () -> Void
) -> (() -> Void)? {
    isOnScreen && !isLoading ? reload : nil
}

/// What a failed list load says, and whether it offers the same load again. iOS names the pull
/// gesture; the Mac says the plain failure, because a button and View > Reload do the retrying.
struct LoadErrorPresentation: Equatable {
    let textKey: L10nKey
    let canRetry: Bool
}

func loadErrorPresentation(for key: L10nKey, mac: Bool = DocsPlatform.isMac) -> LoadErrorPresentation {
    guard mac else { return LoadErrorPresentation(textKey: key, canRetry: false) }
    switch key {
    case .home_error_load: return LoadErrorPresentation(textKey: .mac_home_error_load, canRetry: true)
    case .share_error_load: return LoadErrorPresentation(textKey: .mac_share_error_load, canRetry: true)
    // Its wording names no gesture already.
    case .shared_error_load, .recently_deleted_error:
        return LoadErrorPresentation(textKey: key, canRetry: true)
    default: return LoadErrorPresentation(textKey: key, canRetry: false)
    }
}

/// The Mac menu bar: Settings… (⌘,) in the app menu, New document replaces New Window (one window
/// only), Find in the Edit menu, the open document's Share/Pin/Move/Duplicate/Delete in File, the sidebar
/// toggle, Reload (⌘R), Back (⌘[) and Forward (⌘]) in View, and a Format menu. Format sends the
/// standard toggle actions, and the three marks with no standard action, up the responder chain,
/// which the editor's text view turns into its own marks and refuses where it cannot format.
struct MacMenuCommands: Commands {
    let loc: LocalizationStore
    @FocusedValue(\.newDocument) private var newDocument
    @FocusedValue(\.searchDocuments) private var searchDocuments
    @FocusedValue(\.findInDocument) private var findInDocument
    @FocusedValue(\.findNextInDocument) private var findNextInDocument
    @FocusedValue(\.findPreviousInDocument) private var findPreviousInDocument
    @FocusedValue(\.openSettings) private var openSettings
    @FocusedValue(\.historyBack) private var historyBack
    @FocusedValue(\.historyForward) private var historyForward
    @FocusedValue(\.canFormatDocument) private var canFormatDocument
    @FocusedValue(\.canMarkDocument) private var canMarkDocument
    @FocusedValue(\.documentCaretStyle) private var documentCaretStyle
    @FocusedValue(\.documentActions) private var documentActions
    @FocusedValue(\.editorCoversDocument) private var editorCoversDocument
    @FocusedValue(\.documentPresentsOverPage) private var documentPresentsOverPage
    @FocusedValue(\.toggleSidebar) private var toggleSidebar
    @FocusedValue(\.reloadScreen) private var reloadScreen
    @FocusedValue(\.sheetCoversWindow) private var sheetCoversWindow

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("\(loc[.settings_title])…") { openSettings?() }
                .keyboardShortcut(",")
                .disabled(openSettings == nil)
        }
        CommandGroup(replacing: .newItem) {
            Button(loc[.home_newdoc]) { newDocument?() }
                .keyboardShortcut("n")
                .disabled(newDocument == nil || documentCovered)
        }
        // The same verbs, in the same order and under the same rules as the Mac "…" menu, which
        // comes from `optionsActions` too; the delete they open is its confirmation alert.
        CommandGroup(after: .saveItem) {
            Divider()
            Button(loc[.options_share]) { documentActions?.run(.share) }
                .disabled(!enabled(.share))
            Button(loc[documentActions?.pinTitle ?? .options_pin]) { documentActions?.run(.pin) }
                .disabled(!enabled(.pin))
            Button(loc[.options_move]) { documentActions?.run(.move) }
                .disabled(!enabled(.move))
            Button(loc[.options_duplicate]) { documentActions?.run(.duplicate) }
                .disabled(!enabled(.duplicate))
            Button(loc[.options_delete_document], role: .destructive) { documentActions?.run(.delete) }
                .disabled(!enabled(.delete))
        }
        CommandGroup(after: .pasteboard) {
            Divider()
            Button(loc[.outline_find_placeholder]) { findInDocument?() }
                .keyboardShortcut("f")
                .disabled(findInDocument == nil || covered)
            // Only while the outline's find is up, so ⌘G keeps its system meaning elsewhere.
            Button(loc[.outline_next]) { findNextInDocument?() }
                .keyboardShortcut("g")
                .disabled(findNextInDocument == nil || covered)
            Button(loc[.outline_previous]) { findPreviousInDocument?() }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(findPreviousInDocument == nil || covered)
            Button(loc[.home_search_documents]) { searchDocuments?() }
                .keyboardShortcut("f", modifiers: [.command, .option])
                .disabled(searchDocuments == nil || documentCovered)
        }
        // Replaces whatever sidebar group the system offers, so ⌃⌘S has exactly one owner.
        CommandGroup(replacing: .sidebar) {
            Button(loc[.mac_sidebar_toggle]) { toggleSidebar?() }
                .keyboardShortcut("s", modifiers: [.control, .command])
                .disabled(toggleSidebar == nil || documentCovered)
        }
        // The View menu: Reload, since a Mac has no pull, and the split view's trail on the keys
        // a Mac browser uses.
        CommandGroup(after: .sidebar) {
            Button(loc[.mac_reload]) { reloadScreen?() }
                .keyboardShortcut("r")
                .disabled(reloadScreen == nil || documentCovered)
            Divider()
            Button(loc[.history_back]) { historyBack?() }
                .keyboardShortcut("[")
                .disabled(historyBack == nil || documentCovered)
            Button(loc[.history_forward]) { historyForward?() }
                .keyboardShortcut("]")
                .disabled(historyForward == nil || documentCovered)
        }
        CommandMenu(loc[.native_editor_table_format]) {
            Button(loc[.editor_format_bold]) {
                send(#selector(UIResponderStandardEditActions.toggleBoldface(_:)))
            }
            .keyboardShortcut("b")
            .disabled(!canMark)
            Button(loc[.editor_format_italic]) {
                send(#selector(UIResponderStandardEditActions.toggleItalics(_:)))
            }
            .keyboardShortcut("i")
            .disabled(!canMark)
            Button(loc[.native_editor_format_underline]) {
                send(#selector(UIResponderStandardEditActions.toggleUnderline(_:)))
            }
            .keyboardShortcut("u")
            .disabled(!canMark)
            Divider()
            // No standard edit action covers these three: the text view's own selectors do, and
            // it no longer registers them as key commands on the Mac, so the pair cannot fire twice.
            Button(loc[.native_editor_format_strike]) { send(#selector(NativeTextView.nativeStrikethrough)) }
                .keyboardShortcut("x", modifiers: [.command, .shift])
                .disabled(!canMark)
            Button(loc[.native_editor_format_code]) { send(#selector(NativeTextView.nativeInlineCode)) }
                .keyboardShortcut("e")
                .disabled(!canMark)
            Button(loc[.editor_format_link]) { send(#selector(NativeTextView.nativeLink)) }
                .keyboardShortcut("k")
                .disabled(!canMark)
            Divider()
            styleMenus
        }
    }

    /// The bar's "Aa" menu in the Format menu: the same slash items, split the same way, each sent
    /// to the editor's text view with the item as its sender. A toggle marks the caret block's own
    /// type while the bar's menu can act on it.
    @ViewBuilder private var styleMenus: some View {
        let menu = nativeTextStyleMenu(items: NativeInputCoordinator.slashItems)
        Menu(loc[.editor_format_turn_into]) {
            ForEach(menu.turnInto) { item in
                Toggle(
                    isOn: Binding(
                        get: { item.id == documentCaretStyle?.itemID },
                        set: { _ in apply(item) })
                ) {
                    Text(loc[item.titleKey])
                }
                .disabled(!offers(item))
            }
        }
        .disabled(!canFormat)
        Menu(loc[.editor_format_insert]) {
            ForEach(menu.insert) { item in styleItem(item) }
            if !menu.more.isEmpty {
                Menu(loc[.editor_format_more]) {
                    ForEach(menu.more) { item in styleItem(item) }
                }
            }
        }
        .disabled(!canFormat)
    }

    private func styleItem(_ item: SlashMenuItem) -> some View {
        Button(loc[item.titleKey]) { apply(item) }
            .disabled(!offers(item))
    }

    private func offers(_ item: SlashMenuItem) -> Bool {
        canFormat && documentCaretStyle?.offers(item) == true
    }

    private var covered: Bool { sheetCoversWindow == true }

    /// A table, column, math or diagram editor (or the outline), or one of the document's own
    /// sheets, its Pages drawer or a delete alert, is over the document. The commands that swap,
    /// search or reload the page behind it would act underneath it.
    private var documentCovered: Bool {
        macDocumentCovered(
            sheetCoversWindow: covered, editorCoversDocument: editorCoversDocument,
            documentPresentsOverPage: documentPresentsOverPage)
    }

    /// The marks run only in the editor's text view, on a document it can still format, and never
    /// under one of the page's own presentations (its Share sheet, the Pages drawer, a delete alert).
    private var canFormat: Bool {
        macMenuCommandEnabled(published: canFormatDocument == true, sheetCoversWindow: covered)
            && documentPresentsOverPage != true
    }

    private var canMark: Bool { canFormat && canMarkDocument == true }

    private func enabled(_ kind: OptionsAction.Kind) -> Bool {
        macMenuCommandEnabled(
            published: macOffersDocumentAction(kind, of: documentActions),
            sheetCoversWindow: documentCovered)
    }

    private func send(_ action: Selector, from sender: Any? = nil) {
        UIApplication.shared.sendAction(action, to: nil, from: sender, for: nil)
    }

    /// A style menu item: up the responder chain to the editor's text view, which applies it.
    private func apply(_ item: SlashMenuItem) {
        send(#selector(NativeTextView.nativeApplyStyle(_:)), from: item)
    }
}

extension Scene {
    /// The menu bar commands on the Mac; iPhone and iPad keep their key commands as they are.
    func macMenuCommands(_ loc: LocalizationStore) -> some Scene {
        #if targetEnvironment(macCatalyst)
            return commands { MacMenuCommands(loc: loc) }
        #else
            return self
        #endif
    }
}

#if targetEnvironment(macCatalyst)
    /// The system adds its own Duplicate and Move to File for document apps. Nothing here answers them,
    /// and `MacMenuCommands` has the working pair. SwiftUI offers no way to leave them out.
    final class MacMenuDelegate: UIResponder, UIApplicationDelegate {
        override func buildMenu(with builder: any UIMenuBuilder) {
            super.buildMenu(with: builder)
            guard builder.system == .main else { return }
            builder.remove(command: #selector(UIResponderStandardEditActions.duplicate(_:)))
            builder.remove(command: #selector(UIResponderStandardEditActions.move(_:)))
        }
    }
#endif
