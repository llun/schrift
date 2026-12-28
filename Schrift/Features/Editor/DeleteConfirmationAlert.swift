import SwiftUI

/// The delete confirmation's message, or nil when there is nothing extra to lose.
///
/// Pure and shared by both alert modifiers (`DeleteConfirmationAlert` and
/// `OptionsPresentationsModifier`), so every screen asks the same question with the same
/// wording. A page with sub-pages on the server hears that they go with it; the local-only
/// sentence stays for the sub-pages that exist nowhere else; the general sentence wins when
/// both apply, because it covers both kinds. Nothing extra: no message at all, so the line
/// cannot become chrome the user learns to skip past.
func deleteConfirmationMessageKey(hasLocalSubpages: Bool, hasServerSubpages: Bool) -> L10nKey? {
    if hasServerSubpages { return .options_delete_confirm_server_subpages }
    if hasLocalSubpages { return .options_delete_confirm_subpages }
    return nil
}

/// Confirm deleting a document from a list row.
///
/// Shared by every surface whose rows offer swipe-to-delete — Home, the editor's Subpages
/// section and the Pages drawer — so the wording and the destructive role cannot drift
/// between them, the same argument `PendingDeleteUndoAlert` makes for its own alert. The copy
/// is the Options sheet's, deliberately: this is the same verb reached a shorter way, and two
/// phrasings for one action would be worse than none.
///
/// A system `.alert`, not a `.confirmationDialog`: this is a yes/no question about a single
/// destructive verb, which is what the handoff reserves alerts for — a dialog is for choosing
/// among options.
///
/// `hasLocalSubpages` asks per-document at presentation time whether sub-pages saved only on
/// this device go with it, because a document's local children can change while the list is on
/// screen. `hasServerSubpages` is the row's own `numchild > 0` unless the caller also has a page
/// tree, which knows of sub-pages added since the row was fetched: the server's delete takes
/// them too. The server sentence wins when both apply — it covers both kinds.
struct DeleteConfirmationAlert: ViewModifier {
    @Binding var document: Document?
    let hasLocalSubpages: (Document) -> Bool
    let hasServerSubpages: (Document) -> Bool
    let onConfirm: (Document) -> Void

    @Environment(LocalizationStore.self) private var loc

    func body(content: Content) -> some View {
        content.alert(
            loc[.options_delete_confirm_title], isPresented: isPresented, presenting: document
        ) { target in
            Button(loc[.options_delete], role: .destructive) { onConfirm(target) }
            Button(loc[.common_cancel], role: .cancel) {}
        } message: { target in
            if let key = deleteConfirmationMessageKey(
                hasLocalSubpages: hasLocalSubpages(target), hasServerSubpages: hasServerSubpages(target))
            {
                Text(loc[key])
            }
        }
    }

    /// Derived rather than a second `@State` flag, so the alert and the document it is about
    /// can never disagree — dismissing clears the document, and setting one presents it.
    private var isPresented: Binding<Bool> {
        Binding(
            get: { document != nil },
            set: { if !$0 { document = nil } })
    }
}

extension View {
    /// Confirm deleting `document`, which the caller sets when a row's Delete swipe action is
    /// tapped.
    func deleteConfirmationAlert(
        for document: Binding<Document?>,
        hasLocalSubpages: @escaping (Document) -> Bool = { _ in false },
        hasServerSubpages: @escaping (Document) -> Bool = { $0.numchild > 0 },
        onConfirm: @escaping (Document) -> Void
    ) -> some View {
        modifier(
            DeleteConfirmationAlert(
                document: document, hasLocalSubpages: hasLocalSubpages, hasServerSubpages: hasServerSubpages,
                onConfirm: onConfirm))
    }
}

/// The swipe actions a document row offers, resolved from what is true of that row.
///
/// Pure and testable, and a free function rather than logic inlined in three `ForEach`
/// bodies, so the three surfaces cannot drift on the two rules that matter:
///
///  - a row already **waiting to be deleted** offers only "Keep this document". Delete would
///    be a no-op on it, and the row's own tap already means the undo;
///  - a **locally-created** row offers no Pin. There is no
///    `documents/{local-uuid}/favorite/` route, so the request 404s and
///    `retryableSaveFailure` rightly refuses to retry it — the same gate `OptionsSheetView`
///    applies. Delete stays: dropping the local record *is* the deletion.
///
/// **Move is offered on every row that is not already waiting to be deleted**, including a
/// locally-created one — unlike Pin, a local document has somewhere for the move to go: its
/// pending record is simply re-parented on this device and the replay creates it in the right
/// place. Every surface offers it, because the whole point is to move a document *between*
/// them. **Offline, only the locally-created one keeps it**: the server does the other moves and
/// nothing replays one later.
///
/// **`abilities` decides both verbs, so someone who can only read is not offered them.** Move
/// needs the `move` right and Delete the `destroy` one — two separate answers on the server, an
/// editor holding `update` and neither of these. A locally-created row keeps both: its
/// dictionary claims only what the server would allow for an id it has never seen, while
/// dropping the record here *is* the deletion and re-parenting it is the move. **A nil
/// `abilities`** (a row built from no server document) offers neither: with no answer to ask,
/// the safe reading is that this account may not move or delete it.
///
/// Labels are the caller's already-localized strings, matching `docRowAccessibilityLabel`'s
/// contract, and they reuse the Options sheet's own keys so the two routes to the same verb
/// read identically.
///
/// `pageActions` are the menu-only Copy link and Duplicate (`documentRowPageActions`).
///
/// `offersDelete` is the caller's own veto, narrower than `abilities`: the Pages drawer draws the
/// open page and its ancestors as rows, and a deletion started from a gesture inside one of them
/// would take the presenter down mid-interaction. Delete is otherwise offered exactly as
/// `abilities` says.
func documentRowSwipeActions(
    isPendingDelete: Bool,
    isLocalDocument: Bool,
    isOffline: Bool,
    isFavorite: Bool,
    offersPin: Bool,
    offersDelete: Bool = true,
    abilities: DocumentAbilities?,
    pageActions: [SwipeRevealAction] = [],
    keepLabel: String,
    pinLabel: String,
    unpinLabel: String,
    moveLabel: String,
    deleteLabel: String,
    onKeep: @escaping () -> Void,
    onTogglePin: @escaping () -> Void,
    onMove: @escaping () -> Void,
    onDelete: @escaping () -> Void
) -> [SwipeRevealAction] {
    if isPendingDelete {
        return [
            SwipeRevealAction(id: "keep", icon: .undo, label: keepLabel, role: .brand, handler: onKeep)
        ]
    }
    var actions: [SwipeRevealAction] = []
    if offersPin && !isLocalDocument {
        actions.append(
            SwipeRevealAction(
                id: "pin", icon: .push_pin, label: isFavorite ? unpinLabel : pinLabel,
                role: .neutral, handler: onTogglePin))
    }
    actions += pageActions
    // `account_tree` rather than Material's own `drive_file_move`: the bundled font is a
    // subset of the glyphs the app uses, so a new icon means re-subsetting and committing the
    // binary — deliberately left as a follow-up rather than blocking the feature on it. The
    // tree glyph is the closest thing already bundled and reads correctly here, since what a
    // move changes is the document's place in the page tree. It always appears with the
    // localized "Move" label beside it, in the strip and in the Options sheet alike.
    if isLocalDocument || (abilities?.move == true && !isOffline) {
        actions.append(
            SwipeRevealAction(
                id: "move", icon: .account_tree, label: moveLabel, role: .neutral, handler: onMove))
    }
    if offersDelete && (isLocalDocument || abilities?.destroy == true) {
        actions.append(
            SwipeRevealAction(
                id: "delete", icon: .delete, label: deleteLabel, role: .destructive, handler: onDelete))
    }
    return actions
}
