import XCTest

@testable import Schrift
@testable import SchriftCore

@MainActor
final class AttachmentsViewModelTests: XCTestCase {
    private let origin = "https://docs.llun.dev"
    private let docA = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    private let docB = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!

    private func link(
        _ name: String, document: UUID, file: String, ext: String = "pdf", host: String? = nil
    ) -> String {
        "[\(name)](\(host ?? origin)/media/\(document.uuidString.lowercased())/attachments/\(file).\(ext))"
    }

    private let fileOne = "33333333-3333-4333-8333-333333333333"
    private let fileTwo = "44444444-4444-4444-8444-444444444444"

    private func content(_ id: UUID, _ markdown: String, title: String? = "Doc", at seconds: TimeInterval)
        -> CachedDocumentContent
    {
        CachedDocumentContent(
            documentID: id, title: title, markdown: markdown, syncedAt: Date(timeIntervalSince1970: seconds))
    }

    // MARK: - attachmentLibraryGroups

    func testListsAStandaloneAttachmentLine() {
        let markdown = "Intro\n\n\(link("Q3.pdf", document: docA, file: fileOne))\n\nTail"
        let groups = attachmentLibraryGroups(from: [content(docA, markdown, at: 1)], serverOrigin: origin)
        XCTAssertEqual(groups.map(\.documentID), [docA])
        XCTAssertEqual(groups.first?.attachments.map(\.name), ["Q3.pdf"])
        XCTAssertEqual(groups.first?.title, "Doc")
    }

    func testSkipsDocumentsWithoutAttachments() {
        let groups = attachmentLibraryGroups(
            from: [content(docA, "Just prose\n\n[a link](https://example.com)", at: 1)], serverOrigin: origin)
        XCTAssertEqual(groups, [])
    }

    func testSkipsAnAttachmentOnAnotherHost() {
        let markdown = link("x.pdf", document: docA, file: fileOne, host: "https://evil.example.org")
        XCTAssertEqual(attachmentLibraryGroups(from: [content(docA, markdown, at: 1)], serverOrigin: origin), [])
    }

    func testWithNoOriginNothingIsListed() {
        let markdown = link("x.pdf", document: docA, file: fileOne)
        XCTAssertEqual(attachmentLibraryGroups(from: [content(docA, markdown, at: 1)], serverOrigin: ""), [])
    }

    func testSkipsALinkInsideProse() {
        // Adjacent to prose it is part of a multi-line `.unknown`/paragraph block,
        // which the editor draws as text — so it isn't an attachment here either.
        let markdown = "See \(link("x.pdf", document: docA, file: fileOne)) for details"
        XCTAssertEqual(attachmentLibraryGroups(from: [content(docA, markdown, at: 1)], serverOrigin: origin), [])
    }

    func testListsTheSameFileOncePerDocument() {
        let line = link("x.pdf", document: docA, file: fileOne)
        let markdown = "\(line)\n\n\(line)\n\n\(link("y.docx", document: docA, file: fileTwo, ext: "docx"))"
        let groups = attachmentLibraryGroups(from: [content(docA, markdown, at: 1)], serverOrigin: origin)
        XCTAssertEqual(groups.first?.attachments.map(\.name), ["x.pdf", "y.docx"])
    }

    func testGroupsAreNewestSyncFirst() {
        let groups = attachmentLibraryGroups(
            from: [
                content(docA, link("a.pdf", document: docA, file: fileOne), at: 1),
                content(docB, link("b.pdf", document: docB, file: fileTwo), at: 2),
            ],
            serverOrigin: origin)
        XCTAssertEqual(groups.map(\.documentID), [docB, docA])
    }

    // MARK: - Rows

    func testRowsPutAHeaderBeforeEachDocumentsFiles() {
        let groups = attachmentLibraryGroups(
            from: [
                content(docA, link("a.pdf", document: docA, file: fileOne), title: "A", at: 2),
                content(docB, link("b.pdf", document: docB, file: fileTwo), title: "B", at: 1),
            ],
            serverOrigin: origin)
        let rows = attachmentLibraryRows(groups)
        XCTAssertEqual(rows.count, 4)
        XCTAssertEqual(rows[0], .header(documentID: docA, title: "A", isFirst: true))
        XCTAssertEqual(rows[2], .header(documentID: docB, title: "B", isFirst: false))
        guard case .file(_, let display) = rows[1] else { return XCTFail("Expected a file row") }
        XCTAssertEqual(display.name, "a.pdf")
    }

    func testOneFileLinkedFromTwoDocumentsHasDistinctRowIDs() {
        // The lazy stack needs unique ids, and the same url appears under both documents.
        let line = link("shared.pdf", document: docA, file: fileOne)
        let groups = attachmentLibraryGroups(
            from: [content(docA, line, at: 2), content(docB, line, at: 1)], serverOrigin: origin)
        let rows = attachmentLibraryRows(groups)
        XCTAssertEqual(Set(rows.map(\.id)).count, rows.count)
    }

    func testABlankTitleFallsBackToUntitled() {
        XCTAssertNil(attachmentGroupTitle(nil))
        XCTAssertNil(attachmentGroupTitle("  \n"))
        XCTAssertEqual(attachmentGroupTitle(" Notes "), "Notes")
    }

    // MARK: - View model

    private var directory: URL!

    override func setUp() async throws {
        try await super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AttachmentsViewModelTests.\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        directory = nil
        try await super.tearDown()
    }

    func testLoadReadsTheContentCache() async {
        let cache = DocumentContentCacheStore(directory: directory)
        cache.save(content(docA, link("a.pdf", document: docA, file: fileOne), at: 1))
        let viewModel = AttachmentsViewModel(contentCache: cache, serverOrigin: origin)
        XCTAssertFalse(viewModel.hasLoaded)
        await viewModel.load()
        XCTAssertTrue(viewModel.hasLoaded)
        XCTAssertEqual(viewModel.groups.map(\.documentID), [docA])
    }

    /// The view model outlives a re-login, so each load reads the folder of the account in
    /// front of it — never the one that was signed in when it was built.
    func testALoadAfterAnAccountChangeShowsOnlyTheNewAccountsFiles() async {
        let suite = "AttachmentsViewModelTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let signedIn = SignedInUserStore(userDefaults: defaults)
        signedIn.remember(UUID())
        let cache = DocumentContentCacheStore(root: directory, serverOrigin: origin, userDefaults: defaults)
        cache.save(content(docA, link("a.pdf", document: docA, file: fileOne), at: 1))
        let viewModel = AttachmentsViewModel(contentCache: cache, serverOrigin: origin, signedInUser: signedIn)
        await viewModel.load()
        XCTAssertEqual(viewModel.groups.map(\.documentID), [docA])

        signedIn.clear()
        signedIn.remember(UUID())
        await viewModel.load()

        XCTAssertEqual(viewModel.groups, [])
    }

    /// Not even the frame before the reload: once another account is signed in, the previous
    /// account's rows are gone from the screen.
    func testAnotherAccountsRowsAreHiddenBeforeTheReload() async {
        let suite = "AttachmentsViewModelTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let signedIn = SignedInUserStore(userDefaults: defaults)
        signedIn.remember(UUID())
        let cache = DocumentContentCacheStore(root: directory, serverOrigin: origin, userDefaults: defaults)
        cache.save(content(docA, link("a.pdf", document: docA, file: fileOne), at: 1))
        let viewModel = AttachmentsViewModel(contentCache: cache, serverOrigin: origin, signedInUser: signedIn)
        await viewModel.load()

        signedIn.clear()
        signedIn.remember(UUID())

        XCTAssertEqual(viewModel.groups, [])
        XCTAssertEqual(viewModel.rows.count, 0)
        XCTAssertFalse(viewModel.hasLoaded)
    }

    func testLoadPicksUpDocumentsCachedSinceTheLastLoad() async {
        let cache = DocumentContentCacheStore(directory: directory)
        let viewModel = AttachmentsViewModel(contentCache: cache, serverOrigin: origin)
        await viewModel.load()
        XCTAssertEqual(viewModel.groups, [])
        cache.save(content(docB, link("b.pdf", document: docB, file: fileTwo), at: 2))
        await viewModel.load()
        XCTAssertEqual(viewModel.groups.map(\.documentID), [docB])
    }

    func testLoadWithholdsADocumentWhoseDeletionIsQueued() async {
        let cache = DocumentContentCacheStore(directory: directory)
        cache.save(content(docA, link("a.pdf", document: docA, file: fileOne), at: 1))
        cache.save(content(docB, link("b.pdf", document: docB, file: fileTwo), at: 2))
        let viewModel = AttachmentsViewModel(
            contentCache: cache, serverOrigin: origin, isPendingDelete: { [docB] in $0 == docB })
        await viewModel.load()
        XCTAssertEqual(viewModel.groups.map(\.documentID), [docA])
        XCTAssertEqual(viewModel.rows.count, 2)
    }

    /// The read runs off the main actor, so two loads can finish out of order — the screen
    /// reloads on every appearance. The older one must not overwrite the newer answer.
    func testAnOlderLoadFinishingLastDoesNotOverwriteANewerOne() async {
        let stale = content(docA, link("a.pdf", document: docA, file: fileOne), at: 1)
        let fresh = content(docB, link("b.pdf", document: docB, file: fileTwo), at: 2)
        let reads = Counter()
        let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
        let viewModel = AttachmentsViewModel(
            serverOrigin: origin,
            readContents: {
                // The first read is held open until the test releases it; the second answers at once.
                if reads.next() == 1 {
                    for await _ in release { break }
                    return [stale]
                }
                return [fresh]
            })

        let first = Task { await viewModel.load() }
        await waitUntil { reads.current >= 1 }
        await viewModel.load()
        XCTAssertEqual(viewModel.groups.map(\.documentID), [docB])

        releaseContinuation.yield()
        releaseContinuation.finish()
        await first.value
        XCTAssertEqual(viewModel.groups.map(\.documentID), [docB], "the superseded read is dropped")
        XCTAssertTrue(viewModel.hasLoaded)
    }

    /// Production builds the body cache itself, bound to the server it lists attachments for.
    func testTheDefaultContentCacheIsBoundToItsServer() {
        let viewModel = AttachmentsViewModel(serverOrigin: "https://other.example.org")

        XCTAssertEqual(viewModel.contentCache.serverOrigin, "https://other.example.org")
    }

    // MARK: - Opening a group's page

    private func page(_ id: UUID, title: String = "Doc") -> Document {
        Document(
            id: id, title: title, abilities: DocumentAbilities(), linkReach: .restricted, linkRole: .reader,
            isFavorite: false, depth: 1, numchild: 0, path: "0001", createdAt: Date(timeIntervalSince1970: 1),
            updatedAt: Date(timeIntervalSince1970: 1), userRole: .owner, creator: nil, deletedAt: nil)
    }

    private func makeOpener(
        listed: [Document], listOwner: UUID, signedInAs user: UUID
    ) -> AttachmentsViewModel {
        let suite = "AttachmentsViewModelTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        addTeardownBlock { @MainActor in MockURLProtocol.reset() }
        let signedIn = SignedInUserStore(userDefaults: defaults)
        signedIn.remember(user)
        let lists = DocumentCacheStore(userDefaults: defaults, serverOrigin: origin)
        lists.saveRecentDocuments(listed, fetchedFor: listOwner)
        return AttachmentsViewModel(
            contentCache: DocumentContentCacheStore(root: directory, serverOrigin: origin, userDefaults: defaults),
            serverOrigin: origin, signedInUser: signedIn,
            client: DocsAPIClient(
                baseURL: URL(string: "\(origin)/api/v1.0/")!, session: MockURLProtocol.makeSession(),
                cookieProvider: { [] }),
            listCache: lists,
            childrenCache: DocumentChildrenCacheStore(userDefaults: defaults, serverOrigin: origin))
    }

    private func stubServer(status: Int = 200, title: String = "From the server") {
        let body = Data(
            """
            {"id": "\(docA.uuidString.lowercased())", "title": "\(title)", "abilities": {},
             "link_reach": "restricted", "link_role": "reader", "is_favorite": false, "depth": 1,
             "numchild": 0, "path": "0001", "created_at": "2026-01-15T10:30:00Z",
             "updated_at": "2026-01-15T10:30:00Z", "user_role": "owner"}
            """.utf8)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: status, headers: [:], body: body, error: nil) }
    }

    func testAListedPageOpensWithoutAskingTheServer() async {
        let user = UUID()
        let viewModel = makeOpener(listed: [page(docA, title: "Listed")], listOwner: user, signedInAs: user)
        stubServer(status: 500)

        let opened = await viewModel.page(for: docA)

        XCTAssertEqual(opened?.title, "Listed")
        XCTAssertNil(viewModel.openErrorKey)
    }

    /// Found by search or a link: its body is cached, so its files are listed, but no list has it.
    func testAPageInNoListIsFetched() async {
        let user = UUID()
        let viewModel = makeOpener(listed: [], listOwner: user, signedInAs: user)
        stubServer()

        let opened = await viewModel.page(for: docA)

        XCTAssertEqual(opened?.title, "From the server")
    }

    func testAnotherAccountsRowIsNeverOpened() async {
        let viewModel = makeOpener(listed: [page(docA, title: "Theirs")], listOwner: UUID(), signedInAs: UUID())
        stubServer()

        let opened = await viewModel.page(for: docA)

        XCTAssertEqual(opened?.title, "From the server")
    }

    func testAPageThatCannotBeReachedSaysSo() async {
        let user = UUID()
        let viewModel = makeOpener(listed: [], listOwner: user, signedInAs: user)
        stubServer(status: 500)

        let opened = await viewModel.page(for: docA)

        XCTAssertNil(opened)
        XCTAssertEqual(viewModel.openErrorKey, .attachments_error_open_page)
    }

    /// Leaving the screen, or tapping another name, cancels the tap: nothing opens and nothing is said.
    func testACancelledTapOpensNothing() async {
        let user = UUID()
        let viewModel = makeOpener(listed: [], listOwner: user, signedInAs: user)
        stubServer()

        let tap = Task { await viewModel.page(for: docA) }
        tap.cancel()
        let opened = await tap.value

        XCTAssertNil(opened)
        XCTAssertNil(viewModel.openErrorKey)
    }
}
