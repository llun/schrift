import SwiftUI
import UIKit

/// What the menu bar can run, published by the screen that owns each action through
/// `focusedSceneValue`. Nil when that screen is not on screen or cannot run it now.
extension FocusedValues {
    @Entry var newDocument: (() -> Void)?
    @Entry var searchDocuments: (() -> Void)?
    @Entry var findInDocument: (() -> Void)?
    @Entry var openSettings: (() -> Void)?
    /// A sheet covers the window (Settings, re-login): the screens behind it keep publishing, so
    /// their commands are held here instead.
    @Entry var sheetCoversWindow: Bool?
}

/// The Mac menu bar: Settings… (⌘,) in the app menu, New document replaces New Window (one window
/// only), Find in the Edit menu, and a Format menu. Format sends the standard toggle actions up
/// the responder chain, which the editor's text view turns into its own marks and refuses where
/// it cannot format.
struct MacMenuCommands: Commands {
    let loc: LocalizationStore
    @FocusedValue(\.newDocument) private var newDocument
    @FocusedValue(\.searchDocuments) private var searchDocuments
    @FocusedValue(\.findInDocument) private var findInDocument
    @FocusedValue(\.openSettings) private var openSettings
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
                .disabled(newDocument == nil || covered)
        }
        CommandGroup(after: .pasteboard) {
            Divider()
            Button(loc[.outline_find_placeholder]) { findInDocument?() }
                .keyboardShortcut("f")
                .disabled(findInDocument == nil || covered)
            Button(loc[.home_search_documents]) { searchDocuments?() }
                .keyboardShortcut("f", modifiers: [.command, .option])
                .disabled(searchDocuments == nil || covered)
        }
        CommandMenu(loc[.native_editor_table_format]) {
            Button(loc[.editor_format_bold]) {
                send(#selector(UIResponderStandardEditActions.toggleBoldface(_:)))
            }
            .keyboardShortcut("b")
            Button(loc[.editor_format_italic]) {
                send(#selector(UIResponderStandardEditActions.toggleItalics(_:)))
            }
            .keyboardShortcut("i")
            Button(loc[.native_editor_format_underline]) {
                send(#selector(UIResponderStandardEditActions.toggleUnderline(_:)))
            }
            .keyboardShortcut("u")
        }
    }

    private var covered: Bool { sheetCoversWindow == true }

    private func send(_ action: Selector) {
        UIApplication.shared.sendAction(action, to: nil, from: nil, for: nil)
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
