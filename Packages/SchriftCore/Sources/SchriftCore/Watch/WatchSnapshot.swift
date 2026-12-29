import Foundation

/// One document in the snapshot the iPhone hands the watch: what a row needs
/// (title, age, whether it can be edited) plus the Markdown the iPhone already
/// has cached. `markdown` is nil when the iPhone has no cached body, so the
/// watch shows the row without text rather than waiting for a fetch it cannot
/// make.
public struct WatchDocument: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let title: String?
    /// The document's server update time (`Document.listUpdatedAt`), not the
    /// snapshot's own send time.
    public let updatedAt: Date?
    /// `Document.abilities.update`: whether the signed-in account may edit it.
    public let canEdit: Bool
    /// Whether the iPhone holds a local replica it can write a tick through.
    /// A tick never seeds one, so a document without it cannot be ticked.
    public let canTick: Bool
    public let markdown: String?

    public init(
        id: UUID, title: String?, updatedAt: Date?, canEdit: Bool, canTick: Bool = false, markdown: String?
    ) {
        self.id = id
        self.title = title
        self.updatedAt = updatedAt
        self.canEdit = canEdit
        self.canTick = canTick
        self.markdown = markdown
    }

    /// `canTick` came after the first snapshots: one without it decodes as not
    /// tickable rather than failing.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt)
        canEdit = try container.decode(Bool.self, forKey: .canEdit)
        canTick = try container.decodeIfPresent(Bool.self, forKey: .canTick) ?? false
        markdown = try container.decodeIfPresent(String.self, forKey: .markdown)
    }
}

/// The whole document list the watch keeps: pinned first, then the most recent
/// documents that are not pinned. Carries no session cookie, token or other
/// credential — only document metadata and text the iPhone already cached.
public struct WatchSnapshot: Codable, Equatable, Sendable {
    public static let currentFormatVersion = 1

    public let formatVersion: Int
    /// The account the snapshot belongs to. nil means "cleared": forget
    /// everything, which is what sign-out and an account switch send.
    public let ownerUserID: UUID?
    public let syncedAt: Date
    public let pinned: [WatchDocument]
    public let recent: [WatchDocument]

    public init(
        formatVersion: Int = WatchSnapshot.currentFormatVersion, ownerUserID: UUID?, syncedAt: Date,
        pinned: [WatchDocument], recent: [WatchDocument]
    ) {
        self.formatVersion = formatVersion
        self.ownerUserID = ownerUserID
        self.syncedAt = syncedAt
        self.pinned = pinned
        self.recent = recent
    }

    /// The snapshot that tells the watch to forget its copy.
    public static func cleared(at date: Date) -> WatchSnapshot {
        WatchSnapshot(ownerUserID: nil, syncedAt: date, pinned: [], recent: [])
    }

    /// Everything but `syncedAt`, so the phone can skip sending a snapshot whose
    /// content has not changed.
    public func hasSameContent(as other: WatchSnapshot) -> Bool {
        formatVersion == other.formatVersion && ownerUserID == other.ownerUserID
            && pinned == other.pinned && recent == other.recent
    }
}

/// Builds the snapshot from the lists Home renders. Pinned keeps the given
/// order; recent keeps its order minus anything already pinned, capped at 20.
/// Markdown comes from the content cache when the iPhone has it, through `markdown` (which
/// puts the page's formulas back); `hasReplica` says whether a tick can be written for the
/// document.
public func makeWatchSnapshot(
    pinned: [Document], recent: [Document], content: (UUID) -> CachedDocumentContent?,
    markdown: (CachedDocumentContent) -> String = { $0.markdown }, hasReplica: (UUID) -> Bool, ownerUserID: UUID?,
    now: Date
) -> WatchSnapshot {
    let pinnedIDs = Set(pinned.map(\.id))
    let recentDocuments = recent.filter { !pinnedIDs.contains($0.id) }.prefix(20)

    func watchDocument(_ document: Document) -> WatchDocument {
        WatchDocument(
            id: document.id,
            title: document.title,
            updatedAt: document.listUpdatedAt,
            canEdit: document.abilities.update,
            canTick: document.abilities.update && hasReplica(document.id),
            markdown: content(document.id).map(markdown)
        )
    }

    return WatchSnapshot(
        ownerUserID: ownerUserID,
        syncedAt: now,
        pinned: pinned.map(watchDocument),
        recent: recentDocuments.map(watchDocument)
    )
}

/// Which snapshot the watch keeps. An incoming snapshot in a format this build
/// does not know is ignored (nil). A cleared snapshot always replaces what is
/// held, whatever its time, so no clock change can leave a signed-out account's
/// documents on the watch. Any other snapshot, for this account or another, must
/// be later than the held one (a held clear included, which the watch keeps on
/// disk), so a stale transfer that lands late cannot roll the list back or bring
/// a signed-out account back.
public func watchSnapshotToKeep(current: WatchSnapshot?, incoming: WatchSnapshot) -> WatchSnapshot? {
    guard incoming.formatVersion == WatchSnapshot.currentFormatVersion else { return nil }
    guard let current, incoming.ownerUserID != nil else { return incoming }
    return incoming.syncedAt > current.syncedAt ? incoming : current
}

/// JSON for the WatchConnectivity file transfer. Dates are ISO-8601 with
/// fractional seconds: `syncedAt` orders snapshots, and whole-second truncation
/// would make two snapshots in the same second compare equal.
public enum WatchSnapshotCodec {
    public static func encode(_ snapshot: WatchSnapshot) throws -> Data {
        nonisolated(unsafe) let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(formatter.string(from: date))
        }
        return try encoder.encode(snapshot)
    }

    public static func decode(_ data: Data) throws -> WatchSnapshot {
        nonisolated(unsafe) let withFractionalSeconds = ISO8601DateFormatter()
        withFractionalSeconds.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        nonisolated(unsafe) let withoutFractionalSeconds = ISO8601DateFormatter()
        withoutFractionalSeconds.formatOptions = [.withInternetDateTime]
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            if let date = withFractionalSeconds.date(from: string) { return date }
            if let date = withoutFractionalSeconds.date(from: string) { return date }
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "Expected ISO8601 date, got \(string)")
        }
        return try decoder.decode(WatchSnapshot.self, from: data)
    }
}
