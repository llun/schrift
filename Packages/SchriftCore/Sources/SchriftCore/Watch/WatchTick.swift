import Foundation

/// One checklist tick made on the watch, carried to the iPhone as user info.
/// `ordinal` is the item's index among the document's checklist items in
/// preorder (the order `parseEditorBlocks` yields them), `text` is its plain
/// text, and `itemCount` how many items the watch saw, so the iPhone can still
/// find the item when an earlier edit shifted the ordinal.
public struct WatchTick: Codable, Equatable, Sendable {
    public let id: UUID
    public let documentID: UUID
    public let ownerUserID: UUID
    public let ordinal: Int
    public let text: String
    public let itemCount: Int
    public let checked: Bool
    public let madeAt: Date

    public init(
        id: UUID, documentID: UUID, ownerUserID: UUID, ordinal: Int, text: String, itemCount: Int,
        checked: Bool, madeAt: Date
    ) {
        self.id = id
        self.documentID = documentID
        self.ownerUserID = ownerUserID
        self.ordinal = ordinal
        self.text = text
        self.itemCount = itemCount
        self.checked = checked
        self.madeAt = madeAt
    }
}

/// What a tick means for the document as it is now.
public enum WatchTickResolution: Equatable, Sendable {
    /// Write `checked` on this block.
    case apply(blockID: String)
    /// The item already shows the tick's state: write nothing.
    case alreadyMatches
    /// The item is gone, or its text is no longer unique: write nothing.
    case gone
}

/// Resolves a tick against the document's checklist items, in preorder.
/// The ordinal is trusted only while its text still matches and the text is
/// either unique or the item count is unchanged (so a duplicated text still
/// names the same item); otherwise the item is found by its text, and only when
/// that text is unique.
public func watchTickTarget(
    _ tick: WatchTick, items: [(id: String, text: String, checked: Bool)]
) -> WatchTickResolution {
    let sameText = items.filter { $0.text == tick.text }
    let target: (id: String, text: String, checked: Bool)?
    if items.indices.contains(tick.ordinal), items[tick.ordinal].text == tick.text,
        sameText.count == 1 || items.count == tick.itemCount
    {
        target = items[tick.ordinal]
    } else {
        target = sameText.count == 1 ? sameText[0] : nil
    }
    guard let target else { return .gone }
    return target.checked == tick.checked ? .alreadyMatches : .apply(blockID: target.id)
}

/// The checklist items a Markdown body shows, in the same preorder the reader
/// draws them: the watch's ordinal and text for a tick.
public func watchChecklistItems(_ markdown: String) -> [(id: String, text: String, checked: Bool)] {
    parseEditorBlocks(markdown).compactMap { block in
        guard case .checklistItem(let checked) = block.kind else { return nil }
        return (id: block.id.uuidString, text: spokenText(block.text), checked: checked)
    }
}

/// How long a tick may wait: the iPhone drops an older one, and the watch stops
/// showing it as pending. abs(): a clock running ahead must not keep it forever.
/// shortcut: a fixed age, not the server's clock; revisit if a tick must survive a
/// long offline stretch.
public let watchTickMaxAge: TimeInterval = 24 * 60 * 60

public func watchTickIsExpired(_ tick: WatchTick, now: Date) -> Bool {
    abs(now.timeIntervalSince(tick.madeAt)) > watchTickMaxAge
}

/// The pending ticks still worth showing: the item exists with the same text,
/// its document can be ticked, and it does not already show the tick's state.
/// A tick whose document left the snapshot, or whose account changed, is gone.
/// So is one past `watchTickMaxAge`.
public func watchPendingTicks(_ pending: [WatchTick], against snapshot: WatchSnapshot, now: Date = Date())
    -> [WatchTick]
{
    let documents = snapshot.pinned + snapshot.recent
    return pending.filter { tick in
        guard !watchTickIsExpired(tick, now: now), tick.ownerUserID == snapshot.ownerUserID,
            let document = documents.first(where: { $0.id == tick.documentID }),
            document.canTick, let markdown = document.markdown
        else { return false }
        switch watchTickTarget(tick, items: watchChecklistItems(markdown)) {
        case .apply: return true
        case .alreadyMatches, .gone: return false
        }
    }
}

/// JSON for the WatchConnectivity user info. Dates are milliseconds since 1970,
/// as the app's other recency-carrying stores encode them.
public enum WatchTickCodec {
    public static func encode(_ tick: WatchTick) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return try encoder.encode(tick)
    }

    public static func decode(_ data: Data) throws -> WatchTick {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try decoder.decode(WatchTick.self, from: data)
    }
}
