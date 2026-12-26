import XCTest

@testable import SchriftCore

final class YUpdateBatchTests: XCTestCase {
    private let limit = 256 * 1024
    private let checkpoint = BlockNoteYjs.encode(
        [
            BlockNoteBlock(
                node: "paragraph", props: [("textAlignment", .string("left"))], runs: [InlineRun("One")], id: "one")
        ], clientID: 1)

    private func replica(clientID: UInt, _ updates: [Data] = []) throws -> YDoc {
        let doc = YDoc(clientID: clientID)
        try doc.applyUpdate(YUpdateDecoder.decode(checkpoint), origin: .remote)
        for update in updates { try doc.applyUpdate(YUpdateDecoder.decode(update), origin: .remote) }
        return doc
    }

    /// Random typing, replacing and deleting, one journaled update an edit. Each session has its own client id.
    private func typed(edits: Int, sessions: [UInt], seed: UInt64) throws -> [Data] {
        var random = SplitMix(state: seed)
        var updates: [Data] = []
        for session in sessions {
            let doc = try replica(clientID: session, updates)
            defer { doc.destroy() }
            var length = NativeBlockProjection.lossyMarkdownShadow(doc, interlinkingOrigin: nil).utf16.count
            for _ in 0..<edits {
                let start = Int(random.next() % UInt64(length + 1))
                let removed = min(Int(random.next() % 3), length - start)
                let text = random.next() % 4 == 0 && removed > 0 ? "" : "ab"
                updates.append(
                    try BlockNoteWriter(doc: doc).replaceText(
                        block: "one", range: start..<(start + removed), with: text))
                length += text.utf16.count - removed
            }
        }
        return updates
    }

    private struct SplitMix {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    func testJoinedEditsLeaveTheSameStateAsSendingEachOne() throws {
        for seed in 1...20 as ClosedRange<UInt64> {
            let updates = try typed(edits: 60, sessions: [2, 9, 5], seed: seed)
            let groups = YUpdateBatch.groups(updates, byteLimit: limit)
            XCTAssertEqual(groups.map(\.count), [180], "seed \(seed)")
            let one = try replica(clientID: 100, updates)
            let joined = try replica(clientID: 100, groups.map(\.update))
            defer {
                one.destroy()
                joined.destroy()
            }
            XCTAssertEqual(
                try YStateEncoder.encodeStateAsUpdate(joined), try YStateEncoder.encodeStateAsUpdate(one),
                "seed \(seed)")
        }
    }

    func testAJoinedUpdateCanArriveTwiceOrAfterItsParts() throws {
        let updates = try typed(edits: 40, sessions: [2], seed: 7)
        let joined = try XCTUnwrap(YUpdateBatch.groups(updates, byteLimit: limit).first?.update)
        let one = try replica(clientID: 100, updates)
        let repeated = try replica(clientID: 100, Array(updates.prefix(15)) + [joined, joined])
        defer {
            one.destroy()
            repeated.destroy()
        }
        XCTAssertEqual(
            try YStateEncoder.encodeStateAsUpdate(repeated), try YStateEncoder.encodeStateAsUpdate(one))
    }

    func testTheByteLimitSplitsTheEditsInOrder() throws {
        let updates = try typed(edits: 50, sessions: [2], seed: 3)
        let groups = YUpdateBatch.groups(updates, byteLimit: 300)
        XCTAssertGreaterThan(groups.count, 1)
        XCTAssertEqual(groups.map(\.count).reduce(0, +), updates.count)
        let one = try replica(clientID: 100, updates)
        let split = try replica(clientID: 100, groups.map(\.update))
        defer {
            one.destroy()
            split.destroy()
        }
        XCTAssertEqual(try YStateEncoder.encodeStateAsUpdate(split), try YStateEncoder.encodeStateAsUpdate(one))
    }

    func testAnUpdateOverTheLimitTravelsAloneWithItsOwnBytes() throws {
        let updates = try typed(edits: 3, sessions: [2], seed: 3)
        XCTAssertEqual(
            YUpdateBatch.groups(updates, byteLimit: 1), updates.map { YUpdateBatch.Group(count: 1, update: $0) })
    }

    func testAClockGapStartsANewGroup() throws {
        let updates = try typed(edits: 3, sessions: [2], seed: 11)
        XCTAssertEqual(YUpdateBatch.groups([updates[0], updates[2]], byteLimit: limit).map(\.count), [1, 1])
    }

    func testUnreadableBytesTravelAloneAndUntouched() throws {
        let updates = try typed(edits: 4, sessions: [2], seed: 5)
        let bad = Data([0xFF])
        let groups = YUpdateBatch.groups([updates[0], updates[1], bad, updates[2], updates[3]], byteLimit: limit)
        XCTAssertEqual(groups.map(\.count), [2, 1, 2])
        XCTAssertEqual(groups[1].update, bad)
    }
}
