import Foundation

/// Public server config (`GET /api/v1.0/config/`). The Docs backend returns
/// `RELEASE_VERSION`; `JSONDecoder.docsAPI`'s `.convertFromSnakeCase` rewrites
/// that JSON key to `releaseVersion` *before* matching, so the property is named
/// to match the converted key (no custom CodingKeys). Optional ⇒ synthesized
/// `decodeIfPresent`, so a config without the key decodes to nil.
public struct ServerConfig: Codable, Equatable, Sendable {
    let releaseVersion: String?
    /// The backend's `COLLABORATION_WS_URL` (snake_case-converted). Present when
    /// the deployment runs the y-provider collaboration server.
    let collaborationWsUrl: String?
    /// The backend's `DOCUMENT_IMAGE_MAX_SIZE` (snake_case-converted): the upload cap this
    /// deployment enforces, in bytes. Nil when it does not advertise one.
    public let documentImageMaxSize: Int?
    /// The backend's `TRASHBIN_CUTOFF_DAYS`: how long a deleted page stays restorable. Nil when
    /// it does not advertise one.
    public let trashbinCutoffDays: Int?

    /// The backend's `COLLABORATION_VERSION_GRANULARITY_MS`: edits closer together than this are one
    /// version. Nil when it does not advertise one.
    let collaborationVersionGranularityMs: Int?

    /// How close edits are when they make one version of a page: the web app's own default.
    var versionGranularity: Int { collaborationVersionGranularityMs.flatMap { $0 > 0 ? $0 : nil } ?? 60_000 }

    /// The Docs default when a deployment does not advertise `DOCUMENT_IMAGE_MAX_SIZE`.
    public static let defaultDocumentImageMaxSize = 10 * 1024 * 1024

    /// The Docs default when a deployment does not advertise `TRASHBIN_CUTOFF_DAYS`.
    public static let defaultTrashbinCutoffDays = 30

    /// How many days a deleted page stays restorable on this server.
    public var trashbinCutoff: Int { trashbinCutoffDays ?? Self.defaultTrashbinCutoffDays }

    /// Convenience alias for the Profile row.
    public var version: String? { releaseVersion }

    /// The native editor's server capability: a Docs 6 deployment that
    /// advertises its collaboration socket. Native typing exists only on Docs 6.
    public var supportsNativeLiveCollaboration: Bool {
        collaborationWsUrl?.isEmpty == false && usesCollaborationYDocServer
    }

    /// Whether this is a Docs 6+ deployment, whose document content lives in the yhub
    /// collaboration server rather than behind `documents/{id}/content/` — known from the
    /// release major, or from a collaboration URL in yhub's `/ws/v1/{org}` shape (which a
    /// deployment that hides or customizes its version still exposes).
    public var usesCollaborationYDocServer: Bool {
        if let major = releaseVersionComponents(releaseVersion)?.first, major >= 6 { return true }
        return collaborationOrgPathSegment != nil
    }

    /// The yhub organization for this server's document routes: the last path segment of a
    /// `…/ws/v1/{org}` collaboration URL when it is plain URL-safe text, else `docs` (yhub's
    /// default). Only the *org segment* is ever taken from config — never the host — and it
    /// is character-validated because it is interpolated into a request path.
    public var collaborationOrg: String {
        // Absolute anchors also reject a final newline (regex `$` accepts one).
        guard let segment = collaborationOrgPathSegment,
            segment.range(of: #"\A[A-Za-z0-9._~-]+\z"#, options: .regularExpression) != nil,
            segment != ".", segment != ".."
        else { return "docs" }
        return segment
    }

    /// The `{org}` of a collaboration URL whose path ends in `/ws/v1/{org}` (yhub's
    /// y-websocket endpoint), unvalidated; nil for any other shape (Hocuspocus's
    /// `/collaboration/ws/`, an empty or unparsable value).
    private var collaborationOrgPathSegment: String? {
        guard let raw = collaborationWsUrl, !raw.isEmpty, let url = URL(string: raw) else { return nil }
        let components = url.pathComponents.filter { $0 != "/" }
        guard components.count >= 3, components[components.count - 3] == "ws",
            components[components.count - 2] == "v1"
        else { return nil }
        return components[components.count - 1]
    }

    init(
        releaseVersion: String? = nil, collaborationWsUrl: String? = nil, documentImageMaxSize: Int? = nil,
        trashbinCutoffDays: Int? = nil, collaborationVersionGranularityMs: Int? = nil
    ) {
        self.releaseVersion = releaseVersion
        self.collaborationWsUrl = collaborationWsUrl
        self.documentImageMaxSize = documentImageMaxSize
        self.trashbinCutoffDays = trashbinCutoffDays
        self.collaborationVersionGranularityMs = collaborationVersionGranularityMs
    }
}

extension DocsAPIClient {
    /// Best-effort; the Profile hides the server-version row when unavailable.
    ///
    /// Also records where this server's document content is saved (`contentSaveRoute`)
    /// whenever the config says so definitively, so the first save on a Docs 6 server goes
    /// straight to the collaboration server instead of discovering the legacy route's 404.
    /// The save path fetches config itself only after the legacy route 404s, to learn the
    /// collaboration org; see `ContentSaveRoute`.
    ///
    /// Concurrent callers (launch task, Profile, favorites route discovery) share one request;
    /// the slot clears when it settles, so later calls refetch.
    public func serverConfig() async throws -> ServerConfig {
        if let task = inFlightServerConfig { return try await task.value }
        let task = Task { try await self.fetchServerConfig() }
        inFlightServerConfig = task
        defer { inFlightServerConfig = nil }
        return try await task.value
    }

    private func fetchServerConfig() async throws -> ServerConfig {
        let config: ServerConfig = try await get("config/")
        if let route = ContentSaveRoute(config: config) {
            contentSaveRoute = route
        }
        notifyServerConfig(config)
        return config
    }
}

/// Last-known server capabilities (`GET /api/v1.0/config/`) persisted per
/// `serverOrigin`, so offline local-document creation and offline Docs 6
/// read-only guards know whether the server runs Docs 6 and its yhub org.
public struct ServerConfigStore: @unchecked Sendable {
    private static let key = "dev.llun.Schrift.serverConfigs"

    private let userDefaults: UserDefaults

    public init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
    }

    public func config(forServerOrigin origin: String) -> ServerConfig? {
        guard !origin.isEmpty else { return nil }
        return allConfigs()[origin]
    }

    public func remember(_ config: ServerConfig, forServerOrigin origin: String) {
        guard !origin.isEmpty else { return }
        var configs = allConfigs()
        configs[origin] = config
        if let data = try? JSONEncoder().encode(configs) {
            userDefaults.set(data, forKey: Self.key)
        }
    }

    private func allConfigs() -> [String: ServerConfig] {
        guard let data = userDefaults.data(forKey: Self.key),
            let configs = try? JSONDecoder().decode([String: ServerConfig].self, from: data)
        else { return [:] }
        return configs
    }
}
