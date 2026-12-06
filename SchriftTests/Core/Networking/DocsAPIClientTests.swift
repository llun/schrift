import XCTest

@testable import Schrift
@testable import SchriftCore

final class DocsAPIClientTests: XCTestCase {
    private let baseURL = URL(string: "https://docs.example.org/api/v1.0/")!

    override func tearDown() {
        MockURLProtocol.reset()
        super.tearDown()
    }

    private func makeClient(cookies: [HTTPCookie] = []) -> DocsAPIClient {
        DocsAPIClient(
            baseURL: baseURL,
            session: MockURLProtocol.makeSession(),
            cookieProvider: { cookies }
        )
    }

    func testGetDecodesSuccessfulResponse() async throws {
        struct Config: Decodable, Equatable { let theme: String }
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 200, headers: [:], body: #"{"theme": "indigo"}"#.data(using: .utf8)!, error: nil)
        }

        let client = makeClient()
        let config: Config = try await client.get("config/")
        XCTAssertEqual(config, Config(theme: "indigo"))
    }

    /// Collects `onTransportOutcome` calls. The hook is `@Sendable` and runs on the client
    /// actor, so the box is lock-guarded.
    private final class OutcomeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [TransportOutcome] = []
        private var instants: [ContinuousClock.Instant] = []
        func record(_ outcome: TransportOutcome, _ startedAt: ContinuousClock.Instant) {
            lock.withLock {
                stored.append(outcome)
                instants.append(startedAt)
            }
        }
        var outcomes: [TransportOutcome] { lock.withLock { stored } }
        var startInstants: [ContinuousClock.Instant] { lock.withLock { instants } }
    }

    func testAnyHTTPResponseReportsReachedServer() async {
        struct Config: Decodable {}
        let box = OutcomeBox()
        let client = DocsAPIClient(
            baseURL: baseURL,
            session: MockURLProtocol.makeSession(),
            cookieProvider: { [] },
            onTransportOutcome: { box.record($0, $1) }
        )

        // Hold the response so an instant taken while the request is provably in flight
        // separates "stamped at the start" from "stamped on completion".
        let gate = MockURLProtocol.ResponseGate()
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 200, headers: [:], body: Data("{}".utf8), error: nil, releasedBy: gate)
        }
        let task = Task { () -> Config? in try? await client.get("config/") }
        await waitUntil { MockURLProtocol.deferredDeliveryCount == 1 }
        let mid = ContinuousClock.now
        gate.open()
        _ = await task.value
        XCTAssertEqual(box.outcomes, [.reachedServer])
        guard let start = box.startInstants.first else { return XCTFail("no start instant was reported") }
        XCTAssertLessThan(start, mid, "stamped with the request's start, not when the response arrived")

        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }
        let _: Config? = try? await client.get("config/")
        XCTAssertEqual(box.outcomes, [.reachedServer, .reachedServer], "a 500 still proves the server answered")
    }

    func testConnectivityFailureReportsUnreachableAndStillThrowsNetwork() async {
        struct Config: Decodable {}
        let box = OutcomeBox()
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.notConnectedToInternet))
        }
        let client = DocsAPIClient(
            baseURL: baseURL,
            session: MockURLProtocol.makeSession(),
            cookieProvider: { [] },
            onTransportOutcome: { box.record($0, $1) }
        )

        do {
            let _: Config = try await client.get("config/")
            XCTFail("Expected error to be thrown")
        } catch let error as DocsAPIError {
            guard case .network = error else { return XCTFail("Expected .network, got \(error)") }
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
        XCTAssertEqual(box.outcomes, [.unreachable])
    }

    /// A stale keep-alive connection after resume fails the first request with -1005 on a working
    /// network. A `GET` gets one fresh attempt instead of surfacing that as a failure.
    func testGetRetriesOnceWhenThePooledConnectionWasLost() async throws {
        struct Config: Decodable, Equatable { let theme: String }
        let attempts = AttemptCounter()
        let box = OutcomeBox()
        MockURLProtocol.stubHandler = { _ in
            if attempts.next() == 1 {
                return .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.networkConnectionLost))
            }
            return .init(statusCode: 200, headers: [:], body: #"{"theme": "indigo"}"#.data(using: .utf8)!, error: nil)
        }
        let client = DocsAPIClient(
            baseURL: baseURL,
            session: MockURLProtocol.makeSession(),
            cookieProvider: { [] },
            onTransportOutcome: { box.record($0, $1) }
        )

        let config: Config = try await client.get("config/")

        XCTAssertEqual(config, Config(theme: "indigo"))
        XCTAssertEqual(attempts.count, 2)
        XCTAssertEqual(box.outcomes, [.reachedServer], "The recovered request is no evidence of being offline")
    }

    func testGetThatLosesItsConnectionTwiceStillFails() async {
        struct Config: Decodable {}
        let attempts = AttemptCounter()
        MockURLProtocol.stubHandler = { _ in
            _ = attempts.next()
            return .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.networkConnectionLost))
        }
        let client = makeClient()

        do {
            let _: Config = try await client.get("config/")
            XCTFail("Expected error to be thrown")
        } catch let error as DocsAPIError {
            guard case .network = error else { return XCTFail("Expected .network, got \(error)") }
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
        XCTAssertEqual(attempts.count, 2, "Retried exactly once")
    }

    func testMutatingRequestIsNeverRetriedAfterALostConnection() async {
        let attempts = AttemptCounter()
        MockURLProtocol.stubHandler = { _ in
            _ = attempts.next()
            return .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.networkConnectionLost))
        }
        let client = makeClient()

        do {
            try await client.sendVoid(path: "documents/", method: "POST", body: Data("{}".utf8))
            XCTFail("Expected error to be thrown")
        } catch let error as DocsAPIError {
            guard case .network = error else { return XCTFail("Expected .network, got \(error)") }
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
        XCTAssertEqual(attempts.count, 1, "The server may have acted on the first POST")
    }

    private final class AttemptCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func next() -> Int {
            lock.withLock {
                value += 1
                return value
            }
        }
        var count: Int { lock.withLock { value } }
    }

    func testUnauthorizedResponseThrowsSessionExpired() async {
        struct Config: Decodable {}
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 401, headers: [:], body: Data(), error: nil)
        }

        let client = makeClient()
        do {
            let _: Config = try await client.get("users/me/")
            XCTFail("Expected error to be thrown")
        } catch let error as DocsAPIError {
            XCTAssertEqual(error, .sessionExpired)
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    func testUnauthorizedResponseFiresOnSessionExpiredAndStillThrows() async {
        struct Config: Decodable {}
        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func set() { lock.withLock { value = true } }
            var isSet: Bool { lock.withLock { value } }
        }
        let fired = Flag()
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 401, headers: [:], body: Data(), error: nil)
        }

        let client = DocsAPIClient(
            baseURL: baseURL,
            session: MockURLProtocol.makeSession(),
            cookieProvider: { [] },
            onSessionExpired: { _ in fired.set() }
        )
        do {
            let _: Config = try await client.get("users/me/")
            XCTFail("Expected error to be thrown")
        } catch let error as DocsAPIError {
            XCTAssertEqual(error, .sessionExpired)
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
        XCTAssertTrue(fired.isSet)
    }

    func testSuccessAndServerErrorDoNotFireOnSessionExpired() async {
        struct Config: Decodable { let theme: String }
        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func set() { lock.withLock { value = true } }
            var isSet: Bool { lock.withLock { value } }
        }
        let fired = Flag()
        let client = DocsAPIClient(
            baseURL: baseURL,
            session: MockURLProtocol.makeSession(),
            cookieProvider: { [] },
            onSessionExpired: { _ in fired.set() }
        )

        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 200, headers: [:], body: #"{"theme": "indigo"}"#.data(using: .utf8)!, error: nil)
        }
        let _: Config? = try? await client.get("config/")

        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 500, headers: [:], body: Data(), error: nil)
        }
        let _: Config? = try? await client.get("config/")

        XCTAssertFalse(fired.isSet)
    }

    func testRateLimitedResponseCarriesRetryAfter() async {
        struct Config: Decodable {}
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 429, headers: ["Retry-After": "12"], body: Data(), error: nil)
        }

        let client = makeClient()
        do {
            let _: Config = try await client.get("documents/")
            XCTFail("Expected error to be thrown")
        } catch let error as DocsAPIError {
            XCTAssertEqual(error, .rateLimited(retryAfter: 12))
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    func testNetworkFailureMapsToNetworkError() async {
        struct Config: Decodable {}
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.notConnectedToInternet))
        }

        let client = makeClient()
        do {
            let _: Config = try await client.get("config/")
            XCTFail("Expected error to be thrown")
        } catch let error as DocsAPIError {
            guard case .network = error else {
                return XCTFail("Expected .network, got \(error)")
            }
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    func testMutatingRequestAttachesCsrfTokenFromCookies() async throws {
        struct Empty: Decodable {}
        let cookie = HTTPCookie(properties: [
            .domain: "docs.example.org",
            .path: "/",
            .name: "csrftoken",
            .value: "test-csrf-value",
        ])!
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 200, headers: [:], body: "{}".data(using: .utf8)!, error: nil)
        }

        let client = makeClient(cookies: [cookie])
        let _: Empty = try await client.send(path: "documents/1/", method: "PATCH", body: "{}".data(using: .utf8))

        XCTAssertEqual(MockURLProtocol.lastRequest?.value(forHTTPHeaderField: "X-CSRFToken"), "test-csrf-value")
    }

    func testGetRequestDoesNotAttachCsrfToken() async throws {
        struct Empty: Decodable {}
        let cookie = HTTPCookie(properties: [
            .domain: "docs.example.org",
            .path: "/",
            .name: "csrftoken",
            .value: "test-csrf-value",
        ])!
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 200, headers: [:], body: "{}".data(using: .utf8)!, error: nil)
        }

        let client = makeClient(cookies: [cookie])
        let _: Empty = try await client.get("documents/")

        XCTAssertNil(MockURLProtocol.lastRequest?.value(forHTTPHeaderField: "X-CSRFToken"))
    }

    // Django's CsrfViewMiddleware rejects unsafe requests on HTTPS that carry a
    // valid token but no Origin/Referer ("CSRF Failed: Referer checking failed -
    // no Referer."). These regression tests pin the Origin/Referer headers that
    // every write must carry, matching the site origin — not the /api/v1.0/ path.
    func testMutatingRequestAttachesOriginAndRefererForSiteOrigin() async throws {
        struct Empty: Decodable {}
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 200, headers: [:], body: "{}".data(using: .utf8)!, error: nil)
        }

        let client = makeClient()
        let _: Empty = try await client.send(path: "documents/1/", method: "PATCH", body: "{}".data(using: .utf8))

        XCTAssertEqual(MockURLProtocol.lastRequest?.value(forHTTPHeaderField: "Origin"), "https://docs.example.org")
        XCTAssertEqual(MockURLProtocol.lastRequest?.value(forHTTPHeaderField: "Referer"), "https://docs.example.org/")
    }

    func testPostRequestAttachesOrigin() async throws {
        struct Empty: Decodable {}
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 201, headers: [:], body: "{}".data(using: .utf8)!, error: nil)
        }

        let client = makeClient()
        let _: Empty = try await client.send(path: "documents/", method: "POST", body: "{}".data(using: .utf8))

        XCTAssertEqual(MockURLProtocol.lastRequest?.value(forHTTPHeaderField: "Origin"), "https://docs.example.org")
    }

    func testMutatingRequestUsesBracketedOriginForIPv6Host() async throws {
        struct Empty: Decodable {}
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 200, headers: [:], body: "{}".data(using: .utf8)!, error: nil)
        }
        let client = DocsAPIClient(
            baseURL: URL(string: "https://[fe80::1]:8443/api/v1.0/")!,
            session: MockURLProtocol.makeSession(),
            cookieProvider: { [] }
        )
        let _: Empty = try await client.send(path: "documents/", method: "POST", body: "{}".data(using: .utf8))

        XCTAssertEqual(MockURLProtocol.lastRequest?.value(forHTTPHeaderField: "Origin"), "https://[fe80::1]:8443")
        XCTAssertEqual(MockURLProtocol.lastRequest?.value(forHTTPHeaderField: "Referer"), "https://[fe80::1]:8443/")
    }

    func testGetRequestDoesNotAttachOriginOrReferer() async throws {
        struct Empty: Decodable {}
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 200, headers: [:], body: "{}".data(using: .utf8)!, error: nil)
        }

        let client = makeClient()
        let _: Empty = try await client.get("documents/")

        XCTAssertNil(MockURLProtocol.lastRequest?.value(forHTTPHeaderField: "Origin"))
        XCTAssertNil(MockURLProtocol.lastRequest?.value(forHTTPHeaderField: "Referer"))
    }

    // MARK: - Server-relative URL resolution

    func testAbsoluteServerURLResolvesAgainstServerRootNotAPIBase() async {
        let url = await makeClient().absoluteServerURL(for: "/media/1111/attachments/2222.jpg")
        XCTAssertEqual(url?.absoluteString, "https://docs.example.org/media/1111/attachments/2222.jpg")
    }

    func testAbsoluteServerURLPreservesPort() async {
        let client = DocsAPIClient(
            baseURL: URL(string: "https://docs.example.org:8443/api/v1.0/")!,
            session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        let url = await client.absoluteServerURL(for: "/media/a.jpg")
        XCTAssertEqual(url?.absoluteString, "https://docs.example.org:8443/media/a.jpg")
    }

    /// The URL is embedded in a document every collaborator reads. An address stored before the
    /// address field refused credentials must not put them there.
    func testAbsoluteServerURLNeverCarriesCredentials() async {
        let client = DocsAPIClient(
            baseURL: URL(string: "https://alice:secret@docs.example.org/api/v1.0/")!,
            session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        let url = await client.absoluteServerURL(for: "/media/1111/attachments/2222.jpg")
        XCTAssertEqual(url?.absoluteString, "https://docs.example.org/media/1111/attachments/2222.jpg")
        let named = await client.absoluteServerURL(for: "//bob:other@docs.example.org/media/a.jpg")
        XCTAssertEqual(named?.absoluteString, "https://docs.example.org/media/a.jpg")
    }

    /// The path is server-controlled and gets embedded in a persisted, shared
    /// document. `URL(string:relativeTo:)` will happily leave the origin, so the
    /// resolver must pin scheme + host + port.
    func testAbsoluteServerURLRejectsOffOriginPaths() async {
        let client = makeClient()
        for hostile in [
            "//evil.com/x.jpg",  // protocol-relative authority
            "https://evil.com/x.jpg",  // absolute, other host
            "http://docs.example.org/x.jpg",  // scheme downgrade
            "javascript:alert(1)",
            "data:image/svg+xml;base64,AAAA",
            "file:///etc/passwd",
            "///evil.com/x",
        ] {
            let url = await client.absoluteServerURL(for: hostile)
            XCTAssertNil(url, "absoluteServerURL must reject \(hostile), got \(String(describing: url))")
        }
    }

    func testAbsoluteServerURLRejectsAPortChange() async {
        let url = await makeClient().absoluteServerURL(for: "https://docs.example.org:8443/media/a.jpg")
        XCTAssertNil(url)
    }

    /// Dot segments normalize within the origin, so they stay allowed.
    func testAbsoluteServerURLAllowsPathTraversalThatStaysOnOrigin() async {
        let url = await makeClient().absoluteServerURL(for: "/media/../../evil")
        XCTAssertEqual(url?.host, "docs.example.org")
    }

    // MARK: - Redirects

    /// An API request follows a redirect only within the server: anywhere else would carry the
    /// session's cookies to a host the reader never chose and let its answer stand as the server's.
    /// A refused redirect ends the request on the 3xx, which the status mapping reports.
    func testGetFollowsARedirectOnlyWithinTheServer() async throws {
        struct Config: Decodable, Equatable { let theme: String }
        for (target, followed) in [
            ("https://docs.example.org/api/v1.0/moved/", true),
            ("https://cdn.example.net/api/v1.0/moved/", false),
            ("http://docs.example.org/api/v1.0/moved/", false),
            ("https://docs.example.org:8443/api/v1.0/moved/", false),
            ("https://user@docs.example.org/api/v1.0/moved/", false),
        ] {
            let moved = try XCTUnwrap(URL(string: target))
            let log = RequestRecorder()
            MockURLProtocol.stubHandler = { request in
                log.record(request)
                return request.url?.path == "/api/v1.0/config"
                    ? .redirect(to: moved)
                    : .init(
                        statusCode: 200, headers: [:], body: Data(#"{"theme": "indigo"}"#.utf8), error: nil)
            }
            let client = makeClient()

            if followed {
                let config: Config = try await client.get("config/")
                XCTAssertEqual(config, Config(theme: "indigo"), target)
            } else {
                do {
                    let _: Config = try await client.get("config/")
                    XCTFail("Expected the redirect to \(target) to be refused")
                } catch let error as DocsAPIError {
                    XCTAssertEqual(error, .server(statusCode: 302), target)
                }
            }
            XCTAssertEqual(log.count(ofMethod: "GET", urlContaining: "/api/v1.0/config/"), 1, target)
            XCTAssertEqual(log.count(ofMethod: "GET", urlContaining: "moved/"), followed ? 1 : 0, target)
        }
    }

    /// A mutating request is refused the same way, so the other host never sees the POST or the
    /// CSRF token and cookies that go with it.
    func testMutatingRequestRefusesACrossHostRedirect() async throws {
        let moved = try XCTUnwrap(URL(string: "https://cdn.example.net/api/v1.0/documents/"))
        let log = RequestRecorder()
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return request.url?.path == "/api/v1.0/documents"
                ? .redirect(to: moved)
                : .init(statusCode: 200, headers: [:], body: Data("{}".utf8), error: nil)
        }
        let client = makeClient()

        do {
            try await client.sendVoid(path: "documents/", method: "POST", body: Data("{}".utf8))
            XCTFail("Expected the redirect to be refused")
        } catch let error as DocsAPIError {
            XCTAssertEqual(error, .server(statusCode: 302))
        }
        XCTAssertEqual(log.count(ofMethod: "POST", urlContaining: "/api/v1.0/documents/"), 1)
        XCTAssertEqual(log.count(ofMethod: "POST", urlContaining: "cdn.example.net"), 0)
    }

    /// `URLCache` keys a response by URL alone, so the API session keeps none: the next account on
    /// the device is never answered from the previous one's cached document or attachment.
    func testTheDefaultSessionKeepsNoHTTPCacheButSharesTheCookieStore() {
        let configuration = DocsAPIClient.uncachedSession.configuration
        XCTAssertNil(configuration.urlCache)
        XCTAssertEqual(configuration.requestCachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertTrue(configuration.httpCookieStorage === HTTPCookieStorage.shared, "sign-in cookies still apply")
        XCTAssertTrue(configuration.httpShouldSetCookies)
    }

    /// The confirmation's session has its own cookie store, a fresh one per confirmation: a stale
    /// confirmation's `Set-Cookie` lands there, never in the shared store. No credential store or
    /// cache is shared either.
    func testTheConfirmationSessionKeepsItsOwnCookieStore() throws {
        let configuration = DocsAPIClient.confirmationConfiguration()
        let store = try XCTUnwrap(configuration.httpCookieStorage)
        XCTAssertFalse(store === HTTPCookieStorage.shared)
        XCTAssertFalse(store === DocsAPIClient.confirmationConfiguration().httpCookieStorage)
        // Not defaults: an ephemeral configuration has its own cache and credential store.
        XCTAssertNil(configuration.urlCredentialStorage)
        XCTAssertNil(configuration.urlCache)
    }

    /// The confirmation client sends the handover's cookies from its own store and keeps the
    /// answer's `Set-Cookie` there, for the caller to install only if it is still current.
    func testTheConfirmationClientKeepsSetCookieInItsOwnStore() async throws {
        let serverURL = try XCTUnwrap(URL(string: "https://docs.example.org"))
        let handover = try XCTUnwrap(
            HTTPCookie(properties: [
                .domain: "docs.example.org", .path: "/", .name: "sessionid", .value: "fake-handover",
            ]))
        MockURLProtocol.stubHandler = { _ in
            .init(
                statusCode: 200, headers: ["Set-Cookie": "sessionid=fake-rotated; Path=/"],
                body: Data("{}".utf8), error: nil)
        }
        let client = DocsAPIClient.confirmation(
            serverURL: serverURL, cookies: [handover],
            configuration: MockURLProtocol.routing(DocsAPIClient.confirmationConfiguration()))
        struct Empty: Decodable {}
        _ = try await client.get("users/me/") as Empty

        XCTAssertEqual(MockURLProtocol.lastRequest?.value(forHTTPHeaderField: "Cookie"), "sessionid=fake-handover")
        let cookies = await client.confirmationCookies()
        XCTAssertEqual(cookies.map(\.value), ["fake-rotated"])
    }
}
