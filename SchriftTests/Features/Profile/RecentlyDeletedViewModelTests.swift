import XCTest

@testable import Schrift
@testable import SchriftCore

@MainActor
final class RecentlyDeletedViewModelTests: XCTestCase {
    private let baseURL = URL(string: "https://docs.example.org/api/v1.0/")!
    private let newerID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    private let olderID = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func tearDown() {
        MockURLProtocol.reset()
        super.tearDown()
    }

    private func makeClient() -> DocsAPIClient {
        DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
    }

    private func makeAvailability(offline: Bool = false) -> OnlineAvailability {
        let defaults = UserDefaults(suiteName: "RecentlyDeletedViewModelTests.\(UUID().uuidString)")!
        defaults.set(offline, forKey: OnlineAvailability.workOfflineKey)
        return OnlineAvailability(userDefaults: defaults)
    }

    private func makeViewModel(offline: Bool = false) -> RecentlyDeletedViewModel {
        RecentlyDeletedViewModel(client: makeClient(), availability: makeAvailability(offline: offline))
    }

    private func document(
        id: UUID, title: String?, deletedAt: Date?, userRole: DocumentRole = .owner,
        canUpdate: Bool = true, numchild: Int = 0
    ) -> Document {
        var abilities = DocumentAbilities()
        abilities.update = canUpdate
        return Document(
            id: id, title: title, abilities: abilities, linkReach: .restricted, linkRole: .reader,
            isFavorite: false, depth: 1, numchild: numchild, path: "0001", createdAt: now,
            updatedAt: now, userRole: userRole, creator: nil, deletedAt: deletedAt)
    }

    private func trashPage(rows: [Document], next: String? = nil) -> Data {
        let results = rows.map { document -> [String: Any] in
            var json: [String: Any] = [
                "id": document.id.uuidString.lowercased(),
                "title": document.title ?? "",
                "abilities": ["update": document.abilities.update],
                "link_reach": "restricted",
                "link_role": "reader",
                "created_at": "2026-01-15T10:30:00Z",
                "depth": 1,
                "numchild": document.numchild,
                "path": "0001",
                "updated_at": "2026-01-15T10:30:00Z",
                "user_role": document.userRole?.rawValue ?? "owner",
            ]
            if let deletedAt = document.deletedAt {
                json["deleted_at"] = ISO8601DateFormatter().string(from: deletedAt)
            }
            return json
        }
        let page: [String: Any] = [
            "count": results.count,
            "next": next ?? NSNull(),
            "previous": NSNull(),
            "results": results,
        ]
        return try! JSONSerialization.data(withJSONObject: page)
    }

    private func configBody(cutoff: Int?) -> Data {
        var json: [String: Any] = ["RELEASE_VERSION": "6.1.1"]
        if let cutoff { json["TRASHBIN_CUTOFF_DAYS"] = cutoff }
        return try! JSONSerialization.data(withJSONObject: json)
    }

    /// Serves the trash list, then config, then whatever the test gives for that document.
    private func stubTrash(_ rows: [Document], cutoff: Int? = 30) {
        let list = trashPage(rows: rows)
        let config = configBody(cutoff: cutoff)
        MockURLProtocol.stubHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("trashbin") {
                return .init(statusCode: 200, headers: [:], body: list, error: nil)
            }
            if url.hasSuffix("config/") {
                return .init(statusCode: 200, headers: [:], body: config, error: nil)
            }
            return .init(statusCode: 500, headers: [:], body: Data(), error: nil)
        }
    }

    // MARK: - Load

    /// The server does not order the trash list for us: newest deletion first is the app's job.
    func testLoadSortsNewestDeletionFirst() async {
        stubTrash([
            document(id: olderID, title: "Older", deletedAt: now.addingTimeInterval(-5 * 86_400)),
            document(id: newerID, title: "Newer", deletedAt: now.addingTimeInterval(-86_400)),
        ])
        let viewModel = makeViewModel()

        await viewModel.load()

        XCTAssertEqual(viewModel.rows.map(\.id), [newerID, olderID])
        XCTAssertTrue(viewModel.hasLoaded)
        XCTAssertNil(viewModel.errorKey)
    }

    func testLoadTakesTheServersOwnCutoff() async {
        stubTrash([document(id: newerID, title: "A page", deletedAt: now)], cutoff: 7)
        let viewModel = makeViewModel()

        await viewModel.load()

        XCTAssertEqual(viewModel.cutoffDays, 7)
    }

    func testAServerThatNamesNoCutoffKeepsTheThirtyDayDefault() async {
        stubTrash([document(id: newerID, title: "A page", deletedAt: now)], cutoff: nil)
        let viewModel = makeViewModel()

        await viewModel.load()

        XCTAssertEqual(viewModel.cutoffDays, 30)
    }

    func testLoadFailureSetsAnErrorAndKeepsTheRows() async {
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }
        let viewModel = makeViewModel()

        await viewModel.load()

        XCTAssertEqual(viewModel.errorKey, .recently_deleted_error)
        XCTAssertTrue(viewModel.rows.isEmpty)
        XCTAssertFalse(viewModel.hasLoaded)
    }

    func testAnOfflineLoadAsksTheServerNothing() async {
        let recorder = RequestRecorder()
        MockURLProtocol.stubHandler = { request in
            recorder.record(request)
            return .init(statusCode: 200, headers: [:], body: Data(), error: nil)
        }
        let viewModel = makeViewModel(offline: true)

        await viewModel.load()

        XCTAssertTrue(recorder.urls.isEmpty)
        XCTAssertFalse(viewModel.hasLoaded)
    }

    // MARK: - The date line

    func testWholeDaysNeverGoesNegative() {
        XCTAssertEqual(recentlyDeletedWholeDays(now.addingTimeInterval(60), now: now), 0)
        XCTAssertEqual(recentlyDeletedWholeDays(now.addingTimeInterval(-2 * 86_400 - 60), now: now), 2)
    }

    func testDaysLeftCountsTheCutoffDownFromTheWholeDays() {
        XCTAssertEqual(
            recentlyDeletedDaysLeft(deletedAt: now.addingTimeInterval(-2 * 86_400), now: now, cutoffDays: 30), 28)
        // Past the cutoff: the server may have dropped it already, and "−3 days left" is not a thing.
        XCTAssertEqual(
            recentlyDeletedDaysLeft(deletedAt: now.addingTimeInterval(-40 * 86_400), now: now, cutoffDays: 30), 0)
    }

    func testTheRowSaysWhenItWentAndHowLongIsLeft() {
        let loc = LocalizationStore(userDefaults: UserDefaults(suiteName: #function)!)
        loc.language = .english

        let subtitle = recentlyDeletedSubtitle(
            deletedAt: now.addingTimeInterval(-2 * 86_400), now: now, cutoffDays: 30, loc: loc)

        XCTAssertEqual(subtitle, "Deleted 2 days ago · 28 days left")
    }

    func testADeletionFromTodaySaysToday() {
        let loc = LocalizationStore(userDefaults: UserDefaults(suiteName: #function)!)
        loc.language = .english

        let subtitle = recentlyDeletedSubtitle(
            deletedAt: now.addingTimeInterval(-3_600), now: now, cutoffDays: 30, loc: loc)

        XCTAssertEqual(subtitle, "Deleted today · 30 days left")
    }

    func testTheLastDayAndTheLastTwoDaysArePlural() {
        let loc = LocalizationStore(userDefaults: UserDefaults(suiteName: #function)!)
        loc.language = .english

        XCTAssertEqual(
            recentlyDeletedSubtitle(
                deletedAt: now.addingTimeInterval(-29 * 86_400), now: now, cutoffDays: 30, loc: loc),
            "Deleted 29 days ago · 1 day left")
        XCTAssertEqual(
            recentlyDeletedSubtitle(deletedAt: now.addingTimeInterval(-86_400), now: now, cutoffDays: 30, loc: loc),
            "Deleted 1 day ago · 29 days left")
    }

    /// A row the server sent without a date still says how long is left, and claims nothing about
    /// when it went.
    func testARowWithoutADateOnlySaysHowLongIsLeft() {
        let loc = LocalizationStore(userDefaults: UserDefaults(suiteName: #function)!)
        loc.language = .english

        XCTAssertEqual(recentlyDeletedSubtitle(deletedAt: nil, now: now, cutoffDays: 30, loc: loc), "30 days left")
    }

    // MARK: - Restore

    private func stubRestore(pageStillInTrash: Bool, failure: Int? = nil) {
        let restored = detail(canUpdate: !pageStillInTrash)
        let list = trashPage(rows: [])
        let config = configBody(cutoff: 30)
        MockURLProtocol.stubHandler = { request in
            if let failure {
                return .init(statusCode: failure, headers: [:], body: Data(), error: nil)
            }
            if request.httpMethod == "POST" {
                return .init(statusCode: 200, headers: [:], body: Data(#"{"detail":"ok"}"#.utf8), error: nil)
            }
            let url = request.url?.absoluteString ?? ""
            let body = url.contains("trashbin") ? list : url.hasSuffix("config/") ? config : restored
            return .init(statusCode: 200, headers: [:], body: body, error: nil)
        }
    }

    /// The restored page as `documents/{id}/` answers it: one object, not a list.
    private func detail(canUpdate: Bool) -> Data {
        let page = trashPage(rows: [document(id: newerID, title: "A page", deletedAt: nil, canUpdate: canUpdate)])
        let json = try! JSONSerialization.jsonObject(with: page) as! [String: Any]
        return try! JSONSerialization.data(withJSONObject: (json["results"] as! [Any])[0])
    }

    func testASuccessfulRestoreTakesTheRowOffAndHandsBackThePage() async {
        stubTrash([document(id: newerID, title: "A page", deletedAt: now)])
        let viewModel = makeViewModel()
        await viewModel.load()
        stubRestore(pageStillInTrash: false)

        await viewModel.restore(viewModel.rows[0])

        XCTAssertTrue(viewModel.rows.isEmpty)
        XCTAssertEqual(viewModel.restoredDocument?.id, newerID)
        XCTAssertNil(viewModel.parentStillDeletedID)
        XCTAssertNil(viewModel.errorKey)
        XCTAssertNil(viewModel.restoringID)
    }

    /// The server answers its owner with a 200 for a page whose ancestor is still deleted, and
    /// says it is still in the trash by refusing `update`. The screen explains instead of offering
    /// to open it, and reads the list again.
    func testAPageWhoseParentIsStillDeletedIsNotOfferedToOpen() async {
        stubTrash([document(id: newerID, title: "A page", deletedAt: now, canUpdate: true)])
        let viewModel = makeViewModel()
        await viewModel.load()
        stubRestore(pageStillInTrash: true)

        await viewModel.restore(viewModel.rows[0])

        XCTAssertEqual(viewModel.parentStillDeletedID, newerID)
        XCTAssertNil(viewModel.restoredDocument)
        XCTAssertNil(viewModel.restoringID)
        XCTAssertTrue(viewModel.rows.isEmpty, "the list was not read again")
    }

    func testAFailedRestoreKeepsTheRowAndSaysSo() async {
        stubTrash([document(id: newerID, title: "A page", deletedAt: now)])
        let viewModel = makeViewModel()
        await viewModel.load()
        stubRestore(pageStillInTrash: false, failure: 400)

        await viewModel.restore(viewModel.rows[0])

        XCTAssertEqual(viewModel.rows.count, 1)
        XCTAssertEqual(viewModel.errorKey, .recently_deleted_error_restore)
        XCTAssertNil(viewModel.restoringID)
    }

    /// A second tap while the first is still on the wire sends nothing.
    func testASecondTapWhileRestoringIsIgnored() async {
        stubTrash([document(id: newerID, title: "A page", deletedAt: now)])
        let viewModel = makeViewModel()
        await viewModel.load()
        let recorder = RequestRecorder()
        let gate = MockURLProtocol.ResponseGate()
        let body = Data(#"{"detail":"ok"}"#.utf8)
        MockURLProtocol.stubHandler = { request in
            recorder.record(request)
            return .init(statusCode: 200, headers: [:], body: body, error: nil, releasedBy: gate)
        }

        let first = Task { await viewModel.restore(viewModel.rows[0]) }
        await waitUntil { viewModel.restoringID == newerID }
        await viewModel.restore(viewModel.rows[0])
        gate.open()
        await first.value

        XCTAssertEqual(recorder.count(ofMethod: "POST"), 1)
    }

    /// The restore landed; only reading the page back failed. Calling that a failed restore would
    /// leave a row whose next Restore the server refuses.
    func testARestoreWhosePageCannotBeReadBackStillTakesTheRowOff() async {
        stubTrash([document(id: newerID, title: "A page", deletedAt: now)])
        let viewModel = makeViewModel()
        await viewModel.load()
        MockURLProtocol.stubHandler = { request in
            .init(
                statusCode: request.httpMethod == "POST" ? 200 : 500, headers: [:],
                body: Data(#"{"detail":"ok"}"#.utf8), error: nil)
        }

        await viewModel.restore(viewModel.rows[0])

        XCTAssertTrue(viewModel.rows.isEmpty)
        XCTAssertNil(viewModel.restoredDocument)
        XCTAssertNil(viewModel.errorKey)
    }

    /// Pulling to refresh while a restore is on the wire must not lose the restore: the row goes,
    /// and the older list does not bring it back.
    func testARefreshDuringARestoreDoesNotLoseIt() async {
        let deleted = document(id: newerID, title: "A page", deletedAt: now)
        stubTrash([deleted])
        let viewModel = makeViewModel()
        await viewModel.load()
        let restored = detail(canUpdate: true)
        let staleList = trashPage(rows: [deleted])
        let restoreGate = MockURLProtocol.ResponseGate()
        let listGate = MockURLProtocol.ResponseGate()
        MockURLProtocol.stubHandler = { request in
            let isList = request.url?.absoluteString.contains("trashbin") == true
            return .init(
                statusCode: 200, headers: [:], body: isList ? staleList : restored, error: nil,
                releasedBy: isList ? listGate : restoreGate)
        }

        let restore = Task { await viewModel.restore(viewModel.rows[0]) }
        await waitUntil { viewModel.restoringID == newerID }
        let refresh = Task { await viewModel.load() }
        await waitUntil { viewModel.isLoading }
        restoreGate.open()
        await restore.value
        listGate.open()
        await refresh.value

        XCTAssertTrue(viewModel.rows.isEmpty)
        XCTAssertEqual(viewModel.restoredDocument?.id, newerID)
        XCTAssertFalse(viewModel.isLoading)
    }

    /// A re-login may be another account: a restore asked for before it is not drawn after it.
    func testAResponseThatLandsAfterASignInChangeIsDropped() async {
        stubTrash([document(id: newerID, title: "A page", deletedAt: now)])
        let clock = SignInGenerationClock()
        let defaults = UserDefaults(suiteName: "RecentlyDeletedViewModelTests.\(UUID().uuidString)")!
        let coordinator = DocumentSaveCoordinator(
            client: makeClient(), draftStore: PendingDraftStore(userDefaults: defaults, serverOrigin: ""),
            createStore: PendingDocumentCreateStore(userDefaults: defaults),
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            listCache: DocumentCacheStore(userDefaults: defaults),
            childrenCache: DocumentChildrenCacheStore(userDefaults: defaults),
            backgroundTasks: .noop, sleep: neverSleep)
        coordinator.signInIsCurrent = { clock.isCurrent() }
        let viewModel = RecentlyDeletedViewModel(
            client: makeClient(), availability: makeAvailability(), saveCoordinator: coordinator)
        await viewModel.load()
        let gate = MockURLProtocol.ResponseGate()
        let restored = detail(canUpdate: true)
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 200, headers: [:], body: restored, error: nil, releasedBy: gate)
        }

        let restore = Task { await viewModel.restore(viewModel.rows[0]) }
        await waitUntil { viewModel.restoringID == newerID }
        clock.advance()
        viewModel.signInChanged()
        gate.open()
        await restore.value

        XCTAssertNil(viewModel.restoredDocument, "the restored page was shown to the new session")
        XCTAssertTrue(viewModel.rows.isEmpty)
        XCTAssertFalse(viewModel.hasLoaded)
    }

    /// The view model outlives the screen, so a list asked for by the previous account must not
    /// land in the next one's.
    func testAListThatLandsAfterASignInChangeIsDropped() async {
        let gate = MockURLProtocol.ResponseGate()
        let list = trashPage(rows: [document(id: newerID, title: "A page", deletedAt: now)])
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 200, headers: [:], body: list, error: nil, releasedBy: gate)
        }
        let viewModel = makeViewModel()

        let load = Task { await viewModel.load() }
        await waitUntil { viewModel.isLoading }
        viewModel.signInChanged()
        gate.open()
        await load.value

        XCTAssertTrue(viewModel.rows.isEmpty, "the previous account's deleted pages were shown")
        XCTAssertFalse(viewModel.hasLoaded)
    }

    /// Losing the connection mid-load reloads nothing, so nothing else would end the skeleton.
    func testGoingOfflineDuringALoadEndsTheLoadingState() async {
        let gate = MockURLProtocol.ResponseGate()
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 200, headers: [:], body: Data(), error: nil, releasedBy: gate)
        }
        let defaults = UserDefaults(suiteName: "RecentlyDeletedViewModelTests.\(UUID().uuidString)")!
        let availability = OnlineAvailability(userDefaults: defaults)
        let viewModel = RecentlyDeletedViewModel(client: makeClient(), availability: availability)

        let first = Task { await viewModel.load() }
        await waitUntil { viewModel.isLoading }
        defaults.set(true, forKey: OnlineAvailability.workOfflineKey)
        availability.preferencesChanged()
        await viewModel.load()
        gate.open()
        await first.value

        XCTAssertFalse(viewModel.isLoading)
    }

    /// A page whose deletion is still queued here, with edits kept for its undo.
    private func queuedDeletionSetup() async -> (RecentlyDeletedViewModel, DocumentSaveCoordinator, PendingDraftStore) {
        let owner = UUID()
        let defaults = UserDefaults(suiteName: "RecentlyDeletedViewModelTests.\(UUID().uuidString)")!
        let signedIn = SignedInUserStore(userDefaults: defaults)
        signedIn.remember(owner)
        let drafts = PendingDraftStore(userDefaults: defaults, serverOrigin: "https://docs.example.org")
        let coordinator = DocumentSaveCoordinator(
            client: makeClient(), draftStore: drafts,
            createStore: PendingDocumentCreateStore(userDefaults: defaults),
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            listCache: DocumentCacheStore(userDefaults: defaults),
            childrenCache: DocumentChildrenCacheStore(userDefaults: defaults),
            serverOrigin: "https://docs.example.org", backgroundTasks: .noop, sleep: neverSleep)
        stubTrash([document(id: newerID, title: "A page", deletedAt: now)])
        let viewModel = RecentlyDeletedViewModel(
            client: makeClient(), availability: makeAvailability(), saveCoordinator: coordinator)
        await viewModel.load()
        drafts.save(
            PendingDraft(
                documentID: newerID, title: "A page", markdown: "Unsent body", updatedAt: .now,
                ownerUserID: owner, serverOrigin: "https://docs.example.org"))
        coordinator.recordPendingDelete(documentID: newerID, ownerUserID: owner)
        XCTAssertTrue(coordinator.isPendingDelete(documentID: newerID), "precondition")
        return (viewModel, coordinator, drafts)
    }

    /// Deletes land, restores work, and no save does, so a draft that is gone was thrown away.
    private func stubRestore(
        of signedInID: UUID, recorder: RequestRecorder, deleteGate: MockURLProtocol.ResponseGate? = nil,
        restoreGate: MockURLProtocol.ResponseGate? = nil,
        restoreStatus: Int = 200
    ) {
        let restored = detail(canUpdate: true)
        let me = Data(
            #"{"id":"\#(signedInID.uuidString.lowercased())","email":"a@example.org","full_name":"A","short_name":"A","language":"en-us"}"#
                .utf8)
        MockURLProtocol.stubHandler = { request in
            recorder.record(request)
            let url = request.url?.absoluteString ?? ""
            switch request.httpMethod {
            case "DELETE":
                return .init(statusCode: 204, headers: [:], body: Data(), error: nil, releasedBy: deleteGate)
            case "GET":
                return .init(statusCode: 200, headers: [:], body: url.contains("users/me") ? me : restored, error: nil)
            default:
                let isRestore = url.contains("/restore/")
                return .init(
                    statusCode: isRestore ? restoreStatus : 500, headers: [:], body: restored, error: nil,
                    releasedBy: isRestore ? restoreGate : nil)
            }
        }
    }

    /// The server already holds the page in its trash, so sending the queued DELETE again would
    /// only clear the edits kept here for its undo.
    func testRestoringAPageWithAQueuedDeletionKeepsItsUnsentEdits() async throws {
        let (viewModel, coordinator, drafts) = await queuedDeletionSetup()
        let owner = try XCTUnwrap(drafts.allDrafts().first?.ownerUserID)
        let recorder = RequestRecorder()
        stubRestore(of: owner, recorder: recorder)

        await viewModel.restore(viewModel.rows[0])

        XCTAssertEqual(viewModel.restoredDocument?.id, newerID)
        XCTAssertFalse(coordinator.isPendingDelete(documentID: newerID))
        await coordinator.syncPendingDraftsAndAwaitCompletion()
        XCTAssertEqual(recorder.count(ofMethod: "DELETE"), 0)
        XCTAssertEqual(drafts.draft(for: newerID)?.markdown, "Unsent body")
        XCTAssertFalse(coordinator.hasOpenEditorForTesting(documentID: newerID), "the hold is released")
    }

    /// A DELETE already on the wire is answered before the restore is sent, or it could take the
    /// restored page away again. Its answer clears nothing either.
    func testADeletionOnTheWireIsAnsweredBeforeTheRestore() async throws {
        let (viewModel, coordinator, drafts) = await queuedDeletionSetup()
        let owner = try XCTUnwrap(drafts.allDrafts().first?.ownerUserID)
        let recorder = RequestRecorder()
        let gate = MockURLProtocol.ResponseGate()
        stubRestore(of: owner, recorder: recorder, deleteGate: gate)
        let sync = Task { await coordinator.syncPendingDrafts() }
        await waitUntil { recorder.count(ofMethod: "DELETE") == 1 }

        let restore = Task { await viewModel.restore(viewModel.rows[0]) }
        await waitUntil { coordinator.hasOpenEditorForTesting(documentID: self.newerID) }
        XCTAssertFalse(recorder.urls.contains { $0.contains("/restore/") })
        gate.open()
        await restore.value
        await sync.value

        XCTAssertEqual(recorder.count(ofMethod: "DELETE"), 1)
        XCTAssertEqual(viewModel.restoredDocument?.id, newerID)
        XCTAssertFalse(coordinator.isPendingDelete(documentID: newerID))
        XCTAssertEqual(drafts.draft(for: newerID)?.markdown, "Unsent body")
    }

    /// The server restored the page although the answer came after a re-login. The deletion queued
    /// here must not stay, or the same account's next sync would delete the page again.
    func testASignInChangeDuringARestoreStillDropsTheQueuedDeletion() async throws {
        let (viewModel, coordinator, drafts) = await queuedDeletionSetup()
        let owner = try XCTUnwrap(drafts.allDrafts().first?.ownerUserID)
        let clock = SignInGenerationClock()
        coordinator.signInIsCurrent = { clock.isCurrent() }
        let recorder = RequestRecorder()
        let gate = MockURLProtocol.ResponseGate()
        stubRestore(of: owner, recorder: recorder, restoreGate: gate)

        let restore = Task { await viewModel.restore(viewModel.rows[0]) }
        await waitUntil { recorder.urls.contains { $0.contains("/restore/") } }
        clock.advance()
        gate.open()
        await restore.value

        XCTAssertNil(viewModel.restoredDocument)
        XCTAssertFalse(coordinator.isPendingDelete(documentID: newerID))
        await coordinator.syncPendingDraftsAndAwaitCompletion()
        XCTAssertEqual(recorder.count(ofMethod: "DELETE"), 0)
        XCTAssertEqual(drafts.draft(for: newerID)?.markdown, "Unsent body")
    }

    /// A restore whose answer was lost may have landed all the same, and the page was in the trash
    /// before it: the deletion queued here is never sent again, and the unsent edits stay.
    func testAFailedRestoreDropsTheQueuedDeletionAndKeepsTheUnsentEdits() async throws {
        let (viewModel, coordinator, drafts) = await queuedDeletionSetup()
        let owner = try XCTUnwrap(drafts.allDrafts().first?.ownerUserID)
        let recorder = RequestRecorder()
        stubRestore(of: owner, recorder: recorder, restoreStatus: 502)

        await viewModel.restore(viewModel.rows[0])

        XCTAssertEqual(viewModel.errorKey, .recently_deleted_error_restore)
        XCTAssertEqual(viewModel.rows.count, 1)
        await coordinator.syncPendingDraftsAndAwaitCompletion()
        XCTAssertEqual(recorder.count(ofMethod: "DELETE"), 0)
        XCTAssertFalse(coordinator.isPendingDelete(documentID: newerID))
        XCTAssertEqual(drafts.draft(for: newerID)?.markdown, "Unsent body")
    }

    /// The same when the sign-in changes while an earlier DELETE is still being answered: the restore
    /// is not sent for the new session, and the old one's edits stay.
    func testASignInChangeBeforeTheRestoreIsSentKeepsTheUnsentEdits() async throws {
        let (viewModel, coordinator, drafts) = await queuedDeletionSetup()
        let owner = try XCTUnwrap(drafts.allDrafts().first?.ownerUserID)
        let clock = SignInGenerationClock()
        coordinator.signInIsCurrent = { clock.isCurrent() }
        let recorder = RequestRecorder()
        let gate = MockURLProtocol.ResponseGate()
        stubRestore(of: owner, recorder: recorder, deleteGate: gate)
        let sync = Task { await coordinator.syncPendingDrafts() }
        await waitUntil { recorder.count(ofMethod: "DELETE") == 1 }

        let restore = Task { await viewModel.restore(viewModel.rows[0]) }
        await waitUntil { coordinator.hasOpenEditorForTesting(documentID: self.newerID) }
        clock.advance()
        gate.open()
        await restore.value
        await sync.value
        await coordinator.syncPendingDraftsAndAwaitCompletion()

        XCTAssertFalse(recorder.urls.contains { $0.contains("/restore/") })
        XCTAssertEqual(recorder.count(ofMethod: "DELETE"), 1)
        XCTAssertEqual(drafts.draft(for: newerID)?.markdown, "Unsent body")
    }
}
