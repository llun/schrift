import Foundation

public struct CurrentUser: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID?
    public let email: String?
    public let fullName: String?
    public let shortName: String?
    public let language: String?

    public init(
        id: UUID? = nil,
        email: String? = nil,
        fullName: String? = nil,
        shortName: String? = nil,
        language: String? = nil
    ) {
        self.id = id
        self.email = email
        self.fullName = fullName
        self.shortName = shortName
        self.language = language
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case email
        case fullName
        case shortName
        case language
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id)
        email = try container.decodeIfPresent(String.self, forKey: .email)
        fullName = try container.decodeIfPresent(String.self, forKey: .fullName)
        shortName = try container.decodeIfPresent(String.self, forKey: .shortName)
        language = try container.decodeIfPresent(String.self, forKey: .language)
    }
}

extension CurrentUser {
    public var displayName: String {
        fullName ?? shortName ?? email ?? "Account"
    }

    public var languageLabel: String? {
        guard let language, !language.isEmpty else { return nil }
        switch language.lowercased() {
        case "en", "en-us":
            return "English"
        case "fr":
            return "Français"
        default:
            return language
        }
    }
}

extension DocsAPIClient {
    /// Every call does its own GET and is never shared: identity must come from a live fetch made
    /// with the cookies in force *now*, and a joined request could have been sent with the
    /// previous account's cookies across a login handover.
    public func currentUser() async throws -> CurrentUser {
        try await get("users/me/")
    }

    /// The login flows' confirming `GET users/me/`. Any JSON object confirms the session, as it
    /// always has; an `id` that is missing or not a UUID only leaves the identity unknown (nil),
    /// which Home re-asks for later. Transport and non-2xx failures still throw.
    public func confirmSession() async throws -> UUID? {
        try await (get("users/me/") as SessionConfirmation).id
    }
}

private struct SessionConfirmation: Decodable {
    let id: UUID?

    private enum CodingKeys: String, CodingKey { case id }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? container.decodeIfPresent(UUID.self, forKey: .id)) ?? nil
    }
}
