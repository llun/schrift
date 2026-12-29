import Foundation

extension JSONDecoder {
    static let docsAPI: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase

        // `ISO8601DateFormatter` is thread-safe for parsing but not `Sendable`; the
        // decoder's `@Sendable` strategy closure reads them from any thread.
        nonisolated(unsafe) let withFractionalSeconds = ISO8601DateFormatter()
        withFractionalSeconds.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        nonisolated(unsafe) let withoutFractionalSeconds = ISO8601DateFormatter()
        withoutFractionalSeconds.formatOptions = [.withInternetDateTime]

        decoder.dateDecodingStrategy = .custom { dateDecoder in
            let container = try dateDecoder.singleValueContainer()
            let string = try container.decode(String.self)
            if let date = withFractionalSeconds.date(from: string) {
                return date
            }
            if let date = withoutFractionalSeconds.date(from: string) {
                return date
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Expected ISO8601 date, got \(string)"
            )
        }
        return decoder
    }()
}

extension LinkReach: Codable {}

public struct DocumentAbilities: Codable, Equatable, Hashable, Sendable {
    public var update: Bool = false
    var partialUpdate: Bool = false
    public var destroy: Bool = false
    /// May change this document's link access and link role.
    public var linkConfiguration: Bool = false
    /// May manage this document's existing accesses (and pending invitations).
    public var accessesManage: Bool = false
    /// May invite new members to this document (owner or admin on a top-level document in Docs
    /// 6.2+). Falls back to `accessesManage` when absent (Docs 6.1.1 and older caches).
    public var accessesCreate: Bool = false { didSet { statesAccessesCreate = true } }
    /// Whether the response actually named `accessesCreate`. Kept alongside `accessesCreate` so a
    /// cached row still distinguishes silence (Docs 6.1.1) from an explicit refusal (a subpage on
    /// Docs 6.2+).
    public private(set) var statesAccessesCreate = false
    var favorite: Bool = false
    /// May copy this document on the server (`optionsActions`' Duplicate row).
    public var duplicate: Bool = false
    /// May file a sub-page under this document.
    public var childrenCreate: Bool = false { didSet { statesChildrenCreate = true } }
    /// Whether the response actually named `childrenCreate`. A document detail, or a row from a
    /// server that leaves the ability out, decodes the flag above to `false` too — so a caller
    /// that must tell "the server said no" from "the server did not say" reads this first.
    public private(set) var statesChildrenCreate = false
    public var mention: Bool = false
    /// May move this document elsewhere in the tree — its own right on the server, granted to an
    /// owner or an administrator and **not** implied by `update`: an editor may edit a page it
    /// may not move.
    public var move: Bool = false
    /// May read this document's history: the server gives it only to people it is shared with, not
    /// to a visitor who has just the link. True until the server says no.
    public var versionsList: Bool = true

    enum CodingKeys: String, CodingKey {
        case update, partialUpdate, destroy, linkConfiguration, accessesManage, accessesCreate, favorite, duplicate,
            childrenCreate, mention, move, versionsList
    }

    public init() {}

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        update = try container.decodeIfPresent(Bool.self, forKey: .update) ?? false
        partialUpdate = try container.decodeIfPresent(Bool.self, forKey: .partialUpdate) ?? false
        destroy = try container.decodeIfPresent(Bool.self, forKey: .destroy) ?? false
        linkConfiguration = try container.decodeIfPresent(Bool.self, forKey: .linkConfiguration) ?? false
        accessesManage = try container.decodeIfPresent(Bool.self, forKey: .accessesManage) ?? false
        if let explicitAccessesCreate = try container.decodeIfPresent(Bool.self, forKey: .accessesCreate) {
            accessesCreate = explicitAccessesCreate
            statesAccessesCreate = true
        } else {
            accessesCreate = accessesManage
            statesAccessesCreate = false
        }
        favorite = try container.decodeIfPresent(Bool.self, forKey: .favorite) ?? false
        duplicate = try container.decodeIfPresent(Bool.self, forKey: .duplicate) ?? false
        childrenCreate = try container.decodeIfPresent(Bool.self, forKey: .childrenCreate) ?? false
        statesChildrenCreate = container.contains(.childrenCreate)
        mention = try container.decodeIfPresent(Bool.self, forKey: .mention) ?? false
        // A row cached before `move` was read lacks the key; the server grants both to the same
        // owners and admins, so it answers for it until the next fetch.
        move = try container.decodeIfPresent(Bool.self, forKey: .move) ?? accessesManage
        versionsList = try container.decodeIfPresent(Bool.self, forKey: .versionsList) ?? true
    }

    /// `childrenCreate` and `accessesCreate` are written only when they were stated, so a cached
    /// row still tells silence from a refusal.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(update, forKey: .update)
        try container.encode(partialUpdate, forKey: .partialUpdate)
        try container.encode(destroy, forKey: .destroy)
        try container.encode(linkConfiguration, forKey: .linkConfiguration)
        try container.encode(accessesManage, forKey: .accessesManage)
        if statesAccessesCreate { try container.encode(accessesCreate, forKey: .accessesCreate) }
        try container.encode(favorite, forKey: .favorite)
        try container.encode(duplicate, forKey: .duplicate)
        if statesChildrenCreate { try container.encode(childrenCreate, forKey: .childrenCreate) }
        try container.encode(mention, forKey: .mention)
        try container.encode(move, forKey: .move)
        try container.encode(versionsList, forKey: .versionsList)
    }
}

public struct Document: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public var title: String?
    public var excerpt: String?
    public let abilities: DocumentAbilities
    public var linkReach: LinkReach
    public var linkRole: LinkRole
    var computedLinkReach: LinkReach?
    var computedLinkRole: LinkRole?
    public var isFavorite: Bool
    public internal(set) var depth: Int
    public let numchild: Int
    public internal(set) var path: String
    public let createdAt: Date
    public let updatedAt: Date
    /// Latest update of this document or any of its descendants (Docs 6.2+); nil on Docs 6.1.1 and
    /// older caches.
    public let subtreeUpdatedAt: Date?
    /// The signed-in account's own role on this document, when the server names one: only an
    /// owner may grant ownership, which is what gates the invite picker's Owner role.
    public let userRole: DocumentRole?
    public let creator: UUID?
    /// When the server says this page was deleted. Only the trash list sends it: `deleted_at` is
    /// the earliest deletion among the page and the pages above it, and the list is never cached.
    public let deletedAt: Date?

    public init(
        id: UUID, title: String? = nil, excerpt: String? = nil, abilities: DocumentAbilities, linkReach: LinkReach,
        linkRole: LinkRole, computedLinkReach: LinkReach? = nil, computedLinkRole: LinkRole? = nil, isFavorite: Bool,
        depth: Int, numchild: Int, path: String, createdAt: Date, updatedAt: Date, subtreeUpdatedAt: Date? = nil,
        userRole: DocumentRole?, creator: UUID?, deletedAt: Date? = nil
    ) {
        self.id = id
        self.title = title
        self.excerpt = excerpt
        self.abilities = abilities
        self.linkReach = linkReach
        self.linkRole = linkRole
        self.computedLinkReach = computedLinkReach
        self.computedLinkRole = computedLinkRole
        self.isFavorite = isFavorite
        self.depth = depth
        self.numchild = numchild
        self.path = path
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.subtreeUpdatedAt = subtreeUpdatedAt
        self.userRole = userRole
        self.creator = creator
        self.deletedAt = deletedAt
    }
}

extension Document {
    /// The timestamp lists order by and rows display: `subtreeUpdatedAt` when the server sends it
    /// (Docs 6.2+), else `updatedAt` (Docs 6.1.1 and older caches). Freshness, sync and conflict
    /// checks of this page's own content keep reading `updatedAt`.
    public var listUpdatedAt: Date { subtreeUpdatedAt ?? updatedAt }

    /// Whether the page, or a page above it, is in the trash. The server answers its owner with a
    /// 200 for as long as it can be restored, and only then is an owner refused `update`; everyone
    /// else gets a 404.
    public var isInTrash: Bool { userRole == .owner && !abilities.update }
}

// The decoder lives in an extension so the memberwise initializer survives — `SubpageRow`'s
// preview builds a `Document` with it.
extension Document {
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        excerpt = try container.decodeIfPresent(String.self, forKey: .excerpt)
        abilities = try container.decode(DocumentAbilities.self, forKey: .abilities)
        linkReach = try container.decode(LinkReach.self, forKey: .linkReach)
        linkRole = try container.decode(LinkRole.self, forKey: .linkRole)
        computedLinkReach = try container.decodeIfPresent(LinkReach.self, forKey: .computedLinkReach)
        computedLinkRole = try container.decodeIfPresent(LinkRole.self, forKey: .computedLinkRole)
        // `is_favorite` is a queryset annotation the *list* endpoints add. `POST documents/`
        // and `POST documents/{id}/children/` serialize a freshly created instance that
        // carries no such attribute, so the key is absent from both create responses.
        // Requiring it made every create fail with `keyNotFound` — after the server had
        // already created the document. A brand-new document is never a favorite.
        isFavorite = try container.decodeIfPresent(Bool.self, forKey: .isFavorite) ?? false
        depth = try container.decode(Int.self, forKey: .depth)
        numchild = try container.decode(Int.self, forKey: .numchild)
        path = try container.decode(String.self, forKey: .path)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        subtreeUpdatedAt = try container.decodeIfPresent(Date.self, forKey: .subtreeUpdatedAt)
        userRole = try container.decodeIfPresent(DocumentRole.self, forKey: .userRole)
        creator = try container.decodeIfPresent(UUID.self, forKey: .creator)
        deletedAt = try container.decodeIfPresent(Date.self, forKey: .deletedAt)
    }
}
