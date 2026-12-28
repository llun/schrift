import Foundation

/// One row of the Options sheet, or one item of the Mac "…" menu.
struct OptionsAction: Equatable {
    enum Kind: Hashable {
        case outline, findInPage, hideCompleted, pin, copyLink, shareLink, share, versionHistory, move, duplicate,
            delete
    }

    let kind: Kind
    /// Version history and Move stay visible while unavailable, so the offline explanation has
    /// somewhere to live.
    var isEnabled = true
}

/// The actions the Options sheet and the Mac "…" menu offer, in display order.
///
/// Pure, and shared by both surfaces, so the two routes to the same verbs cannot drift on
/// which rows appear or which are disabled. The callers differ only in where `isOffline`
/// comes from and whether they can share at all.
///
/// `abilities` is what the **server** says this document allows, and it decides Move (the
/// `move` right), Duplicate (`duplicate`) and Delete (`destroy`): someone who can only read a
/// page is not offered any of them, and an editor — who holds `update` but not `move` — may
/// edit it without moving it. Nil means the screen holds no server row to ask, and all three
/// are hidden: failing closed is the only safe reading of "no answer", and the same rule the
/// swipe actions and Add a subpage follow. Version history (`versionsList`) is the exception: it
/// is offered until the server says no, since reading it changes nothing.
///
/// `offersHideCompleted` is true while a page with a checklist is being read: editing always shows
/// every item.
///
/// A **locally-created** document claims only `update`/`partialUpdate`, because that dictionary
/// means what the server would allow for an id it has never seen. Both verbs still work on this
/// device — dropping the record is the deletion, and re-parenting it is the move — so
/// `isLocalDocument` offers them regardless.
func optionsActions(
    isLocalDocument: Bool, isOffline: Bool, canOpenOutline: Bool, canShare: Bool,
    abilities: DocumentAbilities?, offersHideCompleted: Bool = false
) -> [OptionsAction] {
    var actions: [OptionsAction] = []
    if canOpenOutline {
        actions.append(OptionsAction(kind: .outline))
        actions.append(OptionsAction(kind: .findInPage))
    }
    if offersHideCompleted {
        actions.append(OptionsAction(kind: .hideCompleted))
    }
    // Everything below addresses the *server's* copy, and a document created on this device
    // has none: Pin POSTs to `…/favorite/` and 404s, Copy link yields a URL nobody can open,
    // Share lists accesses that do not exist, and Version history asks for versions of an id
    // the server has never seen. Move and Delete stay — a local document can be re-parented
    // on this device, and dropping its record is the only way to throw it away.
    if !isLocalDocument {
        actions.append(OptionsAction(kind: .pin))
        actions.append(OptionsAction(kind: .copyLink))
        actions.append(OptionsAction(kind: .shareLink))
        if canShare && !isOffline {
            actions.append(OptionsAction(kind: .share))
        }
        if abilities?.versionsList != false {
            actions.append(OptionsAction(kind: .versionHistory, isEnabled: !isOffline))
        }
    }
    if isLocalDocument || abilities?.move == true {
        // The server does the move, and nothing replays one later.
        actions.append(OptionsAction(kind: .move, isEnabled: isLocalDocument || !isOffline))
    }
    if !isLocalDocument && abilities?.duplicate == true {
        // Same rule as Move: only the server can copy a page, so the row stays visible offline
        // and says why it cannot be pressed.
        actions.append(OptionsAction(kind: .duplicate, isEnabled: !isOffline))
    }
    if isLocalDocument || abilities?.destroy == true {
        actions.append(OptionsAction(kind: .delete))
    }
    return actions
}
