import SwiftUI
import UIKit
import XCTest

@testable import Schrift
@testable import SchriftCore

/// Step 3 of native inline pickers (`PR13c2`): `NativeEditorOpen.canMention`,
/// `EditorViewModel.nativePageLinkCandidates()`, `NativeMentionPickerView`,
/// `NativeEditorView` / `EditorView` integration, title priming, and silent
/// failure isolation.
@MainActor
final class NativeEditorInlinePickerViewTests: NativeEditingTestCase {
    private let owner = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
    private let otherOwner = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
    private let origin = "https://docs.example.org"
    private var windows: [(window: UIWindow, previous: UIWindow?)] = []

    override func tearDown() async throws {
        windows.removeAll()
        MockURLProtocol.reset()
        try await super.tearDown()
    }

    @MainActor
    private func dismissHostedWindows() {
        for entry in windows {
            entry.window.endEditing(true)
            entry.window.rootViewController = nil
            entry.window.isHidden = true
            entry.previous?.makeKey()
        }
        windows.removeAll()
    }

    @MainActor
    @discardableResult
    private func hostController(_ controller: UIViewController) throws -> UIWindow {
        let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene
        let previous = scene?.windows.first(where: \.isKeyWindow)
        let window =
            try makeTestWindow()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UINavigationController(rootViewController: controller)
        window.makeKeyAndVisible()
        addTeardownBlock { @MainActor [weak window, weak previous] in
            window?.endEditing(true)
            window?.rootViewController = nil
            window?.isHidden = true
            previous?.makeKey()
        }
        windows.append((window, previous))
        return window
    }

    private struct Env {
        let model: EditorViewModel
        let coordinator: DocumentSaveCoordinator
        let defaults: UserDefaults
        let suite: String
        let directory: URL
        let ownership: ReplicaOwnershipStore
        let replicaStore: ReplicaStore
        let contentCache: DocumentContentCacheStore
        let listCache: DocumentCacheStore
        let childrenCache: DocumentChildrenCacheStore
        let signedInUser: SignedInUserStore
        let client: DocsAPIClient

        func clean() {
            MockURLProtocol.reset()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func makeEnv(
        documentID: UUID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!,
        userID: UUID? = nil,
        isOffline: Bool = false,
        isLocalDocument: Bool = false,
        accountScopedContentCache: Bool = false
    ) -> Env {
        MockURLProtocol.reset()
        let suite = "NativeEditorInlinePickerViewTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        if isOffline {
            defaults.set(true, forKey: "schrift.workOffline")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let client = DocsAPIClient(
            baseURL: URL(string: "\(origin)/api/v1.0/")!, session: MockURLProtocol.makeSession(),
            cookieProvider: { [] })
        let content =
            accountScopedContentCache
            ? DocumentContentCacheStore(root: directory, serverOrigin: origin, userDefaults: defaults)
            : DocumentContentCacheStore(directory: directory)
        let children = DocumentChildrenCacheStore(userDefaults: defaults)
        let listCache = DocumentCacheStore(userDefaults: defaults)
        let ownership = ReplicaOwnershipStore(userDefaults: defaults)
        let replicaStore = ReplicaStore(
            directory: directory.appendingPathComponent("ReplicaDrafts"), ownershipStore: ownership)
        let createStore = PendingDocumentCreateStore(userDefaults: defaults)
        let deleteStore = PendingDocumentDeleteStore(userDefaults: defaults)
        let coordinator = DocumentSaveCoordinator(
            client: client, draftStore: PendingDraftStore(userDefaults: defaults, serverOrigin: client.serverOrigin),
            replicaStore: replicaStore,
            contentCache: content,
            createStore: createStore,
            deleteStore: deleteStore,
            attachmentStore: PendingAttachmentStore(
                userDefaults: defaults, directory: directory.appendingPathComponent("attachments")),
            listCache: listCache, childrenCache: children, serverOrigin: origin, backgroundTasks: .noop,
            sleep: neverSleep)
        let signedIn = SignedInUserStore(userDefaults: defaults)
        if let userID { signedIn.remember(userID) }
        var effectiveDocumentID = documentID
        if isLocalDocument, let userID {
            effectiveDocumentID =
                coordinator.createLocalDocument(
                    title: "Local Draft", parentID: nil, ownerUserID: userID
                ).id
        }
        let availability = OnlineAvailability(userDefaults: defaults)
        let model = EditorViewModel(
            client: client, documentID: effectiveDocumentID, title: "Current Doc", saveCoordinator: coordinator,
            serverOrigin: origin, signedInUser: signedIn, contentCache: content, childrenCache: children,
            listCache: listCache, availability: availability)
        return Env(
            model: model, coordinator: coordinator, defaults: defaults, suite: suite, directory: directory,
            ownership: ownership, replicaStore: replicaStore, contentCache: content, listCache: listCache,
            childrenCache: children, signedInUser: signedIn, client: client)
    }

    private func makeDocument(
        id: UUID, title: String?, updatedAt: Date = Date(timeIntervalSince1970: 1_000),
        depth: Int = 1, path: String = "0001"
    ) -> Schrift.Document {
        Schrift.Document(
            id: id, title: title, excerpt: nil, abilities: DocumentAbilities(),
            linkReach: .restricted, linkRole: .reader, isFavorite: false,
            depth: depth, numchild: 0, path: path,
            createdAt: updatedAt, updatedAt: updatedAt, userRole: nil, creator: nil)
    }

    private func seedState() -> Data {
        BlockNoteYjs.encode([paragraph("p1", "Hello")], clientID: 1)
    }

    private func stubEditorOpen(
        state: Data,
        canUpdate: Bool = true,
        canMention: Bool = true,
        detailStatus: Int = 200,
        accessesStatus: Int = 200,
        accessesJSON: String = "[]",
        recorder: RequestRecorder? = nil
    ) {
        MockURLProtocol.stubHandler = { [weak recorder] request in
            recorder?.record(request)
            let url = request.url?.absoluteString ?? ""
            let json = ["Content-Type": "application/json"]
            if url.hasSuffix("/config/") {
                return .init(
                    statusCode: 200, headers: json, body: Data(#"{"RELEASE_VERSION":"6.0.0"}"#.utf8), error: nil)
            }
            if url.contains("/collaboration/ydoc/") {
                let body = try! JSONSerialization.data(withJSONObject: ["doc": state.base64EncodedString()])
                return .init(statusCode: 200, headers: json, body: body, error: nil)
            }
            if url.contains("formatted-content") {
                let id = request.url!.path.split(separator: "/").first { UUID(uuidString: String($0)) != nil }!
                let object: [String: Any] = [
                    "id": String(id), "title": "Current Doc", "content": "Hello",
                    "created_at": "2026-11-07T10:00:00Z", "updated_at": "2026-11-07T10:00:00Z",
                ]
                return .init(
                    statusCode: 200, headers: json, body: try! JSONSerialization.data(withJSONObject: object),
                    error: nil)
            }
            if url.contains("/children/") {
                return .init(
                    statusCode: 200, headers: json, body: Data(#"{"count":0,"results":[]}"#.utf8), error: nil)
            }
            if url.contains("/accesses/") {
                return .init(
                    statusCode: accessesStatus, headers: json,
                    body: Data(accessesJSON.utf8), error: nil)
            }
            if request.httpMethod == "GET", url.hasSuffix("/"),
                let id = url.split(separator: "/").last.flatMap({ UUID(uuidString: String($0)) })
            {
                if detailStatus != 200 {
                    return .init(statusCode: detailStatus, headers: [:], body: Data(), error: nil)
                }
                let detail: [String: Any] = [
                    "id": id.uuidString.lowercased(), "title": "Current Doc", "excerpt": NSNull(),
                    "abilities": ["update": canUpdate, "mention": canMention],
                    "computed_link_reach": "restricted", "computed_link_role": NSNull(),
                    "created_at": "2026-11-07T10:00:00Z", "creator": NSNull(),
                    "depth": 1, "link_role": "reader", "link_reach": "restricted", "numchild": 0, "path": "0001",
                    "updated_at": "2026-11-07T10:00:00Z", "user_role": "owner",
                ]
                return .init(
                    statusCode: 200, headers: json, body: try! JSONSerialization.data(withJSONObject: detail),
                    error: nil)
            }
            return .init(statusCode: 204, headers: [:], body: Data(), error: nil)
        }
    }

    // MARK: - NativeEditorOpen.canMention

    func testNativeEditorOpenReadsServerAbilityFallsBackOn5xxAndForcesFalseForReaders() async {
        let env = makeEnv(userID: owner)
        defer { env.clean() }
        let state = seedState()

        // 1. Server answers abilities.mention = true (overrides false pinRow).
        stubEditorOpen(state: state, canUpdate: true, canMention: true)
        let open = NativeEditorOpen()
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true, canMention: false)
        XCTAssertTrue(open.canMention)
        XCTAssertNotNil(open.serverLink, "Share starts from the server's link access, not the row's")
        open.close()
        XCTAssertFalse(open.canMention, "close() resets canMention")
        XCTAssertNil(open.serverLink, "close() forgets the answer")

        // The page now has a copy here, which opens first and asks the server after.
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true, canMention: false)
        for _ in 0..<200 where open.serverLink == nil { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(open.serverLink, .init(reach: .restricted, role: .reader))
        open.close()

        // 2. Server answers abilities.mention = false (overrides true pinRow).
        let env2 = makeEnv(userID: owner)
        defer { env2.clean() }
        stubEditorOpen(state: state, canUpdate: true, canMention: false)
        let open2 = NativeEditorOpen()
        await open2.open(viewModel: env2.model, isOffline: false, canUpdate: true, canMention: true)
        XCTAssertFalse(open2.canMention)
        open2.close()

        // 3. Server detail fails with 503 (unanswered): falls back to pinRow.abilities.mention == true.
        let env3 = makeEnv(userID: owner)
        defer { env3.clean() }
        stubEditorOpen(state: state, detailStatus: 503)
        let open3 = NativeEditorOpen()
        await open3.open(viewModel: env3.model, isOffline: false, canUpdate: true, canMention: true)
        XCTAssertTrue(open3.canMention)
        open3.close()

        // 4. Server detail answers 403 (reader): forces canMention = false even with pinRow true.
        let env4 = makeEnv(userID: owner)
        defer { env4.clean() }
        stubEditorOpen(state: state, detailStatus: 403)
        let open4 = NativeEditorOpen()
        await open4.open(viewModel: env4.model, isOffline: false, canUpdate: true, canMention: true)
        XCTAssertFalse(open4.canMention)
        open4.close()
    }

    func testOwnedReplicaUpdatesCanMentionFromServerIntegration() async throws {
        let env = makeEnv(userID: owner)
        defer { env.clean() }
        let scope = ReplicaScope(
            serverOrigin: env.model.client.serverOrigin, ownerUserID: owner, org: "docs",
            documentID: env.model.documentID)
        _ = try env.replicaStore.create(for: scope, checkpoint: seedState())

        stubEditorOpen(state: seedState(), canUpdate: true, canMention: false)
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true, canMention: true)
        XCTAssertFalse(open.canMention, "server abilities.mention = false overrides stale pinRow")
    }

    // MARK: - EditorViewModel.nativePageLinkCandidates

    func testNativePageLinkCandidatesAreAccountScopedAndWorkOfflineAndOnLocalDocuments() {
        let env = makeEnv(userID: owner, isOffline: true, isLocalDocument: true)
        defer { env.clean() }
        let docID = env.model.documentID

        let subpageID = UUID(uuidString: "aaaa0001-0000-4000-8000-000000000001")!
        let homeID = UUID(uuidString: "aaaa0002-0000-4000-8000-000000000002")!
        let childID = UUID(uuidString: "aaaa0003-0000-4000-8000-000000000003")!
        let pendingDeleteID = UUID(uuidString: "aaaa0005-0000-4000-8000-000000000005")!
        let otherAccountID = UUID(uuidString: "bbbb0001-0000-4000-8000-000000000001")!

        let localChild = env.coordinator.createLocalDocument(
            title: "Local Only", parentID: nil, ownerUserID: owner)
        env.coordinator.recordPendingDelete(documentID: pendingDeleteID, ownerUserID: owner)

        env.model.subpages = [
            makeDocument(id: subpageID, title: "Subpage Alpha"),
            localChild,
        ]
        env.listCache.saveRecentDocuments(
            [
                makeDocument(id: docID, title: "Self Doc"),
                makeDocument(id: homeID, title: "Home Beta"),
                makeDocument(id: pendingDeleteID, title: "Deleting"),
            ],
            fetchedFor: owner)
        env.listCache.savePinnedDocuments(
            [makeDocument(id: otherAccountID, title: "Other User Secret")], fetchedFor: otherOwner)
        env.childrenCache.save([makeDocument(id: childID, title: "Child Gamma")], for: homeID)

        let candidateIDs = Set(env.model.nativePageLinkCandidates().map(\.id))
        XCTAssertEqual(candidateIDs, [subpageID, homeID, childID])
    }

    func testNativePageLinkCandidatesAndTitlesFindDeepOfflineLibraryPagesWithoutDuplicates() {
        let env = makeEnv(userID: owner, isOffline: true, accountScopedContentCache: true)
        defer { env.clean() }
        let docID = env.model.documentID

        let rootID = UUID(uuidString: "aaaa0010-0000-4000-8000-000000000010")!
        let level1ID = UUID(uuidString: "aaaa0011-0000-4000-8000-000000000011")!
        let level2ID = UUID(uuidString: "aaaa0012-0000-4000-8000-000000000012")!
        let level3ID = UUID(uuidString: "aaaa0013-0000-4000-8000-000000000013")!
        let pendingDeleteID = UUID(uuidString: "aaaa0014-0000-4000-8000-000000000014")!

        env.coordinator.recordPendingDelete(documentID: pendingDeleteID, ownerUserID: owner)
        let localOnly = env.coordinator.createLocalDocument(title: "Pending Create", parentID: nil, ownerUserID: owner)

        env.listCache.saveRecentDocuments(
            [makeDocument(id: rootID, title: "Root Fresh", updatedAt: Date(timeIntervalSince1970: 2_000))],
            fetchedFor: owner)

        var library = OfflineLibrary(state: .finished)
        library.isListed = true
        library.pages = [
            makeDocument(id: docID, title: "Self Library", depth: 1, path: "0000"),
            makeDocument(
                id: rootID, title: "Root Stale", updatedAt: Date(timeIntervalSince1970: 1_000), depth: 1, path: "0001"),
            makeDocument(id: level1ID, title: "Level 1", depth: 2, path: "00010001"),
            makeDocument(id: level2ID, title: "Level 2", depth: 3, path: "000100010001"),
            makeDocument(id: level3ID, title: "Deep Leaf", depth: 4, path: "0001000100010001"),
            makeDocument(id: pendingDeleteID, title: "Deleted Deep", depth: 4, path: "0001000100010002"),
            localOnly,
        ]
        env.contentCache.saveOfflineLibrary(library)

        let candidates = env.model.nativePageLinkCandidates()
        let ids = candidates.map(\.id)
        XCTAssertEqual(ids.count, Set(ids).count, "candidates must contain no duplicates")
        XCTAssertEqual(Set(ids), [rootID, level1ID, level2ID, level3ID])
        XCTAssertEqual(
            candidates.first(where: { $0.id == rootID })?.title, "Root Fresh",
            "fresher list row must win over the offline library row for the same id")
        XCTAssertEqual(env.model.cachedDocumentTitle(for: level3ID), "Deep Leaf")
        XCTAssertEqual(env.model.cachedDocumentTitle(for: rootID), "Root Fresh")
    }

    func testNativePageLinkCandidatesAndTitlesIgnoreAnotherAccountsOfflineLibrary() {
        let env = makeEnv(userID: owner, isOffline: true, accountScopedContentCache: true)
        defer { env.clean() }

        let ownerDeepID = UUID(uuidString: "aaaa0020-0000-4000-8000-000000000020")!
        let otherDeepID = UUID(uuidString: "bbbb0020-0000-4000-8000-000000000020")!

        var ownerLibrary = OfflineLibrary(state: .finished)
        ownerLibrary.isListed = true
        ownerLibrary.pages = [makeDocument(id: ownerDeepID, title: "Owner Deep Secret", depth: 4, path: "000100010001")]
        env.contentCache.saveOfflineLibrary(ownerLibrary)

        XCTAssertTrue(env.model.nativePageLinkCandidates().contains { $0.id == ownerDeepID })
        XCTAssertEqual(env.model.cachedDocumentTitle(for: ownerDeepID), "Owner Deep Secret")

        // Signed out: no offline library pages may show.
        env.signedInUser.clear()
        XCTAssertFalse(env.model.nativePageLinkCandidates().contains { $0.id == ownerDeepID })
        XCTAssertNil(env.model.cachedDocumentTitle(for: ownerDeepID))

        // Another account signed in: first account's offline library stays invisible.
        env.signedInUser.remember(otherOwner)
        XCTAssertFalse(env.model.nativePageLinkCandidates().contains { $0.id == ownerDeepID })
        XCTAssertNil(env.model.cachedDocumentTitle(for: ownerDeepID))

        var otherLibrary = OfflineLibrary(state: .finished)
        otherLibrary.isListed = true
        otherLibrary.pages = [
            makeDocument(id: otherDeepID, title: "Other Account Deep", depth: 4, path: "000100010001")
        ]
        env.contentCache.saveOfflineLibrary(otherLibrary)

        let otherCandidates = env.model.nativePageLinkCandidates().map(\.id)
        XCTAssertEqual(Set(otherCandidates), [otherDeepID])
        XCTAssertEqual(env.model.cachedDocumentTitle(for: otherDeepID), "Other Account Deep")
        XCTAssertNil(env.model.cachedDocumentTitle(for: ownerDeepID))
    }

    // MARK: - NativeMentionPickerView hosting

    func testNativeMentionPickerViewRendersLoadingEmptyAndCandidateStatesWithoutClipping() {
        let loc = LocalizationStore()
        let ada = MentionCandidate(
            userID: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
            fullName: "Ada Lovelace", shortName: "Ada", email: "ada@example.org")
        let grace = MentionCandidate(
            userID: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
            fullName: "grace@example.org", shortName: nil, email: "grace@example.org")

        for state in [
            NativeMentionPickerState(query: "", isLoading: true, matches: [], highlightedIndex: 0),
            NativeMentionPickerState(query: "zzz", isLoading: false, matches: [], highlightedIndex: 0),
            NativeMentionPickerState(query: "ada", isLoading: false, matches: [ada, grace], highlightedIndex: 0),
        ] {
            let host = UIHostingController(
                rootView: NativeMentionPickerView(picker: state, onSelect: { _ in })
                    .environment(loc)
                    .environment(\.dynamicTypeSize, .accessibility3))
            let size = host.sizeThatFits(in: CGSize(width: 360, height: 1_000))
            XCTAssertGreaterThan(size.height, 44)
            XCTAssertLessThan(size.height, 600)
        }
    }

    func testPickerViewsAndRecordedTitlesScrubBidiOverridesAndBoundLength() async throws {
        let env = makeEnv(userID: owner)
        defer { env.clean() }
        let targetID = UUID(uuidString: "55555555-5555-4555-8555-555555555555")!
        let oversizedBidi = String(repeating: "A", count: 500) + "\u{202E}\u{FFFC}\nTail"

        env.model.recordNativeDocumentTitle(oversizedBidi, for: targetID)
        let recorded = try XCTUnwrap(env.model.cachedDocumentTitle(for: targetID))
        XCTAssertLessThanOrEqual(recorded.unicodeScalars.count, NativeInlineObject.defaultDisplayLimit + 1)
        XCTAssertFalse(recorded.unicodeScalars.contains { $0.value == 0x202E || $0.value == 0xFFFC })

        let surface = NativeTextSurface(blocks: [], storage: NativeTextView().textStorage)
        surface.recordDocumentTitle("Spec\u{202E}\nNotes\u{FFFC}", for: targetID)
        XCTAssertEqual(surface.attachmentGeometry.documentTitles[targetID], "Spec Notes")

        let dirtyCandidate = MentionCandidate(
            userID: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
            fullName: "Ada\u{202E}Lovelace\n" + String(repeating: "x", count: 400),
            shortName: nil,
            email: "ada\u{202E}@example.org")
        let label = NativeMentionPickerView.rowAccessibilityLabel(for: dirtyCandidate)
        XCTAssertFalse(label.unicodeScalars.contains { $0.value == 0x202E })
        XCTAssertFalse(label.contains("\n"))
        XCTAssertLessThanOrEqual(label.unicodeScalars.count, (NativeInlineObject.defaultDisplayLimit + 1) * 2 + 2)
    }

    // MARK: - NativeEditorView & EditorView integration

    func testNativeEditorViewPickPageLinkPrimesTitleAndSlashMenuOffersLinkPage() async throws {
        let env = makeEnv(userID: owner)
        defer { env.clean() }
        let targetID = UUID(uuidString: "55555555-5555-4555-8555-555555555555")!
        let targetDoc = makeDocument(id: targetID, title: "Product Roadmap")
        env.listCache.saveRecentDocuments([targetDoc], fetchedFor: owner)

        let session = try await NativeEditorSession.seed(
            state: BlockNoteYjs.encode([paragraph("p1", "")], clientID: 1),
            interlinkingOrigin: origin)
        addTeardownBlock { await session.close().value }
        session.enableTyping(persist: { _, _ in })
        let loader = NativeMentionAccessLoader(
            client: env.client,
            scope: .init(
                serverOrigin: origin, ownerUserID: owner, documentID: env.model.documentID, signInGeneration: 0),
            canMention: true, isLocalDocument: false, isOffline: false)
        let source = NativeInlinePickerSource(
            canInsertPageLink: { !documentLinkHost(forOrigin: self.origin).isEmpty },
            pageLinkCandidates: { [model = env.model] in model.nativePageLinkCandidates() },
            excludedDocumentID: env.model.documentID,
            onRecordDocumentTitle: { [model = env.model] id, title in
                model.recordNativeDocumentTitle(title, for: id)
            },
            canMention: { true },
            mentionState: { loader.state },
            requestMentions: { loader.requestMentions(for: $0) },
            clearMentionFailure: { loader.clearFailure() })

        let hosting = UIHostingController(
            rootView: NativeEditorView(
                session: session,
                title: "Doc",
                serverOrigin: origin,
                documentID: env.model.documentID,
                documentTitle: { [model = env.model] id in model.cachedDocumentTitle(for: id) },
                inlinePickerSource: source
            ).environment(LocalizationStore()))
        _ = try hostController(hosting)

        let input = try XCTUnwrap(session.input)
        await waitUntil { input.inlinePickerSource != nil }

        // Slash items offer "Link a page" when serverOrigin is valid.
        XCTAssertTrue(input.slashItems.contains { $0.action == .linkPage })

        // Type `[[Road` and pick the candidate.
        XCTAssertTrue(input.replace(range: NSRange(location: 0, length: 0), with: "[[Road"))
        await session.settle()
        guard case .pageLink(let picker)? = input.inlinePicker else {
            return XCTFail("expected page link picker")
        }
        XCTAssertEqual(picker.matches.map(\.id), [targetID])

        let committed = await session.run { input.commitHighlightedInlinePicker() }
        XCTAssertTrue(committed)

        // Remove from listCache after pick to prove title priming itself resolves the chip.
        env.listCache.saveRecentDocuments([], fetchedFor: owner)
        XCTAssertEqual(env.model.cachedDocumentTitle(for: targetID), "Product Roadmap")
        XCTAssertEqual(session.surface.attachmentGeometry.documentTitles[targetID], "Product Roadmap")
    }

    func testEditorViewMentionPickerFetchesSilentlyHandles403AndResetsOnSignInGenerationBump() async throws {
        let docID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
        let env = makeEnv(documentID: docID, userID: owner)
        defer { env.clean() }
        let adaID = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let recorder = RequestRecorder()

        let accessesJSON = """
            [
              {
                "id": "99999999-0000-4000-8000-000000000001",
                "user": {
                  "id": "\(adaID.uuidString.lowercased())",
                  "email": "ada@example.org",
                  "full_name": "Ada Lovelace",
                  "short_name": "Ada"
                },
                "team": null,
                "role": "editor",
                "abilities": {}
              }
            ]
            """

        // 403 on listAccesses silently hides picker without setting errorKey.
        stubEditorOpen(
            state: seedState(), canUpdate: true, canMention: true,
            accessesStatus: 403, accessesJSON: "{}", recorder: recorder)

        let open = NativeEditorOpen()
        addTeardownBlock { open.close() }
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true, canMention: true)
        guard case .native(let session) = open.route else { return XCTFail("expected native session") }
        XCTAssertTrue(open.canMention)

        let loader = NativeMentionAccessLoader(
            client: env.client,
            scope: .init(serverOrigin: origin, ownerUserID: owner, documentID: docID, signInGeneration: 0),
            canMention: open.canMention, isLocalDocument: env.model.isLocalDocument, isOffline: false)
        let source = NativeInlinePickerSource(
            canInsertPageLink: { true },
            pageLinkCandidates: { env.model.nativePageLinkCandidates() },
            excludedDocumentID: docID,
            onRecordDocumentTitle: { id, title in env.model.recordNativeDocumentTitle(title, for: id) },
            canMention: { open.canMention },
            mentionState: { loader.state },
            requestMentions: { loader.requestMentions(for: $0) },
            clearMentionFailure: { loader.clearFailure() })

        let hosting = UIHostingController(
            rootView: NativeEditorView(
                session: session, title: "Doc", serverOrigin: origin,
                documentID: docID,
                documentTitle: { env.model.cachedDocumentTitle(for: $0) },
                inlinePickerSource: source
            ).environment(LocalizationStore()))
        _ = try hostController(hosting)

        let input = try XCTUnwrap(session.input)
        await waitUntil { input.inlinePickerSource != nil }

        // Move caret to end of "Hello" and type " @ada".
        session.textView.selectedRange = NSRange(location: 5, length: 0)
        XCTAssertTrue(input.replace(range: NSRange(location: 5, length: 0), with: " @ada"))
        await session.settle()
        await waitUntil {
            if case .failed = loader.state { return true }
            return false
        }
        XCTAssertNil(input.inlinePicker, "403 silently suppresses picker")
        XCTAssertNil(env.model.errorKey, "403 on listAccesses must never set errorKey")

        // Now stub 200 and bump signInGeneration: loader resets and new account can mention.
        stubEditorOpen(
            state: seedState(), canUpdate: true, canMention: true,
            accessesStatus: 200, accessesJSON: accessesJSON, recorder: recorder)
        loader.update(
            scope: .init(serverOrigin: origin, ownerUserID: otherOwner, documentID: docID, signInGeneration: 1),
            canMention: true, isLocalDocument: false, isOffline: false)
        XCTAssertEqual(loader.state, .idle)

        input.refreshInlinePicker()
        await waitUntil {
            if case .mention(let state)? = input.inlinePicker { return !state.isLoading && state.matches.count == 1 }
            return false
        }
        let committed = await session.run { input.commitHighlightedInlinePicker() }
        XCTAssertTrue(committed)
        let block = try XCTUnwrap(session.surface.blocks.first)
        XCTAssertTrue(
            block.runs.contains {
                $0.inlineObject == .mention(userID: adaID.uuidString.lowercased(), fullName: "Ada Lovelace")
            })
    }

    func testEditorViewWiresInlinePickerSourceAndResetsOnSignInGenerationChange() async throws {
        let docID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
        let env = makeEnv(documentID: docID, userID: owner)
        defer { env.clean() }
        let adaID = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let graceID = UUID(uuidString: "cccccccc-cccc-4ccc-8ccc-cccccccccccc")!
        let recorder = RequestRecorder()

        let adaJSON = """
            [{"id":"99999999-0000-4000-8000-000000000001","user":{"id":"\(adaID.uuidString.lowercased())","email":"ada@example.org","full_name":"Ada Lovelace","short_name":"Ada"},"team":null,"role":"editor","abilities":{}}]
            """
        let graceJSON = """
            [{"id":"99999999-0000-4000-8000-000000000002","user":{"id":"\(graceID.uuidString.lowercased())","email":"grace@example.org","full_name":"Grace Hopper","short_name":"Grace"},"team":null,"role":"editor","abilities":{}}]
            """

        let useGrace = Locked(false)
        MockURLProtocol.stubHandler = { [weak recorder, weak useGrace] request in
            recorder?.record(request)
            let url = request.url?.absoluteString ?? ""
            let json = ["Content-Type": "application/json"]
            if url.hasSuffix("/config/") {
                return .init(
                    statusCode: 200, headers: json, body: Data(#"{"RELEASE_VERSION":"6.0.0"}"#.utf8), error: nil)
            }
            if url.contains("/collaboration/ydoc/") {
                let state = BlockNoteYjs.encode(
                    [BlockNoteBlock(node: "paragraph", props: [], runs: [InlineRun("Hello")], id: "p1")], clientID: 1)
                let body = try! JSONSerialization.data(withJSONObject: ["doc": state.base64EncodedString()])
                return .init(statusCode: 200, headers: json, body: body, error: nil)
            }
            if url.contains("formatted-content") {
                let id = request.url!.path.split(separator: "/").first { UUID(uuidString: String($0)) != nil }!
                let object: [String: Any] = [
                    "id": String(id), "title": "Current Doc", "content": "Hello",
                    "created_at": "2026-11-07T10:00:00Z", "updated_at": "2026-11-07T10:00:00Z",
                ]
                return .init(
                    statusCode: 200, headers: json, body: try! JSONSerialization.data(withJSONObject: object),
                    error: nil)
            }
            if url.contains("/children/") {
                return .init(
                    statusCode: 200, headers: json, body: Data(#"{"count":0,"results":[]}"#.utf8), error: nil)
            }
            if url.contains("/accesses/") {
                let payload = (useGrace?.value == true) ? graceJSON : adaJSON
                return .init(statusCode: 200, headers: json, body: Data(payload.utf8), error: nil)
            }
            if request.httpMethod == "GET", url.hasSuffix("/"),
                let id = url.split(separator: "/").last.flatMap({ UUID(uuidString: String($0)) })
            {
                let detail: [String: Any] = [
                    "id": id.uuidString.lowercased(), "title": "Current Doc", "excerpt": NSNull(),
                    "abilities": ["update": true, "mention": true],
                    "computed_link_reach": "restricted", "computed_link_role": NSNull(),
                    "created_at": "2026-11-07T10:00:00Z", "creator": NSNull(),
                    "depth": 1, "link_role": "reader", "link_reach": "restricted", "numchild": 0, "path": "0001",
                    "updated_at": "2026-11-07T10:00:00Z", "user_role": "owner",
                ]
                return .init(
                    statusCode: 200, headers: json, body: try! JSONSerialization.data(withJSONObject: detail),
                    error: nil)
            }
            return .init(statusCode: 204, headers: [:], body: Data(), error: nil)
        }

        let genBox = InlinePickerGenerationBox()
        let registry = NativeSessionRegistry()
        let loc = LocalizationStore()

        let hosting = UIHostingController(
            rootView: InlinePickerEditorHost(
                viewModel: env.model,
                childrenCache: env.childrenCache,
                genBox: genBox,
                registry: registry,
                loc: loc))
        _ = try hostController(hosting)

        let scopeA = ReplicaScope(
            serverOrigin: origin, ownerUserID: owner, org: "docs", documentID: docID)
        await waitUntil { registry.surfaces(of: scopeA).first?.input?.inlinePickerSource != nil }

        let sessionA = try XCTUnwrap(registry.surfaces(of: scopeA).first)
        let inputA = try XCTUnwrap(sessionA.input)
        XCTAssertTrue(inputA.inlinePickerSource?.canMention() == true)
        sessionA.textView.onRequestEdit?()
        await waitUntil { sessionA.textView.isEditable }
        sessionA.textView.selectedRange = NSRange(location: 5, length: 0)
        XCTAssertTrue(inputA.replace(range: NSRange(location: 5, length: 0), with: " @"))
        await sessionA.settle()

        await waitUntil {
            if case .mention(let state)? = inputA.inlinePicker {
                return !state.isLoading && state.matches.map(\.fullName) == ["Ada Lovelace"]
            }
            return false
        }

        // Bump signInGeneration: EditorView resets mentionLoader and reopens cleanly.
        useGrace.value = true
        genBox.generation = 1

        await waitUntil {
            registry.surfaces(of: scopeA).contains {
                $0 !== sessionA && !$0.isClosed && $0.input?.inlinePickerSource != nil
            }
        }

        let sessionB = try XCTUnwrap(
            registry.surfaces(of: scopeA).first { $0 !== sessionA && !$0.isClosed })
        let inputB = try XCTUnwrap(sessionB.input)
        sessionB.textView.onRequestEdit?()
        await waitUntil { sessionB.textView.isEditable }
        sessionB.textView.selectedRange = NSRange(location: 5, length: 0)
        XCTAssertTrue(inputB.replace(range: NSRange(location: 5, length: 0), with: " @"))
        await sessionB.settle()

        await waitUntil {
            if case .mention(let state)? = inputB.inlinePicker {
                return !state.isLoading && state.matches.map(\.fullName) == ["Grace Hopper"]
            }
            return false
        }
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "/accesses/"), 2)
        await sessionA.close().value
        await sessionB.close().value
        registry.drainAll()
        dismissHostedWindows()
        await Task.yield()
    }
}

@MainActor @Observable
private final class InlinePickerGenerationBox {
    var generation = 0
}

private struct InlinePickerEditorHost: View {
    let viewModel: EditorViewModel
    let childrenCache: DocumentChildrenCacheStore
    let genBox: InlinePickerGenerationBox
    let registry: NativeSessionRegistry
    let loc: LocalizationStore

    var body: some View {
        EditorView(
            viewModel: viewModel,
            reach: .restricted,
            serverOrigin: "https://docs.example.org",
            childrenCache: childrenCache,
            pinRow: Document(
                id: viewModel.documentID, title: "Current Doc", excerpt: nil,
                abilities: {
                    var a = DocumentAbilities()
                    a.update = true
                    a.mention = true
                    return a
                }(),
                linkReach: .restricted, linkRole: .reader, isFavorite: false,
                depth: 1, numchild: 0, path: "0001",
                createdAt: Date(), updatedAt: Date(), userRole: .owner, creator: nil),
            signInGeneration: genBox.generation
        )
        .environment(registry)
        .environment(loc)
    }
}
