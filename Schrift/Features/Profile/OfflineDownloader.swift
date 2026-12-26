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
    private var progress: Int?
    @ObservationIgnored private var retry: Task<Void, Never>?

    /// Pages found so far, kept across a pause so listing goes on where it stopped.
    @ObservationIgnored private var listing: (pages: [Document], parents: [Document], changes: Int?)?
    @ObservationIgnored private var owner: UUID?
    @ObservationIgnored private var isActive = false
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
    /// How long a download that could not go on waits before it tries again by itself.
    private static let retryInterval: Duration = .seconds(60)
    /// As `DocsAPIClient.maxFullListPages`: a server whose list never ends cannot loop this forever.
    private static let maxListPages = 100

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
        // Its subpages' copies go as well.
        saveCoordinator.observeDocumentDeleted(self) { [weak self] _ in self?.purgeDropped() }
    }

    @Sendable static func currentPathIsCostly() async -> Bool {
        for await path in NWPathMonitor() { return path.isExpensive || path.isConstrained }
        return false
    }

    var status: Status {
        guard let library else { return .never }
        if task != nil {
            guard library.isListed else { return .finding }
            let total = library.pages.count
            return .downloading(done: min(progress ?? library.done, total), total: total)
        }
        if library.state == .finished, let finishedAt = library.finishedAt {
            return .downloaded(pages: library.pages.count, missing: library.missing, at: finishedAt)
        }
        return .paused(done: library.done, total: library.isListed ? library.pages.count : 0)
    }

    var isOffline: Bool { availability.isOffline }

    /// A page deleted elsewhere in the app has left the stored library.
    func reload() {
        guard task == nil, owner == signedInUser.userID else { return }
        library = contentCache.offlineLibrary
        purgeDropped()
    }

    // MARK: - The row's actions

    private var canStart: Bool {
        task == nil && isActive && !availability.isOffline && owner != nil && owner == signedInUser.userID
    }

    /// Download, Update and Continue.
    func start() async {
        guard canStart else { return }
        retry?.cancel()  // it must not start the download behind the question
        if await isCostlyNetwork() {
            asksAboutCostlyNetwork = canStart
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
        // The connection, the app or the account may have gone while the network was asked about.
        guard canStart else { return }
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
        self.isActive = isActive
        if self.signInGeneration != signInGeneration || owner != signedInUser.userID {
            cancel()
            if owner != signedInUser.userID { listing = nil }
            self.signInGeneration = signInGeneration
            owner = signedInUser.userID
            library = contentCache.offlineLibrary
        }
        // A lost page that was open is closed by now, perhaps.
        purgeDropped()
        if isActive, !availability.isOffline { resume() } else { cancel() }
    }

    private func resume() {
        guard canStart, library?.state == .running else { return }
        retry?.cancel()
        let session = signedInUser.session
        task = Task { [weak self] in await self?.run(session) }
    }

    private func cancel() {
        retry?.cancel()
        guard let task else { return }
        task.cancel()
        park()
    }

    private func park() {
        task = nil
        if let progress { change { $0.done = min(progress, $0.pages.count) } }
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
                $0.missing = $0.pages.count { missing.contains($0.id) }
                $0.done = $0.pages.count
            }
            task = nil
            purgeDropped()
            saveCoordinator.noteContentCached()
        } catch {
            // Cancelled: whoever cancelled it has settled the state.
            guard !Task.isCancelled else { return }
            park()
            // Only the server's trouble passes by itself. A sign-in ends the pause of an ended
            // session, through `update`, and mobile data waits for the user.
            if error is CancellationError { return }
            if case DocsAPIError.sessionExpired = error { return }
            retry = Task { [weak self, sleep] in
                try? await sleep(Self.retryInterval)
                if !Task.isCancelled { self?.resume() }
            }
        }
    }

    /// Throws once this run is over. Every step after an `await` starts with it, since a newer run,
    /// or another account's, may have taken over meanwhile.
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
                let wait = retryAfter.flatMap { $0.isFinite ? $0 : nil } ?? 60
                try await sleep(.seconds(min(max(wait, 1), 300)))
            } catch {
                try check(session)
                throw error
            }
        }
    }

    private func documents(under parentID: UUID?, _ session: SignedInSession) async throws -> [Document] {
        var rows: [Document] = []
        for number in 1...Self.maxListPages {
            let page: PaginatedResponse<Document>
            do {
                page = try await request(session) {
                    try await client.documentListPage(under: parentID, page: number)
                }
            } catch DocsAPIError.notFound where number > 1 {
                break  // the list got shorter meanwhile; this says nothing about `parentID`
            }
            rows += page.results
            if page.next == nil || page.results.isEmpty { break }
        }
        var seen = Set<UUID>()
        return rows.filter { seen.insert($0.id).inserted }
    }

    // shortcut: a parent whose subpages the server never manages to list pauses the download each
    // time; skip it and keep its earlier subpages if that happens on a server that otherwise works.
    private func list(_ session: SignedInSession) async throws {
        repeat {
            let changes = contentCache.offlineLibrary?.changesWhileListing
            if listing?.changes != changes { listing = nil }
            if listing == nil {
                let top = try await documents(under: nil, session)
                listing = (top, top.filter { $0.numchild > 0 }, changes)
            }
            var seen = Set(listing?.pages.map(\.id) ?? [])
            while let parent = listing?.parents.first {
                var children: [Document] = []
                do {
                    children = try await documents(under: parent.id, session)
                    // The editor and the Pages drawer read this list first, so it must not stay older.
                    if saveCoordinator.childrenCache.children(for: parent.id) != nil {
                        saveCoordinator.childrenCache.save(children, for: parent.id)
                    }
                } catch DocsAPIError.notFound, DocsAPIError.forbidden {
                    // Gone since it was listed.
                    listing?.pages.removeAll { $0.id == parent.id }
                }
                let new = children.filter { seen.insert($0.id).inserted }
                listing?.pages += new
                listing?.parents.removeFirst()
                listing?.parents += new.filter { $0.numchild > 0 }
            }
        } while listing?.changes != contentCache.offlineLibrary?.changesWhileListing
        let pages = listing?.pages ?? []
        change(during: session) {
            $0.dropped = $0.dropped.union($0.pages.map(\.id)).subtracting(pages.map(\.id))
            $0.pages = pages
            $0.isListed = true
            $0.done = 0
        }
        listing = nil
        purgeDropped()
        // A parent whose last subpage moved away is asked for no list above.
        let childrenCache = saveCoordinator.childrenCache
        for page in pages where page.numchild == 0 && childrenCache.children(for: page.id)?.isEmpty == false {
            childrenCache.save([], for: page.id)
        }
    }

    /// The account can no longer read this page (deleted, or access taken away), so its copies leave
    /// this device, as when opening it is refused. Not while it has unsent work or is open: false
    /// then, and the next `purgeDropped` tries again.
    private func purge(_ documentID: UUID) -> Bool {
        guard mayReplaceLocalCopy(of: documentID), !isOpen(documentID) else { return false }
        if case .owned(let scope) = saveCoordinator.nativeOwnership(documentID: documentID),
            scope.ownerUserID == signedInUser.userID
        {
            saveCoordinator.removeCleanNativeReplica(scope: scope)
        }
        contentCache.remove(documentID: documentID)
        saveCoordinator.childrenCache.remove(parentID: documentID)
        saveCoordinator.childrenCache.removeDocument(documentID)
        return true
    }

    /// Not while a listing is under way: it may name the page again.
    private func purgeDropped() {
        guard owner == signedInUser.userID, let library = contentCache.offlineLibrary, library.isListed else { return }
        let purged = library.dropped.filter(purge)
        guard !purged.isEmpty else { return }
        change { $0.dropped.subtract(purged) }
        // The search indexes in memory hold their text.
        saveCoordinator.noteContentCached()
    }

    private struct KeepsFailing: Error {}

    private enum PageResult {
        /// Downloaded, or left as it is for unsent work or because it is open.
        case kept
        case gone
        /// The server gave no usable answer; several in a row pause the download.
        case failed
        /// Its replica here could not take the server's state, so the older copy stays.
        case outdated
    }

    /// Returns the pages that could not be downloaded.
    private func downloadBodies(_ session: SignedInSession) async throws -> Set<UUID> {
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
        var waiting = Set(changed.map(\.id))
        var missing: Set<UUID> = []
        var failuresInARow = 0
        countProgress(waiting)
        for page in changed {
            // A page can leave on the way: deleted in the app, or with its parent.
            if isListed(page.id) {
                let result = try await download(page, session)
                switch result {
                case .kept, .outdated:
                    failuresInARow = 0
                case .gone:
                    failuresInARow = 0
                    change(during: session) { $0.remove(page.id) }
                    purgeDropped()
                case .failed:
                    failuresInARow += 1
                    if failuresInARow == Self.failuresBeforePausing { throw KeepsFailing() }
                }
                let isHere =
                    contentCache.hasContent(for: page.id) || saveCoordinator.hasLocalReplica(documentID: page.id)
                if result != .kept || !isHere { missing.insert(page.id) }
            }
            waiting.remove(page.id)
            countProgress(waiting)
        }
        return missing
    }

    private func isListed(_ documentID: UUID) -> Bool {
        contentCache.offlineLibrary?.pages.contains { $0.id == documentID } == true
    }

    private func countProgress(_ waiting: Set<UUID>) {
        library = contentCache.offlineLibrary
        progress = library?.pages.count { !waiting.contains($0.id) }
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
        } catch DocsAPIError.sessionExpired {
            throw DocsAPIError.sessionExpired
        } catch is DocsAPIError {
            return .failed
        }
        // A page opened here before shows its replica offline, and later edits build on it, so the
        // replica moves first: a cached copy newer than it would hide a web change from the
        // conflict check.
        if case .owned(let scope) = ownership, scope.ownerUserID == signedInUser.userID {
            let refreshed = try await refreshReplica(scope, session)
            try check(session)
            guard refreshed == .kept else { return refreshed }
        }
        let cached = contentCache.content(for: page.id)
        guard isListed(page.id), mayReplaceLocalCopy(of: page.id), !isOpen(page.id),
            saveCoordinator.nativeOwnership(documentID: page.id) == ownership,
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
        guard saveCoordinator.hasNoUnsentWork(documentID: documentID) else { return false }
        switch saveCoordinator.nativeOwnership(documentID: documentID) {
        case .none: return true
        case .unreadable: return false
        case .owned(let scope):
            // Another account's replica says nothing about this account's own cached copy.
            return scope.ownerUserID != signedInUser.userID
                || saveCoordinator.mayRemoveCleanNativeReplica(scope: scope)
        }
    }

    private func isOpen(_ documentID: UUID) -> Bool {
        if saveCoordinator.openEditorCount(documentID: documentID) > 0 { return true }
        guard case .owned(let scope) = saveCoordinator.nativeOwnership(documentID: documentID) else { return false }
        return saveCoordinator.nativeSessions?.busyScopes.contains(scope) == true
    }

    /// Merges the server's state into a replica that has nothing unsent, as opening its page would.
    private func refreshReplica(_ scope: ReplicaScope, _ session: SignedInSession) async throws -> PageResult {
        // A server whose organisation moved answers the old one with an empty page.
        guard let registry = saveCoordinator.nativeSessions,
            saveCoordinator.cachedServerConfig()?.collaborationOrg == scope.org
        else { return .outdated }
        do {
            let state = try await request(session) {
                try await client.collaborationYDocState(documentID: scope.documentID, org: scope.org)
            }
            guard mayReplaceLocalCopy(of: scope.documentID), !isOpen(scope.documentID) else { return .kept }
            guard !state.isEmpty,
                let replica = try await registry.open(store: saveCoordinator.replicaStore, scope: scope)
            else { return .outdated }
            var merged = false
            if !Task.isCancelled, signedInUser.session == session {
                merged = (try? await replica.integrateServerState(state)) != nil
            }
            await replica.close().value
            return merged ? .kept : .outdated
        } catch DocsAPIError.sessionExpired {
            throw DocsAPIError.sessionExpired
        } catch is DocsAPIError {
            return .failed
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .outdated  // the replica could not be opened
        }
    }
}
