import Foundation

/// Takes one restore back. True when the server has undone it; it can be tried again otherwise.
typealias UndoRestore = @MainActor () async -> Bool

/// Drives the version history sheet and the old page it opens (`VersionHistorySheetView`).
@MainActor
@Observable
final class VersionHistoryViewModel {
    /// An old version, read and ready to show.
    struct OpenedVersion: Identifiable {
        let version: PageVersion
        let session: NativeEditorSession
        var id: Int { version.id }
    }

    /// Newest first: the first is the page as it is now.
    private(set) var versions: [PageVersion] = []
    private(set) var isLoading = false
    private(set) var errorKey: L10nKey?
    /// The names the server gives for the people with access, by account id.
    private(set) var names: [UUID: String] = [:]
    /// The version being fetched.
    private(set) var openingID: Int?
    var opened: OpenedVersion?
    private(set) var isRestoring = false
    private(set) var restoreErrorKey: L10nKey?

    let availability: OnlineAvailability
    private var loadGeneration = 0
    private var openGeneration = 0

    private let client: DocsAPIClient
    private let documentID: UUID
    private let saveCoordinator: DocumentSaveCoordinator?
    private let signedInUser: SignedInUserStore

    init(
        client: DocsAPIClient, documentID: UUID, saveCoordinator: DocumentSaveCoordinator? = nil,
        signedInUser: SignedInUserStore = SignedInUserStore(),
        availability: OnlineAvailability = OnlineAvailability()
    ) {
        self.availability = availability
        self.client = client
        self.documentID = documentID
        self.saveCoordinator = saveCoordinator
        self.signedInUser = signedInUser
    }

    func load() async {
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = false
        guard !availability.isOffline else { return }
        let token = availability.token
        isLoading = true
        errorKey = nil
        do {
            let fetched = try await client.pageHistory(documentID: documentID)
            guard generation == loadGeneration else { return }
            isLoading = false
            guard availability.permitsResponse(for: token), !Task.isCancelled else { return }
            versions = fetched
        } catch {
            guard generation == loadGeneration else { return }
            isLoading = false
            guard availability.permitsResponse(for: token), !Task.isCancelled else { return }
            versions = []
            errorKey = .versions_error
            return
        }
        // Best effort: someone who may not see the members reads "Someone else".
        guard versions.contains(where: { $0.people.contains { UUID(uuidString: $0) != signedInUser.userID } }),
            let accesses = try? await client.listAccesses(documentID: documentID), generation == loadGeneration
        else { return }
        names = Dictionary(
            accesses.compactMap { access in
                guard let id = access.user?.id, let name = access.user?.fullName, !name.isEmpty else { return nil }
                return (id, name)
            }, uniquingKeysWith: { first, _ in first })
    }

    /// Who edited `version`: you first, then the names known, then one "Someone else" for the rest.
    /// Nil when the server names nobody (as for a version it imported), or this account's own id is not known.
    func authors(of version: PageVersion, you: String, someoneElse: String, locale: Locale) -> String? {
        guard let me = signedInUser.userID, !version.people.isEmpty else { return nil }
        let ids = version.people.map(UUID.init(uuidString:))
        var people = ids.contains(me) ? [you] : []
        let others = ids.filter { $0 != me }
        let known = others.compactMap { $0.flatMap { names[$0] } }
        people += known
        if known.count < others.count { people.append(someoneElse) }
        return people.formatted(.list(type: .and).locale(locale))
    }

    func open(_ version: PageVersion) async {
        guard openingID == nil, !availability.isOffline else { return }
        let generation = openGeneration
        let token = availability.token
        openingID = version.id
        errorKey = nil
        restoreErrorKey = nil
        // Nothing opens once the sheet is closed or the connection dropped meanwhile.
        var isWanted: Bool {
            generation == openGeneration && availability.permitsResponse(for: token) && !Task.isCancelled
        }
        defer { if generation == openGeneration { openingID = nil } }
        do {
            let state = try await client.pageState(documentID: documentID, at: version)
            let session = try await NativeEditorSession.inspect(
                state: state, interlinkingOrigin: client.serverOrigin)
            guard isWanted else { return }
            opened = OpenedVersion(version: version, session: session)
        } catch {
            guard isWanted else { return }
            errorKey = .versions_error_open
        }
    }

    /// The sheet closed: the next one starts at the list, whatever was open or on its way.
    func close() {
        openGeneration += 1
        openingID = nil
        opened = nil
    }

    /// Whether the server has said since the page was opened that this account may only read it.
    var isReader: Bool {
        guard let saveCoordinator, let account = signedInUser.userID,
            let config = saveCoordinator.serverConfigStore.config(forServerOrigin: client.serverOrigin)
        else { return false }
        return saveCoordinator.isNativeReader(
            ReplicaScope(
                serverOrigin: client.serverOrigin, ownerUserID: account, org: config.collaborationOrg,
                documentID: documentID))
    }

    /// Takes the page back to `version` on the server, once everything typed here is there too:
    /// an edit sent afterwards would land on top of the restored page. Returns what undoes it, or nil
    /// when nothing was restored.
    func restore(_ version: PageVersion) async -> UndoRestore? {
        guard !isRestoring else { return nil }
        guard !availability.isOffline else {
            restoreErrorKey = .versions_offline_explanation
            return nil
        }
        isRestoring = true
        restoreErrorKey = nil
        defer { isRestoring = false }
        let isCurrent = saveCoordinator?.signInIsCurrent?()
        if let saveCoordinator {
            saveCoordinator.flushOpenEditor(documentID)
            // Bounded: a save that never settles is refused rather than waited on forever.
            await saveCoordinator.awaitSaveSettled(documentID: documentID, timeout: .seconds(10))
            guard !saveCoordinator.holdsUnsentEdits(documentID: documentID) else {
                restoreErrorKey = .versions_error_restore_unsaved
                return nil
            }
        }
        let restoreID = UUID()
        do {
            try await DocsAPIClient.$saveIsCurrent.withValue(isCurrent) {
                try await client.restorePage(documentID: documentID, to: version, restoreID: restoreID)
            }
            guard isCurrent?() != false else { return nil }
        } catch {
            restoreErrorKey = .versions_error_restore
            return nil
        }
        // Unsent edits need not land first: only the restore is undone, not what was typed since.
        return { [client, documentID, availability] in
            guard !availability.isOffline else { return false }
            do {
                try await DocsAPIClient.$saveIsCurrent.withValue(isCurrent) {
                    try await client.undoRestore(documentID: documentID, to: version, restoreID: restoreID)
                }
                return isCurrent?() != false
            } catch {
                return false
            }
        }
    }
}
