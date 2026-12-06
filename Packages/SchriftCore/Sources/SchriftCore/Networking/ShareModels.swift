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
