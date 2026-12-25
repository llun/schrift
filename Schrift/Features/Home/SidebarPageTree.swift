import SwiftUI

/// The Mac sidebar's subpages: a list row with children gets a disclosure arrow, and expanding it
/// lists its subpages beneath it, to any depth. Levels load through `PagesTreeViewModel`, the
/// Pages drawer's model, so they are cached, offline-aware and follow deletes and moves.
enum SidebarPageTreeLayout {
    static let indentPerLevel: CGFloat = 14
    static let disclosureWidth: CGFloat = 16
}

/// A tree for a sidebar list: its root is no document, so every level is reached through
/// `rows(under:)` from a list row.
@MainActor
func makeSidebarPageTree(
    client: DocsAPIClient, saveCoordinator: DocumentSaveCoordinator?, signedInUser: SignedInUserStore,
    availability: OnlineAvailability, cache: DocumentChildrenCacheStore? = nil, userDefaults: UserDefaults = .standard
) -> PagesTreeViewModel {
    let tree = PagesTreeViewModel(
        rootID: UUID(), client: client, cache: cache, userDefaults: userDefaults, saveCoordinator: saveCoordinator,
        signedInUser: signedInUser,
        availability: availability)
    tree.followLandedSaves()
    return tree
}

/// The arrow beside a list row or a subpage row. Clear space of the same width when there is
/// nothing to expand, so titles at one level line up.
struct SidebarDisclosure: View {
    @Environment(\.docsTheme) private var theme
    @Environment(LocalizationStore.self) private var loc
    @Bindable var tree: PagesTreeViewModel
    let document: Document
    let hasChildren: Bool

    var body: some View {
        if hasChildren {
            let isExpanded = tree.isExpanded(document.id)
            Button {
                Task { await tree.toggle(document) }
            } label: {
                Group {
                    if tree.loading.contains(document.id) && !isExpanded {
                        ProgressView().controlSize(.mini)
                    } else {
                        MaterialSymbol(.chevron_right, size: 14)
                            .foregroundStyle(theme.colors.textTertiary)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    }
                }
                .frame(width: SidebarPageTreeLayout.disclosureWidth, height: DocsSpacing.controlHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // Which page it expands: with several rows the bare verb named nothing.
            .accessibilityLabel(
                "\(loc[isExpanded ? .pages_collapse : .pages_expand]), \(docRowTitleParts(document.title, loc: loc).title)"
            )
        } else {
            Color.clear.frame(width: SidebarPageTreeLayout.disclosureWidth, height: 1)
        }
    }
}

/// The expanded subpages of `parent`, indented one level per depth.
struct SidebarSubpages: View {
    @Environment(LocalizationStore.self) private var loc
    @Bindable var tree: PagesTreeViewModel
    let parent: Document
    let selectedDocumentID: UUID?
    var onOpen: (Document) -> Void
    /// A struck-through row's tap: offer to keep it rather than open it.
    var onOpenPendingDelete: (Document) -> Void
    /// The right-click menu for a subpage; empty for none.
    var menuActions: (Document) -> [SwipeRevealAction] = { _ in [] }

    var body: some View {
        if tree.isExpanded(parent.id) {
            ForEach(tree.rows(under: parent.id)) { row in
                subpageRow(row)
            }
        }
    }

    private func subpageRow(_ row: PagesTreeRow) -> some View {
        let document = row.document
        let isPendingDelete = tree.isDeletePending(document)
        let isLocal = tree.isLocalDocument(document)
        let isSelected = document.id == selectedDocumentID
        let parts = docRowTitleParts(document.title, loc: loc)
        let title = parts.title
        let state: L10nKey? = isPendingDelete ? .docrow_pending_delete : isLocal ? .docrow_on_this_device : nil
        let actions = menuActions(document)
        return MacSidebarRow(
            selected: isSelected,
            indent: CGFloat(row.depth + 1) * SidebarPageTreeLayout.indentPerLevel
        ) {
            SidebarDisclosure(
                tree: tree, document: document, hasChildren: row.hasChildren || tree.hasChildren(document))
            MacSidebarDocRow(
                emoji: parts.emoji,
                title: title,
                reach: document.linkReach,
                date: documentRowDate(document, locale: loc.locale),
                pendingSync: isLocal,
                pendingDelete: isPendingDelete,
                tintSeed: document.id,
                selected: isSelected,
                accessibilityLabel: state.map { "\(title), \(loc[$0])" } ?? title,
                onOpen: {
                    if isPendingDelete { onOpenPendingDelete(document) } else { onOpen(document) }
                }
            )
            .contextMenu {
                ForEach(actions) { action in
                    Button(role: action.role == .destructive ? .destructive : nil, action: action.handler) {
                        Text(action.label)
                    }
                }
            }
            .accessibilityActions {
                ForEach(actions) { action in
                    Button(action.label, action: action.handler)
                }
            }
        }
    }
}
