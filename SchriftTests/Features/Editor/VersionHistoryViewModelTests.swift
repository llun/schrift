import SwiftUI
import XCTest
import os

@testable import Schrift
@testable import SchriftCore

@MainActor
final class VersionHistoryViewModelTests: XCTestCase {
    private let documentID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    private let me = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
    private let ana = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!
    private let old = PageVersion(from: 1000, to: 1200, authors: [])
    private var directories: [URL] = []

    override func tearDown() async throws {
        for directory in directories { try? FileManager.default.removeItem(at: directory) }
        directories.removeAll()
        MockURLProtocol.reset()
        try await super.tearDown()
    }

    private struct Environment {
        let viewModel: VersionHistoryViewModel
        let coordinator: DocumentSaveCoordinator
        let drafts: PendingDraftStore
        let requests: RequestRecorder
        let defaults: UserDefaults
    }

    /// A Docs 6 server: `answers` by the last word of the route before `/v1/`, or by path suffix.
    private func makeEnvironment(_ answers: [String: (Int, String)] = [:], gate: MockURLProtocol.ResponseGate? = nil)
        -> Environment
    {
        let requests = RequestRecorder()
        MockURLProtocol.stubHandler = { request in
            requests.record(request)
            let path = request.url!.path + "/"
            let json = ["Content-Type": "application/json"]
            for (key, answer) in answers where path.contains("/\(key)/") {
                return .init(
                    statusCode: answer.0, headers: json, body: Data(answer.1.utf8), error: nil, releasedBy: gate)
            }
            let isConfig = path.hasSuffix("/config/")
            return .init(
                statusCode: isConfig ? 200 : 500, headers: json,
                body: Data(#"{"RELEASE_VERSION":"6.2.0"}"#.utf8), error: nil)
        }
        let client = DocsAPIClient(
            baseURL: URL(string: "https://docs.example.org/api/v1.0/")!, session: MockURLProtocol.makeSession(),
            cookieProvider: { [] })
        let defaults = InMemoryUserDefaults()
        let drafts = PendingDraftStore(userDefaults: defaults, serverOrigin: "https://docs.example.org")
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VersionHistoryViewModelTests.\(UUID().uuidString)", isDirectory: true)
        directories.append(directory)
        let coordinator = DocumentSaveCoordinator(
            client: client, draftStore: drafts,
            replicaStore: ReplicaStore(
                directory: directory, ownershipStore: ReplicaOwnershipStore(userDefaults: defaults)),
            createStore: PendingDocumentCreateStore(userDefaults: defaults),
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            listCache: DocumentCacheStore(userDefaults: defaults),
            childrenCache: DocumentChildrenCacheStore(userDefaults: defaults),
            serverOrigin: "https://docs.example.org", backgroundTasks: .noop, sleep: neverSleep)
        let signedIn = SignedInUserStore(userDefaults: defaults)
        signedIn.remember(me)
        return Environment(
            viewModel: VersionHistoryViewModel(
                client: client, documentID: documentID, saveCoordinator: coordinator, signedInUser: signedIn,
                availability: OnlineAvailability(userDefaults: defaults)),
            coordinator: coordinator, drafts: drafts, requests: requests, defaults: defaults)
    }

    private func authors(_ version: PageVersion, _ viewModel: VersionHistoryViewModel) -> String? {
        viewModel.authors(of: version, you: "You", someoneElse: "Someone else", locale: Locale(identifier: "en_US"))
    }

    func testLoadListsTheVersionsAndNamesWhoTheServerNames() async throws {
        let activity = """
            {"activity":[{"from":100,"to":200,"by":"\(me)"},{"from":150,"to":300,"by":"\(ana)"},
            {"from":900000,"to":900100,"by":"anonymous"}]}
            """
        let accesses = """
            [{"id":"\(UUID())","user":{"id":"\(ana)","full_name":"Ana Lima"},"team":"","role":"editor"}]
            """
        let viewModel = makeEnvironment(["activity": (200, activity), "accesses": (200, accesses)]).viewModel

        await viewModel.load()

        XCTAssertNil(viewModel.errorKey)
        XCTAssertFalse(viewModel.isLoading)
        XCTAssertEqual(viewModel.versions.map(\.to), [900_100, 300])
        XCTAssertEqual(viewModel.versions.map { authors($0, viewModel) }, ["Someone else", "You and Ana Lima"])
    }

    func testNamesAreLeftOutWhenTheServerGivesNone() async {
        let viewModel = makeEnvironment(["activity": (200, #"{"activity":[{"from":1,"to":2,"by":null}]}"#)]).viewModel
        await viewModel.load()
        XCTAssertEqual(viewModel.versions.count, 1)
        XCTAssertNil(authors(viewModel.versions[0], viewModel))
    }

    func testAnImportedVersionIsNobodys() async {
        let environment = makeEnvironment(["activity": (200, #"{"activity":[{"from":1,"to":2,"by":"system"}]}"#)])
        await environment.viewModel.load()
        XCTAssertEqual(environment.viewModel.versions.count, 1)
        XCTAssertNil(authors(environment.viewModel.versions[0], environment.viewModel))
        XCTAssertFalse(environment.requests.urls.contains { $0.contains("accesses") }, "there is no name to ask for")
    }

    /// An old page that arrived late would cover the screen, with Restore on it, at the next look.
    func testClosingTheHistoryForgetsTheVersionOpenOrOnItsWay() async throws {
        let state = try XCTUnwrap(BlockNoteTableCaptures.fixtures.first?.update)
        let gate = MockURLProtocol.ResponseGate()
        let environment = makeEnvironment(["changeset": (200, #"{"ydoc":"\#(state)"}"#)], gate: gate)
        let viewModel = environment.viewModel
        let opening = Task { await viewModel.open(old) }
        await waitUntil { MockURLProtocol.deferredDeliveryCount == 1 }
        viewModel.close()
        gate.open()
        await opening.value
        XCTAssertNil(viewModel.opened)
        XCTAssertNil(viewModel.openingID)

        await viewModel.open(old)
        XCTAssertNotNil(viewModel.opened)
        viewModel.close()
        XCTAssertNil(viewModel.opened)
    }

    func testAFailedLoadSaysSo() async {
        let viewModel = makeEnvironment().viewModel
        await viewModel.load()
        XCTAssertTrue(viewModel.versions.isEmpty)
        XCTAssertEqual(viewModel.errorKey, .versions_error)
        XCTAssertFalse(viewModel.isLoading)
    }

    func testOpeningAVersionShowsItsText() async throws {
        let state = try XCTUnwrap(BlockNoteTableCaptures.fixtures.first?.update)
        let viewModel = makeEnvironment(["changeset": (200, #"{"ydoc":"\#(state)"}"#)]).viewModel
        await viewModel.open(old)
        XCTAssertNil(viewModel.errorKey)
        XCTAssertEqual(viewModel.opened?.version, old)
        XCTAssertNil(viewModel.opened?.session.input, "an old version is only read")
        XCTAssertFalse(try XCTUnwrap(viewModel.opened).session.surface.blocks.isEmpty)
    }

    func testAVersionThatCannotBeReadIsNotOpened() async {
        let viewModel = makeEnvironment(["changeset": (200, #"{"ydoc":null}"#)]).viewModel
        await viewModel.open(old)
        XCTAssertNil(viewModel.opened)
        XCTAssertNil(viewModel.openingID)
        XCTAssertEqual(viewModel.errorKey, .versions_error_open)
    }

    func testRestoreHandsOverOpenEditsFirst() async {
        let environment = makeEnvironment(["rollback": (200, "{}")])
        var flushedAfter: Int?
        let owner = NSObject()
        environment.coordinator.registerOpenEditor(documentID, owner: owner) {
            flushedAfter = environment.requests.urls.count
        }

        let restored = await environment.viewModel.restore(old)

        XCTAssertNotNil(restored)
        XCTAssertNil(environment.viewModel.restoreErrorKey)
        XCTAssertEqual(flushedAfter, 0)
        XCTAssertEqual(environment.requests.count(ofMethod: "POST"), 1)
    }

    /// Text sent after the server went back would land on top of the restored page.
    func testRestoreIsRefusedWhileEditsAreNotOnTheServer() async {
        let environment = makeEnvironment(["rollback": (200, "{}")])
        environment.drafts.save(
            PendingDraft(
                documentID: documentID, title: "Plan", markdown: "typed", updatedAt: .now, ownerUserID: me,
                serverOrigin: "https://docs.example.org"))

        let restored = await environment.viewModel.restore(old)

        XCTAssertNil(restored)
        XCTAssertEqual(environment.viewModel.restoreErrorKey, .versions_error_restore_unsaved)
        XCTAssertEqual(environment.requests.count(ofMethod: "POST"), 0)
    }

    func testRestoreSendsNothingOfflineOrOnceTheSignInChanged() async {
        let environment = makeEnvironment(["rollback": (200, "{}")])
        environment.coordinator.signInIsCurrent = { { false } }
        let restored = await environment.viewModel.restore(old)
        XCTAssertNil(restored)
        XCTAssertEqual(environment.requests.count(ofMethod: "POST"), 0)

        environment.coordinator.signInIsCurrent = nil
        environment.defaults.set(true, forKey: OnlineAvailability.workOfflineKey)
        let restoredOffline = await environment.viewModel.restore(old)
        XCTAssertNil(restoredOffline)
        XCTAssertEqual(environment.viewModel.restoreErrorKey, .versions_offline_explanation)
        XCTAssertEqual(environment.requests.count(ofMethod: "POST"), 0)
    }

    func testARestoreCanBeUndoneOnceTheServerAnswers() async throws {
        let environment = makeEnvironment(["rollback": (200, "{}")])
        let restored = await environment.viewModel.restore(old)
        let undo = try XCTUnwrap(restored)

        let undone = await undo()

        XCTAssertTrue(undone)
        let sent = try environment.requests.bodies(ofMethod: "POST").map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any])
        }
        XCTAssertEqual(sent.count, 2)
        let mark = try XCTUnwrap(sent.first?["customAttributions"] as? NSArray)
        XCTAssertEqual(sent.last?["withCustomAttributions"] as? NSArray, mark, "the undo names its own restore")
        XCTAssertNil(sent.last?["customAttributions"])
    }

    func testAnUndoTheServerRefusesSaysSo() async throws {
        let environment = makeEnvironment(["rollback": (200, "{}")])
        let restored = await environment.viewModel.restore(old)
        let undo = try XCTUnwrap(restored)

        MockURLProtocol.stubHandler = { _ in .init(statusCode: 403, headers: [:], body: Data(), error: nil) }
        let undone = await undo()

        XCTAssertFalse(undone)
    }

    func testAnUndoThatCannotBeMadeSaysSoAndCanBeTriedAgain() async throws {
        let environment = makeEnvironment(["rollback": (200, "{}")])
        let isSignedIn = OSAllocatedUnfairLock(initialState: true)
        environment.coordinator.signInIsCurrent = { { isSignedIn.withLock { $0 } } }
        let restored = await environment.viewModel.restore(old)
        let undo = try XCTUnwrap(restored)

        environment.defaults.set(true, forKey: OnlineAvailability.workOfflineKey)
        let undoneOffline = await undo()
        XCTAssertFalse(undoneOffline)
        XCTAssertEqual(environment.requests.count(ofMethod: "POST"), 1)
        environment.defaults.set(false, forKey: OnlineAvailability.workOfflineKey)
        let undone = await undo()
        XCTAssertTrue(undone)
        XCTAssertEqual(environment.requests.count(ofMethod: "POST"), 2)

        // Never under another sign-in.
        isSignedIn.withLock { $0 = false }
        let undoneSignedOut = await undo()
        XCTAssertFalse(undoneSignedOut)
        XCTAssertEqual(environment.requests.count(ofMethod: "POST"), 2)
    }

    func testAnAccountTheServerMadeAReaderIsOne() async throws {
        let environment = makeEnvironment(["rollback": (200, "{}")])
        XCTAssertFalse(environment.viewModel.isReader)
        environment.coordinator.serverConfigStore.remember(
            ServerConfig(releaseVersion: "6.2.0"), forServerOrigin: "https://docs.example.org")
        let org = try XCTUnwrap(
            environment.coordinator.serverConfigStore.config(forServerOrigin: "https://docs.example.org")
        ).collaborationOrg
        environment.coordinator.noteNativeReader(
            ReplicaScope(
                serverOrigin: "https://docs.example.org", ownerUserID: me, org: org, documentID: documentID))
        XCTAssertTrue(environment.viewModel.isReader)
    }

    func testARefusedRestoreSaysSoAndCanBeTriedAgain() async {
        let environment = makeEnvironment(["rollback": (403, #"{"detail":"no"}"#)])
        let restored = await environment.viewModel.restore(old)
        XCTAssertNil(restored)
        XCTAssertFalse(environment.viewModel.isRestoring)
        XCTAssertEqual(environment.viewModel.restoreErrorKey, .versions_error_restore)
    }

    /// The old page, the list and the Options sheet under them all close in one step.
    func testARestoreClosesEverythingOverThePage() async throws {
        let state = try XCTUnwrap(BlockNoteTableCaptures.fixtures.first?.update)
        let environment = makeEnvironment([
            "activity": (200, #"{"activity":[]}"#), "changeset": (200, #"{"ydoc":"\#(state)"}"#),
        ])
        let client = DocsAPIClient(
            baseURL: URL(string: "https://docs.example.org/api/v1.0/")!, session: MockURLProtocol.makeSession(),
            cookieProvider: { [] })
        let availability = OnlineAvailability(userDefaults: environment.defaults)
        let presentations = OptionsPresentations(
            client: client, documentID: documentID, serverOrigin: "https://docs.example.org",
            saveCoordinator: environment.coordinator,
            signedInUser: SignedInUserStore(userDefaults: environment.defaults), availability: availability)
        let page = OptionsPage()
        let window = try makeTestWindow()
        let root = UIHostingController(
            rootView: OptionsPageHost(
                page: page, presentations: presentations,
                options: OptionsViewModel(client: client, documentID: documentID, isFavorite: false),
                availability: availability
            )
            .environment(LocalizationStore(userDefaults: environment.defaults)))
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        /// How many screens stand over the page, or nil while one is moving.
        func depth() -> Int? {
            var count = 0
            var top: UIViewController = root
            while let next = top.presentedViewController {
                if next.isBeingPresented || next.isBeingDismissed { return nil }
                count += 1
                top = next
            }
            return count
        }
        page.showsOptions = true
        await waitUntil { depth() == 1 }
        presentations.isPresentingVersionHistory = true
        await waitUntil { depth() == 2 }
        await presentations.versionHistoryViewModel.open(old)
        await waitUntil { depth() == 3 }

        presentations.isPresentingVersionHistory = false
        page.showsOptions = false

        await waitUntil { depth() == 0 }
        XCTAssertNil(presentations.versionHistoryViewModel.opened)
    }

    func testDaysAreNamedAndGroupedNewestFirst() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let locale = Locale(identifier: "en_US")
        func version(_ iso: String) throws -> PageVersion {
            let to = Int(try Date(iso, strategy: .iso8601).timeIntervalSince1970 * 1000)
            return PageVersion(from: to, to: to, authors: [])
        }
        let now = try Date("2026-12-28T15:00:00Z", strategy: .iso8601)
        let versions = try [
            "2026-12-28T13:19:00Z", "2026-12-28T07:21:00Z", "2026-12-27T17:21:00Z", "2026-12-02T13:21:00Z",
            "2025-12-02T13:21:00Z",
        ].map(version)

        let days = versionDays(versions, calendar: calendar)

        XCTAssertEqual(days.map(\.versions.count), [2, 1, 1, 1])
        XCTAssertEqual(
            days.map { versionDayTitle($0.day, locale: locale, calendar: calendar, now: now) },
            ["Today", "Yesterday", "December 2", "December 2, 2025"])
        XCTAssertTrue(versionTime(versions[0], locale: locale, calendar: calendar).hasPrefix("1:19"))
    }
}

@MainActor
@Observable
private final class OptionsPage {
    var showsOptions = false
}

/// A page with the Options sheet over it, which presents the history as the real one does.
private struct OptionsPageHost: View {
    @Bindable var page: OptionsPage
    let presentations: OptionsPresentations
    let options: OptionsViewModel
    let availability: OnlineAvailability

    var body: some View {
        Color.clear.sheet(isPresented: $page.showsOptions) {
            Color.clear.modifier(
                OptionsPresentationsModifier(
                    presentations: presentations, viewModel: options, availability: availability, onDeleted: { _ in }))
        }
    }
}
