import Foundation
import Observation

/// One document's attachments, as the Attachments screen lists them.
struct AttachmentLibraryGroup: Equatable, Identifiable, Sendable {
    let documentID: UUID
    let title: String?
    let syncedAt: Date
    let attachments: [AttachmentDisplay]

    var id: UUID { documentID }
}

/// The attachments found in the cached documents, grouped by document, newest
/// sync first.
///
/// Docs has no endpoint that lists a user's attachments, so the cached markdown
/// is the only source this app has: the screen can only ever show documents
/// opened on this device. Classification goes through `parseEditorBlocks` with
/// the server origin — the same gate the editor's cards use — so a link the
/// editor would draw as plain text never appears here, and nothing listed can
/// name another host. A document linking one file twice lists it once.
func attachmentLibraryGroups(from contents: [CachedDocumentContent], serverOrigin: String) -> [AttachmentLibraryGroup] {
    contents
        .compactMap { content -> AttachmentLibraryGroup? in
            var seen = Set<String>()
            var attachments: [AttachmentDisplay] = []
            for block in parseEditorBlocks(content.markdown, serverOrigin: serverOrigin) {
                guard case .attachment(let name, let url) = block.kind,
                    let display = parseAttachmentLink("[\(name)](\(url))", serverOrigin: serverOrigin),
                    seen.insert(display.urlString).inserted
                else { continue }
                attachments.append(display)
            }
            guard !attachments.isEmpty else { return nil }
            return AttachmentLibraryGroup(
                documentID: content.documentID, title: content.title, syncedAt: content.syncedAt,
                attachments: attachments)
        }
        .sorted { $0.syncedAt > $1.syncedAt }
}

/// One row of the Attachments list: a document's header or one of its files.
///
/// The list is flattened into rows so every card is its own child of the lazy
/// stack. Ids are scoped by document, because one file linked from two
/// documents appears under both and a lazy stack needs every id unique.
enum AttachmentLibraryRow: Equatable, Identifiable {
    case header(documentID: UUID, title: String?, isFirst: Bool)
    case file(documentID: UUID, display: AttachmentDisplay)

    var id: String {
        switch self {
        case .header(let documentID, _, _):
            return "\(documentID.uuidString)#header"
        case .file(let documentID, let display):
            return "\(documentID.uuidString)#\(display.urlString)"
        }
    }
}

func attachmentLibraryRows(_ groups: [AttachmentLibraryGroup]) -> [AttachmentLibraryRow] {
    var rows: [AttachmentLibraryRow] = []
    for (index, group) in groups.enumerated() {
        rows.append(.header(documentID: group.documentID, title: group.title, isFirst: index == 0))
        rows += group.attachments.map { .file(documentID: group.documentID, display: $0) }
    }
    return rows
}

/// A group's header text, or nil to fall back to "Untitled". A blank title is
/// treated as absent, as `SubpageRow` does, so a header is never empty.
func attachmentGroupTitle(_ title: String?) -> String? {
    let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return trimmed.isEmpty ? nil : trimmed
}

/// Lists the files attached to documents cached on this device. Read-only and
/// local: loading issues no request, and downloads happen in each card through
/// the shared `AttachmentLoader`, exactly as they do in the editor.
@MainActor
@Observable
final class AttachmentsViewModel {
    /// Only the account in front of the screen's: another account's read is never drawn, not
    /// even for the frame before the reload a re-login starts.
    var groups: [AttachmentLibraryGroup] { isLoadedForCurrentAccount ? loadedGroups : [] }
    var rows: [AttachmentLibraryRow] { isLoadedForCurrentAccount ? loadedRows : [] }
    /// False until the first `load()` lands, so the empty state never flashes
    /// before the cache has been read. It is the screen's only loading state —
    /// the list renders blank until then, with no spinner, as every list does.
    var hasLoaded: Bool { isLoadedForCurrentAccount && didLoad }
    private var loadedGroups: [AttachmentLibraryGroup] = []
    private var loadedRows: [AttachmentLibraryRow] = []
    private var didLoad = false
    private var isLoadedForCurrentAccount: Bool { loadedOwner == signedInUser.userID }

    /// Reads every cached document body. Called off the main actor: it is up to
    /// the cache's whole limit of files read and JSON-decoded.
    private let readContents: (@Sendable () async -> [CachedDocumentContent])?
    /// The cache is one folder per account and this view model outlives a re-login (it is
    /// `MainTabView` state), so each load asks for the folder of the account in front of it.
    let contentCache: DocumentContentCacheStore
    private let signedInUser: SignedInUserStore
    /// The account the groups on screen were read for.
    private var loadedOwner: UUID?
    private let serverOrigin: String
    /// Where a group's page comes from when its name is tapped: the lists already on this device,
    /// then the server.
    private let client: DocsAPIClient?
    private let listCache: DocumentCacheStore?
    private let childrenCache: DocumentChildrenCacheStore?
    /// Why the last tapped page did not open; the screen shows it once and clears it.
    var openErrorKey: L10nKey?
    private var isOpeningPage = false
    /// A document the user has deleted whose deletion is still queued keeps its
    /// content-cache entry until the deletion lands; it is withheld here, as
    /// every other list strikes or hides it.
    private let isPendingDelete: @MainActor (UUID) -> Bool
    /// Latest-wins guard: the screen reloads on every appearance, and a read
    /// that started earlier may finish later — it must not overwrite a newer one.
    private var loadGeneration = 0

    /// `readContents` replaces the cache read (tests hold it open to order two
    /// loads); nil reads `contentCache`.
    init(
        contentCache: DocumentContentCacheStore? = nil, serverOrigin: String,
        signedInUser: SignedInUserStore = SignedInUserStore(),
        client: DocsAPIClient? = nil, listCache: DocumentCacheStore? = nil,
        childrenCache: DocumentChildrenCacheStore? = nil,
        isPendingDelete: @escaping @MainActor (UUID) -> Bool = { _ in false },
        readContents: (@Sendable () async -> [CachedDocumentContent])? = nil
    ) {
        self.readContents = readContents
        self.contentCache = contentCache ?? DocumentContentCacheStore(serverOrigin: serverOrigin)
        self.signedInUser = signedInUser
        self.serverOrigin = serverOrigin
        self.client = client
        self.listCache = listCache
        self.childrenCache = childrenCache
        self.isPendingDelete = isPendingDelete
    }

    /// Reads the cache and parses every body **off the main actor** — the disk
    /// read, the decode and a `parseEditorBlocks` per document are all pure value
    /// work, and doing them on the main actor stalled the push into this screen.
    /// Only the result is applied here, and only by the newest load. The
    /// queued-deletion filter is applied at that point, on the main actor where
    /// its predicate lives, so it is as fresh as the moment the list appears.
    func load() async {
        loadGeneration += 1
        let generation = loadGeneration
        let owner = signedInUser.userID
        let read = contentCache.allContentsReader()
        let readContents = readContents ?? { read() }
        let origin = serverOrigin
        let parsed = await Task.detached(priority: .userInitiated) {
            let contents = await readContents()
            return attachmentLibraryGroups(from: contents, serverOrigin: origin)
        }.value
        // A read that began under another account is that account's.
        guard generation == loadGeneration, signedInUser.userID == owner else { return }
        loadedOwner = owner
        loadedGroups = parsed.filter { !isPendingDelete($0.documentID) }
        loadedRows = attachmentLibraryRows(loadedGroups)
        didLoad = true
    }

    /// The page a tapped header names, or nil when it cannot be opened (`openErrorKey` says why,
    /// unless the re-login sheet is already up). A page found by search or a link is in no list
    /// here, so the server is asked for it.
    func page(for documentID: UUID) async -> Document? {
        guard !isOpeningPage else { return nil }
        isOpeningPage = true
        defer { isOpeningPage = false }
        openErrorKey = nil
        let owner = signedInUser.userID
        if let known = knownPage(documentID, owner: owner) { return known }
        do {
            guard let page = try await client?.document(documentID: documentID) else { return nil }
            // The screen was left, or another account signed in, while the server answered.
            return !Task.isCancelled && signedInUser.userID == owner ? page : nil
        } catch DocsAPIError.sessionExpired {
            return nil
        } catch {
            if !Task.isCancelled { openErrorKey = .attachments_error_open_page }
            return nil
        }
    }

    /// Only rows this account is known to see: neither the lists nor their children are cleared
    /// on sign-out.
    private func knownPage(_ documentID: UUID, owner: UUID?) -> Document? {
        guard let owner else { return nil }
        let lists = listCache?.documents(fetchedFor: owner) ?? []
        if let listed = lists.first(where: { $0.id == documentID }) { return listed }
        let children = childrenCache?.children(ofParents: Set(lists.map(\.id))) ?? []
        return children.first { $0.id == documentID }
            ?? contentCache.offlineLibrary?.pages.first { $0.id == documentID }
    }
}
