import SwiftUI

/// What the formatting bar's "Aa" menu offers: the slash menu's own items
/// (`NativeInputCoordinator.slashItems`), split by what choosing one does. There is no second
/// list — a type added to `/` appears here and in the Mac's Format menu at once.
struct NativeTextStyleMenu {
    /// The types the caret block can become.
    let turnInto: [SlashMenuItem]
    /// The blocks and chips to insert; long enough and the rest move under "More".
    let insert: [SlashMenuItem]
    let more: [SlashMenuItem]
}

/// How many insert rows a menu holds before the rest fold into "More": past this the list runs
/// longer than the page's own menu bar and the tail is a tap away rather than an eyesore.
let nativeTextStyleMaxInsertRows = 8

@MainActor func nativeTextStyleMenu(
    items: [SlashMenuItem], maxInsertRows: Int = nativeTextStyleMaxInsertRows
) -> NativeTextStyleMenu {
    var turnInto: [SlashMenuItem] = []
    var inserts: [SlashMenuItem] = []
    for item in items {
        // "Link a page" consumes the "/query" it replaces, and the bar's menu has no token: it
        // stays a slash item.
        if case .linkPage = item.action { continue }
        if NativeInputCoordinator.slashType(item.action) != nil {
            turnInto.append(item)
        } else {
            inserts.append(item)
        }
    }
    return NativeTextStyleMenu(
        turnInto: turnInto, insert: Array(inserts.prefix(maxInsertRows)), more: Array(inserts.dropFirst(maxInsertRows)))
}

/// The item whose type the block already is, which the menu marks: the same `slashType` the
/// conversion writes, matched against the block's node and the props it carries (a heading's
/// level, a toggle heading's `isToggleable`). The last match wins, so a level-1 toggle heading
/// marks "Toggle heading" rather than "Heading 1".
@MainActor func nativeTextStyleCurrentID(node: String, props: [ProjectedProp], items: [SlashMenuItem]) -> String? {
    items.last { item in
        guard let type = NativeInputCoordinator.slashType(item.action) else { return false }
        return type.node == node && type.props.allSatisfy(props.contains)
    }?.id
}

/// The "Aa" menu's contents: "Turn into" over the types, "Insert" over the blocks. Its own view so
/// the formatting bar's body stays small enough for the type checker.
struct NativeTextStyleMenuContent: View {
    let input: NativeInputCoordinator
    @Environment(LocalizationStore.self) private var loc

    var body: some View {
        let menu = nativeTextStyleMenu(items: input.slashItems)
        let current = input.caretStyleItemID
        Section {
            ForEach(menu.turnInto) { item in
                // A toggle draws the menu's checkmark on the block's current type.
                Toggle(
                    isOn: Binding(
                        get: { item.id == current },
                        set: { _ in _ = input.applyStyleItem(item) })
                ) {
                    label(item)
                }
            }
        } header: {
            Text(loc[.editor_format_turn_into])
        }
        Section {
            ForEach(menu.insert) { item in apply(item) }
            if !menu.more.isEmpty {
                Menu(loc[.editor_format_more]) {
                    ForEach(menu.more) { item in apply(item) }
                }
            }
        } header: {
            Text(loc[.editor_format_insert])
        }
    }

    private func apply(_ item: SlashMenuItem) -> some View {
        Button {
            _ = input.applyStyleItem(item)
        } label: {
            label(item)
        }
        .disabled(!input.canApplyStyleItem(item))
    }

    private func label(_ item: SlashMenuItem) -> some View {
        Label {
            Text(loc[item.titleKey])
        } icon: {
            item.icon.templateImage(pointSize: 22)
        }
    }
}
