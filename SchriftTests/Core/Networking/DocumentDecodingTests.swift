import XCTest

@testable import SchriftCore

final class DocumentDecodingTests: XCTestCase {
    private let fixture = """
        {
            "id": "8b1b1b1b-1b1b-4b1b-8b1b-1b1b1b1b1b1b",
            "title": "Q3 Planning",
            "excerpt": "Some excerpt text",
            "abilities": {
                "update": true,
                "partial_update": true,
                "destroy": false,
                "link_configuration": true,
                "accesses_manage": true,
                "favorite": true,
                "duplicate": true,
                "children_create": true,
                "link_select_options": {"restricted": null, "public": ["reader", "editor"]},
                "versions_list": true
            },
            "ancestors_link_reach": "restricted",
            "ancestors_link_role": null,
            "computed_link_reach": "authenticated",
            "computed_link_role": "reader",
            "created_at": "2026-01-15T10:30:00.123456Z",
            "creator": "8b1b1b1b-1b1b-4b1b-8b1b-1b1b1b1b1b1b",
            "deleted_at": null,
            "depth": 1,
            "link_role": "reader",
            "link_reach": "restricted",
            "nb_accesses_ancestors": 2,
            "nb_accesses_direct": 3,
            "numchild": 0,
            "path": "0001",
            "updated_at": "2026-01-16T11:00:00Z",
            "user_role": "owner",
            "is_favorite": true
        }
        """.data(using: .utf8)!

    func testDecodesFullFixtureIgnoringUnmodeledKeys() throws {
        let document = try JSONDecoder.docsAPI.decode(Document.self, from: fixture)

        XCTAssertEqual(document.title, "Q3 Planning")
        XCTAssertEqual(document.excerpt, "Some excerpt text")
        XCTAssertEqual(document.linkReach, .restricted)
        XCTAssertEqual(document.linkRole, .reader)
        XCTAssertEqual(document.computedLinkReach, .authenticated)
        XCTAssertEqual(document.computedLinkRole, .reader)
        XCTAssertTrue(document.isFavorite)
        XCTAssertEqual(document.depth, 1)
        XCTAssertEqual(document.numchild, 0)
        XCTAssertEqual(document.path, "0001")
        XCTAssertEqual(document.userRole, .owner)
        XCTAssertNotNil(document.creator)
    }

    func testDecodesAbilitiesIgnoringNonBooleanKeys() throws {
        let document = try JSONDecoder.docsAPI.decode(Document.self, from: fixture)

        XCTAssertTrue(document.abilities.update)
        XCTAssertTrue(document.abilities.partialUpdate)
        XCTAssertFalse(document.abilities.destroy)
        XCTAssertTrue(document.abilities.linkConfiguration)
        XCTAssertTrue(document.abilities.accessesManage)
        XCTAssertTrue(document.abilities.favorite)
        XCTAssertTrue(document.abilities.duplicate)
        XCTAssertTrue(document.abilities.childrenCreate)
        XCTAssertFalse(document.abilities.mention)
    }

    func testDecodesExplicitMentionAbilityTrueAndFalse() throws {
        let original = String(decoding: fixture, as: UTF8.self)
        for (raw, expected) in [("true", true), ("false", false)] {
            let json = original.replacingOccurrences(
                of: "\"children_create\": true,",
                with: "\"children_create\": true,\n                \"mention\": \(raw),")
            let document = try JSONDecoder.docsAPI.decode(Document.self, from: Data(json.utf8))
            XCTAssertEqual(document.abilities.mention, expected)

            let roundTripped = try JSONDecoder().decode(Document.self, from: try JSONEncoder().encode(document))
            XCTAssertEqual(roundTripped.abilities.mention, expected)
        }
    }

    /// **`move` is its own ability, not `update`.** The server grants it to an owner or an
    /// administrator, so an editor holds `update` without it and the Move affordance must read
    /// this key or it offers a verb the server refuses.
    func testDecodesTheMoveAbilitySeparatelyFromUpdate() throws {
        let original = String(decoding: fixture, as: UTF8.self)
        let json = original.replacingOccurrences(
            of: "\"children_create\": true,",
            with: "\"children_create\": true,\n                \"move\": true,")
        let document = try JSONDecoder.docsAPI.decode(Document.self, from: Data(json.utf8))

        XCTAssertTrue(document.abilities.move)
        XCTAssertTrue(document.abilities.update)

        let roundTripped = try JSONDecoder().decode(Document.self, from: try JSONEncoder().encode(document))
        XCTAssertTrue(roundTripped.abilities.move, "the ability survives a round trip, as the caches store it")
    }

    /// A row cached before `move` was read has no such key: `accesses_manage`, which the server
    /// grants to the same owners and admins, answers for it — so an upgrade does not hide Move
    /// from owners until the next fetch, and a reader's cached row still gets no Move.
    func testAnAbsentMoveAbilityFollowsAccessesManage() throws {
        let owner = try JSONDecoder.docsAPI.decode(Document.self, from: fixture)
        XCTAssertTrue(owner.abilities.move)

        let readerJSON = String(decoding: fixture, as: UTF8.self)
            .replacingOccurrences(of: "\"accesses_manage\": true", with: "\"accesses_manage\": false")
        let reader = try JSONDecoder.docsAPI.decode(Document.self, from: Data(readerJSON.utf8))
        XCTAssertFalse(reader.abilities.move)
    }

    func testDecodesDatesWithAndWithoutFractionalSeconds() throws {
        let document = try JSONDecoder.docsAPI.decode(Document.self, from: fixture)

        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!

        XCTAssertEqual(utc.component(.year, from: document.createdAt), 2026)
        XCTAssertEqual(utc.component(.minute, from: document.createdAt), 30)
        XCTAssertEqual(utc.component(.hour, from: document.updatedAt), 11)
    }

    func testDecodesNullTitleAndExcerptAsNil() throws {
        let json = """
            {
                "id": "8b1b1b1b-1b1b-4b1b-8b1b-1b1b1b1b1b1b",
                "title": null,
                "excerpt": null,
                "abilities": {},
                "computed_link_reach": null,
                "computed_link_role": null,
                "created_at": "2026-01-15T10:30:00Z",
                "creator": null,
                "depth": 0,
                "link_role": "reader",
                "link_reach": "restricted",
                "numchild": 0,
                "path": "0001",
                "updated_at": "2026-01-15T10:30:00Z",
                "user_role": null,
                "is_favorite": false
            }
            """.data(using: .utf8)!

        let document = try JSONDecoder.docsAPI.decode(Document.self, from: json)
        XCTAssertNil(document.title)
        XCTAssertNil(document.excerpt)
        XCTAssertNil(document.creator)
        XCTAssertNil(document.userRole)
        XCTAssertNil(document.computedLinkReach)
        XCTAssertFalse(document.abilities.update)
    }

    // MARK: - Create responses omit `is_favorite`

    /// The exact body `POST /documents/` returns, captured from a live docs backend.
    /// `is_favorite` is a **queryset annotation** the list endpoints add; `perform_create`
    /// serializes a freshly built instance that has no such attribute, so the key is simply
    /// absent — as it is from `POST documents/{id}/children/`. Decoding it as a required
    /// `Bool` threw `keyNotFound`, which surfaced as "Couldn't create a document. Please try
    /// again." *after* the server had already created the document.
    private let createResponseFixture = """
        {
            "id": "b0429ca8-39ec-4e70-a383-810e511a3fcb",
            "abilities": {"destroy": true, "partial_update": true, "children_create": true},
            "ancestors_link_reach": null,
            "ancestors_link_role": null,
            "computed_link_reach": "restricted",
            "computed_link_role": null,
            "content": "",
            "created_at": "2026-07-09T08:07:54.123456Z",
            "creator": "dea263d7-5b7a-4bdc-8db2-8e2f835cd2a6",
            "deleted_at": null,
            "depth": 1,
            "excerpt": null,
            "link_reach": "restricted",
            "link_role": "reader",
            "nb_accesses_ancestors": 1,
            "nb_accesses_direct": 1,
            "numchild": 0,
            "path": "00000Fq",
            "title": "Untitled document",
            "updated_at": "2026-07-09T08:07:54.123456Z",
            "user_role": "owner"
        }
        """.data(using: .utf8)!

    func testDecodesACreateResponseThatOmitsIsFavorite() throws {
        let document = try JSONDecoder.docsAPI.decode(Document.self, from: createResponseFixture)

        // A brand-new document is never a favorite, so absent must mean false — not a throw.
        XCTAssertFalse(document.isFavorite)
        XCTAssertEqual(document.title, "Untitled document")
        XCTAssertEqual(document.depth, 1)
        XCTAssertTrue(document.abilities.childrenCreate)
    }

    /// Every role the server can grant a link must decode, not only `reader`.
    func testDecodesCommenterAndEditorLinkRoles() throws {
        let original = String(decoding: fixture, as: UTF8.self)
        for (raw, expected) in [("commenter", LinkRole.commenter), ("editor", .editor)] {
            let json = original.replacingOccurrences(of: "\"link_role\": \"reader\"", with: "\"link_role\": \"\(raw)\"")
            XCTAssertNotEqual(json, original)
            let document = try JSONDecoder.docsAPI.decode(Document.self, from: Data(json.utf8))
            XCTAssertEqual(document.linkRole, expected)
        }
    }

    /// An explicit value must still win over the default.
    func testAnExplicitIsFavoriteStillDecodes() throws {
        let document = try JSONDecoder.docsAPI.decode(Document.self, from: fixture)

        XCTAssertTrue(document.isFavorite)
    }

    /// The cache re-encodes `Document` with a bare `JSONEncoder` and reads it back with a
    /// bare `JSONDecoder` (no key strategy). A hand-written `init(from:)` breaks that
    /// round-trip if its `CodingKeys` stop matching the synthesized encoder's output.
    func testDocumentSurvivesTheBareEncoderRoundTripUsedByTheCaches() throws {
        let original = try JSONDecoder.docsAPI.decode(Document.self, from: fixture)

        let reencoded = try JSONEncoder().encode(original)
        let roundTripped = try JSONDecoder().decode(Document.self, from: reencoded)

        XCTAssertEqual(roundTripped, original)
    }

    /// A cached row keeps whether the server named `childrenCreate`: silence must not turn into a
    /// refusal, nor a refusal into silence.
    func testCachedAbilitiesKeepWhetherChildrenCreateWasStated() throws {
        for (json, states) in [
            ("{}", false), ("{\"childrenCreate\":false}", true), ("{\"childrenCreate\":true}", true),
        ] {
            let abilities = try JSONDecoder().decode(DocumentAbilities.self, from: Data(json.utf8))
            let cached = try JSONDecoder().decode(
                DocumentAbilities.self, from: JSONEncoder().encode(abilities))
            XCTAssertEqual(cached, abilities, json)
            XCTAssertEqual(cached.statesChildrenCreate, states, json)
        }
    }

    // MARK: - Docs 6.2 `accesses_create` and `subtree_updated_at`

    /// Docs 6.2.0 adds `accesses_create` (owner or admin on a root page; false on a subpage even
    /// when `accesses_manage` is true). Docs 6.1.1 and older caches omit the key, so it falls
    /// back to `accesses_manage`.
    func testAccessesCreateDecodesExplicitlyAndFallsBackToAccessesManageWhenAbsent() throws {
        let original = String(decoding: fixture, as: UTF8.self)

        // Absent with accesses_manage=true (Docs 6.1.1 / old cache) -> true, not stated.
        let legacyManager = try JSONDecoder.docsAPI.decode(Document.self, from: fixture)
        XCTAssertTrue(legacyManager.abilities.accessesManage)
        XCTAssertTrue(legacyManager.abilities.accessesCreate)
        XCTAssertFalse(legacyManager.abilities.statesAccessesCreate)

        // Absent with accesses_manage=false -> false, not stated.
        let legacyReaderJSON = original.replacingOccurrences(
            of: "\"accesses_manage\": true", with: "\"accesses_manage\": false")
        let legacyReader = try JSONDecoder.docsAPI.decode(Document.self, from: Data(legacyReaderJSON.utf8))
        XCTAssertFalse(legacyReader.abilities.accessesManage)
        XCTAssertFalse(legacyReader.abilities.accessesCreate)
        XCTAssertFalse(legacyReader.abilities.statesAccessesCreate)

        // Explicit false with accesses_manage=true (Docs 6.2.0 subpage) -> false, stated.
        let subpageJSON = original.replacingOccurrences(
            of: "\"accesses_manage\": true,",
            with: "\"accesses_manage\": true,\n                \"accesses_create\": false,")
        let subpage = try JSONDecoder.docsAPI.decode(Document.self, from: Data(subpageJSON.utf8))
        XCTAssertTrue(subpage.abilities.accessesManage)
        XCTAssertFalse(subpage.abilities.accessesCreate)
        XCTAssertTrue(subpage.abilities.statesAccessesCreate)

        // Explicit true with accesses_manage=true (Docs 6.2.0 root) -> true, stated.
        let rootJSON = original.replacingOccurrences(
            of: "\"accesses_manage\": true,",
            with: "\"accesses_manage\": true,\n                \"accesses_create\": true,")
        let root = try JSONDecoder.docsAPI.decode(Document.self, from: Data(rootJSON.utf8))
        XCTAssertTrue(root.abilities.accessesManage)
        XCTAssertTrue(root.abilities.accessesCreate)
        XCTAssertTrue(root.abilities.statesAccessesCreate)
    }

    /// A cached row keeps `accessesCreate` and whether the server named it, matching
    /// `childrenCreate`.
    func testCachedAbilitiesKeepAccessesCreateAndWhetherItWasStated() throws {
        for (json, expected, states) in [
            ("{\"accessesManage\":true}", true, false),
            ("{\"accessesManage\":false}", false, false),
            ("{\"accessesManage\":true,\"accessesCreate\":false}", false, true),
            ("{\"accessesManage\":true,\"accessesCreate\":true}", true, true),
        ] {
            let abilities = try JSONDecoder().decode(DocumentAbilities.self, from: Data(json.utf8))
            XCTAssertEqual(abilities.accessesCreate, expected, json)
            XCTAssertEqual(abilities.statesAccessesCreate, states, json)
            let cached = try JSONDecoder().decode(
                DocumentAbilities.self, from: JSONEncoder().encode(abilities))
            XCTAssertEqual(cached, abilities, json)
            XCTAssertEqual(cached.accessesCreate, expected, json)
            XCTAssertEqual(cached.statesAccessesCreate, states, json)
        }
    }

    /// Docs 6.2.0 adds `subtree_updated_at`; Docs 6.1.1 and older caches omit it.
    func testSubtreeUpdatedAtDecodesWhenPresentAndDefaultsToNilWhenAbsent() throws {
        let legacy = try JSONDecoder.docsAPI.decode(Document.self, from: fixture)
        XCTAssertNil(legacy.subtreeUpdatedAt)
        XCTAssertEqual(legacy.listUpdatedAt, legacy.updatedAt)

        let original = String(decoding: fixture, as: UTF8.self)
        let withSubtree = original.replacingOccurrences(
            of: "\"updated_at\": \"2026-01-16T11:00:00Z\",",
            with:
                "\"updated_at\": \"2026-01-16T11:00:00Z\",\n            \"subtree_updated_at\": \"2026-02-01T14:45:00.500000Z\","
        )
        let docs62 = try JSONDecoder.docsAPI.decode(Document.self, from: Data(withSubtree.utf8))
        let subtreeDate = try XCTUnwrap(docs62.subtreeUpdatedAt)
        XCTAssertGreaterThan(subtreeDate, docs62.updatedAt)
        XCTAssertEqual(docs62.listUpdatedAt, subtreeDate)

        // Round-trips through the bare encoder/decoder the caches use.
        let roundTripped = try JSONDecoder().decode(Document.self, from: JSONEncoder().encode(docs62))
        XCTAssertEqual(roundTripped, docs62)
        XCTAssertEqual(roundTripped.subtreeUpdatedAt, subtreeDate)

        // An older cache payload without `subtreeUpdatedAt` or `accessesCreate` still decodes.
        let legacyRoundTripped = try JSONDecoder().decode(Document.self, from: JSONEncoder().encode(legacy))
        XCTAssertEqual(legacyRoundTripped, legacy)
        XCTAssertNil(legacyRoundTripped.subtreeUpdatedAt)
    }
}
