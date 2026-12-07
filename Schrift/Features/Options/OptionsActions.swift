import Foundation

/// One row of the Options sheet, or one item of the Mac "…" menu.
struct OptionsAction: Equatable {
    enum Kind: Hashable {
        case outline, pin, copyLink, share, versionHistory, move, delete
    }

    let kind: Kind
    /// Version history is the only action that stays visible while unavailable, so the
    /// offline explanation has somewhere to live.
    var isEnabled = true
}

/// The actions the Options sheet and the Mac "…" menu offer, in display order.
///
/// Pure, and shared by both surfaces, so the two routes to the same verbs cannot drift on
/// which rows appear or which are disabled. The callers differ only in where `isOffline`
/// comes from and whether they can share at all.
func optionsActions(
    isLocalDocument: Bool, isOffline: Bool, canOpenOutline: Bool, canShare: Bool
) -> [OptionsAction] {
    var actions: [OptionsAction] = []
    if canOpenOutline {
        actions.append(OptionsAction(kind: .outline))
    }
    // Everything below addresses the *server's* copy, and a document created on this device
    // has none: Pin POSTs to `…/favorite/` and 404s, Copy link yields a URL nobody can open,
    // Share lists accesses that do not exist, and Version history asks for versions of an id
    // the server has never seen. Move and Delete stay — a local document can be re-parented
    // on this device, and dropping its record is the only way to throw it away.
    if !isLocalDocument {
        actions.append(OptionsAction(kind: .pin))
        actions.append(OptionsAction(kind: .copyLink))
        if canShare && !isOffline {
            actions.append(OptionsAction(kind: .share))
        }
        actions.append(OptionsAction(kind: .versionHistory, isEnabled: !isOffline))
    }
    actions.append(OptionsAction(kind: .move))
    actions.append(OptionsAction(kind: .delete))
    return actions
}
