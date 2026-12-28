import SwiftUI

// The fixture uses core internals (network-path stub, markdown-to-Yjs); the host only builds in Debug (testable).
@testable import SchriftCore

/// Disposable fixture hosting the real Home navigation, editor and Options surfaces.
/// The shipping app has no launch-argument branches or test-network hooks.
struct OfflineControlsTestHost: View {
    private let defaults: UserDefaults
    private let path: OfflineFixturePath
    private let availability: OnlineAvailability
    private let client: DocsAPIClient
    private let coordinator: DocumentSaveCoordinator
    @State private var options: OptionsViewModel
    @State private var home: HomeViewModel
    @State private var loc: LocalizationStore
    @State private var appearance: AppearanceStore
    @State private var theme: ThemeStore

    init() {
        let suite = "SchriftOfflineControlsTestHost"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        // Editing belongs to a known account: with none, pages are read-only. It is the
        // account `users/me` answers, since Profile re-remembers that one and a replica
        // owned by any other account opens as unavailable.
        let owner = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
        SignedInUserStore(userDefaults: defaults).remember(owner)
        // The editor screens MainTabView builds read the standard defaults, as in the app.
        SignedInUserStore().remember(owner)
        // Recent searches live in the standard defaults, per account: each launch starts with none,
        // or with two when a test asks.
        let recentSearches = RecentSearchesStore()
        recentSearches.clear()
        if ProcessInfo.processInfo.arguments.contains("--recent-searches") {
            recentSearches.add("Roadmap")
            recentSearches.add("Meeting notes")
        }
        // Shared and Search read the standard list cache: a page an earlier launch loaded there
        // must not come back as Search's "On this device" matches.
        let standardLists = DocumentCacheStore(serverOrigin: "https://docs.example.org")
        standardLists.savePinnedDocuments([])
        standardLists.saveRecentDocuments([])
        standardLists.saveSharedWithMeDocuments([])
        // The iPad reopens the page an earlier launch left open, where these tests start from the list.
        LastOpenedDocumentStore(userDefaults: .standard).removeAll()
        self.defaults = defaults
        let path = OfflineFixturePath()
        self.path = path
        let monitor = ConnectivityMonitor(
            monitoring: NetworkPathMonitoring { update in
                path.update = update
                return {}
            })
        let availability = OnlineAvailability(connectivity: monitor, userDefaults: defaults)
        self.availability = availability
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OfflineFixtureProtocol.self]
        let client = DocsAPIClient(
            baseURL: URL(string: "https://docs.example.org/api/v1.0/")!,
            session: URLSession(configuration: configuration),
            cookieProvider: { [] })
        self.client = client
        let cache = DocumentContentCacheStore(serverOrigin: client.serverOrigin)
        cache.remove(documentID: OfflineFixtureProtocol.documentID)
        if !ProcessInfo.processInfo.arguments.contains("--uncached") {
            cache.save(
                CachedDocumentContent(
                    documentID: OfflineFixtureProtocol.documentID, title: "Offline fixture",
                    markdown: OfflineFixtureProtocol.markdown,
                    syncedAt: Date()))
        }
        let lists = DocumentCacheStore(userDefaults: defaults, serverOrigin: client.serverOrigin)
        let documents = try! JSONDecoder.docsAPI.decode(
            PaginatedResponse<Document>.self, from: OfflineFixtureProtocol.page
        )
        .results
        let document = documents[0]
        lists.savePinnedDocuments([])
        lists.saveRecentDocuments(documents)
        let children = DocumentChildrenCacheStore(userDefaults: defaults, serverOrigin: client.serverOrigin)
        children.save([], for: document.id)
        // The cached page is a native replica, so Home opens it offline and writable.
        // `--uncached` leaves the document with nothing on this device.
        let replicaDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(suite, isDirectory: true)
        try? FileManager.default.removeItem(at: replicaDirectory)
        let replicaStore = ReplicaStore(
            directory: replicaDirectory, ownershipStore: ReplicaOwnershipStore(userDefaults: defaults))
        if !ProcessInfo.processInfo.arguments.contains("--uncached") {
            let scope = ReplicaScope(
                serverOrigin: "https://docs.example.org", ownerUserID: owner, org: "docs",
                documentID: OfflineFixtureProtocol.documentID)
            _ = try? replicaStore.create(
                for: scope,
                checkpoint: BlockNoteYjs.encode(
                    MarkdownYjs.blockNoteBlocks(
                        from: OfflineFixtureProtocol.markdown, serverOrigin: "https://docs.example.org"),
                    clientID: 1))
        }
        let coordinator = DocumentSaveCoordinator(
            client: client, draftStore: PendingDraftStore(userDefaults: defaults, serverOrigin: client.serverOrigin),
            replicaStore: replicaStore,
            contentCache: cache,
            createStore: PendingDocumentCreateStore(userDefaults: defaults),
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults), listCache: lists, childrenCache: children,
            serverOrigin: "https://docs.example.org", backgroundTasks: .noop)
        self.coordinator = coordinator
        _options = State(
            initialValue: OptionsViewModel(
                client: client, documentID: document.id, isFavorite: false, saveCoordinator: coordinator))
        _home = State(
            initialValue: HomeViewModel(
                client: client, cache: lists, saveCoordinator: coordinator, userDefaults: defaults,
                availability: availability))
        let loc = LocalizationStore(userDefaults: defaults)
        loc.language = .english
        _loc = State(initialValue: loc)
        let appearance = AppearanceStore(userDefaults: defaults)
        appearance.selected = ProcessInfo.processInfo.arguments.contains("--theme-dark") ? .dark : .light
        _appearance = State(initialValue: appearance)
        let theme = ThemeStore(userDefaults: defaults)
        for option in AppTheme.allCases where ProcessInfo.processInfo.arguments.contains("--theme-\(option.rawValue)") {
            theme.selected = option
        }
        _theme = State(initialValue: theme)
        if ProcessInfo.processInfo.arguments.contains("--theme-audit") {
            path.update?(true)
        } else if !ProcessInfo.processInfo.arguments.contains("--transport-failure") {
            path.update?(false)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !ProcessInfo.processInfo.arguments.contains("--theme-audit") {
                HStack {
                    Button("Go offline") { path.update?(false) }.accessibilityIdentifier("fixture.offline")
                    Button("Go online") { path.update?(true) }.accessibilityIdentifier("fixture.online")
                    Button("Work Offline") {
                        defaults.set(!defaults.bool(forKey: "schrift.workOffline"), forKey: "schrift.workOffline")
                        availability.preferencesChanged()
                    }.accessibilityIdentifier("fixture.workOffline")
                }
                .buttonStyle(.bordered)
            }
            if ProcessInfo.processInfo.arguments.contains("--options-transitions") {
                // Keep this production surface mounted while the external fixture driver
                // changes availability, including Work Offline on a reachable path.
                OptionsSheetView(
                    viewModel: options, client: client, documentID: OfflineFixtureProtocol.documentID,
                    serverOrigin: "https://docs.example.org",
                    shareURL: URL(string: "https://docs.example.org/docs/fixture/"),
                    saveCoordinator: coordinator, availability: availability, onShare: {})
            } else {
                MainTabView(
                    viewModel: home, serverHost: "docs.example.org", serverOrigin: "https://docs.example.org",
                    signInGeneration: 0)
            }
        }
        .defaultAppStorage(defaults)
        .environment(loc)
        .environment(appearance)
        .environment(theme)
        .environment(\.docsTheme, theme.selected)
        .tint(theme.selected.colors.textBrand)
        .environment(AttachmentLoader.inert())
        .environment(ImageLoader.inert())
        .environment(DocumentCollaborationManager.inert())
        .preferredColorScheme(appearance.selected.colorScheme)
        .environment(
            \.dynamicTypeSize,
            ProcessInfo.processInfo.arguments.contains("--theme-accessibility") ? .accessibility3 : .large)
    }
}

private final class OfflineFixturePath: @unchecked Sendable {
    // Installed synchronously at init, then only read on the main actor.
    var update: (@Sendable (Bool) -> Void)?
}

private final class OfflineFixtureProtocol: URLProtocol, @unchecked Sendable {
    private static let failures = OfflineFixtureFailures()
    static let documentID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    static var markdown: String {
        ProcessInfo.processInfo.arguments.contains("--theme-audit")
            ? """
            Make room for the work.

            Schrift should feel calm, familiar, and built for reading and writing.

            ## A clear hierarchy

            Let the document lead. Keep controls close when needed and quiet while reading.

            - [x] Use familiar controls
            - [ ] Keep the page uncluttered

            > Less interface. More document.

            The writing surface fills the available width. Only the normal text inset remains.

            Read the [project notes](https://docs.example.org/docs/notes/).
            """
            : "Cached readable body"
    }

    /// `--long-list` adds enough rows for Home's large title to collapse on scroll. `--paged-list`
    /// serves the list as two pages: 20 rows that say there is more, then 5 for `page=2`.
    static let isPaged = ProcessInfo.processInfo.arguments.contains("--paged-list")
    static let page: Data = {
        if isPaged { return listPage(1...20, count: 25, hasNext: true) }
        let count = ProcessInfo.processInfo.arguments.contains("--long-list") ? 31 : 1
        return listPage(1...count, count: count, hasNext: false)
    }()

    static func listPage(_ indices: ClosedRange<Int>, count: Int, hasNext: Bool) -> Data {
        let rows = indices.map { index in
            """
            {"id":"11111111-1111-4111-8111-\(String(format: "%012ld", index == 1 ? 111_111_111_111 : index))",
             "title":"\(index == 1 ? "Offline fixture" : "Long list row \(index)")",
             "abilities":{"update":true,"partial_update":true,"destroy":true},"link_reach":"restricted","link_role":"reader",
             "is_favorite":false,"depth":1,"numchild":0,"path":"\(String(format: "%04d", index))",
             "created_at":"2026-01-15T10:30:00Z","updated_at":"2026-01-15T10:30:00Z"}
            """
        }
        let next = hasNext ? "\"https://docs.example.org/api/v1.0/documents/?page=2\"" : "null"
        return Data("{\"count\":\(count),\"next\":\(next),\"results\":[\(rows.joined(separator: ","))]}".utf8)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url!.path
        let body: Data
        if path.contains("formatted-content") {
            if ProcessInfo.processInfo.arguments.contains("--transport-failure"), Self.failures.takeFirst() {
                client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
                return
            }
            body = try! JSONSerialization.data(withJSONObject: [
                "id": "11111111-1111-4111-8111-111111111111", "title": "Offline fixture", "content": Self.markdown,
                "created_at": "2026-01-15T10:30:00Z", "updated_at": "2026-01-15T10:30:00Z",
            ])
        } else if path.contains("accesses") {
            body = Data(
                """
                [{"id":"33333333-3333-4333-8333-333333333333",
                  "user":{"id":"22222222-2222-4222-8222-222222222222","email":"camille@example.org",
                          "full_name":"Camille Moreau","short_name":"Camille"},"role":"administrator"},
                 {"id":"44444444-4444-4444-8444-444444444444",
                  "user":{"id":"55555555-5555-4555-8555-555555555555","email":"alex@example.org",
                          "full_name":"Alex Martin","short_name":"Alex"},"role":"editor"}]
                """.utf8)
        } else if path.contains("invitations") {
            body = Data(
                """
                {"count":1,"results":[{"id":"66666666-6666-4666-8666-666666666666",
                 "email":"new.member@example.org","role":"reader","is_expired":false}]}
                """.utf8)
        } else if path.contains("children") {
            body = Data("{\"count\":0,\"results\":[]}".utf8)
        } else if path.contains("versions") {
            body = Data(
                "{\"versions\":[{\"version_id\":\"v1\",\"last_modified\":\"2026-01-15T10:30:00Z\",\"is_current\":true}]}"
                    .utf8)
        } else if path.contains("users/me") {
            body = Data(
                """
                {"id":"22222222-2222-4222-8222-222222222222", "email":"camille@example.org",
                 "full_name":"Camille Moreau", "short_name":"Camille", "language":"en"}
                """.utf8)
        } else if path.contains("/collaboration/ydoc/") {
            // The native open's document state; `--transport-failure` fails the first one.
            if ProcessInfo.processInfo.arguments.contains("--transport-failure"), Self.failures.takeFirst() {
                client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
                return
            }
            let state = BlockNoteYjs.encode(
                MarkdownYjs.blockNoteBlocks(from: Self.markdown, serverOrigin: "https://docs.example.org"),
                clientID: 1)
            body = try! JSONSerialization.data(withJSONObject: ["doc": state.base64EncodedString()])
        } else if path.contains("config") {
            // A Docs 6 deployment: the native editor reads the collaboration state, not `content`.
            body = Data("{\"release_version\":\"6.0.0\"}".utf8)
        } else if path.contains("favorite_list") || path.contains("favorites") {
            // Docs 5.7+ (this fixture's 6.0.0 config) lists pins at `documents/favorites/`.
            body = Data("{\"count\":0,\"results\":[]}".utf8)
        } else if Self.isPaged, request.url?.query?.contains("page=2") == true {
            body = Self.listPage(21...25, count: 25, hasNext: false)
        } else {
            body = Self.page
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class OfflineFixtureFailures: @unchecked Sendable {
    private let lock = NSLock()
    private var isFirst = true
    func takeFirst() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let first = isFirst
        isFirst = false
        return first
    }
}
