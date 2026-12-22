import Foundation

public struct ShareUser: Codable, Equatable, Hashable, Sendable {
    public let id: UUID?
    public let email: String?
    public let fullName: String?
    public let shortName: String?
}

public struct DocumentAccess: Codable, Equatable, Identifiable, Hashable, Sendable {
    public let id: UUID
    public let user: ShareUser?
    let team: String?
    public var role: DocumentRole
    public var maxRole: DocumentRole? = nil
    /// What the server lets this account do with **this** access, which is not the document's
    /// own answer: an owner may edit one member's role and not another's. Absent reads as
    /// "nothing", the sheet then offering no control on that row.
    public var abilities: DocumentAccessAbilities? = nil
}

/// One access's own abilities (`DocumentAccess.get_abilities`): whether this account may remove
/// that member, and the roles it may set on them — already narrowed by the server to the ones
/// it would accept, so the share sheet offers exactly those.
public struct DocumentAccessAbilities: Codable, Equatable, Hashable, Sendable {
    public var destroy: Bool = false
    public var setRoleTo: [DocumentRole] = []

    public init(destroy: Bool = false, setRoleTo: [DocumentRole] = []) {
        self.destroy = destroy
        self.setRoleTo = setRoleTo
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        destroy = try container.decodeIfPresent(Bool.self, forKey: .destroy) ?? false
        setRoleTo = try container.decodeIfPresent([DocumentRole].self, forKey: .setRoleTo) ?? []
    }
}

public struct Invitation: Codable, Equatable, Identifiable, Hashable, Sendable {
    public let id: UUID
    public let email: String
    public var role: DocumentRole
    let isExpired: Bool
}

public struct UserSearchResult: Codable, Equatable, Identifiable, Hashable, Sendable {
    public let id: UUID
    public let email: String
    public let fullName: String
    public let shortName: String
}

public struct LinkConfiguration: Codable, Equatable, Sendable {
    public let linkReach: LinkReach
    public let linkRole: LinkRole?
}

public enum ShareMember: Identifiable, Hashable {
    case access(DocumentAccess)
    case invitation(Invitation)

    public var id: String {
        switch self {
        case .access(let access): return "access-\(access.id.uuidString)"
        case .invitation(let invitation): return "invitation-\(invitation.id.uuidString)"
        }
    }

    public var displayName: String {
        switch self {
        case .access(let access):
            return access.user?.fullName ?? access.user?.email ?? access.team ?? "Unknown"
        case .invitation(let invitation):
            return invitation.email
        }
    }

    public var email: String {
        switch self {
        case .access(let access): return access.user?.email ?? ""
        case .invitation(let invitation): return invitation.email
        }
    }

    public var role: DocumentRole {
        switch self {
        case .access(let access): return access.role
        case .invitation(let invitation): return invitation.role
        }
    }

    public var isPending: Bool {
        switch self {
        case .access: return false
        case .invitation: return true
        }
    }
}

public func shareMembers(accesses: [DocumentAccess], invitations: [Invitation]) -> [ShareMember] {
    accesses.map(ShareMember.access) + invitations.filter { !$0.isExpired }.map(ShareMember.invitation)
}
