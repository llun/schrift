import XCTest

@testable import Schrift
@testable import SchriftCore

final class WatchTickTests: XCTestCase {
    private let owner = UUID(uuidString: "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA")!
    private let documentID = UUID(uuidString: "BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB")!
    private let now = Date(timeIntervalSince1970: 1_000_000)

    private func tick(
        ordinal: Int = 0, text: String = "Buy milk", itemCount: Int = 3, checked: Bool = true
    ) -> WatchTick {
        WatchTick(
            id: UUID(), documentID: documentID, ownerUserID: owner, ordinal: ordinal, text: text,
            itemCount: itemCount, checked: checked, madeAt: now)
    }

    private func items(_ rows: [(String, String, Bool)]) -> [(id: String, text: String, checked: Bool)] {
        rows.map { (id: $0.0, text: $0.1, checked: $0.2) }
    }

    // MARK: - Resolution

    func testTheOrdinalAppliesWhenItsTextStillMatches() {
        let resolution = watchTickTarget(
            tick(ordinal: 1, text: "Buy milk"),
            items: items([("a", "Intro", false), ("b", "Buy milk", false), ("c", "Ship", false)]))
        XCTAssertEqual(resolution, .apply(blockID: "b"))
    }

    func testAShiftedOrdinalFindsTheItemByItsText() {
        let resolution = watchTickTarget(
            tick(ordinal: 1, text: "Buy milk"),
            items: items([("a", "Intro", false), ("b", "New first item", false), ("c", "Buy milk", false)]))
        XCTAssertEqual(resolution, .apply(blockID: "c"))
    }

    func testAmbiguousTextIsGone() {
        let resolution = watchTickTarget(
            tick(ordinal: 5, text: "Buy milk"),
            items: items([("a", "Buy milk", false), ("b", "Buy milk", false)]))
        XCTAssertEqual(resolution, .gone)
    }

    func testADeletedItemIsGone() {
        let resolution = watchTickTarget(
            tick(ordinal: 0, text: "Buy milk"), items: items([("a", "Intro", false)]))
        XCTAssertEqual(resolution, .gone)
    }

    func testADuplicatedTextKeepsTheOrdinalWhenTheItemCountIsUnchanged() {
        let resolution = watchTickTarget(
            tick(ordinal: 1, text: "Buy milk", itemCount: 2),
            items: items([("a", "Buy milk", false), ("b", "Buy milk", false)]))
        XCTAssertEqual(resolution, .apply(blockID: "b"))
    }

    func testADuplicatedTextWithAShiftedItemCountIsGone() {
        let resolution = watchTickTarget(
            tick(ordinal: 1, text: "Buy milk", itemCount: 3),
            items: items([("a", "Buy milk", false), ("b", "Buy milk", false)]))
        XCTAssertEqual(resolution, .gone)
    }

    func testAnItemAlreadyShowingTheStateWritesNothing() {
        let resolution = watchTickTarget(
            tick(ordinal: 0, text: "Buy milk", checked: true),
            items: items([("a", "Buy milk", true)]))
        XCTAssertEqual(resolution, .alreadyMatches)
    }

    // MARK: - Overlay

    private func snapshot(canTick: Bool = true, markdown: String?, owner: UUID? = nil) -> WatchSnapshot {
        WatchSnapshot(
            ownerUserID: owner ?? self.owner, syncedAt: now,
            pinned: [
                WatchDocument(
                    id: documentID, title: "Doc", updatedAt: now, canEdit: canTick, canTick: canTick,
                    markdown: markdown)
            ], recent: [])
    }

    func testTheOverlayKeepsATickTheDocumentStillNeeds() {
        let pending = watchPendingTicks(
            [tick(ordinal: 0, text: "Buy milk", checked: true)],
            against: snapshot(markdown: "- [ ] Buy milk"), now: now)
        XCTAssertEqual(pending.count, 1)
    }

    func testTheOverlayClearsATickTheSnapshotAlreadyShows() {
        let pending = watchPendingTicks(
            [tick(ordinal: 0, text: "Buy milk", checked: true)],
            against: snapshot(markdown: "- [x] Buy milk"), now: now)
        XCTAssertEqual(pending, [])
    }

    func testTheOverlayClearsATickWhoseItemIsGone() {
        let pending = watchPendingTicks(
            [tick(ordinal: 0, text: "Buy milk", checked: true)],
            against: snapshot(markdown: "- [ ] Something else"), now: now)
        XCTAssertEqual(pending, [])
    }

    func testTheOverlayClearsATickInADocumentThatCannotBeTicked() {
        let pending = watchPendingTicks(
            [tick(ordinal: 0, text: "Buy milk", checked: true)],
            against: snapshot(canTick: false, markdown: "- [ ] Buy milk"), now: now)
        XCTAssertEqual(pending, [])
    }

    func testTheOverlayClearsAnotherAccountsTick() {
        let pending = watchPendingTicks(
            [tick(ordinal: 0, text: "Buy milk", checked: true)],
            against: snapshot(markdown: "- [ ] Buy milk", owner: UUID()), now: now)
        XCTAssertEqual(pending, [])
    }

    // MARK: - Codec

    func testTheCodecRoundTripsATick() throws {
        let original = tick(ordinal: 3, text: "Buy milk", checked: false)
        XCTAssertEqual(try WatchTickCodec.decode(WatchTickCodec.encode(original)), original)
    }

    func testTheOverlayClearsATickOlderThanADay() {
        let pending = watchPendingTicks(
            [tick(ordinal: 0, text: "Buy milk", checked: true)],
            against: snapshot(markdown: "- [ ] Buy milk"), now: now.addingTimeInterval(25 * 60 * 60))
        XCTAssertEqual(pending, [])
    }
}
