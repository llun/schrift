import Foundation

public actor DocsAPIClient {
    private let baseURL: URL
    private let session: URLSession
    private let cookieProvider: @Sendable () -> [HTTPCookie]
    /// The sign-in confirmation's private cookie store (`confirmation`); nil for every other
    /// client.
    let confirmationCookieStore: HTTPCookieStorage?
    /// Fired on every real 401 (before `.sessionExpired` is thrown) so the app
    /// can raise its re-login flow. Consumers must be idempotent — concurrent
    /// requests can all 401 at once. Production default is a no-op.
    /// Given the instant the refused request was *issued*, so a 401 for a request that
    /// predates a re-login can be told apart from the new session being refused.
    private let onSessionExpired: @Sendable (ContinuousClock.Instant) -> Void
    /// Fired on every non-2xx response (before the mapped error is thrown) with
    /// the status and the server's own explanation, which `DocsAPIError` drops.
    /// Called synchronously, so a caller's `catch` can quote it. Production
    /// default is a no-op.
    private let onRequestFailure: @Sendable (RequestFailure) -> Void
    /// Fired when a request proves the server reachable (any HTTP response, whatever
    /// its status) or proves it unreachable (a connectivity-class `URLError`). Feeds
    /// `ConnectivityMonitor`'s display-only "server unreachable" evidence. Production
    /// default is a no-op.
    private let onTransportOutcome: @Sendable (TransportOutcome, ContinuousClock.Instant) -> Void
    private let onServerConfig: @Sendable (ServerConfig) -> Void
    /// Set once a server has proved it has no `formatted-content/` route *and* that
    /// `content/` answers, so every later content load skips the detection instead of paying
    /// for it per document. Both halves matter: pinning this to a route that cannot answer
    /// would break every content read for the rest of the client's life, with no way back but
    /// a relaunch. See `formattedContent(documentID:format:)`.
    var prefersLegacyContentRoute = false

    /// Set once this server has answered the BlockNote tree read (`formattedContentTree`) with
    /// a missing route or a `400` — a server whose `formatted-content/` does not speak
    /// `content_format=json` — so every later content read skips a second request that can
    /// only fail the same way. Safe to pin, unlike a content route: the tree is best-effort,
    /// and its absence costs only the leaf-nesting overlay, never a read. Scoped to this
    /// client, so an upgraded server is asked again after the next sign-in or launch.
    var contentTreeUnsupported = false

    /// A favorites route that returned a decoded page. Scoped to this server/client;
    /// discarded on a later 404 so a server upgrade can be detected without signing out.
    var favoriteListPath: String?

    /// Where `saveDocumentContent` writes a document's body on this server (through
    /// `saveContentViaRoute`): the legacy `documents/{id}/content/` PATCH, or Docs 6's
    /// collaboration server (`/collaboration/ydoc/v1/{org}/{id}`). nil until something
    /// proved which one — `serverConfig()` (release version / collaboration URL shape), or
    /// a legacy PATCH answering Django's HTML 404 followed by a collaboration request that
    /// answered (the classic save's GET). See `ContentSaveRoute`
    /// (`CollaborationYDocEndpoints.swift`).
    var contentSaveRoute: ContentSaveRoute?

    /// The `config/` GET currently on the wire. Concurrent callers (launch task, Profile,
    /// favorites route discovery) join one request instead of each issuing their own; the slot is
    /// cleared as soon as it settles, so a later call always goes to the network. Server config
    /// is not account-scoped. `users/me/` is deliberately **not** shared: see `currentUser()`.
    var inFlightServerConfig: Task<ServerConfig, any Error>?

    /// The app's API session: the shared cookie store, but no HTTP cache. `URLCache` keys a
    /// response by URL only, so one account's document or attachment could be answered from disk
    /// to the next account on the device without a server access check; the app keeps its own
    /// account-scoped caches instead.
    public static let uncachedSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }()

    /// The sign-in confirmation's session: an ephemeral configuration, so its own private
    /// cookie store (not `HTTPCookieStorage.shared`), no credential store and no cache.
    static func confirmationConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return configuration
    }

    /// A client for the login flows' confirming `GET users/me/` (and Connect's `config/`), and
    /// both view models' production `apiClientFactory`. Its store starts with the handover's
    /// `cookies` and takes the server's `Set-Cookie` as URLSession normally would, so a stale
    /// confirmation's answer never reaches the shared store; the caller copies
    /// `confirmationCookies()` there only once it is current.
    public static func confirmation(serverURL: URL, cookies: [HTTPCookie]) -> DocsAPIClient {
        confirmation(serverURL: serverURL, cookies: cookies, configuration: confirmationConfiguration())
    }

    public static func confirmation(
        serverURL: URL, cookies: [HTTPCookie], configuration: URLSessionConfiguration
    ) -> DocsAPIClient {
        let store = configuration.httpCookieStorage
        store?.setCookies(cookies, for: serverURL, mainDocumentURL: nil)
        let baseURL = serverURL.appendingPathComponent("api/v1.0/")
        return DocsAPIClient(
            baseURL: baseURL,
            session: URLSession(configuration: configuration),
            cookieProvider: { store?.cookies(for: baseURL) ?? [] },
            confirmationCookieStore: store
        )
    }

    /// Every cookie in the confirmation's store, whatever its path: the handover's, as the
    /// server's answers left them. A cookie the server deleted is missing.
    public func confirmationCookies() -> [HTTPCookie] {
        confirmationCookieStore?.cookies ?? []
    }

    deinit {
        // The confirmation's session keeps its store, a copy of the session cookies, until invalidated.
        if confirmationCookieStore != nil { session.finishTasksAndInvalidate() }
    }

    public init(
        baseURL: URL,
        session: URLSession = DocsAPIClient.uncachedSession,
        cookieProvider: (@Sendable () -> [HTTPCookie])? = nil,
        confirmationCookieStore: HTTPCookieStorage? = nil,
        onSessionExpired: @escaping @Sendable (ContinuousClock.Instant) -> Void = { _ in },
        onRequestFailure: @escaping @Sendable (RequestFailure) -> Void = { _ in },
        onTransportOutcome: @escaping @Sendable (TransportOutcome, ContinuousClock.Instant) -> Void = { _, _ in },
        onServerConfig: @escaping @Sendable (ServerConfig) -> Void = { _ in }
    ) {
        self.baseURL = baseURL
        self.session = session
        self.cookieProvider = cookieProvider ?? { HTTPCookieStorage.shared.cookies(for: baseURL) ?? [] }
        self.confirmationCookieStore = confirmationCookieStore
        self.onSessionExpired = onSessionExpired
        self.onRequestFailure = onRequestFailure
        self.onTransportOutcome = onTransportOutcome
        self.onServerConfig = onServerConfig
    }

    func notifyServerConfig(_ config: ServerConfig) {
        onServerConfig(config)
    }

    /// The bare site origin (scheme + host [+ port]) derived from `baseURL`, used
    /// for the CSRF `Origin`/`Referer` headers. Note this is *not* `baseURL`,
    /// which includes the `/api/v1.0/` path. The derivation is the shared pure
    /// `siteOrigin(for:)` (`SiteOrigin.swift`), also used by the collaboration
    /// WebSocket so both pin to the same origin.
    ///
    /// Django compares `Origin` against its own host and answers a mismatch with
    /// `403 CSRF Failed: Origin checking failed`, which kills **every** non-GET while
    /// GETs — which carry no Origin — keep working, making the app look mysteriously
    /// read-only.
    private var siteOrigin: String? { SchriftCore.siteOrigin(for: baseURL) }

    /// The signed-in server's origin, for the encoder's attachment
    /// classification (`MarkdownYjs.encode(markdown:serverOrigin:)`).
    ///
    /// Lives here for the same reason `absoluteServerURL` does — `baseURL` is
    /// private — and it means the origin never has to be threaded through the
    /// save coordinator to reach the one place that encodes.
    public nonisolated var serverOrigin: String { SchriftCore.siteOrigin(for: baseURL) ?? "" }

    /// Resolves a server-relative path (e.g. the `/media/…` value returned by
    /// media-check) against the **server origin**, not the `/api/v1.0/` base.
    /// Lives here because `baseURL` is private.
    ///
    /// `path` is **server-controlled**, and `URL(string:relativeTo:)` happily
    /// escapes the origin: `//evil.com/x` resolves to `https://evil.com/x`, and
    /// `http://evil.com/x` even downgrades the scheme. The resolved URL would be
    /// embedded in the document and persisted for every collaborator, so pin it
    /// to the same origin as `baseURL` and return nil otherwise.
    func absoluteServerURL(for path: String) -> URL? {
        guard let url = URL(string: path, relativeTo: baseURL)?.absoluteURL,
            url.scheme == baseURL.scheme, url.host == baseURL.host, url.port == baseURL.port,
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        // An address stored before `normalizedServerURL` refused them may hold credentials.
        components.user = nil
        components.password = nil
        return components.url
    }

    /// `accept` sets the `Accept` header; nil (the default) sends none, exactly as every
    /// Django route has always been called. Only the collaboration server's document route
    /// needs it, to choose its JSON representation over raw bytes.
    public func get<T: Decodable>(_ path: String, accept: String? = nil) async throws -> T {
        try await send(path: path, method: "GET", body: nil, accept: accept)
    }

    /// A file's bytes.
    func getRawData(_ path: String) async throws -> Data {
        try await performRequest(path: path, method: "GET", body: nil, contentType: nil)
    }

    /// `getRawData` streamed to `destination` instead of memory (`downloadMediaFile`): refused past
    /// `byteLimit` with `URLError(.dataLengthExceedsMaximum)`, which is not a transport failure, so
    /// nothing retries it on its own.
    func getRawFile(_ path: String, to destination: URL, byteLimit: Int) async throws {
        guard let url = URL(string: path, relativeTo: baseURL) else {
            throw DocsAPIError.network("Invalid path: \(path)")
        }
        let startedAt = ContinuousClock.now
        let response: HTTPURLResponse
        do {
            response = try await downloadMediaFile(
                URLRequest(url: url), session: session, to: destination, byteLimit: byteLimit, external: false)
        } catch let error as URLError where error.code == .dataLengthExceedsMaximum {
            onTransportOutcome(.reachedServer, startedAt)
            throw error
        } catch {
            if isConnectivityFailure(error) {
                onTransportOutcome(.unreachable, startedAt)
            }
            throw DocsAPIError.network(error.localizedDescription)
        }
        onTransportOutcome(.reachedServer, startedAt)
        try checkStatus(response, body: Data(), method: "GET", path: path, startedAt: startedAt)
    }

    public func send<T: Decodable>(
        path: String, method: String, body: Data?, contentType: String? = "application/json", accept: String? = nil,
        isCurrent: (@Sendable () -> Bool)? = nil, delegate: (any URLSessionTaskDelegate)? = nil,
        useUploadTask: Bool = false
    ) async throws -> T {
        let data = try await performRequest(
            path: path, method: method, body: body, contentType: contentType, accept: accept, isCurrent: isCurrent,
            delegate: delegate, useUploadTask: useUploadTask)
        do {
            return try JSONDecoder.docsAPI.decode(T.self, from: data)
        } catch {
            throw DocsAPIError.decoding(safeErrorSummary(error))
        }
    }

    /// One quiet retry for a `GET` whose pooled connection had already died.
    ///
    /// `URLError.networkConnectionLost` (-1005) is what the first request after a resume
    /// typically gets on a perfectly good Wi-Fi: the keep-alive connection it was handed went
    /// stale while the app slept. Reporting that as a failure turned a pull-to-refresh into
    /// "Couldn't load documents" and the Offline banner. A `GET` is safe to send twice, and the
    /// retry opens a fresh connection; a second failure is a real one and is thrown as before.
    /// Unsafe methods are never retried — the server may have acted on the first attempt.
    private func dataRetryingDroppedConnection(
        for request: URLRequest, delegate: (any URLSessionTaskDelegate)?
    ) async throws -> (Data, URLResponse) {
        do {
            return try await session.data(for: request, delegate: delegate)
        } catch {
            let lostConnection = (error as? URLError)?.code == .networkConnectionLost
            guard lostConnection, request.httpMethod == "GET", !Task.isCancelled else { throw error }
            return try await session.data(for: request, delegate: delegate)
        }
    }

    func sendVoid(path: String, method: String, body: Data?, contentType: String? = "application/json") async throws {
        _ = try await performRequest(path: path, method: method, body: body, contentType: contentType)
    }

    /// The sign-in generation a whole save is bound to (PR13b review X1): the
    /// coordinator runs each save under it, so every request the save makes —
    /// body and title, every route — is checked like an explicit `isCurrent`.
    /// A task-local, so it reaches every nested call without a parameter.
    @TaskLocal public static var saveIsCurrent: (@Sendable () -> Bool)?

    /// Set only by `refusalRead`: only a JSON 403/404 is a refusal (`DocsAPIErrorMapper.map`).
    @TaskLocal static var requiresJSONRefusal = false

    /// A read whose 404/403 may forget a page: sent only while `signIn` is current, and only an
    /// `application/json` 403/404 counts (`.forbidden`/`.notFound`); any other is no answer.
    public static func refusalRead<T>(
        signIn: (@Sendable () -> Bool)?, isolation: isolated (any Actor)? = #isolation,
        _ read: () async throws -> T
    ) async throws -> T {
        try await $requiresJSONRefusal.withValue(true) {
            try await $saveIsCurrent.withValue(signIn, operation: read)
        }
    }

    /// `isCurrent` (PR13a review V1) is asked synchronously once the request
    /// is built, right before it is sent: false sends nothing and throws
    /// `CancellationError` (the session changed under a request that waited).
    private func performRequest(
        path: String, method: String, body: Data?, contentType: String?, accept: String? = nil,
        isCurrent: (@Sendable () -> Bool)? = nil, delegate: (any URLSessionTaskDelegate)? = nil,
        useUploadTask: Bool = false
    ) async throws -> Data {
        guard let url = URL(string: path, relativeTo: baseURL) else {
            throw DocsAPIError.network("Invalid path: \(path)")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let accept {
            request.setValue(accept, forHTTPHeaderField: "Accept")
        }

        if let body {
            if !useUploadTask {
                request.httpBody = body
            }
            if let contentType {
                request.setValue(contentType, forHTTPHeaderField: "Content-Type")
            }
        }

        if method != "GET" {
            if let token = csrfToken(from: cookieProvider(), host: baseURL.host ?? "") {
                request.setValue(token, forHTTPHeaderField: "X-CSRFToken")
            }
            // Django's CsrfViewMiddleware requires an Origin (or, failing that, a
            // Referer) header that matches the host on HTTPS. URLSession sends
            // neither, so every unsafe request 403s with "CSRF Failed: Referer
            // checking failed - no Referer." until we set the site origin here.
            // Origin is checked first and is sufficient; Referer is sent too in
            // case the platform strips a custom Origin header.
            if let origin = siteOrigin {
                request.setValue(origin, forHTTPHeaderField: "Origin")
                request.setValue(origin + "/", forHTTPHeaderField: "Referer")
            }
        }

        // Built; nothing after this suspends before the request is handed to the session.
        if let isCurrent, !isCurrent() { throw CancellationError() }
        if let saveIsCurrent = Self.saveIsCurrent, !saveIsCurrent() { throw CancellationError() }
        let data: Data
        let response: URLResponse
        // Captured before the await: a request issued on a dead link reports only when its
        // timeout fires, and the monitor needs to know it began long before that.
        let startedAt = ContinuousClock.now
        do {
            // A redirect off the server would carry the session's cookies to a host the user never
            // chose and let its answer stand as the server's; only a same-origin one is followed.
            // A caller's delegate (upload progress) replaces this one, so it must carry the same guard.
            let delegate = delegate ?? ServerMediaRedirects()
            if useUploadTask, let body {
                (data, response) = try await session.upload(for: request, from: body, delegate: delegate)
            } else {
                (data, response) = try await dataRetryingDroppedConnection(for: request, delegate: delegate)
            }
        } catch {
            if isConnectivityFailure(error) {
                onTransportOutcome(.unreachable, startedAt)
            }
            throw DocsAPIError.network(error.localizedDescription)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw DocsAPIError.network("Response was not an HTTP response")
        }
        // Any status proves the server answered; only the status handling below differs.
        onTransportOutcome(.reachedServer, startedAt)
        try checkStatus(httpResponse, body: data, method: method, path: path, startedAt: startedAt)
        return data
    }

    /// A non-2xx answer: reported, mapped, and a 401 raises the re-login flow.
    private func checkStatus(
        _ httpResponse: HTTPURLResponse, body: Data, method: String, path: String,
        startedAt: ContinuousClock.Instant
    ) throws {
        guard !(200..<300).contains(httpResponse.statusCode) else { return }
        onRequestFailure(
            RequestFailure(method: method, path: path, statusCode: httpResponse.statusCode, body: body))
        var headers: [String: String] = [:]
        for (key, value) in httpResponse.allHeaderFields {
            if let key = key as? String, let value = value as? String {
                headers[key] = value
            }
        }
        let error = DocsAPIErrorMapper.map(
            statusCode: httpResponse.statusCode, headers: headers, requiresJSONRefusal: Self.requiresJSONRefusal
        )
        if error == .sessionExpired {
            onSessionExpired(startedAt)
        }
        throw error
    }
}
