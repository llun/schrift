import XCTest

@testable import Schrift
@testable import SchriftCore

/// The create replay's migration when the *server* id is live too: deferral while an editor,
/// queued save or in-flight save holds it, draft adoption and the conflict/baseline rules.
@MainActor
final class DocumentSaveCoordinatorReplayMigrationTests: DocumentSaveCoordinatorReplayTestCase {
    /// Once a record is checkpointed the local row is withheld and the *server* document comes
    /// back in an ordinary list fetch — so the user can be editing it under `serverID` while
    /// the migration still guards only `localID`. Migrating then would overwrite that screen's
    /// draft and replace its queued keystrokes.
    func testAMigrationDefersWhileAnEditorHoldsTheServerID() async {
        let log = RequestRecorder()
        stubReplayPipeline(log: log)
        let env = makeEnvironment()
        let local = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: user)
        var record = env.creates.create(for: local.id)!
        record.syncedServerID = serverID
        env.creates.save(record)

        // No competing save: the retain is the *only* thing that can defer this, so the
        // assertion cannot be satisfied by one of the sibling guards instead.
        let relaunched = makeEnvironment(sharing: env.defaults)
        relaunched.coordinator.retainOpenEditor(documentID: serverID)
        await relaunched.coordinator.syncPendingDrafts()

        XCTAssertNotNil(relaunched.creates.create(for: local.id), "the migration deferred")
        XCTAssertNil(relaunched.drafts.draft(for: serverID), "and wrote nothing under the server id")
    }

    /// The same hazard without a registered editor: a save for the server id sitting in the
    /// *queued* slot with nothing in flight — the shape the conflict hold produces. Migrating
    /// would replace that slot, and releasing the hold would then PATCH the offline body over
    /// the text the user typed.
    func testAMigrationDefersWhileASaveForTheServerIDIsQueued() async {
        let log = RequestRecorder()
        stubReplayPipeline(log: log)
        let env = makeEnvironment()
        let local = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: user)
        var record = env.creates.create(for: local.id)!
        record.syncedServerID = serverID
        env.creates.save(record)

        // The local draft has to go, or the both-drafts discriminator defers first and this
        // test passes without ever reaching the guard it names.
        env.drafts.remove(documentID: local.id)

        let relaunched = makeEnvironment(sharing: env.defaults)
        // The enqueue-hold parks the save in `queued` and starts nothing, so `inFlight` is
        // provably nil and only the `queued` half of the guard can be what defers.
        relaunched.coordinator.recordConflict(documentID: serverID, serverUpdatedAt: Date())
        relaunched.coordinator.enqueue(documentID: serverID, title: "Notes", markdown: "# Typed on the real doc")
        XCTAssertEqual(savesInFlight(log), 0, "held, not sent — so `inFlight` is nil")

        await relaunched.coordinator.syncPendingDrafts()

        XCTAssertNotNil(relaunched.creates.create(for: local.id), "the migration deferred")
        // The discriminator is the record above, not the stamp below. An earlier version of
        // this comment claimed the stamp was: it is not, because with the guard deleted
        // `migrateCreatedDocument`'s terminal `enqueue` re-writes
        // `conflictServerUpdatedAt: conflicts[documentID]?.serverUpdatedAt`, restoring exactly
        // what the rewrite dropped. The stamp is asserted anyway — it is the state the hold
        // depends on surviving — but it is not what fails under mutation.
        XCTAssertNotNil(
            relaunched.drafts.draft(for: serverID)?.conflictServerUpdatedAt,
            "the held work keeps its conflict stamp")
        XCTAssertEqual(
            relaunched.drafts.draft(for: serverID)?.markdown, "# Typed on the real doc",
            "and its body")
    }

    /// The other half of the same guard: a save actually on the wire for the server id.
    /// Migrating would replace the queued slot behind it, and `finish` would then PATCH the
    /// offline body over the text the user just typed.
    func testAMigrationDefersWhileASaveForTheServerIDIsInFlight() async {
        let log = RequestRecorder()
        stubReplayPipeline(log: log)
        let env = makeEnvironment()
        let local = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: user)
        var record = env.creates.create(for: local.id)!
        record.syncedServerID = serverID
        env.creates.save(record)
        env.drafts.remove(documentID: local.id)

        let relaunched = makeEnvironment(sharing: env.defaults)
        // The resume GETs must SUCCEED, or the pass never reaches the migration and the test
        // passes for the wrong reason. Only the PATCH is held open, so the save is provably
        // still in flight when the migration runs its guards.
        let formatted = Data(
            """
            {"id": "\(serverID.uuidString.lowercased())", "title": "Notes", "content": "",
             "created_at": "2026-03-01T12:00:00Z", "updated_at": "2026-03-01T12:00:00Z"}
            """.utf8)
        let getGate = MockURLProtocol.ResponseGate()
        let patchGate = MockURLProtocol.ResponseGate()
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            let url = request.url?.absoluteString ?? ""
            if url.hasSuffix("users/me/") {
                return .init(
                    statusCode: 200, headers: [:],
                    body: Data("{\"id\": \"11111111-1111-4111-8111-111111111111\"}".utf8), error: nil)
            }
            if request.httpMethod == "PATCH" {
                return .init(statusCode: 200, headers: [:], body: Data(), error: nil, releasedBy: patchGate)
            }
            if url.contains("formatted-content") {
                return .init(statusCode: 200, headers: [:], body: formatted, error: nil, releasedBy: getGate)
            }
            return .init(statusCode: 200, headers: [:], body: formatted, error: nil)
        }
        // The save must START AFTER the resume takes its marker, or the pass exits at
        // `replayCreate`'s own `mayPredateSave` guard and never reaches `finishMigration` —
        // which is what an earlier version of this test did, passing for a guard it does not
        // name. So it is launched from inside the resume's own fetch window: once the gated
        // `formatted-content` GET is held, the marker is already taken; enqueue the save, wait
        // until its PATCH is also held, then release the GET while the PATCH remains on the wire.
        // `hadPendingSave` is then false and `settledSaves` has not moved, so only
        // `finishMigration`'s `inFlight[serverID] == nil` can defer this.
        let starter = Task { @MainActor in
            await waitUntil {
                MockURLProtocol.deferredDeliveryCount >= 1
                    && log.count(ofMethod: "GET", urlContaining: "formatted-content") == 1
            }
            relaunched.coordinator.enqueue(
                documentID: serverID, title: "Notes", markdown: "# On the wire")
            await waitUntil { MockURLProtocol.deferredDeliveryCount >= 2 }
            getGate.open()
        }

        await relaunched.coordinator.syncPendingDrafts()
        _ = await starter.value

        XCTAssertNotNil(relaunched.creates.create(for: local.id), "the migration deferred")
        XCTAssertEqual(
            log.count(ofMethod: "GET", urlContaining: "formatted-content"), 1,
            "the resume issued its fetch, so the pass reached the migration")
        XCTAssertEqual(savesInFlight(log), 1, "the save was still on the wire when it deferred")
        patchGate.open()
        await waitUntil { relaunched.coordinator.state(for: self.serverID) != .saving }
    }

    /// A death *between* the migration's two draft writes leaves **both** drafts present. The
    /// discriminator reads that as the user's, so the migration defers rather than migrating —
    /// safe, and it recovers, because `runSyncPass` pushes the server-id draft and a later
    /// trigger then migrates.
    func testADeathBetweenTheTwoDraftWritesDefersRatherThanGuessing() async {
        let log = RequestRecorder()
        stubReplayPipeline(log: log)
        let env = makeEnvironment()
        let local = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: user)
        env.coordinator.enqueue(documentID: local.id, title: "Notes", markdown: "# Offline body")
        var record = env.creates.create(for: local.id)!
        record.syncedServerID = serverID
        env.creates.save(record)
        // Both drafts on disk — the server-id one written, the local one not yet removed.
        env.drafts.save(
            PendingDraft(
                documentID: serverID, title: "Notes", markdown: "# Offline body",
                updatedAt: Date(), baseline: nil))

        let relaunched = makeEnvironment(sharing: env.defaults)
        await relaunched.coordinator.syncPendingDrafts()

        XCTAssertNotNil(relaunched.creates.create(for: local.id), "deferred rather than migrated")
        await waitUntil {
            relaunched.coordinator.lastConfirmedPush(documentID: self.serverID) == "# Offline body"
        }
    }

    /// A draft under the server id belongs to the user unless the local draft is already gone
    /// (which is what defines the partial-migration window). With both present, overwriting
    /// the server-id one would destroy work.
    func testAMigrationNeverOverwritesAUserDraftUnderTheServerID() async {
        let log = RequestRecorder()
        stubReplayPipeline(log: log)
        let env = makeEnvironment()
        let local = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: user)
        var record = env.creates.create(for: local.id)!
        record.syncedServerID = serverID
        env.creates.save(record)
        env.drafts.save(
            PendingDraft(
                documentID: serverID, title: "Real doc", markdown: "# Authored against the server",
                updatedAt: Date(), baseline: nil))

        let relaunched = makeEnvironment(sharing: env.defaults)
        await relaunched.coordinator.syncPendingDrafts()

        XCTAssertEqual(
            relaunched.drafts.draft(for: serverID)?.markdown, "# Authored against the server",
            "the user's draft survives")
    }

    /// The partial-migration window itself — the local draft already removed, the server-id
    /// one written. The body must come from there, not fall through to `""`.
    func testAPartiallyMigratedDraftIsAdoptedRatherThanEmptied() async {
        let log = RequestRecorder()
        stubReplayPipeline(log: log)
        let env = makeEnvironment()
        let local = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: user)
        var record = env.creates.create(for: local.id)!
        record.syncedServerID = serverID
        env.creates.save(record)
        // Exactly the shape a death between the two draft writes leaves behind.
        env.drafts.remove(documentID: local.id)
        env.drafts.save(
            PendingDraft(
                documentID: serverID, title: "Notes", markdown: "# Survived the crash",
                updatedAt: Date(), baseline: nil))

        let relaunched = makeEnvironment(sharing: env.defaults)
        await relaunched.coordinator.syncPendingDrafts()

        XCTAssertNil(relaunched.creates.create(for: local.id), "the migration finished")
        await waitUntil {
            relaunched.coordinator.lastConfirmedPush(documentID: self.serverID) == "# Survived the crash"
        }
    }

    /// An empty local body must never be offered as a conflict candidate: "Keep my version"
    /// would PATCH `""` and wipe the document. With nothing local to contribute, adopt the
    /// server.
    func testAnEmptyLocalBodyAdoptsTheServerInsteadOfArmingAWipe() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        let local = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: user)
        var record = env.creates.create(for: local.id)!
        record.syncedServerID = serverID
        env.creates.save(record)
        // No body anywhere on this device — the seed draft is gone too.
        env.drafts.remove(documentID: local.id)
        let formatted = Data(
            """
            {"id": "\(serverID.uuidString.lowercased())", "title": "Notes",
             "content": "# Written on the web",
             "created_at": "2026-03-01T12:00:00Z", "updated_at": "2026-03-02T12:00:00Z"}
            """.utf8)
        // One body answers both GETs (the cosmetic `document` fetch and `formatted-content`).
        stubUsersMeThen(log: log) { _ in .init(statusCode: 200, headers: [:], body: formatted, error: nil) }

        let relaunched = makeEnvironment(sharing: env.defaults)
        await relaunched.coordinator.syncPendingDrafts()

        XCTAssertNil(relaunched.creates.create(for: local.id), "the migration completed")
        XCTAssertNil(relaunched.coordinator.conflict(for: serverID), "nothing to ask about")
        XCTAssertNil(relaunched.drafts.draft(for: serverID), "and no empty draft left to push")
        await waitAndConfirmNever { self.savesInFlight(log) > 0 }
    }

    /// Adopting the server means adopting its **title** as well as its body: this branch has
    /// no evidence its own title is the newer one (it falls back to the mint title, and it
    /// only fires once the server has acquired a body, i.e. after real elapsed time during
    /// which a web rename is at least as likely). So it writes nothing at all — not the body,
    /// which would flatten a co-author's table through `MarkdownYjs`, and not the title, which
    /// would silently revert their rename.
    func testAdoptingTheServerWritesNothingBackAtAll() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        let local = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: user)
        var record = env.creates.create(for: local.id)!
        record.syncedServerID = serverID
        env.creates.save(record)
        // Renamed on this device, never typed into.
        env.drafts.save(
            PendingDraft(
                documentID: local.id, title: "My renamed page", markdown: "", updatedAt: Date(),
                baseline: nil))
        // The co-author's body is a table — an `.unknown` block that cannot round-trip.
        let formatted = Data(
            """
            {"id": "\(serverID.uuidString.lowercased())", "title": "Untitled document",
             "content": "| a | b |\\n| - | - |\\n| 1 | 2 |",
             "created_at": "2026-03-01T12:00:00Z", "updated_at": "2026-03-02T12:00:00Z"}
            """.utf8)
        stubUsersMeThen(log: log) { _ in
            .init(statusCode: 200, headers: [:], body: formatted, error: nil)
        }

        let relaunched = makeEnvironment(sharing: env.defaults)
        await relaunched.coordinator.syncPendingDrafts()

        XCTAssertNil(relaunched.creates.create(for: local.id), "the migration completed")
        XCTAssertNil(relaunched.drafts.draft(for: serverID), "no draft left behind")
        // Nothing is written back: not a content PATCH that would flatten the table, and not a
        // title PATCH that would revert a rename this branch cannot prove is stale. The window
        // is widened past the 0.3 s default because a regression here would most likely be a
        // fire-and-forget `Task`, which the default could outrun.
        await waitAndConfirmNever(timeout: 2) {
            log.count(ofMethod: "PATCH", urlContaining: "documents/") > 0
        }
    }

    /// Both sides canonically empty satisfies `==`, but proves nothing: `serverMarkdown` is
    /// `formatted.content ?? ""`, so the equality is manufactured by the fallback rather than
    /// by anyone making the server match us. `willAdoptServer` requires a non-empty server, so
    /// this state falls through to the release — and releasing here would push an empty body
    /// unheld, which is more destructive than the arm the condition was narrowed to exclude.
    func testABothEmptyComparisonDoesNotReleaseAConflict() async {
        let log = RequestRecorder()
        stubReplayPipeline(log: log)
        let env = makeEnvironment()
        let local = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: user)
        var record = env.creates.create(for: local.id)!
        record.syncedServerID = serverID
        env.creates.save(record)
        // Empty local body against the stub's empty server copy, with a persisted stamp.
        env.drafts.remove(documentID: local.id)
        env.drafts.save(
            PendingDraft(
                documentID: serverID, title: "Untitled document", markdown: "  \n\n ",
                updatedAt: Date(), baseline: nil, lastPushedMarkdown: nil,
                conflictServerUpdatedAt: Date(timeIntervalSince1970: 1)))

        let relaunched = makeEnvironment(sharing: env.defaults)
        XCTAssertNotNil(relaunched.coordinator.conflict(for: serverID), "rehydrated from the draft")

        await relaunched.coordinator.syncPendingDrafts()

        XCTAssertNotNil(
            relaunched.coordinator.conflict(for: serverID),
            "kept — an equality manufactured by the `?? \"\"` fallback is not evidence")
    }

    /// The other arm of `!diverged`, which must **not** release. An empty server with a
    /// non-empty local body is not proof the conflict is moot: `serverMarkdown` is
    /// `formatted.content ?? ""`, so a response carrying no body is indistinguishable from an
    /// emptied document, and nothing here compares the observed `updated_at` against the stamp
    /// the conflict was recorded with. Releasing would discharge a pill the user has already
    /// been shown and then immediately full-overwrite the co-author, since the enqueue that
    /// follows would no longer be parked.
    func testAnEmptyServerDoesNotReleaseAConflictAgainstANonEmptyLocalBody() async {
        let log = RequestRecorder()
        stubReplayPipeline(log: log)
        let env = makeEnvironment()
        let local = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: user)
        var record = env.creates.create(for: local.id)!
        record.syncedServerID = serverID
        env.creates.save(record)
        // Partial-migration window, stamped — but with a real body, against the stub's empty
        // server copy. So `diverged` is false via the empty-server arm, not via equality.
        env.drafts.remove(documentID: local.id)
        env.drafts.save(
            PendingDraft(
                documentID: serverID, title: "Untitled document", markdown: "# Real local work",
                updatedAt: Date(), baseline: nil, lastPushedMarkdown: nil,
                conflictServerUpdatedAt: Date(timeIntervalSince1970: 1)))

        let relaunched = makeEnvironment(sharing: env.defaults)
        XCTAssertNotNil(relaunched.coordinator.conflict(for: serverID), "rehydrated from the draft")

        await relaunched.coordinator.syncPendingDrafts()

        XCTAssertNotNil(
            relaunched.coordinator.conflict(for: serverID),
            "kept — an absent body is not proof the co-author's document is empty")
        await waitAndConfirmNever { self.savesInFlight(log) > 0 }
    }

    /// A conflict stamp persisted by an earlier session is rehydrated by `init` for the
    /// *server* id. If the migration then finds the server holding our own body — the
    /// **equality** arm, the only one that proves anything — that record protects nothing —
    /// and leaving it parks the enqueue below, makes `runSyncPass` skip the
    /// document, and self-perpetuates until the user happens to open the editor.
    func testAnUndivergedMigrationReleasesAConflictItProvesIsMoot() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        let local = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: user)
        var record = env.creates.create(for: local.id)!
        record.syncedServerID = serverID
        env.creates.save(record)
        // A **non-empty** body that the server also holds. Both-empty would satisfy `==` too,
        // but only via `formatted.content ?? ""` — no one made anything match there, so it
        // proves nothing and is deliberately excluded.
        let shared = "# Shared body"
        let serverID = self.serverID
        env.drafts.remove(documentID: local.id)
        env.drafts.save(
            PendingDraft(
                documentID: serverID, title: "Untitled document", markdown: shared, updatedAt: Date(),
                baseline: nil, lastPushedMarkdown: nil,
                conflictServerUpdatedAt: Date(timeIntervalSince1970: 1)))
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            let url = request.url?.absoluteString ?? ""
            if url.hasSuffix("users/me/") {
                return .init(
                    statusCode: 200, headers: [:],
                    body: Data("{\"id\": \"11111111-1111-4111-8111-111111111111\"}".utf8), error: nil)
            }
            if url.contains("formatted-content") {
                return .init(
                    statusCode: 200, headers: [:],
                    body: Data(
                        """
                        {"id": "\(serverID.uuidString.lowercased())", "title": "Untitled document",
                         "content": "\(shared)", "created_at": "2026-03-01T12:00:00Z",
                         "updated_at": "2026-03-01T12:00:00Z"}
                        """.utf8), error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: Data(), error: nil)
        }

        let relaunched = makeEnvironment(sharing: env.defaults)
        XCTAssertNotNil(relaunched.coordinator.conflict(for: serverID), "rehydrated from the draft")

        await relaunched.coordinator.syncPendingDrafts()

        XCTAssertNil(
            relaunched.coordinator.conflict(for: serverID),
            "released — the server holds our own non-empty body, so nothing is left to protect")
        XCTAssertNil(relaunched.creates.create(for: local.id), "and the migration completed")
    }

    /// The registry the deferrals key off is now wired from `EditorView`, so a balanced
    /// appear/disappear pair must actually defer a migration and then let it complete. This
    /// pins the coordinator half of that contract — the view owns the balance, the view model
    /// only forwards.
    func testAnEditorRegistrationDefersTheMigrationAndReleasingCompletesIt() async {
        let log = RequestRecorder()
        stubReplayPipeline(log: log)
        let env = makeEnvironment()
        let local = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: user)
        env.coordinator.enqueue(documentID: local.id, title: "Notes", markdown: "# Written offline")

        env.coordinator.retainOpenEditor(documentID: local.id)
        await env.coordinator.syncPendingDrafts()
        XCTAssertEqual(creates(log), 0, "deferred while the screen holds it")
        XCTAssertNotNil(env.creates.create(for: local.id))

        env.coordinator.releaseOpenEditor(documentID: local.id)
        await waitUntil { env.creates.create(for: local.id) == nil }

        XCTAssertEqual(creates(log), 1, "and releasing kicks the funnel — no extra trigger needed")
    }

    /// Adopting the server removes every trace of local work for that id, so a conflict record
    /// rehydrated from a persisted stamp is now moot — and a record outliving the work it
    /// protects parks every future save for that document behind a pill with nothing to ask.
    func testAdoptingTheServerReleasesAConflictThatIsNowMoot() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        let local = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: user)
        var record = env.creates.create(for: local.id)!
        record.syncedServerID = serverID
        env.creates.save(record)
        env.drafts.remove(documentID: local.id)
        // A server-id draft with an empty body carrying a conflict stamp — what `init`
        // rehydrates `conflicts` from.
        env.drafts.save(
            PendingDraft(
                documentID: serverID, title: "Notes", markdown: "", updatedAt: Date(), baseline: nil,
                lastPushedMarkdown: nil, conflictServerUpdatedAt: Date(timeIntervalSince1970: 1)))
        let formatted = Data(
            """
            {"id": "\(serverID.uuidString.lowercased())", "title": "Notes",
             "content": "# Written on the web",
             "created_at": "2026-03-01T12:00:00Z", "updated_at": "2026-03-02T12:00:00Z"}
            """.utf8)
        stubUsersMeThen(log: log) { _ in .init(statusCode: 200, headers: [:], body: formatted, error: nil) }

        let relaunched = makeEnvironment(sharing: env.defaults)
        XCTAssertNotNil(relaunched.coordinator.conflict(for: serverID), "rehydrated from the draft")

        await relaunched.coordinator.syncPendingDrafts()

        XCTAssertNil(
            relaunched.coordinator.conflict(for: serverID),
            "released — otherwise every later save for this document is parked behind it")
    }

    /// Releasing the editor that held the *server* id must kick the funnel too, or the
    /// deferred migration waits for an unrelated foreground or reconnect.
    func testReleasingAnEditorOnTheServerIDRunsTheDeferredMigration() async {
        let log = RequestRecorder()
        stubReplayPipeline(log: log)
        let env = makeEnvironment()
        let local = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: user)
        var record = env.creates.create(for: local.id)!
        record.syncedServerID = serverID
        env.creates.save(record)

        let relaunched = makeEnvironment(sharing: env.defaults)
        relaunched.coordinator.retainOpenEditor(documentID: serverID)
        await relaunched.coordinator.syncPendingDrafts()
        XCTAssertNotNil(relaunched.creates.create(for: local.id), "deferred while held")

        relaunched.coordinator.releaseOpenEditor(documentID: serverID)

        await waitUntil { relaunched.creates.create(for: local.id) == nil }
    }

    /// The conflict check compares **canonically**, because the local body has been through
    /// the parser and the server's has not. Without that, a formatting-only difference in the
    /// export records a conflict against a document nothing is wrong with — and the pill then
    /// parks every future save for it behind a question with no real answer.
    func testAFormattingOnlyDifferenceIsNotAConflict() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        let local = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: user)
        env.coordinator.enqueue(documentID: local.id, title: "Notes", markdown: "# Heading\n\nBody")
        var record = env.creates.create(for: local.id)!
        record.syncedServerID = serverID
        env.creates.save(record)
        // Same document, spelled with trailing whitespace and an extra blank line.
        let formatted = Data(
            """
            {"id": "\(serverID.uuidString.lowercased())", "title": "Notes",
             "content": "# Heading  \\n\\n\\nBody\\n",
             "created_at": "2026-03-01T12:00:00Z", "updated_at": "2026-03-02T12:00:00Z"}
            """.utf8)
        // One body answers both GETs (the cosmetic `document` fetch and `formatted-content`).
        stubUsersMeThen(log: log) { _ in .init(statusCode: 200, headers: [:], body: formatted, error: nil) }

        let relaunched = makeEnvironment(sharing: env.defaults)
        await relaunched.coordinator.syncPendingDrafts()

        XCTAssertNil(relaunched.creates.create(for: local.id), "the migration completed")
        XCTAssertNil(
            relaunched.coordinator.conflict(for: serverID),
            "a formatting-only export difference is not a divergence to ask about")
    }

    /// **The conflict must survive rule 1 as well as rule 2.** A checkpointed document is met
    /// under its *server* id, so the user can have opened it, typed and had that save land
    /// before the migration runs — leaving `lastConfirmedPushMarkdown[serverID]` holding the
    /// very body the migration then records a conflict against. `enqueue` stamps that onto the
    /// draft, and rule 1 (`serverHoldsOurLastPush`) is consulted *before* rule 2, so an honest
    /// baseline is never even reached: `releaseConflictIfProven` clears the conflict and the
    /// held save overwrites them. Every other conflict test uses a relaunched coordinator,
    /// where that map is structurally empty — which is exactly why this axis was uncovered.
    func testAConflictSurvivesEvidenceOfAPushUnderTheServerID() async throws {
        let log = RequestRecorder()
        let env = makeEnvironment()
        let local = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: user)
        env.coordinator.enqueue(documentID: local.id, title: "Notes", markdown: "# Written offline")
        var record = env.creates.create(for: local.id)!
        record.syncedServerID = serverID
        env.creates.save(record)

        // Relaunch so the mirror picks up the checkpoint, then — in *this* session — the user
        // meets the document under its server id and their save lands, leaving push evidence
        // on the same coordinator the migration will run on.
        let relaunched = makeEnvironment(sharing: env.defaults)
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return .init(statusCode: 200, headers: [:], body: Data(), error: nil)
        }
        relaunched.coordinator.enqueue(documentID: serverID, title: "Notes", markdown: "# Their newer text")
        await waitUntil {
            relaunched.coordinator.lastConfirmedPush(documentID: self.serverID) == "# Their newer text"
        }

        let formatted = Data(
            """
            {"id": "\(serverID.uuidString.lowercased())", "title": "Notes",
             "content": "# Their newer text",
             "created_at": "2026-03-01T12:00:00Z", "updated_at": "2026-03-02T09:00:00Z"}
            """.utf8)
        stubUsersMeThen(log: log) { _ in .init(statusCode: 200, headers: [:], body: formatted, error: nil) }
        await relaunched.coordinator.syncPendingDrafts()

        XCTAssertNotNil(relaunched.coordinator.conflict(for: serverID), "the divergence is recorded")
        let draft = try XCTUnwrap(relaunched.drafts.draft(for: serverID))
        XCTAssertNil(
            draft.lastPushedMarkdown,
            "the push evidence is cleared — the offline body does not descend from that push")
        let decision = draftSyncDecision(
            baseline: draft.baseline, lastPushedMarkdown: draft.lastPushedMarkdown,
            localMarkdown: draft.markdown, draftTitle: draft.title, draftUpdatedAt: draft.updatedAt,
            serverTitle: "Notes",
            serverUpdatedAt: ISO8601DateFormatter().date(from: "2026-03-02T09:00:00Z")!,
            serverMarkdown: "# Their newer text")
        guard case .conflict = decision else {
            return XCTFail("rule 1 must not release the conflict — got \(decision)")
        }
    }

    /// Both emptiness tests are **canonical**, matching the inequality between them. Raw, a
    /// local body of `" "` is non-empty, so it skips the adopt branch and falls to the conflict
    /// — arming a "Keep my version" that PATCHes whitespace over the co-author, the exact wipe
    /// that branch exists to prevent.
    func testAWhitespaceOnlyLocalBodyAdoptsTheServerRatherThanArmingAWipe() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        let local = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: user)
        var record = env.creates.create(for: local.id)!
        record.syncedServerID = serverID
        env.creates.save(record)
        // Present, and whitespace-only — canonically empty but raw non-empty.
        env.drafts.save(
            PendingDraft(
                documentID: local.id, title: "Notes", markdown: "   \n\n  ", updatedAt: Date(),
                baseline: nil))
        let formatted = Data(
            """
            {"id": "\(serverID.uuidString.lowercased())", "title": "Notes",
             "content": "# Written on the web",
             "created_at": "2026-03-01T12:00:00Z", "updated_at": "2026-03-02T12:00:00Z"}
            """.utf8)
        stubUsersMeThen(log: log) { _ in .init(statusCode: 200, headers: [:], body: formatted, error: nil) }

        let relaunched = makeEnvironment(sharing: env.defaults)
        await relaunched.coordinator.syncPendingDrafts()

        // Positive first: without it, anything that stops the pass reaching the migration
        // turns the two absences green while testing nothing.
        XCTAssertNil(relaunched.creates.create(for: local.id), "the migration completed")
        XCTAssertNil(relaunched.coordinator.conflict(for: serverID), "nothing to ask about")
        XCTAssertNil(relaunched.drafts.draft(for: serverID), "and no whitespace draft left to push")
    }

    /// The other direction: a server body that is raw non-empty but canonically empty must not
    /// record a conflict at all. Raw, it records one that the very next evaluation releases
    /// (rule 2's body tiebreak matches `"" == ""`) — a pill that provably self-clears.
    func testAWhitespaceOnlyServerBodyIsNotADivergence() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        let local = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: user)
        env.coordinator.enqueue(documentID: local.id, title: "Notes", markdown: "# Written offline")
        var record = env.creates.create(for: local.id)!
        record.syncedServerID = serverID
        env.creates.save(record)
        let formatted = Data(
            """
            {"id": "\(serverID.uuidString.lowercased())", "title": "Notes", "content": "  \\n\\n ",
             "created_at": "2026-03-01T12:00:00Z", "updated_at": "2026-03-02T12:00:00Z"}
            """.utf8)
        stubUsersMeThen(log: log) { _ in .init(statusCode: 200, headers: [:], body: formatted, error: nil) }

        let relaunched = makeEnvironment(sharing: env.defaults)
        await relaunched.coordinator.syncPendingDrafts()

        XCTAssertNil(relaunched.creates.create(for: local.id), "the migration completed")
        XCTAssertNil(
            relaunched.coordinator.conflict(for: serverID),
            "a canonically empty server body is not a divergence to ask about")
    }

    /// A server body that differs from the offline one only in how italic is spelled — the
    /// app writes `_x_`, the server's export `*x*` — is not a divergence either. Compared
    /// strictly, it recorded a conflict that held the save until the user opened the document.
    func testAnItalicSpellingOnlyServerBodyIsNotADivergence() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        let local = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: user)
        env.coordinator.enqueue(documentID: local.id, title: "Notes", markdown: "Written _offline_")
        var record = env.creates.create(for: local.id)!
        record.syncedServerID = serverID
        env.creates.save(record)
        let formatted = Data(
            """
            {"id": "\(serverID.uuidString.lowercased())", "title": "Notes", "content": "Written *offline*\\n",
             "created_at": "2026-03-01T12:00:00Z", "updated_at": "2026-03-02T12:00:00Z"}
            """.utf8)
        stubUsersMeThen(log: log) { _ in .init(statusCode: 200, headers: [:], body: formatted, error: nil) }

        let relaunched = makeEnvironment(sharing: env.defaults)
        await relaunched.coordinator.syncPendingDrafts()

        XCTAssertNil(relaunched.creates.create(for: local.id), "the migration completed")
        XCTAssertNil(
            relaunched.coordinator.conflict(for: serverID), "the same italic, spelled the server's way")
    }

    /// Adopting the server must also reset the state, as `resolveConflictKeepingServer` does
    /// for the same "the local side is gone" transition. Left at `.failed`, the editing surface
    /// keeps a live retry whose `saveNow` enqueues the *server's own* re-fetched body with no
    /// baseline — a full overwrite re-encoded through `MarkdownYjs`, exactly the flattening
    /// this branch refuses to perform.
    func testAdoptingTheServerClearsAFailedStateUnderTheServerID() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        let local = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: user)
        var record = env.creates.create(for: local.id)!
        record.syncedServerID = serverID
        env.creates.save(record)
        env.drafts.remove(documentID: local.id)

        let relaunched = makeEnvironment(sharing: env.defaults)
        // A save under the server id, rejected on the merits, leaving `.failed` and an empty
        // server-id draft — the partial-migration shape the branch's comment names.
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return .init(statusCode: 400, headers: [:], body: Data(), error: nil)
        }
        relaunched.coordinator.enqueue(documentID: serverID, title: "Notes", markdown: "")
        await waitUntil {
            if case .failed = relaunched.coordinator.state(for: self.serverID) { return true }
            return false
        }

        let formatted = Data(
            """
            {"id": "\(serverID.uuidString.lowercased())", "title": "Notes",
             "content": "# Written on the web",
             "created_at": "2026-03-01T12:00:00Z", "updated_at": "2026-03-02T12:00:00Z"}
            """.utf8)
        stubUsersMeThen(log: log) { _ in .init(statusCode: 200, headers: [:], body: formatted, error: nil) }
        await relaunched.coordinator.syncPendingDrafts()

        XCTAssertNil(relaunched.creates.create(for: local.id), "the migration completed")
        if case .failed = relaunched.coordinator.state(for: serverID) {
            XCTFail("a live retry here would PATCH the co-author's own body back, re-encoded")
        }
    }

    /// The partial-migration draft's push evidence must be **carried forward** when the body
    /// comes from it. That body is not the offline one — a previous attempt already wrote it
    /// under the server id — so "the local body does not descend from that push" is false of
    /// it, and dropping the stamp raises a conflict no evidence can ever release against the
    /// user's own earlier write. Every other test builds server-id drafts with a nil stamp, so
    /// replacing `carriedPush` with `nil` outright leaves them all green.
    func testAPartiallyMigratedDraftKeepsThePushItDescendsFrom() async throws {
        let log = RequestRecorder()
        let env = makeEnvironment()
        let local = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: user)
        var record = env.creates.create(for: local.id)!
        record.syncedServerID = serverID
        env.creates.save(record)
        // The partial-migration shape: local draft gone, server-id draft present — and it
        // records that its body was already pushed.
        env.drafts.remove(documentID: local.id)
        env.drafts.save(
            PendingDraft(
                documentID: serverID, title: "Notes", markdown: "# Already pushed",
                updatedAt: Date(), baseline: nil, lastPushedMarkdown: "# Already pushed"))
        // The server holds that same pushed body, so this is our own write, not a divergence.
        let formatted = Data(
            """
            {"id": "\(serverID.uuidString.lowercased())", "title": "Notes",
             "content": "# Already pushed",
             "created_at": "2026-03-01T12:00:00Z", "updated_at": "2026-03-02T12:00:00Z"}
            """.utf8)
        stubUsersMeThen(log: log) { _ in .init(statusCode: 200, headers: [:], body: formatted, error: nil) }

        let relaunched = makeEnvironment(sharing: env.defaults)
        await relaunched.coordinator.syncPendingDrafts()

        XCTAssertNil(relaunched.creates.create(for: local.id), "the migration completed")
        let draft = try XCTUnwrap(relaunched.drafts.draft(for: serverID))
        XCTAssertEqual(
            draft.lastPushedMarkdown, "# Already pushed",
            "the evidence rides along, so rule 1 can still recognise our own landed write")
    }

    /// The migration writes the body under `serverID` before removing the local draft, so a
    /// death in that window leaves it as the **only copy** — and `isPendingCreate` is keyed on
    /// the *local* id, so `runSyncPass`'s 404/403 catch does not see it as protected. The
    /// `.notFound` start-over rescues it by moving it back; a `.forbidden` resume has no such
    /// branch and would land here, as would any pass where the record simply is not replayable
    /// this session (a foreign origin, another account, a failing `/users/me/`, an open
    /// editor — not a build block, which cannot coexist with a checkpoint). Skipping keeps it
    /// from being stamped `.failed` as a missing server document.
    func testSyncPassNeverMarksCheckpointedServerIDDraftFailed() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        let local = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: user)
        var record = env.creates.create(for: local.id)!
        record.syncedServerID = serverID
        env.creates.save(record)
        // The partial-migration window: local draft gone, body only under the server id.
        env.drafts.remove(documentID: local.id)
        env.drafts.save(
            PendingDraft(
                documentID: serverID, title: "Notes", markdown: "# The only copy",
                updatedAt: Date(), baseline: nil))
        // Everything 403s — the resume takes the transient branch and does not rescue it.
        stubUsersMeThen(log: log) { _ in .init(statusCode: 403, headers: [:], body: Data(), error: nil) }

        let relaunched = makeEnvironment(sharing: env.defaults)
        await relaunched.coordinator.syncPendingDrafts()

        XCTAssertEqual(
            relaunched.drafts.draft(for: serverID)?.markdown, "# The only copy",
            "the pass must keep the body of a checkpointed record untouched")
        XCTAssertEqual(
            relaunched.coordinator.state(for: serverID), .idle,
            "and must skip without marking a checkpointed record's draft failed")
    }

    /// A rename made **on this device, under the server id** must survive the migration.
    /// Once checkpointed the local row is withheld, so the user meets the document under
    /// `serverID` in an ordinary list; a rename there lands and `finish` removes that draft,
    /// leaving the seed draft holding the mint title. Preferring the local title
    /// unconditionally PATCHes "Untitled document" back over their rename, silently.
    func testAMigrationDoesNotRevertARenameMadeUnderTheServerID() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        let local = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: user)
        var record = env.creates.create(for: local.id)!
        record.syncedServerID = serverID
        env.creates.save(record)
        // The seed draft still holds the mint title — the local side never renamed.
        // The server has since been renamed under its own id.
        let formatted = Data(
            """
            {"id": "\(serverID.uuidString.lowercased())", "title": "Recipes", "content": "",
             "created_at": "2026-03-01T12:00:00Z", "updated_at": "2026-03-02T12:00:00Z"}
            """.utf8)
        stubUsersMeThen(log: log) { _ in .init(statusCode: 200, headers: [:], body: formatted, error: nil) }

        let relaunched = makeEnvironment(sharing: env.defaults)
        await relaunched.coordinator.syncPendingDrafts()

        XCTAssertNil(relaunched.creates.create(for: local.id), "the migration completed")
        XCTAssertEqual(
            relaunched.drafts.draft(for: serverID)?.title, "Recipes",
            "the server's rename is kept — the local side only ever held the mint title")
    }

    /// The `.discardServerWins` branch's own server-id guard. Rule 3 needs a nil baseline,
    /// which no production writer produces under a server id — but the guard states the
    /// invariant directly so a checkpointed record's draft is never stamped with a conflict,
    /// matching its twin in the 404/403 catch.
    func testSyncPassNeverRecordsConflictOnCheckpointedServerIDDraft() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        let local = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: user)
        var record = env.creates.create(for: local.id)!
        record.syncedServerID = serverID
        env.creates.save(record)
        env.drafts.remove(documentID: local.id)
        // Baseline-less, and far older than the 120 s tolerance, so rule 3 answers
        // `.discardServerWins`.
        env.drafts.save(
            PendingDraft(
                documentID: serverID, title: "Notes", markdown: "# The only copy",
                updatedAt: Date(timeIntervalSince1970: 1), baseline: nil))
        let formatted = Data(
            """
            {"id": "\(serverID.uuidString.lowercased())", "title": "Notes",
             "content": "# Written on the web",
             "created_at": "2026-03-01T12:00:00Z", "updated_at": "2026-03-02T12:00:00Z"}
            """.utf8)
        // Another account, so `runCreatePass` skips the record before it can migrate or rescue.
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            if request.url?.absoluteString.hasSuffix("users/me/") == true {
                return .init(
                    statusCode: 200, headers: [:],
                    body: Data("{\"id\": \"99999999-9999-4999-8999-999999999999\"}".utf8), error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: formatted, error: nil)
        }

        let relaunched = makeEnvironment(sharing: env.defaults)
        await relaunched.coordinator.recoverDrafts()

        XCTAssertEqual(
            relaunched.drafts.draft(for: serverID)?.markdown, "# The only copy",
            "the pass must keep a checkpointed record's only copy untouched")
        XCTAssertNil(
            relaunched.coordinator.conflict(for: serverID),
            "and must skip without stamping a conflict onto a checkpointed record")
        XCTAssertEqual(relaunched.coordinator.state(for: serverID), .idle)
    }

    /// **Both sides renamed.** A rename made *before* the POST is already the server's name,
    /// so comparing against the mint title reads it as a local rename forever — and the resume
    /// then pushes that now-stale title over the newer one made under the server id. Comparing
    /// against what the POST actually sent is what settles it.
    func testARenameMadeBeforeThePostDoesNotOutrankOneMadeAfterIt() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        let local = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: user)
        // Renamed before the replay, so this is the title the POST sent.
        env.coordinator.enqueue(documentID: local.id, title: "Recipes", markdown: "# Body")
        var record = env.creates.create(for: local.id)!
        record.syncedServerID = serverID
        record.postedTitle = "Recipes"
        env.creates.save(record)
        // Then renamed again under the server id, which is where the user meets it.
        let formatted = Data(
            """
            {"id": "\(serverID.uuidString.lowercased())", "title": "Notes", "content": "# Body",
             "created_at": "2026-03-01T12:00:00Z", "updated_at": "2026-03-02T12:00:00Z"}
            """.utf8)
        stubUsersMeThen(log: log) { _ in .init(statusCode: 200, headers: [:], body: formatted, error: nil) }

        let relaunched = makeEnvironment(sharing: env.defaults)
        await relaunched.coordinator.syncPendingDrafts()

        XCTAssertNil(relaunched.creates.create(for: local.id), "the migration completed")
        XCTAssertEqual(
            relaunched.drafts.draft(for: serverID)?.title, "Notes",
            "the rename made after the server learned the name is the newer one")
    }

    /// The mirror cell: a rename made *after* the POST must still win. Comparing against the
    /// POSTed title must not weaken the case the discriminator was built for.
    func testARenameMadeAfterThePostStillWins() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        let local = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: user)
        var record = env.creates.create(for: local.id)!
        record.syncedServerID = serverID
        record.postedTitle = "Untitled document"
        env.creates.save(record)
        env.drafts.save(
            PendingDraft(
                documentID: local.id, title: "Renamed locally", markdown: "# Body",
                updatedAt: Date(), baseline: nil))
        // The server still holds the POSTed title — nobody renamed it there.
        let formatted = Data(
            """
            {"id": "\(serverID.uuidString.lowercased())", "title": "Untitled document",
             "content": "# Body",
             "created_at": "2026-03-01T12:00:00Z", "updated_at": "2026-03-02T12:00:00Z"}
            """.utf8)
        stubUsersMeThen(log: log) { _ in .init(statusCode: 200, headers: [:], body: formatted, error: nil) }

        let relaunched = makeEnvironment(sharing: env.defaults)
        await relaunched.coordinator.syncPendingDrafts()

        XCTAssertEqual(
            relaunched.drafts.draft(for: serverID)?.title, "Renamed locally",
            "a local rename after the POST is still the newer one")
    }

    /// A save under the server id that starts **and settles inside the resume's fetch** leaves
    /// `inFlight`/`queued` nil and removes its own draft — so all three of `finishMigration`'s
    /// guards pass and the migration decides from a body the server no longer holds, pushing
    /// the older local one over content the user just saw confirmed as saved. That is the
    /// boolean this coordinator documents as insufficient; `mayPredateSave` is the instrument.
    func testAMigrationNeverActsOnABodyASaveOvertookMidFetch() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        let local = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: user)
        var record = env.creates.create(for: local.id)!
        record.syncedServerID = serverID
        record.postedTitle = "Untitled document"
        env.creates.save(record)

        let relaunched = makeEnvironment(sharing: env.defaults)
        let coordinator = relaunched.coordinator
        // The resume's `formatted-content` GET is held open; everything else answers at once.
        let formatted = Data(
            """
            {"id": "\(serverID.uuidString.lowercased())", "title": "Untitled document",
             "content": "",
             "created_at": "2026-03-01T12:00:00Z", "updated_at": "2026-03-01T12:00:00Z"}
            """.utf8)
        let getGate = MockURLProtocol.ResponseGate()
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            let url = request.url?.absoluteString ?? ""
            if url.hasSuffix("users/me/") {
                return .init(
                    statusCode: 200, headers: [:],
                    body: Data("{\"id\": \"11111111-1111-4111-8111-111111111111\"}".utf8), error: nil)
            }
            if url.contains("formatted-content") {
                return .init(statusCode: 200, headers: [:], body: formatted, error: nil, releasedBy: getGate)
            }
            return .init(statusCode: 200, headers: [:], body: formatted, error: nil)
        }

        let pass = Task { await coordinator.syncPendingDrafts() }
        // Inside that window the user types under the server id and the save lands.
        await waitUntil {
            MockURLProtocol.deferredDeliveryCount >= 1
                && log.count(ofMethod: "GET", urlContaining: "formatted-content") == 1
        }
        coordinator.enqueue(documentID: serverID, title: "Untitled document", markdown: "# World")
        await waitUntil { coordinator.lastConfirmedPush(documentID: self.serverID) == "# World" }
        getGate.open()
        await pass.value

        XCTAssertNotNil(
            relaunched.creates.create(for: local.id),
            "the migration bailed rather than deciding from a body the save had overtaken")
        await waitAndConfirmNever {
            relaunched.coordinator.lastConfirmedPush(documentID: self.serverID) == ""
        }
    }

    func testNativeLocalCreateSeedsLocalScopeHoldsEditsAndMigratesAtomicallyWithChildAndAttachment() async throws {
        let log = RequestRecorder()
        let defaultsSuite = "NativeMigrationFull.\(UUID().uuidString)"
        suiteNames.append(defaultsSuite)
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        SignedInUserStore(userDefaults: defaults).remember(user)
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        ServerConfigStore(userDefaults: defaults).remember(
            ServerConfig(releaseVersion: "6.0.0", collaborationWsUrl: nil),
            forServerOrigin: client.serverOrigin)

        let replicaDir = cacheDirectory.appendingPathComponent("ReplicaDrafts", isDirectory: true)
        let ownership = ReplicaOwnershipStore(userDefaults: defaults)
        let drafts = PendingDraftStore(userDefaults: defaults, serverOrigin: "https://docs.example.org")
        let creates = PendingDocumentCreateStore(userDefaults: defaults)
        let attachments = PendingAttachmentStore(
            userDefaults: defaults,
            directory: cacheDirectory.appendingPathComponent("Attachments", isDirectory: true))
        let contentCache = DocumentContentCacheStore(directory: cacheDirectory)
        let lists = DocumentCacheStore(userDefaults: defaults)
        let children = DocumentChildrenCacheStore(userDefaults: defaults)
        let registry = NativeSessionRegistry()

        let makeCoord: (@escaping @Sendable () -> Bool) -> DocumentSaveCoordinator = { isOnline in
            let _ = isOnline
            let coordinator = DocumentSaveCoordinator(
                client: client,
                draftStore: drafts,
                replicaStore: ReplicaStore(directory: replicaDir, ownershipStore: ownership),
                contentCache: contentCache,
                createStore: creates,
                deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
                attachmentStore: attachments,
                listCache: lists,
                childrenCache: children,
                serverOrigin: client.serverOrigin,
                mediaCheckRetryInterval: .milliseconds(10),
                backgroundTasks: .noop, sleep: neverSleep)
            coordinator.nativeSessions = registry
            coordinator.nativeCommitInterval = .milliseconds(10)
            return coordinator
        }

        let offlineCoord = makeCoord { false }
        let localDoc = offlineCoord.createLocalDocument(title: "Offline Local", parentID: nil, ownerUserID: user)
        let localScope = ReplicaScope(
            serverOrigin: client.serverOrigin, ownerUserID: user, org: "docs", documentID: localDoc.id)
        let seeded = try XCTUnwrap(
            try ReplicaStore(directory: replicaDir, ownershipStore: ownership).restore(for: localScope),
            "Docs 6 local create must seed an empty BlockNote replica under localScope")
        XCTAssertEqual(ownership.owner(documentID: localDoc.id, serverOrigin: client.serverOrigin), .owned(localScope))
        XCTAssertEqual(drafts.draft(for: localDoc.id)?.replica?.scope, localScope)

        // Type offline and enqueue onto coordinator without throwing .pendingCreate.
        let doc = YDoc(clientID: 2)
        defer { doc.destroy() }
        try doc.applyUpdate(YUpdateDecoder.decode(seeded.checkpoint), origin: .remote)
        let blocks = NativeBlockProjection.project(doc).blocks
        let firstBlockID = try XCTUnwrap(blocks.first?.id)
        let writer = BlockNoteWriter(doc: doc)
        let update = try writer.replaceText(block: firstBlockID, range: 0..<0, with: "Offline typed")
        let imgBlockID = "img-\(UUID().uuidString.lowercased())"
        let targetBlock = try writer.find(firstBlockID)
        let imgUpdate = try writer.insertMedia(
            "image", at: targetBlock.item, in: targetBlock.group, replacing: false, blockID: imgBlockID,
            paragraphID: nil)
        let localAdapter = ReplicaSaveAdapter(
            store: ReplicaStore(directory: replicaDir, ownershipStore: ownership), scope: localScope)
        try localAdapter.record(
            NativeEditCommand(
                id: UUID(), baseRevision: 0, blockID: firstBlockID, range: 0..<0, replacement: "Offline typed"),
            update: update)
        try localAdapter.record(
            NativeEditCommand(id: UUID(), baseRevision: 1, blockID: imgBlockID, range: 0..<0, replacement: ""),
            update: imgUpdate)

        let versionBefore = offlineCoord.pendingCreatesVersion
        try offlineCoord.enqueueReplica(adapter: localAdapter, title: "Typed Native Title", titleEdited: true)
        XCTAssertGreaterThan(offlineCoord.pendingCreatesVersion, versionBefore)

        // Create a child pending create pointing at localDoc.id and queue a native media attachment on localScope.
        let childDoc = offlineCoord.createLocalDocument(title: "Child Doc", parentID: localDoc.id, ownerUserID: user)
        XCTAssertNotNil(
            offlineCoord.queueNativeAttachment(
                scope: localScope,
                target: NativeMediaTarget(
                    org: "docs", blockID: imgBlockID, slot: MediaBlock.Slot(node: "image", url: ""),
                    fileName: "photo.png", contentType: "image/png"),
                data: Data([0x89, 0x50, 0x4E, 0x47])))

        // Offline sync attempt fails at POST /documents/ and never leaks localID to document or attachment routes.
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.notConnectedToInternet))
        }
        await offlineCoord.syncPendingDrafts()
        XCTAssertEqual(log.count(ofMethod: "POST", urlContaining: localDoc.id.uuidString.lowercased()), 0)
        XCTAssertEqual(log.count(ofMethod: "PATCH", urlContaining: localDoc.id.uuidString.lowercased()), 0)
        XCTAssertEqual(log.count(ofMethod: "GET", urlContaining: localDoc.id.uuidString.lowercased()), 0)

        // Now bring the server online and relaunch the coordinator.
        let childServerID = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
        let localIDLower = localDoc.id.uuidString.lowercased()
        let serverIDLower = serverID.uuidString.lowercased()
        let childServerLower = childServerID.uuidString.lowercased()
        let ydocPatchCount = Counter()
        let userLower = user.uuidString.lowercased()

        MockURLProtocol.stubHandler = { request in
            log.record(request)
            let url = request.url?.absoluteString ?? ""
            let method = request.httpMethod ?? "GET"
            if url.hasSuffix("users/me/") {
                return .init(
                    statusCode: 200, headers: [:],
                    body: Data("{\"id\": \"\(userLower)\"}".utf8), error: nil)
            }
            if url.hasSuffix("/config/") {
                return .init(
                    statusCode: 200, headers: [:], body: Data(#"{"RELEASE_VERSION":"6.0.0"}"#.utf8), error: nil)
            }
            if method == "POST", url.hasSuffix("/documents/") {
                let body = Data(
                    """
                    {"id":"\(serverIDLower)","title":"Typed Native Title","abilities":{"update":true},
                     "link_reach":"restricted","link_role":"reader","depth":1,"numchild":0,"path":"0001",
                     "created_at":"2026-03-01T12:00:00Z","updated_at":"2026-03-01T12:00:00Z"}
                    """.utf8)
                return .init(statusCode: 201, headers: [:], body: body, error: nil)
            }
            if method == "POST", url.hasSuffix("/documents/\(serverIDLower)/children/") {
                let body = Data(
                    """
                    {"id":"\(childServerLower)","title":"Child Doc","abilities":{"update":true},
                     "link_reach":"restricted","link_role":"reader","depth":2,"numchild":0,"path":"00010001",
                     "created_at":"2026-03-01T12:00:00Z","updated_at":"2026-03-01T12:00:00Z"}
                    """.utf8)
                return .init(statusCode: 201, headers: [:], body: body, error: nil)
            }
            if method == "POST", url.contains("/documents/\(serverIDLower)/attachment-upload/") {
                return .init(
                    statusCode: 201, headers: [:],
                    body: Data(#"{"file":"/api/v1.0/documents/x/media-check/?key=k.png"}"#.utf8), error: nil)
            }
            if method == "GET", url.contains("media-check") {
                return .init(
                    statusCode: 200, headers: [:],
                    body: Data(
                        #"{"status":"ready","file":"/media/\#(serverIDLower)/attachments/aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa.png"}"#
                            .utf8),
                    error: nil)
            }
            if method == "PATCH", url.contains("/collaboration/ydoc/") && url.contains(serverIDLower) {
                _ = ydocPatchCount.next()
                return .init(statusCode: 204, headers: [:], body: Data(), error: nil)
            }
            if method == "GET", url.contains("formatted-content") {
                let body = Data(
                    """
                    {"id":"\(serverIDLower)","title":"Typed Native Title","content":"",
                     "created_at":"2026-03-01T12:00:00Z","updated_at":"2026-03-01T12:00:00Z"}
                    """.utf8)
                return .init(statusCode: 200, headers: [:], body: body, error: nil)
            }
            if method == "GET", url.contains("/documents/\(serverIDLower)/") {
                let body = Data(
                    """
                    {"id":"\(serverIDLower)","title":"Typed Native Title","abilities":{"update":true},
                     "link_reach":"restricted","link_role":"reader","depth":1,"numchild":0,"path":"0001",
                     "created_at":"2026-03-01T12:00:00Z","updated_at":"2026-03-01T12:00:00Z"}
                    """.utf8)
                return .init(statusCode: 200, headers: [:], body: body, error: nil)
            }
            if method == "PATCH", url.contains("/documents/") {
                return .init(statusCode: 200, headers: [:], body: Data("{}".utf8), error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: Data("{}".utf8), error: nil)
        }

        let relaunched = makeCoord { true }
        await relaunched.syncPendingDrafts()

        let store = ReplicaStore(directory: replicaDir, ownershipStore: ownership)
        let serverScope = ReplicaScope(
            serverOrigin: client.serverOrigin, ownerUserID: user, org: "docs", documentID: serverID)

        await waitUntil {
            creates.create(for: localDoc.id) == nil
                && creates.create(for: childDoc.id) == nil
                && attachments.allAttachments().isEmpty
                && ydocPatchCount.current > 0
        }

        XCTAssertNil(try store.restore(for: localScope), "local replica folder must be cleaned up after migration")
        XCTAssertNotNil(try store.restore(for: serverScope), "serverScope replica must exist after migration")
        XCTAssertEqual(ownership.owner(documentID: serverID, serverOrigin: client.serverOrigin), .owned(serverScope))
        for method in ["GET", "POST", "PATCH", "PUT", "DELETE"] {
            XCTAssertEqual(
                log.count(ofMethod: method, urlContaining: localIDLower), 0,
                "must never send localID to any server endpoint")
        }
        XCTAssertTrue(
            log.count(ofMethod: "POST", urlContaining: "/documents/\(serverIDLower)/children/") == 1,
            "child create must have had its parentID rewritten to serverID")
        XCTAssertEqual(
            log.count(ofMethod: "POST", urlContaining: "/documents/\(serverIDLower)/attachment-upload/"), 1,
            "native attachment must have migrated to serverID before uploading")
    }

    func testNativeLocalCreateMigrationConflictPreservesLocalReplicaAndDoesNotOverwriteWebAuthor() async throws {
        let log = RequestRecorder()
        let defaultsSuite = "NativeMigrationConflict.\(UUID().uuidString)"
        suiteNames.append(defaultsSuite)
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        SignedInUserStore(userDefaults: defaults).remember(user)
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        ServerConfigStore(userDefaults: defaults).remember(
            ServerConfig(releaseVersion: "6.0.0", collaborationWsUrl: nil),
            forServerOrigin: client.serverOrigin)

        let replicaDir = cacheDirectory.appendingPathComponent("ReplicaDrafts", isDirectory: true)
        let ownership = ReplicaOwnershipStore(userDefaults: defaults)
        let drafts = PendingDraftStore(userDefaults: defaults, serverOrigin: "https://docs.example.org")
        let creates = PendingDocumentCreateStore(userDefaults: defaults)
        let contentCache = DocumentContentCacheStore(directory: cacheDirectory)
        let coord = DocumentSaveCoordinator(
            client: client,
            draftStore: drafts,
            replicaStore: ReplicaStore(directory: replicaDir, ownershipStore: ownership),
            contentCache: contentCache,
            createStore: creates,
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            listCache: DocumentCacheStore(userDefaults: defaults),
            backgroundTasks: .noop, sleep: neverSleep)

        let local = coord.createLocalDocument(title: "Untitled document", parentID: nil, ownerUserID: user)
        let localScope = ReplicaScope(
            serverOrigin: client.serverOrigin, ownerUserID: user, org: "docs", documentID: local.id)
        let store = ReplicaStore(directory: replicaDir, ownershipStore: ownership)
        let restored = try XCTUnwrap(try store.restore(for: localScope))
        let ydoc = YDoc(clientID: 2)
        defer { ydoc.destroy() }
        try ydoc.applyUpdate(YUpdateDecoder.decode(restored.checkpoint), origin: .remote)
        let firstID = try XCTUnwrap(NativeBlockProjection.project(ydoc).blocks.first?.id)
        let update = try BlockNoteWriter(doc: ydoc).replaceText(block: firstID, range: 0..<0, with: "Local phone edit")
        let adapter = ReplicaSaveAdapter(store: store, scope: localScope)
        try adapter.record(
            NativeEditCommand(
                id: UUID(), baseRevision: 0, blockID: firstID, range: 0..<0, replacement: "Local phone edit"),
            update: update)
        try coord.enqueueReplica(adapter: adapter, title: "Phone Title", titleEdited: true)

        var record = creates.create(for: local.id)!
        record.syncedServerID = serverID
        record.postedTitle = "Untitled document"
        creates.save(record)

        let webBody = Data(
            """
            {"id":"\(serverID.uuidString.lowercased())","title":"Web Author Title",
             "content":"# Written on the web",
             "created_at":"2026-03-01T12:00:00Z","updated_at":"2026-03-02T12:00:00Z"}
            """.utf8)
        stubUsersMeThen(log: log) { request in
            if request.url?.absoluteString.hasSuffix("/config/") == true {
                return .init(
                    statusCode: 200, headers: [:], body: Data(#"{"RELEASE_VERSION":"6.0.0"}"#.utf8), error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: webBody, error: nil)
        }

        let relaunched = DocumentSaveCoordinator(
            client: client,
            draftStore: drafts,
            replicaStore: store,
            contentCache: contentCache,
            createStore: creates,
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            listCache: DocumentCacheStore(userDefaults: defaults),
            backgroundTasks: .noop, sleep: neverSleep)
        await relaunched.syncPendingDrafts()

        XCTAssertNil(creates.create(for: local.id))
        XCTAssertNotNil(relaunched.conflict(for: serverID), "conflicting server content must record a conflict")
        let serverScope = ReplicaScope(
            serverOrigin: client.serverOrigin, ownerUserID: user, org: "docs", documentID: serverID)
        let migrated = try XCTUnwrap(try store.restore(for: serverScope))
        XCTAssertFalse(migrated.updates.isEmpty, "user's local replica edits must survive under serverScope")
        XCTAssertEqual(log.count(ofMethod: "PATCH", urlContaining: serverID.uuidString.lowercased()), 0)
        XCTAssertEqual(drafts.draft(for: serverID)?.title, "Phone Title")
        XCTAssertEqual(
            drafts.draft(for: serverID)?.hasPendingTitleEdit, true,
            "a local rename made after checkpointing must stay pending through migration")
    }

    func testNativeLocalCreateEmptyBodyAdoptsServerAndRemovesLocalReplica() async throws {
        let log = RequestRecorder()
        let defaultsSuite = "NativeMigrationAdopt.\(UUID().uuidString)"
        suiteNames.append(defaultsSuite)
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        SignedInUserStore(userDefaults: defaults).remember(user)
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        ServerConfigStore(userDefaults: defaults).remember(
            ServerConfig(releaseVersion: "6.0.0", collaborationWsUrl: nil),
            forServerOrigin: client.serverOrigin)

        let replicaDir = cacheDirectory.appendingPathComponent("ReplicaDrafts", isDirectory: true)
        let ownership = ReplicaOwnershipStore(userDefaults: defaults)
        let drafts = PendingDraftStore(userDefaults: defaults, serverOrigin: "https://docs.example.org")
        let creates = PendingDocumentCreateStore(userDefaults: defaults)
        let coord = DocumentSaveCoordinator(
            client: client,
            draftStore: drafts,
            replicaStore: ReplicaStore(directory: replicaDir, ownershipStore: ownership),
            contentCache: DocumentContentCacheStore(directory: cacheDirectory),
            createStore: creates,
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            listCache: DocumentCacheStore(userDefaults: defaults),
            backgroundTasks: .noop, sleep: neverSleep)

        let local = coord.createLocalDocument(title: "Untitled document", parentID: nil, ownerUserID: user)
        let localScope = ReplicaScope(
            serverOrigin: client.serverOrigin, ownerUserID: user, org: "docs", documentID: local.id)
        var record = creates.create(for: local.id)!
        record.syncedServerID = serverID
        record.postedTitle = "Untitled document"
        creates.save(record)

        let webBody = Data(
            """
            {"id":"\(serverID.uuidString.lowercased())","title":"Renamed on web",
             "content":"# Written on the web",
             "created_at":"2026-03-01T12:00:00Z","updated_at":"2026-03-02T12:00:00Z"}
            """.utf8)
        stubUsersMeThen(log: log) { request in
            if request.url?.absoluteString.hasSuffix("/config/") == true {
                return .init(
                    statusCode: 200, headers: [:], body: Data(#"{"RELEASE_VERSION":"6.0.0"}"#.utf8), error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: webBody, error: nil)
        }

        let relaunched = DocumentSaveCoordinator(
            client: client,
            draftStore: drafts,
            replicaStore: ReplicaStore(directory: replicaDir, ownershipStore: ownership),
            contentCache: DocumentContentCacheStore(directory: cacheDirectory),
            createStore: creates,
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            listCache: DocumentCacheStore(userDefaults: defaults),
            backgroundTasks: .noop, sleep: neverSleep)
        await relaunched.syncPendingDrafts()

        XCTAssertNil(creates.create(for: local.id))
        XCTAssertNil(relaunched.conflict(for: serverID))
        let store = ReplicaStore(directory: replicaDir, ownershipStore: ownership)
        XCTAssertNil(try store.restore(for: localScope), "local replica must be removed after server adoption")
        await waitAndConfirmNever {
            log.count(ofMethod: "PATCH", urlContaining: self.serverID.uuidString.lowercased()) > 0
        }
    }

    func testNativeOfflineCreateEditAndGoOnlineSendsFullYjsStateThatIntegratesIntoEmptyServerYDoc() async throws {
        let defaultsSuite = "NativeOfflineE2E.\(UUID().uuidString)"
        suiteNames.append(defaultsSuite)
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        SignedInUserStore(userDefaults: defaults).remember(user)
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        ServerConfigStore(userDefaults: defaults).remember(
            ServerConfig(releaseVersion: "6.0.0", collaborationWsUrl: nil),
            forServerOrigin: client.serverOrigin)

        let replicaDir = cacheDirectory.appendingPathComponent("ReplicaDrafts", isDirectory: true)
        let ownership = ReplicaOwnershipStore(userDefaults: defaults)
        let drafts = PendingDraftStore(userDefaults: defaults, serverOrigin: "https://docs.example.org")
        let creates = PendingDocumentCreateStore(userDefaults: defaults)
        let deletes = PendingDocumentDeleteStore(userDefaults: defaults)
        let attachments = PendingAttachmentStore(
            userDefaults: defaults, directory: cacheDirectory.appendingPathComponent("Attachments", isDirectory: true))
        let contentCache = DocumentContentCacheStore(directory: cacheDirectory)
        let childrenCache = DocumentChildrenCacheStore(userDefaults: defaults)
        let listCache = DocumentCacheStore(userDefaults: defaults)
        let registry = NativeSessionRegistry()

        func makeCoordinator(isOffline: Bool) -> DocumentSaveCoordinator {
            let availability = OnlineAvailability(connectivity: nil, userDefaults: defaults)
            let coordinator = DocumentSaveCoordinator(
                client: client,
                draftStore: drafts,
                replicaStore: ReplicaStore(directory: replicaDir, ownershipStore: ownership),
                contentCache: contentCache,
                createStore: creates,
                deleteStore: deletes,
                attachmentStore: attachments,
                listCache: listCache,
                childrenCache: childrenCache,
                serverOrigin: client.serverOrigin,
                mediaCheckRetryInterval: .milliseconds(10),
                backgroundTasks: .noop, sleep: neverSleep)
            coordinator.nativeSessions = registry
            coordinator.nativeCommitInterval = .milliseconds(10)
            _ = availability
            _ = isOffline
            return coordinator
        }

        // Step 1: Create document offline and open it in NativeEditorSession to edit offline.
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.notConnectedToInternet))
        }
        let offlineCoord = makeCoordinator(isOffline: true)
        let localDoc = offlineCoord.createLocalDocument(title: "Offline E2E Title", parentID: nil, ownerUserID: user)
        let localScope = ReplicaScope(
            serverOrigin: client.serverOrigin, ownerUserID: user, org: "docs", documentID: localDoc.id)
        let viewModel = EditorViewModel(
            client: client, documentID: localDoc.id, title: "Offline E2E Title",
            saveCoordinator: offlineCoord,
            signedInUser: SignedInUserStore(userDefaults: defaults),
            contentCache: contentCache, childrenCache: childrenCache, listCache: listCache,
            availability: OnlineAvailability(connectivity: nil, userDefaults: defaults))
        let open = NativeEditorOpen()
        open.registry = registry
        await open.open(viewModel: viewModel, isOffline: true, canUpdate: true)
        guard case .native(let session) = open.route else {
            return XCTFail("expected native session for offline-created document")
        }
        session.textView.selectedRange = NSRange(location: 0, length: 0)
        session.input?.textViewDidChangeSelection(session.textView)
        session.textView.insertText("Hello offline world")
        await session.settle()
        open.flushPendingSave()
        open.close()
        await waitUntil {
            offlineCoord.isPendingCreate(documentID: localDoc.id) && drafts.draft(for: localDoc.id) != nil
        }

        // Step 2: Come online, run syncPendingDrafts(), and capture every Yjs PATCH byte.
        let capturedYjsUpdates = Locked<[Data]>([])
        let serverIDLower = serverID.uuidString.lowercased()
        stubUsersMeThen(log: RequestRecorder()) { request in
            let url = request.url?.absoluteString ?? ""
            let method = request.httpMethod ?? ""
            if url.hasSuffix("/config/") {
                return .init(
                    statusCode: 200, headers: [:], body: Data(#"{"RELEASE_VERSION":"6.0.0"}"#.utf8), error: nil)
            }
            if method == "POST", url.hasSuffix("/documents/") {
                let body = Data(
                    """
                    {"id":"\(serverIDLower)","title":"Offline E2E Title",
                     "abilities":{"update":true},"link_reach":"restricted","link_role":"reader",
                     "depth":1,"numchild":0,"path":"0001",
                     "created_at":"2026-03-01T12:00:00Z","updated_at":"2026-03-01T12:00:00Z"}
                    """.utf8)
                return .init(statusCode: 201, headers: [:], body: body, error: nil)
            }
            if method == "GET", url.contains("/collaboration/ydoc/") {
                let emptyDoc = YDoc(clientID: 99)
                defer { emptyDoc.destroy() }
                let emptyState = (try? YStateEncoder.encodeStateAsUpdate(emptyDoc))?.base64EncodedString() ?? ""
                return .init(
                    statusCode: 200, headers: ["Content-Type": "application/json"],
                    body: Data(#"{"doc":"\#(emptyState)"}"#.utf8), error: nil)
            }
            if method == "PATCH", url.contains("/collaboration/ydoc/") && url.contains(serverIDLower) {
                if let body = bodyData(from: request),
                    let json = try? JSONSerialization.jsonObject(with: body) as? [String: String],
                    let encoded = json["update"], let raw = Data(base64Encoded: encoded)
                {
                    capturedYjsUpdates.update { $0.append(raw) }
                }
                return .init(statusCode: 204, headers: [:], body: Data(), error: nil)
            }
            if method == "PATCH", url.contains("/documents/\(serverIDLower)/") {
                return .init(statusCode: 200, headers: [:], body: Data("{}".utf8), error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: Data("{}".utf8), error: nil)
        }

        let onlineCoord = makeCoordinator(isOffline: false)
        await onlineCoord.syncPendingDrafts()

        await waitUntil {
            let count = capturedYjsUpdates.value.count
            return creates.create(for: localDoc.id) == nil
                && count > 0
                && drafts.draft(for: self.serverID) == nil
        }

        let updates = capturedYjsUpdates.value
        XCTAssertFalse(updates.isEmpty, "migration must push full Yjs state via PATCH /collaboration/ydoc/")

        let serverDoc = YDoc(clientID: 100)
        defer { serverDoc.destroy() }
        for update in updates {
            try serverDoc.applyUpdate(YUpdateDecoder.decode(update), origin: .remote)
        }
        XCTAssertNil(
            serverDoc.store.pendingStructs,
            "full Yjs state applied to an empty server YDoc must not park structs as pendingStructs")
        XCTAssertNil(
            serverDoc.store.pendingDs,
            "full Yjs state applied to an empty server YDoc must not leave unapplied pendingDs")
        let projectedText = NativeBlockProjection.project(serverDoc).blocks
            .map { $0.block.runs.map(\.text).joined() }
            .joined(separator: "\n")
        XCTAssertTrue(
            projectedText.contains("Hello offline world"),
            "empty server YDoc must project offline typed text, got: \(projectedText)")
        let store = ReplicaStore(directory: replicaDir, ownershipStore: ownership)
        XCTAssertNil(try store.restore(for: localScope))
    }

    func testNativeOfflineCreateMigrationSendsTitleWhenPostOmitsTitle() async throws {
        let defaultsSuite = "NativeOfflineTitle.\(UUID().uuidString)"
        suiteNames.append(defaultsSuite)
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        SignedInUserStore(userDefaults: defaults).remember(user)
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        ServerConfigStore(userDefaults: defaults).remember(
            ServerConfig(releaseVersion: "6.0.0", collaborationWsUrl: nil),
            forServerOrigin: client.serverOrigin)

        let replicaDir = cacheDirectory.appendingPathComponent("ReplicaDrafts", isDirectory: true)
        let ownership = ReplicaOwnershipStore(userDefaults: defaults)
        let drafts = PendingDraftStore(userDefaults: defaults, serverOrigin: "https://docs.example.org")
        let creates = PendingDocumentCreateStore(userDefaults: defaults)
        let store = ReplicaStore(directory: replicaDir, ownershipStore: ownership)
        let coord = DocumentSaveCoordinator(
            client: client,
            draftStore: drafts,
            replicaStore: store,
            contentCache: DocumentContentCacheStore(directory: cacheDirectory),
            createStore: creates,
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            listCache: DocumentCacheStore(userDefaults: defaults),
            backgroundTasks: .noop, sleep: neverSleep)

        let localDoc = coord.createLocalDocument(
            title: "Offline Created Title", parentID: nil, ownerUserID: user, seedMarkdown: "Seed body")
        let serverIDLower = serverID.uuidString.lowercased()
        let userLower = user.uuidString.lowercased()
        let patchedTitles = Locked<[String]>([])

        MockURLProtocol.stubHandler = { request in
            let url = request.url?.absoluteString ?? ""
            let method = request.httpMethod ?? "GET"
            if url.hasSuffix("users/me/") {
                return .init(
                    statusCode: 200, headers: [:], body: Data("{\"id\":\"\(userLower)\"}".utf8), error: nil)
            }
            if url.hasSuffix("/config/") {
                return .init(
                    statusCode: 200, headers: [:], body: Data(#"{"RELEASE_VERSION":"6.0.0"}"#.utf8), error: nil)
            }
            if method == "POST", url.hasSuffix("/documents/") {
                let body = Data(
                    """
                    {"id":"\(serverIDLower)","title":null,
                     "abilities":{"update":true},"link_reach":"restricted","link_role":"reader",
                     "depth":1,"numchild":0,"path":"0001",
                     "created_at":"2026-03-01T12:00:00Z","updated_at":"2026-03-01T12:00:00Z"}
                    """.utf8)
                return .init(statusCode: 201, headers: [:], body: body, error: nil)
            }
            if method == "PATCH", url.contains("/collaboration/ydoc/") && url.contains(serverIDLower) {
                return .init(statusCode: 204, headers: [:], body: Data(), error: nil)
            }
            if method == "PATCH", url.contains("/documents/\(serverIDLower)/") {
                if let body = bodyData(from: request),
                    let json = try? JSONSerialization.jsonObject(with: body) as? [String: String],
                    let title = json["title"]
                {
                    patchedTitles.update { $0.append(title) }
                }
                return .init(statusCode: 200, headers: [:], body: Data("{}".utf8), error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: Data("{}".utf8), error: nil)
        }

        await coord.syncPendingDrafts()
        await waitUntil {
            creates.create(for: localDoc.id) == nil && drafts.draft(for: self.serverID) == nil
        }

        XCTAssertEqual(
            patchedTitles.value, ["Offline Created Title"],
            "a migrated offline document whose POST omitted the title must still PATCH its title")
        XCTAssertEqual(coord.knownServerTitle(documentID: serverID), "Offline Created Title")
    }

    func testNativeRevivedLocalDocumentWithSeedMarkdownSendsFullYjsStateWithoutEdits() async throws {
        let defaultsSuite = "NativeRevivedSeed.\(UUID().uuidString)"
        suiteNames.append(defaultsSuite)
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        SignedInUserStore(userDefaults: defaults).remember(user)
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        ServerConfigStore(userDefaults: defaults).remember(
            ServerConfig(releaseVersion: "6.0.0", collaborationWsUrl: nil),
            forServerOrigin: client.serverOrigin)

        let replicaDir = cacheDirectory.appendingPathComponent("ReplicaDrafts", isDirectory: true)
        let ownership = ReplicaOwnershipStore(userDefaults: defaults)
        let drafts = PendingDraftStore(userDefaults: defaults, serverOrigin: "https://docs.example.org")
        let creates = PendingDocumentCreateStore(userDefaults: defaults)
        let store = ReplicaStore(directory: replicaDir, ownershipStore: ownership)
        let coord = DocumentSaveCoordinator(
            client: client,
            draftStore: drafts,
            replicaStore: store,
            contentCache: DocumentContentCacheStore(directory: cacheDirectory),
            createStore: creates,
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            listCache: DocumentCacheStore(userDefaults: defaults),
            backgroundTasks: .noop, sleep: neverSleep)

        // Simulates reviveAsLocalDocument seeding non-empty markdown into checkpoint with outbox: [].
        let localDoc = coord.createLocalDocument(
            title: "Revived Title", parentID: nil, ownerUserID: user,
            seedMarkdown: "Carried body from deleted doc")

        let capturedYjsUpdates = Locked<[Data]>([])
        let serverIDLower = serverID.uuidString.lowercased()
        stubUsersMeThen(log: RequestRecorder()) { request in
            let url = request.url?.absoluteString ?? ""
            let method = request.httpMethod ?? ""
            if url.hasSuffix("/config/") {
                return .init(
                    statusCode: 200, headers: [:], body: Data(#"{"RELEASE_VERSION":"6.0.0"}"#.utf8), error: nil)
            }
            if method == "POST", url.hasSuffix("/documents/") {
                let body = Data(
                    """
                    {"id":"\(serverIDLower)","title":"Revived Title",
                     "abilities":{"update":true},"link_reach":"restricted","link_role":"reader",
                     "depth":1,"numchild":0,"path":"0001",
                     "created_at":"2026-03-01T12:00:00Z","updated_at":"2026-03-01T12:00:00Z"}
                    """.utf8)
                return .init(statusCode: 201, headers: [:], body: body, error: nil)
            }
            if method == "PATCH", url.contains("/collaboration/ydoc/") && url.contains(serverIDLower) {
                if let body = bodyData(from: request),
                    let json = try? JSONSerialization.jsonObject(with: body) as? [String: String],
                    let encoded = json["update"], let raw = Data(base64Encoded: encoded)
                {
                    capturedYjsUpdates.update { $0.append(raw) }
                }
                return .init(statusCode: 204, headers: [:], body: Data(), error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: Data("{}".utf8), error: nil)
        }

        await coord.syncPendingDrafts()
        await waitUntil {
            let count = capturedYjsUpdates.value.count
            return creates.create(for: localDoc.id) == nil && count > 0 && drafts.draft(for: self.serverID) == nil
        }

        let updates = capturedYjsUpdates.value
        let serverDoc = YDoc(clientID: 101)
        defer { serverDoc.destroy() }
        for update in updates {
            try serverDoc.applyUpdate(YUpdateDecoder.decode(update), origin: .remote)
        }
        XCTAssertNil(serverDoc.store.pendingStructs)
        XCTAssertNil(serverDoc.store.pendingDs)
        let projectedText = NativeBlockProjection.project(serverDoc).blocks
            .map { $0.block.runs.map(\.text).joined() }
            .joined(separator: "\n")
        XCTAssertTrue(projectedText.contains("Carried body from deleted doc"))
    }

    func testNativeLocalCreateAdoptServerResumesCrashSafelyViaOwnershipMarkerWithoutServerReplica() async throws {
        let log = RequestRecorder()
        let defaultsSuite = "NativeAdoptCrashSafe.\(UUID().uuidString)"
        suiteNames.append(defaultsSuite)
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        SignedInUserStore(userDefaults: defaults).remember(user)
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        ServerConfigStore(userDefaults: defaults).remember(
            ServerConfig(releaseVersion: "6.0.0", collaborationWsUrl: nil),
            forServerOrigin: client.serverOrigin)

        let replicaDir = cacheDirectory.appendingPathComponent("ReplicaDrafts", isDirectory: true)
        let ownership = ReplicaOwnershipStore(userDefaults: defaults)
        let drafts = PendingDraftStore(userDefaults: defaults, serverOrigin: "https://docs.example.org")
        let creates = PendingDocumentCreateStore(userDefaults: defaults)
        let store = ReplicaStore(directory: replicaDir, ownershipStore: ownership)
        let coord = DocumentSaveCoordinator(
            client: client,
            draftStore: drafts,
            replicaStore: store,
            contentCache: DocumentContentCacheStore(directory: cacheDirectory),
            createStore: creates,
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            listCache: DocumentCacheStore(userDefaults: defaults),
            backgroundTasks: .noop, sleep: neverSleep)

        let local = coord.createLocalDocument(title: "Untitled document", parentID: nil, ownerUserID: user)
        let localScope = ReplicaScope(
            serverOrigin: client.serverOrigin, ownerUserID: user, org: "docs", documentID: local.id)
        let serverScope = ReplicaScope(
            serverOrigin: client.serverOrigin, ownerUserID: user, org: "docs", documentID: serverID)

        // Simulate crash window on resume: checkpointed create still exists and local replica exists,
        // even if local PendingDraft was already dropped before cleanup finished.
        var record = try XCTUnwrap(creates.create(for: local.id))
        record.syncedServerID = serverID
        record.postedTitle = "Untitled document"
        creates.save(record)
        drafts.remove(documentID: local.id)

        let webBody = Data(
            """
            {"id":"\(serverID.uuidString.lowercased())","title":"Web Author",
             "content":"# Web Content",
             "created_at":"2026-03-01T12:00:00Z","updated_at":"2026-03-02T12:00:00Z"}
            """.utf8)
        stubUsersMeThen(log: log) { request in
            if request.url?.absoluteString.hasSuffix("/config/") == true {
                return .init(
                    statusCode: 200, headers: [:], body: Data(#"{"RELEASE_VERSION":"6.0.0"}"#.utf8), error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: webBody, error: nil)
        }

        let relaunched = DocumentSaveCoordinator(
            client: client,
            draftStore: drafts,
            replicaStore: store,
            contentCache: DocumentContentCacheStore(directory: cacheDirectory),
            createStore: creates,
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            listCache: DocumentCacheStore(userDefaults: defaults),
            backgroundTasks: .noop, sleep: neverSleep)
        await relaunched.syncPendingDrafts()

        XCTAssertNil(creates.create(for: local.id))
        XCTAssertNil(try store.restore(for: localScope), "local replica must be cleaned up")
        XCTAssertNil(try store.restore(for: serverScope), "adopting server must never leave an empty server replica")
        XCTAssertEqual(ownership.owner(documentID: serverID, serverOrigin: client.serverOrigin), .none)
        XCTAssertNil(drafts.draft(for: serverID))
        await waitAndConfirmNever {
            log.count(ofMethod: "PATCH", urlContaining: self.serverID.uuidString.lowercased()) > 0
        }
    }

    /// Path A: POST checkpoints `syncedServerID = serverID`, then before migration runs
    /// the user opens and closes `serverID` online against the empty server YDoc.
    /// Opening `serverID` must not seed/own an empty server replica, and subsequent
    /// migration must push the local full Yjs state so offline content arrives on server.
    func testCheckpointedCreatePathAOpenAndCloseServerIDBeforeMigrationPreservesAndSyncsLocalContent() async throws {
        let defaultsSuite = "NativePathACheckpoint.\(UUID().uuidString)"
        suiteNames.append(defaultsSuite)
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        SignedInUserStore(userDefaults: defaults).remember(user)
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        ServerConfigStore(userDefaults: defaults).remember(
            ServerConfig(releaseVersion: "6.0.0", collaborationWsUrl: nil),
            forServerOrigin: client.serverOrigin)

        let replicaDir = cacheDirectory.appendingPathComponent("ReplicaDrafts", isDirectory: true)
        let ownership = ReplicaOwnershipStore(userDefaults: defaults)
        let drafts = PendingDraftStore(userDefaults: defaults, serverOrigin: "https://docs.example.org")
        let creates = PendingDocumentCreateStore(userDefaults: defaults)
        let deletes = PendingDocumentDeleteStore(userDefaults: defaults)
        let attachments = PendingAttachmentStore(
            userDefaults: defaults, directory: cacheDirectory.appendingPathComponent("Attachments", isDirectory: true))
        let contentCache = DocumentContentCacheStore(directory: cacheDirectory)
        let childrenCache = DocumentChildrenCacheStore(userDefaults: defaults)
        let listCache = DocumentCacheStore(userDefaults: defaults)
        let registry = NativeSessionRegistry()

        func makeCoordinator() -> DocumentSaveCoordinator {
            let coordinator = DocumentSaveCoordinator(
                client: client,
                draftStore: drafts,
                replicaStore: ReplicaStore(directory: replicaDir, ownershipStore: ownership),
                contentCache: contentCache,
                createStore: creates,
                deleteStore: deletes,
                attachmentStore: attachments,
                listCache: listCache,
                childrenCache: childrenCache,
                serverOrigin: client.serverOrigin,
                mediaCheckRetryInterval: .milliseconds(10),
                backgroundTasks: .noop, sleep: neverSleep)
            coordinator.nativeSessions = registry
            coordinator.nativeCommitInterval = .milliseconds(10)
            return coordinator
        }

        // 1. Author offline in localID.
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.notConnectedToInternet))
        }
        let offlineCoord = makeCoordinator()
        let localDoc = offlineCoord.createLocalDocument(title: "Path A Title", parentID: nil, ownerUserID: user)
        let localScope = ReplicaScope(
            serverOrigin: client.serverOrigin, ownerUserID: user, org: "docs", documentID: localDoc.id)
        let serverScope = ReplicaScope(
            serverOrigin: client.serverOrigin, ownerUserID: user, org: "docs", documentID: serverID)
        let localModel = EditorViewModel(
            client: client, documentID: localDoc.id, title: "Path A Title",
            saveCoordinator: offlineCoord,
            signedInUser: SignedInUserStore(userDefaults: defaults),
            contentCache: contentCache, childrenCache: childrenCache, listCache: listCache,
            availability: OnlineAvailability(connectivity: nil, userDefaults: defaults))
        let localOpen = NativeEditorOpen()
        localOpen.registry = registry
        await localOpen.open(viewModel: localModel, isOffline: true, canUpdate: true)
        guard case .native(let localSession) = localOpen.route else {
            return XCTFail("expected native session for local document")
        }
        localSession.textView.selectedRange = NSRange(location: 0, length: 0)
        localSession.input?.textViewDidChangeSelection(localSession.textView)
        localSession.textView.insertText("Path A offline work")
        await localSession.settle()
        localOpen.flushPendingSave()
        localOpen.close()
        await waitUntil { drafts.draft(for: localDoc.id) != nil }

        // 2. Simulate POST checkpointed `syncedServerID = serverID` before migration ran.
        var record = try XCTUnwrap(creates.create(for: localDoc.id))
        record.syncedServerID = serverID
        record.postedTitle = "Path A Title"
        creates.save(record)

        // 3. Relaunch online and open `serverID` before migration runs.
        let capturedYjsUpdates = Locked<[Data]>([])
        let serverIDLower = serverID.uuidString.lowercased()
        let ownerLower = user.uuidString.lowercased()
        MockURLProtocol.stubHandler = { request in
            let url = request.url?.absoluteString ?? ""
            let method = request.httpMethod ?? ""
            if url.hasSuffix("/users/me/") {
                return .init(statusCode: 200, headers: [:], body: Data(#"{"id":"\#(ownerLower)"}"#.utf8), error: nil)
            }
            if url.hasSuffix("/config/") {
                return .init(
                    statusCode: 200, headers: [:], body: Data(#"{"RELEASE_VERSION":"6.0.0"}"#.utf8), error: nil)
            }
            if url.contains("/collaboration/ydoc/") && method == "GET" {
                let emptyDoc = YDoc(clientID: 99)
                defer { emptyDoc.destroy() }
                let emptyState = (try? YStateEncoder.encodeStateAsUpdate(emptyDoc))?.base64EncodedString() ?? ""
                return .init(
                    statusCode: 200, headers: ["Content-Type": "application/json"],
                    body: Data(#"{"doc":"\#(emptyState)"}"#.utf8), error: nil)
            }
            if url.contains("/collaboration/ydoc/") && method == "PATCH" && url.contains(serverIDLower) {
                if let body = bodyData(from: request),
                    let json = try? JSONSerialization.jsonObject(with: body) as? [String: String],
                    let encoded = json["update"], let raw = Data(base64Encoded: encoded)
                {
                    capturedYjsUpdates.update { $0.append(raw) }
                }
                return .init(statusCode: 204, headers: [:], body: Data(), error: nil)
            }
            if method == "GET", url.contains("formatted-content") {
                return .init(
                    statusCode: 200, headers: [:],
                    body: Data(
                        """
                        {"id":"\(serverIDLower)","title":"Path A Title","content":"",
                         "created_at":"2026-03-01T12:00:00Z","updated_at":"2026-03-01T12:00:00Z"}
                        """.utf8), error: nil)
            }
            if method == "GET", url.hasSuffix("/\(serverIDLower)/") {
                return .init(
                    statusCode: 200, headers: [:],
                    body: Data(
                        """
                        {"id":"\(serverIDLower)","title":"Path A Title",
                         "abilities":{"update":true},"link_reach":"restricted","link_role":"reader",
                         "depth":1,"numchild":0,"path":"0001",
                         "created_at":"2026-03-01T12:00:00Z","updated_at":"2026-03-01T12:00:00Z"}
                        """.utf8), error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: Data("{}".utf8), error: nil)
        }

        let onlineCoord = makeCoordinator()
        let serverModel = EditorViewModel(
            client: client, documentID: serverID, title: "Path A Title",
            saveCoordinator: onlineCoord,
            signedInUser: SignedInUserStore(userDefaults: defaults),
            contentCache: contentCache, childrenCache: childrenCache, listCache: listCache,
            availability: OnlineAvailability(connectivity: nil, userDefaults: defaults))
        let serverOpen = NativeEditorOpen()
        serverOpen.registry = registry
        await serverOpen.open(viewModel: serverModel, isOffline: false, canUpdate: true)

        let store = ReplicaStore(directory: replicaDir, ownershipStore: ownership)
        XCTAssertNil(
            try store.manifest(for: serverScope),
            "opening checkpointed serverID must not seed a server replica")
        XCTAssertEqual(
            onlineCoord.nativeOwnership(documentID: serverID), .none,
            "opening checkpointed serverID must not mark ownership for serverID")

        // 4. Close the serverID editor and run migration.
        serverOpen.close()
        await onlineCoord.syncPendingDrafts()

        await waitUntil {
            creates.create(for: localDoc.id) == nil
                && !capturedYjsUpdates.value.isEmpty
                && drafts.draft(for: self.serverID) == nil
        }

        let serverDoc = YDoc(clientID: 102)
        defer { serverDoc.destroy() }
        for update in capturedYjsUpdates.value {
            try serverDoc.applyUpdate(YUpdateDecoder.decode(update), origin: .remote)
        }
        XCTAssertNil(serverDoc.store.pendingStructs)
        XCTAssertNil(serverDoc.store.pendingDs)
        let projectedText = NativeBlockProjection.project(serverDoc).blocks
            .map { $0.block.runs.map(\.text).joined() }
            .joined(separator: "\n")
        XCTAssertTrue(
            projectedText.contains("Path A offline work"),
            "migration after closing serverID must deliver offline content, got: \(projectedText)")
        XCTAssertNil(try store.restore(for: localScope))
    }

    /// Path B: Crash inside `migrateLocalReplica` after `ownershipStore.mark(destinationScope)`
    /// and before `switchManifest`. On relaunch, opening `serverID` must keep the ownership
    /// marker (refuse `clearNativeOwnership` and stay read-only) so it never seeds an empty
    /// `serverScope` replica, and closing + migrating delivers the offline content.
    func testCheckpointedCreatePathBCrashInsideMigrateLocalReplicaAfterMarkingOwnershipRecoversAndSyncsLocalContent()
        async throws
    {
        enum SimulatedCrash: Error { case interrupted }
        let defaultsSuite = "NativePathBCheckpointed.\(UUID().uuidString)"
        suiteNames.append(defaultsSuite)
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        SignedInUserStore(userDefaults: defaults).remember(user)
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        ServerConfigStore(userDefaults: defaults).remember(
            ServerConfig(releaseVersion: "6.0.0", collaborationWsUrl: nil),
            forServerOrigin: client.serverOrigin)

        let replicaDir = cacheDirectory.appendingPathComponent("ReplicaDrafts", isDirectory: true)
        let ownership = ReplicaOwnershipStore(userDefaults: defaults)
        let drafts = PendingDraftStore(userDefaults: defaults, serverOrigin: "https://docs.example.org")
        let creates = PendingDocumentCreateStore(userDefaults: defaults)
        let deletes = PendingDocumentDeleteStore(userDefaults: defaults)
        let attachments = PendingAttachmentStore(
            userDefaults: defaults, directory: cacheDirectory.appendingPathComponent("Attachments", isDirectory: true))
        let contentCache = DocumentContentCacheStore(directory: cacheDirectory)
        let childrenCache = DocumentChildrenCacheStore(userDefaults: defaults)
        let listCache = DocumentCacheStore(userDefaults: defaults)
        let registry = NativeSessionRegistry()

        func makeCoordinator(store: ReplicaStore) -> DocumentSaveCoordinator {
            let coordinator = DocumentSaveCoordinator(
                client: client,
                draftStore: drafts,
                replicaStore: store,
                contentCache: contentCache,
                createStore: creates,
                deleteStore: deletes,
                attachmentStore: attachments,
                listCache: listCache,
                childrenCache: childrenCache,
                serverOrigin: client.serverOrigin,
                mediaCheckRetryInterval: .milliseconds(10),
                backgroundTasks: .noop, sleep: neverSleep)
            coordinator.nativeSessions = registry
            coordinator.nativeCommitInterval = .milliseconds(10)
            return coordinator
        }

        // 1. Author offline in localID.
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.notConnectedToInternet))
        }
        let offlineCoord = makeCoordinator(store: ReplicaStore(directory: replicaDir, ownershipStore: ownership))
        let localDoc = offlineCoord.createLocalDocument(title: "Path B Title", parentID: nil, ownerUserID: user)
        let localScope = ReplicaScope(
            serverOrigin: client.serverOrigin, ownerUserID: user, org: "docs", documentID: localDoc.id)
        let serverScope = ReplicaScope(
            serverOrigin: client.serverOrigin, ownerUserID: user, org: "docs", documentID: serverID)
        let localModel = EditorViewModel(
            client: client, documentID: localDoc.id, title: "Path B Title",
            saveCoordinator: offlineCoord,
            signedInUser: SignedInUserStore(userDefaults: defaults),
            contentCache: contentCache, childrenCache: childrenCache, listCache: listCache,
            availability: OnlineAvailability(connectivity: nil, userDefaults: defaults))
        let localOpen = NativeEditorOpen()
        localOpen.registry = registry
        await localOpen.open(viewModel: localModel, isOffline: true, canUpdate: true)
        guard case .native(let localSession) = localOpen.route else {
            return XCTFail("expected native session for local document")
        }
        localSession.textView.selectedRange = NSRange(location: 0, length: 0)
        localSession.input?.textViewDidChangeSelection(localSession.textView)
        localSession.textView.insertText("Path B offline work")
        await localSession.settle()
        localOpen.flushPendingSave()
        localOpen.close()
        await waitUntil { drafts.draft(for: localDoc.id) != nil }

        // 2. Checkpoint `syncedServerID = serverID`, then crash inside `migrateLocalReplica`
        // after `ownershipStore.mark(destinationScope)` and before `switchManifest`.
        var record = try XCTUnwrap(creates.create(for: localDoc.id))
        record.syncedServerID = serverID
        record.postedTitle = "Path B Title"
        creates.save(record)

        let capturedYjsUpdates = Locked<[Data]>([])
        let serverIDLower = serverID.uuidString.lowercased()
        let ownerLower = user.uuidString.lowercased()
        MockURLProtocol.stubHandler = { request in
            let url = request.url?.absoluteString ?? ""
            let method = request.httpMethod ?? ""
            if url.hasSuffix("/users/me/") {
                return .init(statusCode: 200, headers: [:], body: Data(#"{"id":"\#(ownerLower)"}"#.utf8), error: nil)
            }
            if url.hasSuffix("/config/") {
                return .init(
                    statusCode: 200, headers: [:], body: Data(#"{"RELEASE_VERSION":"6.0.0"}"#.utf8), error: nil)
            }
            if url.contains("/collaboration/ydoc/") && method == "GET" {
                let emptyDoc = YDoc(clientID: 99)
                defer { emptyDoc.destroy() }
                let emptyState = (try? YStateEncoder.encodeStateAsUpdate(emptyDoc))?.base64EncodedString() ?? ""
                return .init(
                    statusCode: 200, headers: ["Content-Type": "application/json"],
                    body: Data(#"{"doc":"\#(emptyState)"}"#.utf8), error: nil)
            }
            if url.contains("/collaboration/ydoc/") && method == "PATCH" && url.contains(serverIDLower) {
                if let body = bodyData(from: request),
                    let json = try? JSONSerialization.jsonObject(with: body) as? [String: String],
                    let encoded = json["update"], let raw = Data(base64Encoded: encoded)
                {
                    capturedYjsUpdates.update { $0.append(raw) }
                }
                return .init(statusCode: 204, headers: [:], body: Data(), error: nil)
            }
            if method == "GET", url.contains("formatted-content") {
                return .init(
                    statusCode: 200, headers: [:],
                    body: Data(
                        """
                        {"id":"\(serverIDLower)","title":"Path B Title","content":"",
                         "created_at":"2026-03-01T12:00:00Z","updated_at":"2026-03-01T12:00:00Z"}
                        """.utf8), error: nil)
            }
            if method == "GET", url.hasSuffix("/\(serverIDLower)/") {
                return .init(
                    statusCode: 200, headers: [:],
                    body: Data(
                        """
                        {"id":"\(serverIDLower)","title":"Path B Title",
                         "abilities":{"update":true},"link_reach":"restricted","link_role":"reader",
                         "depth":1,"numchild":0,"path":"0001",
                         "created_at":"2026-03-01T12:00:00Z","updated_at":"2026-03-01T12:00:00Z"}
                        """.utf8), error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: Data("{}".utf8), error: nil)
        }

        let crashingStore = ReplicaStore(directory: replicaDir, ownershipStore: ownership) { operation, boundary in
            if operation == .create, boundary == .payloadWritten {
                throw SimulatedCrash.interrupted
            }
        }
        let crashingCoord = makeCoordinator(store: crashingStore)
        await crashingCoord.syncPendingDrafts()

        let healthyStore = ReplicaStore(directory: replicaDir, ownershipStore: ownership)
        XCTAssertEqual(
            ownership.owner(documentID: serverID, serverOrigin: client.serverOrigin),
            .owned(serverScope),
            "crash occurred after marking destination ownership")
        XCTAssertNil(try healthyStore.manifest(for: serverScope), "crash occurred before switching server manifest")
        XCTAssertNotNil(try healthyStore.manifest(for: localScope), "local replica remains intact")
        XCTAssertNotNil(creates.create(for: localDoc.id), "pending create record remains intact")
        XCTAssertTrue(capturedYjsUpdates.value.isEmpty)

        // 3. Relaunch and open `serverID` before migration completes: must stay read-only and keep marker.
        let relaunchedCoord = makeCoordinator(store: healthyStore)
        let serverModel = EditorViewModel(
            client: client, documentID: serverID, title: "Path B Title",
            saveCoordinator: relaunchedCoord,
            signedInUser: SignedInUserStore(userDefaults: defaults),
            contentCache: contentCache, childrenCache: childrenCache, listCache: listCache,
            availability: OnlineAvailability(connectivity: nil, userDefaults: defaults))
        let serverOpen = NativeEditorOpen()
        serverOpen.registry = registry
        await serverOpen.open(viewModel: serverModel, isOffline: false, canUpdate: true)

        guard case .preservedUnavailable = serverOpen.route else {
            return XCTFail("checkpointed serverID with ownership marker and no manifest must stay read-only")
        }
        XCTAssertEqual(
            ownership.owner(documentID: serverID, serverOrigin: client.serverOrigin),
            .owned(serverScope),
            "clearNativeOwnership must not clear serverID ownership while create is checkpointed")
        XCTAssertNil(
            try healthyStore.manifest(for: serverScope),
            "must not seed an empty serverScope replica over checkpointed create")

        // 4. Close and migrate: local full state is migrated and sent to server.
        serverOpen.close()
        await relaunchedCoord.syncPendingDrafts()

        await waitUntil {
            creates.create(for: localDoc.id) == nil
                && !capturedYjsUpdates.value.isEmpty
                && drafts.draft(for: self.serverID) == nil
        }

        let serverDoc = YDoc(clientID: 103)
        defer { serverDoc.destroy() }
        for update in capturedYjsUpdates.value {
            try serverDoc.applyUpdate(YUpdateDecoder.decode(update), origin: .remote)
        }
        XCTAssertNil(serverDoc.store.pendingStructs)
        XCTAssertNil(serverDoc.store.pendingDs)
        let projectedText = NativeBlockProjection.project(serverDoc).blocks
            .map { $0.block.runs.map(\.text).joined() }
            .joined(separator: "\n")
        XCTAssertTrue(
            projectedText.contains("Path B offline work"),
            "migration after Path B recovery must deliver offline content, got: \(projectedText)")
        XCTAssertNil(try healthyStore.restore(for: localScope))
    }

    /// Even if an empty unmigrated `serverScope` manifest is already on disk while `localScope`
    /// still holds unsent work, migration must not trust that empty manifest or delete `localScope`:
    /// it replaces it with `localScope`'s full Yjs state and sends the offline work.
    func testMigrateNativeCreatedDocumentReplacesEmptyUnmigratedServerReplicaAndPreservesLocalWork() async throws {
        let defaultsSuite = "NativeEmptyServerManifest.\(UUID().uuidString)"
        suiteNames.append(defaultsSuite)
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        SignedInUserStore(userDefaults: defaults).remember(user)
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        ServerConfigStore(userDefaults: defaults).remember(
            ServerConfig(releaseVersion: "6.0.0", collaborationWsUrl: nil),
            forServerOrigin: client.serverOrigin)

        let replicaDir = cacheDirectory.appendingPathComponent("ReplicaDrafts", isDirectory: true)
        let ownership = ReplicaOwnershipStore(userDefaults: defaults)
        let drafts = PendingDraftStore(userDefaults: defaults, serverOrigin: "https://docs.example.org")
        let creates = PendingDocumentCreateStore(userDefaults: defaults)
        let store = ReplicaStore(directory: replicaDir, ownershipStore: ownership)
        let coord = DocumentSaveCoordinator(
            client: client,
            draftStore: drafts,
            replicaStore: store,
            contentCache: DocumentContentCacheStore(directory: cacheDirectory),
            createStore: creates,
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            listCache: DocumentCacheStore(userDefaults: defaults),
            backgroundTasks: .noop, sleep: neverSleep)

        let localDoc = coord.createLocalDocument(
            title: "Offline Seed", parentID: nil, ownerUserID: user, seedMarkdown: "Must survive empty server replica")
        var record = try XCTUnwrap(creates.create(for: localDoc.id))
        record.syncedServerID = serverID
        creates.save(record)

        // Simulate a stray empty unmigrated serverScope replica on disk.
        let serverScope = ReplicaScope(
            serverOrigin: client.serverOrigin, ownerUserID: user, org: "docs", documentID: serverID)
        _ = try store.create(
            for: serverScope, checkpoint: MarkdownYjs.encode(markdown: "", serverOrigin: client.serverOrigin))

        let capturedYjsUpdates = Locked<[Data]>([])
        let serverIDLower = serverID.uuidString.lowercased()
        let ownerLower = user.uuidString.lowercased()
        MockURLProtocol.stubHandler = { request in
            let url = request.url?.absoluteString ?? ""
            let method = request.httpMethod ?? ""
            if url.hasSuffix("/users/me/") {
                return .init(statusCode: 200, headers: [:], body: Data(#"{"id":"\#(ownerLower)"}"#.utf8), error: nil)
            }
            if url.hasSuffix("/config/") {
                return .init(
                    statusCode: 200, headers: [:], body: Data(#"{"RELEASE_VERSION":"6.0.0"}"#.utf8), error: nil)
            }
            if url.contains("/collaboration/ydoc/") && method == "PATCH" && url.contains(serverIDLower) {
                if let body = bodyData(from: request),
                    let json = try? JSONSerialization.jsonObject(with: body) as? [String: String],
                    let encoded = json["update"], let raw = Data(base64Encoded: encoded)
                {
                    capturedYjsUpdates.update { $0.append(raw) }
                }
                return .init(statusCode: 204, headers: [:], body: Data(), error: nil)
            }
            if method == "GET", url.contains("formatted-content") {
                return .init(
                    statusCode: 200, headers: [:],
                    body: Data(
                        """
                        {"id":"\(serverIDLower)","title":"Offline Seed","content":"",
                         "created_at":"2026-03-01T12:00:00Z","updated_at":"2026-03-01T12:00:00Z"}
                        """.utf8), error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: Data("{}".utf8), error: nil)
        }

        let relaunched = DocumentSaveCoordinator(
            client: client,
            draftStore: drafts,
            replicaStore: store,
            contentCache: DocumentContentCacheStore(directory: cacheDirectory),
            createStore: creates,
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            listCache: DocumentCacheStore(userDefaults: defaults),
            backgroundTasks: .noop, sleep: neverSleep)
        await relaunched.syncPendingDrafts()

        await waitUntil {
            creates.create(for: localDoc.id) == nil
                && !capturedYjsUpdates.value.isEmpty
                && drafts.draft(for: self.serverID) == nil
        }

        let serverDoc = YDoc(clientID: 104)
        defer { serverDoc.destroy() }
        for update in capturedYjsUpdates.value {
            try serverDoc.applyUpdate(YUpdateDecoder.decode(update), origin: .remote)
        }
        XCTAssertNil(serverDoc.store.pendingStructs)
        let projectedText = NativeBlockProjection.project(serverDoc).blocks
            .map { $0.block.runs.map(\.text).joined() }
            .joined(separator: "\n")
        XCTAssertTrue(projectedText.contains("Must survive empty server replica"))
    }

    /// R3-1 (Trace A): a crash inside `willAdoptServer` after removing drafts and `localScope`
    /// before clearing `serverScope` ownership and `PendingDocumentCreate` must clear the stale
    /// ownership marker, complete migration, and let `clearNativeOwnership` + reopen succeed.
    func testManifestLessServerOwnershipMarkerCompletesMigrationAndUnblocksOpen() async throws {
        let defaultsSuite = "NativeManifestLessServerMarker.\(UUID().uuidString)"
        suiteNames.append(defaultsSuite)
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        SignedInUserStore(userDefaults: defaults).remember(user)
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        ServerConfigStore(userDefaults: defaults).remember(
            ServerConfig(releaseVersion: "6.0.0", collaborationWsUrl: nil),
            forServerOrigin: client.serverOrigin)

        let replicaDir = cacheDirectory.appendingPathComponent("ReplicaDrafts", isDirectory: true)
        let ownership = ReplicaOwnershipStore(userDefaults: defaults)
        let drafts = PendingDraftStore(userDefaults: defaults, serverOrigin: "https://docs.example.org")
        let creates = PendingDocumentCreateStore(userDefaults: defaults)
        let contentCache = DocumentContentCacheStore(directory: cacheDirectory)
        let childrenCache = DocumentChildrenCacheStore(userDefaults: defaults)
        let listCache = DocumentCacheStore(userDefaults: defaults)
        let store = ReplicaStore(directory: replicaDir, ownershipStore: ownership)

        func makeCoordinator() -> DocumentSaveCoordinator {
            let coordinator = DocumentSaveCoordinator(
                client: client,
                draftStore: drafts,
                replicaStore: store,
                contentCache: contentCache,
                createStore: creates,
                deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
                listCache: listCache,
                childrenCache: childrenCache,
                serverOrigin: client.serverOrigin,
                backgroundTasks: .noop, sleep: neverSleep)
            return coordinator
        }

        let initial = makeCoordinator()
        let localDoc = initial.createLocalDocument(title: "Adopted Title", parentID: nil, ownerUserID: user)
        var record = try XCTUnwrap(creates.create(for: localDoc.id))
        record.syncedServerID = serverID
        creates.save(record)

        // Simulate crash inside `willAdoptServer`: local/server drafts and `localScope` replica
        // are already gone, while `serverScope` ownership marker and the checkpointed record remain.
        let localScope = ReplicaScope(
            serverOrigin: client.serverOrigin, ownerUserID: user, org: "docs", documentID: localDoc.id)
        let serverScope = ReplicaScope(
            serverOrigin: client.serverOrigin, ownerUserID: user, org: "docs", documentID: serverID)
        drafts.remove(documentID: localDoc.id)
        drafts.remove(documentID: serverID)
        try store.remove(for: localScope)
        XCTAssertTrue(ownership.mark(serverScope))
        let preMigrationRelaunched = makeCoordinator()
        XCTAssertFalse(
            preMigrationRelaunched.clearNativeOwnership(scope: serverScope),
            "before migration finishes, checkpointed serverID refuses clearNativeOwnership")

        let serverIDLower = serverID.uuidString.lowercased()
        let ownerLower = user.uuidString.lowercased()
        let coAuthorYjs = MarkdownYjs.encode(markdown: "Co-author body", serverOrigin: client.serverOrigin)
            .base64EncodedString()
        MockURLProtocol.stubHandler = { request in
            let url = request.url?.absoluteString ?? ""
            let method = request.httpMethod ?? ""
            if url.hasSuffix("/users/me/") {
                return .init(statusCode: 200, headers: [:], body: Data(#"{"id":"\#(ownerLower)"}"#.utf8), error: nil)
            }
            if url.hasSuffix("/config/") {
                return .init(
                    statusCode: 200, headers: [:], body: Data(#"{"RELEASE_VERSION":"6.0.0"}"#.utf8), error: nil)
            }
            if url.contains("/collaboration/ydoc/") && method == "GET" {
                return .init(
                    statusCode: 200, headers: ["Content-Type": "application/json"],
                    body: Data(#"{"doc":"\#(coAuthorYjs)"}"#.utf8), error: nil)
            }
            if method == "GET", url.contains("formatted-content") {
                return .init(
                    statusCode: 200, headers: [:],
                    body: Data(
                        """
                        {"id":"\(serverIDLower)","title":"Adopted Title","content":"Co-author body",
                         "created_at":"2026-03-01T12:00:00Z","updated_at":"2026-03-02T12:00:00Z"}
                        """.utf8), error: nil)
            }
            if method == "GET", url.hasSuffix("/\(serverIDLower)/") {
                return .init(
                    statusCode: 200, headers: [:],
                    body: Data(
                        """
                        {"id":"\(serverIDLower)","title":"Adopted Title",
                         "abilities":{"update":true},"link_reach":"restricted","link_role":"reader",
                         "depth":1,"numchild":0,"path":"0001",
                         "created_at":"2026-03-01T12:00:00Z","updated_at":"2026-03-02T12:00:00Z"}
                        """.utf8), error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: Data("{}".utf8), error: nil)
        }

        let relaunched = makeCoordinator()
        await relaunched.syncPendingDrafts()

        XCTAssertNil(creates.create(for: localDoc.id), "stale manifest-less create must finish migrating")
        XCTAssertEqual(
            ownership.owner(documentID: serverID, serverOrigin: client.serverOrigin), .none,
            "stale server-scope ownership marker must be cleared")
        XCTAssertFalse(relaunched.hasCheckpointedCreate(forServerID: serverID))
        XCTAssertTrue(
            relaunched.clearNativeOwnership(scope: serverScope),
            "clearNativeOwnership must succeed once migration finishes")

        let serverModel = EditorViewModel(
            client: client, documentID: serverID, title: "Adopted Title",
            saveCoordinator: relaunched,
            signedInUser: SignedInUserStore(userDefaults: defaults),
            contentCache: contentCache, childrenCache: childrenCache, listCache: listCache,
            availability: OnlineAvailability(connectivity: nil, userDefaults: defaults))
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: serverModel, isOffline: false, canUpdate: true)
        guard case .native = open.route else {
            return XCTFail("reopening serverID after clearing stale marker must not stay preservedUnavailable")
        }
    }

    /// R3-1 (Trace B): a failed `replicaStore.create` in `createLocalDocument` cleans up its
    /// partial marker/folder, and a manifest-less `localScope` marker alongside a classic draft
    /// clears the marker and falls back to classic migration instead of stranding the draft.
    func testPartialReplicaCreateCleansUpAndManifestLessLocalMarkerFallsBackToClassicMigration() async throws {
        enum SimulatedFailure: Error { case diskWriteFailed }
        let defaultsSuite = "NativePartialCreateFallback.\(UUID().uuidString)"
        suiteNames.append(defaultsSuite)
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        SignedInUserStore(userDefaults: defaults).remember(user)
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        ServerConfigStore(userDefaults: defaults).remember(
            ServerConfig(releaseVersion: "6.0.0", collaborationWsUrl: nil),
            forServerOrigin: client.serverOrigin)

        let replicaDir = cacheDirectory.appendingPathComponent("ReplicaDrafts", isDirectory: true)
        let ownership = ReplicaOwnershipStore(userDefaults: defaults)
        let drafts = PendingDraftStore(userDefaults: defaults, serverOrigin: "https://docs.example.org")
        let creates = PendingDocumentCreateStore(userDefaults: defaults)

        let failingStore = ReplicaStore(directory: replicaDir, ownershipStore: ownership) { operation, boundary in
            if operation == .create, boundary == .payloadWritten {
                throw SimulatedFailure.diskWriteFailed
            }
        }
        let failingCoord = DocumentSaveCoordinator(
            client: client,
            draftStore: drafts,
            replicaStore: failingStore,
            contentCache: DocumentContentCacheStore(directory: cacheDirectory),
            createStore: creates,
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            listCache: DocumentCacheStore(userDefaults: defaults),
            childrenCache: DocumentChildrenCacheStore(userDefaults: defaults),
            serverOrigin: client.serverOrigin,
            backgroundTasks: .noop, sleep: neverSleep)

        let local1 = failingCoord.createLocalDocument(
            title: "Failed Create", parentID: nil, ownerUserID: user, seedMarkdown: "Fallback body")
        let scope1 = ReplicaScope(
            serverOrigin: client.serverOrigin, ownerUserID: user, org: "docs", documentID: local1.id)
        let healthyStore = ReplicaStore(directory: replicaDir, ownershipStore: ownership)
        XCTAssertNil(drafts.draft(for: local1.id)?.replica, "failed replica create falls back to classic draft")
        XCTAssertNil(try healthyStore.manifest(for: scope1))
        XCTAssertEqual(
            ownership.owner(documentID: local1.id, serverOrigin: client.serverOrigin), .none,
            "failed replica create must clear partial ownership marker")

        // Also exercise a pre-existing manifest-less marker alongside a classic draft (`replica == nil`).
        let capturedPatchBodies = Locked<[String]>([])
        let serverIDLower = serverID.uuidString.lowercased()
        let ownerLower = user.uuidString.lowercased()
        MockURLProtocol.stubHandler = { request in
            let url = request.url?.absoluteString ?? ""
            let method = request.httpMethod ?? ""
            if url.hasSuffix("/users/me/") {
                return .init(statusCode: 200, headers: [:], body: Data(#"{"id":"\#(ownerLower)"}"#.utf8), error: nil)
            }
            if method == "PATCH", url.contains("/content/") {
                if let body = bodyData(from: request), let text = String(data: body, encoding: .utf8) {
                    capturedPatchBodies.update { $0.append(text) }
                }
                return .init(statusCode: 204, headers: [:], body: Data(), error: nil)
            }
            if method == "GET", url.contains("formatted-content") {
                return .init(
                    statusCode: 200, headers: [:],
                    body: Data(
                        """
                        {"id":"\(serverIDLower)","title":"Revived Classic","content":"",
                         "created_at":"2026-03-01T12:00:00Z","updated_at":"2026-03-01T12:00:00Z"}
                        """.utf8), error: nil)
            }
            return .init(
                statusCode: 200, headers: [:],
                body: Data(
                    """
                    {"id":"\(serverIDLower)","title":"Revived Classic","abilities":{"destroy":true,"partial_update":true},
                     "content":"","created_at":"2026-03-01T12:00:00Z","updated_at":"2026-03-01T12:00:00Z",
                     "depth":1,"numchild":0,"path":"0001","link_reach":"restricted","link_role":"reader","user_role":"owner"}
                    """.utf8), error: nil)
        }
        // A failing replica create is what leaves this page a classic draft with no replica,
        // the shape the manifest-less marker below is about.
        let classicCoord = DocumentSaveCoordinator(
            client: client,
            draftStore: drafts,
            replicaStore: failingStore,
            contentCache: DocumentContentCacheStore(directory: cacheDirectory),
            createStore: creates,
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            listCache: DocumentCacheStore(userDefaults: defaults),
            childrenCache: DocumentChildrenCacheStore(userDefaults: defaults),
            serverOrigin: client.serverOrigin,
            backgroundTasks: .noop, sleep: neverSleep)
        let local2 = classicCoord.createLocalDocument(
            title: "Revived Classic", parentID: nil, ownerUserID: user, seedMarkdown: "Revived classic body")
        let scope2 = ReplicaScope(
            serverOrigin: client.serverOrigin, ownerUserID: user, org: "docs", documentID: local2.id)
        XCTAssertTrue(ownership.mark(scope2))
        var record2 = try XCTUnwrap(creates.create(for: local2.id))
        record2.syncedServerID = serverID
        record2.postedTitle = "Revived Classic"
        creates.save(record2)

        // Remove local1 so only local2 runs in this sync pass.
        creates.remove(localID: local1.id)
        drafts.remove(documentID: local1.id)

        let relaunched = DocumentSaveCoordinator(
            client: client,
            draftStore: drafts,
            replicaStore: healthyStore,
            contentCache: DocumentContentCacheStore(directory: cacheDirectory),
            createStore: creates,
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            listCache: DocumentCacheStore(userDefaults: defaults),
            childrenCache: DocumentChildrenCacheStore(userDefaults: defaults),
            serverOrigin: client.serverOrigin,
            backgroundTasks: .noop, sleep: neverSleep)
        await relaunched.syncPendingDrafts()

        await waitUntil { creates.create(for: local2.id) == nil && drafts.draft(for: self.serverID) == nil }
        XCTAssertEqual(ownership.owner(documentID: local2.id, serverOrigin: client.serverOrigin), .none)
        XCTAssertEqual(ownership.owner(documentID: serverID, serverOrigin: client.serverOrigin), .none)
        let deliveredRevivedBody = capturedPatchBodies.value.contains { body in
            guard let data = body.data(using: .utf8),
                let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let base64 = json["content"] as? String,
                let update = Data(base64Encoded: base64)
            else { return false }
            let doc = YDoc(clientID: 105)
            defer { doc.destroy() }
            guard (try? doc.applyUpdate(YUpdateDecoder.decode(update), origin: .remote)) != nil else {
                return false
            }
            let text = NativeBlockProjection.project(doc).blocks
                .map { $0.block.runs.map(\.text).joined() }
                .joined(separator: "\n")
            return text.contains("Revived classic body")
        }
        XCTAssertTrue(
            deliveredRevivedBody,
            "classic fallback migration must deliver the revived body to serverID, got: \(capturedPatchBodies.value)")
    }

    /// R3-1 negative guard: a quarantined (`Recovery/blocked`) server replica folder causes
    /// `manifest(for:)` to throw; `migrateNativeCreatedDocument` must fail closed (keep the
    /// record and ownership marker) rather than treating it as manifest-less.
    func testQuarantinedServerReplicaHoldsMigrationAndPreservesOwnershipMarker() async throws {
        let defaultsSuite = "NativeQuarantinedMigration.\(UUID().uuidString)"
        suiteNames.append(defaultsSuite)
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        SignedInUserStore(userDefaults: defaults).remember(user)
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        ServerConfigStore(userDefaults: defaults).remember(
            ServerConfig(releaseVersion: "6.0.0", collaborationWsUrl: nil),
            forServerOrigin: client.serverOrigin)

        let replicaDir = cacheDirectory.appendingPathComponent("ReplicaDrafts", isDirectory: true)
        let ownership = ReplicaOwnershipStore(userDefaults: defaults)
        let drafts = PendingDraftStore(userDefaults: defaults, serverOrigin: "https://docs.example.org")
        let creates = PendingDocumentCreateStore(userDefaults: defaults)
        let store = ReplicaStore(directory: replicaDir, ownershipStore: ownership)

        let coord = DocumentSaveCoordinator(
            client: client,
            draftStore: drafts,
            replicaStore: store,
            contentCache: DocumentContentCacheStore(directory: cacheDirectory),
            createStore: creates,
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            listCache: DocumentCacheStore(userDefaults: defaults),
            childrenCache: DocumentChildrenCacheStore(userDefaults: defaults),
            serverOrigin: client.serverOrigin,
            backgroundTasks: .noop, sleep: neverSleep)

        let localDoc = coord.createLocalDocument(title: "Quarantined", parentID: nil, ownerUserID: user)
        var record = try XCTUnwrap(creates.create(for: localDoc.id))
        record.syncedServerID = serverID
        creates.save(record)

        let localScope = ReplicaScope(
            serverOrigin: client.serverOrigin, ownerUserID: user, org: "docs", documentID: localDoc.id)
        let serverScope = ReplicaScope(
            serverOrigin: client.serverOrigin, ownerUserID: user, org: "docs", documentID: serverID)
        drafts.remove(documentID: localDoc.id)
        try store.remove(for: localScope)
        XCTAssertTrue(ownership.mark(serverScope))
        let blockedDir =
            replicaDir
            .appendingPathComponent(try serverScope.directoryName(), isDirectory: true)
            .appendingPathComponent("Recovery", isDirectory: true)
        try FileManager.default.createDirectory(at: blockedDir, withIntermediateDirectories: true)
        try Data("blocked".utf8).write(to: blockedDir.appendingPathComponent("blocked"))

        let log = RequestRecorder()
        stubReplayPipeline(log: log, title: "Quarantined")
        await coord.syncPendingDrafts()

        XCTAssertNotNil(creates.create(for: localDoc.id), "quarantined replica must hold migration")
        XCTAssertEqual(
            ownership.owner(documentID: serverID, serverOrigin: client.serverOrigin), .owned(serverScope),
            "quarantined replica must preserve ownership marker")
    }

    /// Q1: When the checkpointed create belongs to Account A (`user`) while `serverID` has a
    /// `ReplicaScope` owned by Account B (`otherUser`), `migrateCreatedDocument` must defer
    /// migration without clearing, adopting, or reading Account B's replica or ownership marker.
    func testCrossAccountServerReplicaHoldsCheckpointedCreateMigration() async throws {
        let defaultsSuite = "NativeCrossAccountMigration.\(UUID().uuidString)"
        suiteNames.append(defaultsSuite)
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        SignedInUserStore(userDefaults: defaults).remember(user)
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        ServerConfigStore(userDefaults: defaults).remember(
            ServerConfig(releaseVersion: "6.0.0", collaborationWsUrl: nil),
            forServerOrigin: client.serverOrigin)

        let replicaDir = cacheDirectory.appendingPathComponent("ReplicaDrafts", isDirectory: true)
        let ownership = ReplicaOwnershipStore(userDefaults: defaults)
        let drafts = PendingDraftStore(userDefaults: defaults, serverOrigin: "https://docs.example.org")
        let creates = PendingDocumentCreateStore(userDefaults: defaults)
        let store = ReplicaStore(directory: replicaDir, ownershipStore: ownership)

        let coord = DocumentSaveCoordinator(
            client: client,
            draftStore: drafts,
            replicaStore: store,
            contentCache: DocumentContentCacheStore(directory: cacheDirectory),
            createStore: creates,
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            listCache: DocumentCacheStore(userDefaults: defaults),
            childrenCache: DocumentChildrenCacheStore(userDefaults: defaults),
            serverOrigin: client.serverOrigin,
            backgroundTasks: .noop, sleep: neverSleep)

        let localDoc = coord.createLocalDocument(title: "Account A Doc", parentID: nil, ownerUserID: user)
        var record = try XCTUnwrap(creates.create(for: localDoc.id))
        record.syncedServerID = serverID
        creates.save(record)

        let localScope = ReplicaScope(
            serverOrigin: client.serverOrigin, ownerUserID: user, org: "docs", documentID: localDoc.id)
        drafts.remove(documentID: localDoc.id)
        try store.remove(for: localScope)

        let otherUser = UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!
        let otherScope = ReplicaScope(
            serverOrigin: client.serverOrigin, ownerUserID: otherUser, org: "docs", documentID: serverID)
        let otherSeed = BlockNoteYjs.encode(
            [BlockNoteBlock(node: "paragraph", props: [], runs: [InlineRun("Account B private body")], id: "b1")],
            clientID: 201)
        _ = try store.create(for: otherScope, checkpoint: otherSeed)

        let log = RequestRecorder()
        stubReplayPipeline(log: log, title: "Account A Doc")
        await coord.syncPendingDrafts()

        XCTAssertNotNil(
            creates.create(for: localDoc.id),
            "cross-account serverScope must defer Account A's checkpointed create migration")
        let otherManifest = try store.manifest(for: otherScope)
        XCTAssertNotNil(otherManifest, "Account B's replica manifest must remain untouched")
        XCTAssertEqual(
            ownership.owner(documentID: serverID, serverOrigin: client.serverOrigin), .owned(otherScope),
            "Account B's ownership marker must remain untouched")
        XCTAssertNil(drafts.draft(for: serverID), "no cross-account draft may be written for Account B's serverID")
    }
}
