import Foundation
import Network
import SchriftCore

/// "Download all pages" (Profile > Offline): lists every page and subpage the account can see, then
/// caches the text of each one that is new or changed, so all of them open and can be searched
/// without a connection. Bodies go where every opened page's body goes
/// (`DocumentContentCacheStore`); `OfflineLibrary` beside them says which pages were downloaded and
/// how far it got, so a download goes on after a pause or a relaunch.
@MainActor
@Observable
final class OfflineDownloader {
    enum Status: Equatable {
        case never
        case finding
        case downloading(done: Int, total: Int)
        /// `total` is 0 while the pages were still being listed.
        case paused(done: Int, total: Int)
        case downloaded(pages: Int, missing: Int, at: Date)
    }

    /// The question asked before a download uses mobile data or Low Data Mode.
    var asksAboutCostlyNetwork = false

    private var library: OfflineLibrary?
    private var task: Task<Void, Never>?
    private var progress: (done: Int, total: Int)?

    /// Pages found so far, kept across a pause so listing goes on where it stopped.
    @ObservationIgnored private var listing: (pages: [Document], parents: [Document])?
    @ObservationIgnored private var owner: UUID?
    @ObservationIgnored private var signInGeneration: Int?
    @ObservationIgnored private var lastRequest: ContinuousClock.Instant?

    private let client: DocsAPIClient
    private let saveCoordinator: DocumentSaveCoordinator
    private let availability: OnlineAvailability
    private let signedInUser: SignedInUserStore
    private let isCostlyNetwork: @Sendable () async -> Bool
    private let sleep: @Sendable (Duration) async throws -> Void

    private var contentCache: DocumentContentCacheStore { saveCoordinator.contentCache }

    /// The server allows 80 requests a minute for the whole app; this leaves the rest of it 20.
    private static let requestInterval: Duration = .seconds(1)
    /// Pages that fail in a row before the server, not the page, is taken to be the trouble.
    private static let failuresBeforePausing = 3

    init(
        client: DocsAPIClient, saveCoordinator: DocumentSaveCoordinator, availability: OnlineAvailability,
        signedInUser: SignedInUserStore,
        isCostlyNetwork: @escaping @Sendable () async -> Bool = OfflineDownloader.currentPathIsCostly,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.client = client
        self.saveCoordinator = saveCoordinator
        self.availability = availability
        self.signedInUser = signedInUser
        self.isCostlyNetwork = isCostlyNetwork
        self.sleep = sleep
    }

    @Sendable static func currentPathIsCostly() async -> Bool {
        for await path in NWPathMonitor() { return path.isExpensive || path.isConstrained }
        return false
    }

    var status: Status {
        guard let library else { return .never }
        if task != nil {
            guard library.isListed else { return .finding }
            return .downloading(done: progress?.done ?? library.done, total: library.pages.count)
        }
        if library.state == .finished, let finishedAt = library.finishedAt {
            return .downloaded(pages: library.pages.count, missing: library.missing, at: finishedAt)
        }
        return .paused(done: library.done, total: library.isListed ? library.pages.count : 0)
    }

    // MARK: - The row's actions

    /// Download, Update and Continue.
    func start() async {
        guard task == nil, !availability.isOffline, signedInUser.userID != nil else { return }
        if await isCostlyNetwork() {
            asksAboutCostlyNetwork = true
        } else {
            begin(allowsCostlyNetwork: false)
        }
    }

    func startOnCostlyNetwork() { begin(allowsCostlyNetwork: true) }

    func stop() {
        cancel()
        change { $0.state = .stopped }
    }

    private func begin(allowsCostlyNetwork: Bool) {
        guard task == nil else { return }
        owner = signedInUser.userID
        var next = contentCache.offlineLibrary ?? OfflineLibrary(state: .running)
        if next.state == .finished {
            next.isListed = false
            next.done = 0
            listing = nil
        }
        next.state = .running
        next.allowsCostlyNetwork = allowsCostlyNetwork
        contentCache.saveOfflineLibrary(next, during: signedInUser.session)
        library = contentCache.offlineLibrary
        resume()
    }

    // MARK: - Pausing and going on

    /// Called whenever the app comes or goes, the connection or Work Offline changes, or a sign-in
    /// lands: a download under way pauses, or goes on where it stopped.
    func update(isActive: Bool, signInGeneration: Int) {
        if self.signInGeneration != signInGeneration || owner != signedInUser.userID {
            cancel()
            if owner != signedInUser.userID { listing = nil }
            self.signInGeneration = signInGeneration
            owner = signedInUser.userID
            library = contentCache.offlineLibrary
        }
        if isActive, !availability.isOffline { resume() } else { cancel() }
    }

    private func resume() {
        guard task == nil, library?.state == .running, signedInUser.userID != nil else { return }
        let session = signedInUser.session
        task = Task { [weak self] in await self?.run(session) }
    }

    private func cancel() {
        guard let task else { return }
        task.cancel()
        park()
    }

    private func park() {
        task = nil
        if let progress { change { $0.done = progress.done } }
        progress = nil
        saveCoordinator.noteContentCached()
    }

    /// Edits the stored library as it is now: a deleted page may have left it meanwhile.
    private func change(during session: SignedInSession? = nil, _ edit: (inout OfflineLibrary) -> Void) {
        guard signedInUser.userID == owner, var next = contentCache.offlineLibrary else { return }
        edit(&next)
        contentCache.saveOfflineLibrary(next, during: session ?? signedInUser.session)
        library = next
    }

    // MARK: - The download

    private func run(_ session: SignedInSession) async {
        do {
            if library?.isListed != true { try await list(session) }
            let missing = try await downloadBodies(session)
            try check(session)
            progress = nil
            change(during: session) {
                $0.state = .finished
                $0.finishedAt = Date()
                $0.missing = missing
                $0.done = $0.pages.count
            }
            task = nil
            saveCoordinator.noteContentCached()
        } catch {
            // Cancelled: whoever cancelled it has settled the state. Anything else (no connection,
            // an ended session, mobile data nobody agreed to) waits for `update` or Continue.
            if !Task.isCancelled { park() }
        }
    }

    private func check(_ session: SignedInSession) throws {
        guard !Task.isCancelled, signedInUser.session == session, !availability.isOffline else {
            throw CancellationError()
        }
    }

    /// One request, at most one a second, waiting out the server's rate limit.
    private func request<T: Sendable>(_ session: SignedInSession, _ send: () async throws -> T) async throws -> T {
        while true {
            if let lastRequest {
                let wait = Self.requestInterval - lastRequest.duration(to: .now)
                if wait > .zero { try await sleep(wait) }
            }
            if library?.allowsCostlyNetwork != true, await isCostlyNetwork() { throw CancellationError() }
            try check(session)
            lastRequest = .now
            do {
                let answer = try await DocsAPIClient.refusalRead(
                    signIn: saveCoordinator.signInIsCurrent?(), send)
                try check(session)
                return answer
            } catch DocsAPIError.rateLimited(let retryAfter) {
                try await sleep(.seconds(min(max(retryAfter ?? 60, 1), 300)))
            }
        }
    }

    private func list(_ session: SignedInSession) async throws {
        if listing == nil {
            let top = try await request(session) { try await client.allListedDocuments() }
            listing = (top, top.filter { $0.numchild > 0 })
        }
        var seen = Set(listing?.pages.map(\.id) ?? [])
        while let parent = listing?.parents.first {
            var children: [Document] = []
            do {
                children = try await request(session) { try await client.listChildren(documentID: parent.id) }
                // The editor and the Pages drawer read this list first, so it must not stay older.
                if saveCoordinator.childrenCache.children(for: parent.id) != nil {
                    saveCoordinator.childrenCache.save(children, for: parent.id)
                }
            } catch DocsAPIError.notFound, DocsAPIError.forbidden {
                // Gone since it was listed; its own request settles it below.
            }
            let new = children.filter { seen.insert($0.id).inserted }
            listing?.pages += new
            listing?.parents.removeFirst()
            listing?.parents += new.filter { $0.numchild > 0 }
        }
        let pages = listing?.pages ?? []
        let unlisted = (contentCache.offlineLibrary?.pages ?? []).filter { !seen.contains($0.id) }
        change(during: session) {
            $0.pages = pages
            $0.isListed = true
            $0.done = 0
        }
        listing = nil
        for page in unlisted { purge(page.id) }
    }

    /// The account can no longer read this page (deleted, or access taken away), so its copies leave
    /// this device, as when opening it is refused. Unsent work keeps them, and an open page closes
    /// itself. Call once the library no longer names it, or its subpages leave the library too.
    private func purge(_ documentID: UUID) {
        guard mayReplaceLocalCopy(of: documentID), !isOpen(documentID) else { return }
        if case .owned(let scope) = saveCoordinator.nativeOwnership(documentID: documentID) {
            saveCoordinator.removeCleanNativeReplica(scope: scope)
        }
        contentCache.remove(documentID: documentID)
        saveCoordinator.childrenCache.remove(parentID: documentID)
        saveCoordinator.childrenCache.removeDocument(documentID)
    }

    private enum PageResult { case kept, gone, failed }

    /// Returns how many pages could not be downloaded.
    private func downloadBodies(_ session: SignedInSession) async throws -> Int {
        let pages = library?.pages ?? []
        let read = contentCache.allContentsReader()
        // Every cached body is read once, to learn its date: off the main actor.
        let changed = await Task.detached(priority: .utility) {
            let cached = Dictionary(
                read().map { ($0.documentID, $0.serverUpdatedAt) }, uniquingKeysWith: { first, _ in first })
            // Dates are kept to the millisecond.
            return pages.filter { page in
                guard let date = cached[page.id] ?? nil else { return true }
                return date.addingTimeInterval(0.001) < page.updatedAt
            }
        }.value
        try check(session)
        var done = pages.count - changed.count
        var missing = 0
        var failuresInARow = 0
        progress = (done, pages.count)
        for page in changed {
            let result = try await download(page, session)
            switch result {
            case .kept:
                failuresInARow = 0
            case .gone:
                failuresInARow = 0
                change(during: session) { $0.pages.removeAll { $0.id == page.id } }
                purge(page.id)
            case .failed:
                failuresInARow += 1
                if failuresInARow == Self.failuresBeforePausing { throw CancellationError() }
            }
            if result != .gone {
                let isHere =
                    contentCache.hasContent(for: page.id) || saveCoordinator.hasLocalReplica(documentID: page.id)
                if result == .failed || !isHere { missing += 1 }
                done += 1
            }
            progress = (done, pages.count)
        }
        return missing
    }

    private func download(_ page: Document, _ session: SignedInSession) async throws -> PageResult {
        // Unsent work stays as it is, and an open page keeps itself fresh.
        guard mayReplaceLocalCopy(of: page.id), !isOpen(page.id) else { return .kept }
        let ownership = saveCoordinator.nativeOwnership(documentID: page.id)
        let marker = saveCoordinator.saveMarker(documentID: page.id)
        let fetched: FormattedDocumentContent
        do {
            fetched = try await request(session) { try await client.formattedContent(documentID: page.id) }
        } catch DocsAPIError.notFound, DocsAPIError.forbidden {
            return .gone
        } catch DocsAPIError.server, DocsAPIError.decoding, DocsAPIError.routeNotFound, DocsAPIError.network {
            // A cancelled request fails as a network error too.
            try check(session)
            return .failed
        }
        // A page opened here before shows its replica offline, and later edits build on it, so the
        // replica moves first: a cached copy newer than it would hide a web change from the
        // conflict check.
        if case .owned(let scope) = ownership {
            guard try await refreshReplica(scope, session) else { return .kept }
        }
        let cached = contentCache.content(for: page.id)
        guard mayReplaceLocalCopy(of: page.id), saveCoordinator.nativeOwnership(documentID: page.id) == ownership,
            !saveCoordinator.mayPredateSave(marker), (cached?.serverUpdatedAt ?? .distantPast) <= fetched.updatedAt
        else { return .kept }
        // shortcut: the flat export loses blocks nested in lists unless the cached copy has them; read
        // the JSON tree as the editor does if downloaded pages should show that nesting too.
        let markdown = serverCopyKeepingLeafNesting(
            fetched: fetched.content ?? "", overlay: .unknown, known: cached?.markdown)
        contentCache.save(
            CachedDocumentContent(
                documentID: page.id, title: fetched.title, markdown: markdown, syncedAt: Date(),
                serverUpdatedAt: fetched.updatedAt), during: session)
        if let title = fetched.title { saveCoordinator.noteServerTitle(documentID: page.id, title: title) }
        return contentCache.hasContent(for: page.id) ? .kept : .failed
    }

    private func mayReplaceLocalCopy(of documentID: UUID) -> Bool {
        guard saveCoordinator.pendingSave(documentID: documentID) == nil,
            !saveCoordinator.hasSaveInFlight(documentID: documentID),
            saveCoordinator.storedDraft(documentID: documentID) == nil,
            !saveCoordinator.isPendingDelete(documentID: documentID),
            !saveCoordinator.isPendingCreate(documentID: documentID),
            !saveCoordinator.hasCheckpointedCreate(forServerID: documentID)
        else { return false }
        switch saveCoordinator.nativeOwnership(documentID: documentID) {
        case .none: return true
        case .unreadable: return false
        case .owned(let scope):
            return scope.ownerUserID == signedInUser.userID
                && saveCoordinator.mayRemoveCleanNativeReplica(scope: scope)
        }
    }

    private func isOpen(_ documentID: UUID) -> Bool {
        guard case .owned(let scope) = saveCoordinator.nativeOwnership(documentID: documentID) else { return false }
        return saveCoordinator.nativeSessions?.busyScopes.contains(scope) == true
    }

    /// Merges the server's state into a replica that has nothing unsent, as opening its page would.
    private func refreshReplica(_ scope: ReplicaScope, _ session: SignedInSession) async throws -> Bool {
        // A server whose organisation moved answers the old one with an empty page.
        guard let registry = saveCoordinator.nativeSessions,
            saveCoordinator.cachedServerConfig()?.collaborationOrg == scope.org
        else { return false }
        do {
            let state = try await DocsAPIClient.refusalRead(signIn: saveCoordinator.signInIsCurrent?()) {
                try await client.collaborationYDocState(documentID: scope.documentID, org: scope.org)
            }
            try check(session)
            guard !state.isEmpty, mayReplaceLocalCopy(of: scope.documentID), !isOpen(scope.documentID),
                let replica = try await registry.open(store: saveCoordinator.replicaStore, scope: scope)
            else { return false }
            var merged = false
            if !Task.isCancelled, signedInUser.session == session {
                merged = (try? await replica.integrateServerState(state)) != nil
            }
            await replica.close().value
            return merged
        } catch {
            try check(session)
            return false
        }
    }
}
