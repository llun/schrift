import XCTest

@testable import Schrift
@testable import SchriftCore

final class AttachmentEndpointsClientTests: XCTestCase {
    private let baseURL = URL(string: "https://docs.example.org/api/v1.0/")!
    private let documentID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!

    override func tearDown() {
        MockURLProtocol.reset()
        super.tearDown()
    }

    private func makeClient() -> DocsAPIClient {
        DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
    }

    // MARK: - Upload

    func testUploadAttachmentPostsMultipartFileAndReturnsFilePath() async throws {
        let responseBody = Data(
            #"{"file": "/api/v1.0/documents/11111111-1111-4111-8111-111111111111/media-check/?key=11111111-1111-4111-8111-111111111111%2Fattachments%2F22222222-2222-4222-8222-222222222222.jpg"}"#
                .utf8)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 201, headers: [:], body: responseBody, error: nil) }
        let payload = Data([0xFF, 0xD8, 0xFF, 0xE0])

        let file = try await makeClient().uploadAttachment(
            documentID: documentID, fileName: "photo.jpg", contentType: "image/jpeg", data: payload)

        XCTAssertTrue(file.hasSuffix("2222.jpg"))
        let request = try XCTUnwrap(MockURLProtocol.lastRequest)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(
            request.url?.absoluteString,
            "https://docs.example.org/api/v1.0/documents/\(documentID.uuidString.lowercased())/attachment-upload/")

        let contentType = try XCTUnwrap(request.value(forHTTPHeaderField: "Content-Type"))
        let prefix = "multipart/form-data; boundary="
        XCTAssertTrue(contentType.hasPrefix(prefix))
        let boundary = String(contentType.dropFirst(prefix.count))

        let body = try XCTUnwrap(bodyData(from: request))
        let bodyString = String(decoding: body, as: UTF8.self)
        XCTAssertTrue(bodyString.contains("--\(boundary)\r\n"))
        XCTAssertTrue(bodyString.contains(#"Content-Disposition: form-data; name="file"; filename="photo.jpg""#))
        XCTAssertTrue(bodyString.contains("Content-Type: image/jpeg"))
        XCTAssertTrue(bodyString.contains("--\(boundary)--\r\n"))
        XCTAssertNotNil(body.range(of: payload))
    }

    /// The upload is a non-GET request, so it must route through `send` and pick
    /// up the CSRF/Origin/Referer headers Django's middleware requires.
    /// PR13a review V1: an upload bound to a sign-in generation is checked
    /// when its request is built; a changed account sends nothing.
    func testAnUploadFromAnEarlierSignInIsNeverSent() async throws {
        let log = RequestRecorder()
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return .init(statusCode: 201, headers: [:], body: Data(#"{"file": "/x"}"#.utf8), error: nil)
        }
        let clock = SignInGenerationClock()
        let isCurrent = clock.isCurrent()
        clock.advance()
        do {
            _ = try await makeClient().uploadAttachment(
                documentID: documentID, fileName: "photo.jpg", contentType: "image/jpeg", data: Data([0xFF]),
                isCurrent: isCurrent)
            XCTFail("sent")
        } catch is CancellationError {
        } catch {
            XCTFail("\(error)")
        }
        XCTAssertEqual(log.count(ofMethod: "POST", urlContaining: "attachment-upload"), 0)
        // The same generation sends.
        _ = try await makeClient().uploadAttachment(
            documentID: documentID, fileName: "photo.jpg", contentType: "image/jpeg", data: Data([0xFF]),
            isCurrent: clock.isCurrent())
        XCTAssertEqual(log.count(ofMethod: "POST", urlContaining: "attachment-upload"), 1)
    }

    func testUploadAttachmentSendsCSRFAndOriginHeaders() async throws {
        let responseBody = Data(#"{"file": "/api/v1.0/documents/1/media-check/?key=1%2Fattachments%2F2.jpg"}"#.utf8)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 201, headers: [:], body: responseBody, error: nil) }
        let cookie = HTTPCookie(properties: [
            .domain: "docs.example.org", .path: "/", .name: "csrftoken", .value: "tok123",
        ])!
        let client = DocsAPIClient(
            baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [cookie] })

        _ = try await client.uploadAttachment(
            documentID: documentID, fileName: "photo.jpg", contentType: "image/jpeg", data: Data([0xFF]))

        let request = try XCTUnwrap(MockURLProtocol.lastRequest)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-CSRFToken"), "tok123")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), "https://docs.example.org")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Referer"), "https://docs.example.org/")
    }

    func testUploadFailureMapsToDocsAPIError() async {
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 400, headers: [:], body: Data(), error: nil) }
        do {
            _ = try await makeClient().uploadAttachment(
                documentID: documentID, fileName: "photo.jpg", contentType: "image/jpeg", data: Data())
            XCTFail("Expected DocsAPIError")
        } catch let error as DocsAPIError {
            XCTAssertEqual(error, .server(statusCode: 400))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testUploadForbiddenMapsToForbidden() async {
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 403, headers: [:], body: Data(), error: nil) }
        do {
            _ = try await makeClient().uploadAttachment(
                documentID: documentID, fileName: "photo.jpg", contentType: "image/jpeg", data: Data())
            XCTFail("Expected DocsAPIError")
        } catch let error as DocsAPIError {
            XCTAssertEqual(error, .forbidden)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - Media check

    func testCheckMediaDecodesReadyResponse() async throws {
        let responseBody = Data(#"{"status": "ready", "file": "/media/1111/attachments/2222.jpg"}"#.utf8)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: responseBody, error: nil) }

        let response = try await makeClient().checkMedia(
            path: "/api/v1.0/documents/1111/media-check/?key=1111%2Fattachments%2F2222.jpg")

        XCTAssertEqual(response, MediaCheckResponse(status: "ready", file: "/media/1111/attachments/2222.jpg"))
        // The server-provided path is rooted, so it must resolve against the host
        // root — NOT get the /api/v1.0/ base appended a second time.
        XCTAssertEqual(
            MockURLProtocol.lastRequest?.url?.absoluteString,
            "https://docs.example.org/api/v1.0/documents/1111/media-check/?key=1111%2Fattachments%2F2222.jpg")
        XCTAssertEqual(MockURLProtocol.lastRequest?.httpMethod, "GET")
    }

    func testCheckMediaDecodesProcessingResponseWithNoFile() async throws {
        let responseBody = Data(#"{"status": "processing"}"#.utf8)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: responseBody, error: nil) }

        let response = try await makeClient().checkMedia(path: "/api/v1.0/documents/1/media-check/?key=k")

        XCTAssertEqual(response, MediaCheckResponse(status: "processing", file: nil))
        XCTAssertNotEqual(response.status, MediaCheckResponse.readyStatus)
    }

    // MARK: - Media download

    func testMediaDataFetchesTheRootedPathAgainstTheOriginAndReturnsBytes() async throws {
        // Arbitrary bytes with an embedded NUL and a byte that is not valid
        // UTF-8: attachments are opaque, so nothing may transcode them.
        let payload = Data([0x25, 0x50, 0x44, 0x46, 0x00, 0xFF, 0xFE, 0x0A])
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: payload, error: nil) }

        let data = try await makeClient().mediaData(
            path: "/media/\(documentID.uuidString.lowercased())/attachments/2222.pdf")

        XCTAssertEqual(data, payload)
        // Resolves against the host root, NOT the /api/v1.0/ base.
        XCTAssertEqual(
            MockURLProtocol.lastRequest?.url?.absoluteString,
            "https://docs.example.org/media/\(documentID.uuidString.lowercased())/attachments/2222.pdf")
        XCTAssertEqual(MockURLProtocol.lastRequest?.httpMethod, "GET")
    }

    /// Same contract as `checkMedia`: the path comes from document content, so a
    /// hostile one must never reach `URLSession`.
    func testMediaDataRejectsOffOriginPathsWithoutIssuingARequest() async {
        for hostile in [
            "//evil.com/media/x.pdf", "https://evil.com/media/x.pdf", "http://evil.com/x",
            "javascript:alert(1)", "file:///etc/passwd", "media/relative.pdf", "",
        ] {
            let log = RequestRecorder()
            MockURLProtocol.stubHandler = { request in
                log.record(request)
                return .init(statusCode: 200, headers: [:], body: Data(), error: nil)
            }
            do {
                _ = try await makeClient().mediaData(path: hostile)
                XCTFail("Expected mediaData to reject \(hostile)")
            } catch let error as DocsAPIError {
                if case .network = error {
                } else {
                    XCTFail("Expected .network for \(hostile), got \(error)")
                }
            } catch {
                XCTFail("Unexpected error for \(hostile): \(error)")
            }
            XCTAssertTrue(log.methods.isEmpty, "mediaData must not issue any request for \(hostile)")
        }
    }

    func testMediaDataForbiddenMapsToForbidden() async {
        // Revoked access to another document's attachment: the loader must be
        // able to tell this from a transport failure.
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 403, headers: [:], body: Data(), error: nil) }
        do {
            _ = try await makeClient().mediaData(path: "/media/1111/attachments/2222.pdf")
            XCTFail("Expected DocsAPIError")
        } catch let error as DocsAPIError {
            XCTAssertEqual(error, .forbidden)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testMediaDataServerErrorMapsToServer() async {
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }
        do {
            _ = try await makeClient().mediaData(path: "/media/1111/attachments/2222.pdf")
            XCTFail("Expected DocsAPIError")
        } catch let error as DocsAPIError {
            XCTAssertEqual(error, .server(statusCode: 500))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - Media-check path validation

    /// The media-check path is the one request URL the *server* chooses. It must
    /// not be able to steer our HTTP client off-origin.
    ///
    /// Asserts on a URL-filtered recorder rather than `MockURLProtocol.lastRequest`:
    /// that static is set by *any* request, and a lingering save from another test
    /// class's `DocumentSaveCoordinator` would clobber it.
    func testCheckMediaRejectsOffOriginPathsWithoutIssuingARequest() async {
        for hostile in [
            "//evil.com/x", "https://evil.com/x", "http://evil.com/x", "javascript:alert(1)",
            "file:///etc/passwd", "api/v1.0/relative",
        ] {
            let log = RequestRecorder()
            MockURLProtocol.stubHandler = { request in
                log.record(request)
                return .init(statusCode: 200, headers: [:], body: Data(), error: nil)
            }
            do {
                _ = try await makeClient().checkMedia(path: hostile)
                XCTFail("Expected checkMedia to reject \(hostile)")
            } catch let error as DocsAPIError {
                // Not `guard … else { continue }`: a `continue` here would skip the
                // request-count assertion on exactly the buggy path that issues a
                // request and then throws `.decoding`, leaving it only ever reached
                // after a correct rejection (where the log is trivially empty).
                if case .network = error {
                } else {
                    XCTFail("Expected .network for \(hostile), got \(error)")
                }
            } catch {
                XCTFail("Unexpected error for \(hostile): \(error)")
            }
            // The invariant is "no request at all", not "no request to a particular
            // host": a substring count is structurally zero for these inputs even if
            // checkMedia wrongly issued a GET to some other URL. Assert the recorder
            // saw nothing, which a rejected path guarantees and a leaked one violates.
            XCTAssertTrue(
                log.methods.isEmpty, "checkMedia must not issue any request for \(hostile)")
        }
    }

    func testIsSameOriginPathAcceptsOnlyPathAbsoluteReferences() {
        XCTAssertTrue(isSameOriginPath("/api/v1.0/documents/1/media-check/?key=k"))
        XCTAssertTrue(isSameOriginPath("/media/a.jpg"))
        XCTAssertFalse(isSameOriginPath("//evil.com/x"))
        XCTAssertFalse(isSameOriginPath("https://evil.com/x"))
        XCTAssertFalse(isSameOriginPath("relative/path"))
        XCTAssertFalse(isSameOriginPath(""))
    }

    // MARK: - Pure helpers

    func testMultipartBodyIsDeterministicAndCRLFDelimited() throws {
        let body = try XCTUnwrap(
            multipartFormDataBody(
                boundary: "B", fieldName: "file", fileName: "photo.jpg", contentType: "image/jpeg",
                fileData: Data("abc".utf8)))
        XCTAssertEqual(
            String(decoding: body, as: UTF8.self),
            "--B\r\nContent-Disposition: form-data; name=\"file\"; filename=\"photo.jpg\"\r\n"
                + "Content-Type: image/jpeg\r\n\r\nabc\r\n--B--\r\n")
    }

    func testMultipartBodyPreservesBinaryPayloadExactly() throws {
        // Raw JPEG bytes must survive untouched — no UTF-8 round trip. The
        // payload here contains a NUL and bytes that are invalid UTF-8.
        let payload = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46])
        let body = try XCTUnwrap(
            multipartFormDataBody(
                boundary: "B", fieldName: "file", fileName: "photo.jpg", contentType: "image/jpeg",
                fileData: payload))

        XCTAssertNotNil(body.range(of: payload))
        let trailer = Data("\r\n--B--\r\n".utf8)
        XCTAssertEqual(body.suffix(trailer.count), trailer)
    }

    /// The sole caller passes constants, but the signature invites a future caller
    /// to pass the picked asset's real filename — which is user-controlled. A
    /// quote or CRLF would break out of the multipart (or HTTP) header.
    ///
    /// Note `"\r\n"` is ONE Swift `Character` (an extended grapheme cluster), so a
    /// `Character`-based check silently misses it. Lone CR and lone LF are covered
    /// too, to pin that the guard compares unicode scalars.
    func testMultipartBodyRejectsHeaderInjectingTokens() {
        let payload = Data("abc".utf8)
        XCTAssertNil(
            multipartFormDataBody(
                boundary: "B", fieldName: "file", fileName: "a\rb", contentType: "image/jpeg", fileData: payload))
        XCTAssertNil(
            multipartFormDataBody(
                boundary: "B", fieldName: "file", fileName: "a\nb", contentType: "image/jpeg", fileData: payload))
        XCTAssertNil(
            multipartFormDataBody(
                boundary: "B", fieldName: "fi\"le", fileName: "photo.jpg", contentType: "image/jpeg",
                fileData: payload))
        XCTAssertNil(
            multipartFormDataBody(
                boundary: "B", fieldName: "file", fileName: "a\"; name=\"evil", contentType: "image/jpeg",
                fileData: payload))
        XCTAssertNil(
            multipartFormDataBody(
                boundary: "B", fieldName: "file", fileName: "a\r\nX-Evil: 1", contentType: "image/jpeg",
                fileData: payload))
        XCTAssertNil(
            multipartFormDataBody(
                boundary: "B", fieldName: "file", fileName: "photo.jpg", contentType: "image/jpeg\r\nX-Evil: 1",
                fileData: payload))
        XCTAssertNil(
            multipartFormDataBody(
                boundary: "B\r\n", fieldName: "file", fileName: "photo.jpg", contentType: "image/jpeg",
                fileData: payload))
    }

    func testUploadAttachmentRejectsHeaderInjectingFileName() async {
        let log = RequestRecorder()
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return .init(statusCode: 201, headers: [:], body: Data(), error: nil)
        }
        do {
            _ = try await makeClient().uploadAttachment(
                documentID: documentID, fileName: "a\r\nX-Evil: 1", contentType: "image/jpeg", data: Data([0xFF]))
            XCTFail("Expected DocsAPIError")
        } catch let error as DocsAPIError {
            guard case .network = error else { return XCTFail("Expected .network, got \(error)") }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(log.count(ofMethod: "POST", urlContaining: "attachment-upload"), 0)
    }

    func testAttachmentKeyDecodesPercentEncodedKey() {
        XCTAssertEqual(
            attachmentKey(fromMediaCheckPath: "/api/v1.0/documents/1/media-check/?key=1%2Fattachments%2F2.jpg"),
            "1/attachments/2.jpg")
        XCTAssertNil(attachmentKey(fromMediaCheckPath: "/api/v1.0/documents/1/media-check/"))
        XCTAssertNil(attachmentKey(fromMediaCheckPath: "not a url ?? key"))
    }

    // MARK: - Ready media URL

    private let checkPath = "/api/v1.0/documents/1111/media-check/?key=1111%2Fattachments%2F2222.jpg"

    func testReadyMediaURLRetriesWhileProcessingThenReturnsTheServersFile() async {
        let log = RequestRecorder()
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            let ready = log.count(ofMethod: "GET") >= 3
            let body =
                ready
                ? #"{"status": "ready", "file": "/media/1111/attachments/2222-final.jpg"}"#
                : #"{"status": "processing"}"#
            return .init(statusCode: 200, headers: [:], body: Data(body.utf8), error: nil)
        }

        let url = await makeClient().readyMediaURLString(
            fromMediaCheckPath: checkPath, maxAttempts: 5, retryInterval: .milliseconds(1))

        XCTAssertEqual(url, "https://docs.example.org/media/1111/attachments/2222-final.jpg")
        XCTAssertEqual(log.count(ofMethod: "GET"), 3, "stops polling as soon as the file is ready")
    }

    func testReadyMediaURLFallsBackToTheKeyDerivedURLAfterTheBudget() async {
        let log = RequestRecorder()
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return .init(statusCode: 200, headers: [:], body: Data(#"{"status": "processing"}"#.utf8), error: nil)
        }

        let url = await makeClient().readyMediaURLString(
            fromMediaCheckPath: checkPath, maxAttempts: 3, retryInterval: .milliseconds(1))

        XCTAssertEqual(url, "https://docs.example.org/media/1111/attachments/2222.jpg")
        XCTAssertEqual(log.count(ofMethod: "GET"), 3)
    }

    func testReadyMediaURLTreatsFailedChecksAsNotReadyAndStillFallsBack() async {
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }

        let url = await makeClient().readyMediaURLString(
            fromMediaCheckPath: checkPath, maxAttempts: 2, retryInterval: .milliseconds(1))

        XCTAssertEqual(url, "https://docs.example.org/media/1111/attachments/2222.jpg")
    }

    func testReadyMediaURLIsNilWhenThePathCarriesNoKey() async {
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 200, headers: [:], body: Data(#"{"status": "processing"}"#.utf8), error: nil)
        }

        let url = await makeClient().readyMediaURLString(
            fromMediaCheckPath: "/api/v1.0/documents/1111/media-check/", maxAttempts: 2,
            retryInterval: .milliseconds(1))

        XCTAssertNil(url)
    }

    func testReadyMediaURLIgnoresAnOffOriginReadyFileAndFallsBack() async {
        MockURLProtocol.stubHandler = { _ in
            .init(
                statusCode: 200, headers: [:],
                body: Data(#"{"status": "ready", "file": "//evil.example/x.jpg"}"#.utf8), error: nil)
        }

        let url = await makeClient().readyMediaURLString(
            fromMediaCheckPath: checkPath, maxAttempts: 1, retryInterval: .milliseconds(1))

        XCTAssertEqual(url, "https://docs.example.org/media/1111/attachments/2222.jpg")
    }
    // MARK: - Redirects

    /// A file on the server follows a redirect only within the server: any other host would learn that
    /// this reader opened the file. Both ways a file is fetched (into memory, streamed to disk) refuse.
    /// The progress delegate replaces the client's redirect guard, so it must refuse an off-server
    /// redirect itself: the upload (and any session cookie) never reaches another host.
    func testAnUploadWithProgressNeverFollowsARedirectOffTheServer() async throws {
        let away = try XCTUnwrap(URL(string: "https://cdn.example.net/upload"))
        let log = RequestRecorder()
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return request.url?.host == "docs.example.org"
                ? .redirect(to: away) : .init(statusCode: 201, headers: [:], body: Data(), error: nil)
        }
        _ = try? await makeClient().uploadAttachment(
            documentID: UUID(), fileName: "photo.jpg", contentType: "image/jpeg", data: Data("jpeg".utf8),
            onProgress: { _ in })
        XCTAssertEqual(log.count(ofMethod: "POST", urlContaining: "cdn.example.net"), 0)
        XCTAssertEqual(log.count(ofMethod: "GET", urlContaining: "cdn.example.net"), 0)
    }

    func testMediaDownloadsFollowARedirectOnlyWithinTheServer() async throws {
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("AttachmentEndpointsClientTests.\(UUID().uuidString).mp4")
        addTeardownBlock { try? FileManager.default.removeItem(at: destination) }
        for (target, followed) in [
            ("https://docs.example.org/media/moved.mp4", true),
            ("https://cdn.example.net/moved.mp4", false),
            ("http://docs.example.org/media/moved.mp4", false),
            ("https://docs.example.org:8443/media/moved.mp4", false),
            ("https://user@docs.example.org/media/moved.mp4", false),
            ("https://%FF@docs.example.org/media/moved.mp4", false),
        ] {
            let moved = try XCTUnwrap(URL(string: target))
            let log = RequestRecorder()
            MockURLProtocol.stubHandler = { request in
                log.record(request)
                return request.url?.path == "/media/a.mp4"
                    ? .redirect(to: moved) : .init(statusCode: 200, headers: [:], body: Data("file".utf8), error: nil)
            }
            let client = makeClient()

            let data = try? await client.mediaData(path: "/media/a.mp4")
            XCTAssertEqual(data, followed ? Data("file".utf8) : nil, target)

            try? FileManager.default.removeItem(at: destination)
            let streamed: Void? = try? await client.mediaFile(path: "/media/a.mp4", to: destination, byteLimit: 64)
            XCTAssertEqual(streamed != nil, followed, target)
            XCTAssertEqual(FileManager.default.fileExists(atPath: destination.path), followed, target)

            XCTAssertEqual(log.count(ofMethod: "GET", urlContaining: "/media/a.mp4"), 2, target)
            XCTAssertEqual(log.count(ofMethod: "GET", urlContaining: "moved.mp4"), followed ? 2 : 0, target)
        }
    }

    // MARK: - Upload progress

    func testUploadProgressDelegateClampsFallsBackThrottlesAndEmitsTerminal() {
        let clock = Locked(ContinuousClock.now)
        let emitted = Locked<[Double]>([])
        let delegate = UploadProgressDelegate(
            totalBytes: 1_000,
            minInterval: .milliseconds(100),
            minDelta: 0.01,
            now: { clock.value },
            onProgress: { fraction in emitted.update { $0.append(fraction) } }
        )

        // First callback emits immediately, using fallback total when expected is unknown (-1) and clamping < 0.
        delegate.record(totalBytesSent: -50, totalBytesExpectedToSend: NSURLSessionTransferSizeUnknown)
        XCTAssertEqual(emitted.value, [0.0])

        // Under 100 ms: skipped even though delta >= 1%.
        clock.value = clock.value.advanced(by: .milliseconds(50))
        delegate.record(totalBytesSent: 100, totalBytesExpectedToSend: NSURLSessionTransferSizeUnknown)
        XCTAssertEqual(emitted.value, [0.0])

        // At 100 ms but delta < 1% (0.005): skipped.
        clock.value = clock.value.advanced(by: .milliseconds(50))
        delegate.record(totalBytesSent: 5, totalBytesExpectedToSend: NSURLSessionTransferSizeUnknown)
        XCTAssertEqual(emitted.value, [0.0])

        // At 100 ms with delta >= 1% (0.25): emitted.
        delegate.record(totalBytesSent: 250, totalBytesExpectedToSend: 1_000)
        XCTAssertEqual(emitted.value, [0.0, 0.25])

        // Terminal 1.0 (clamped when sent > total) emits even under 100 ms, and a duplicate 1.0 is suppressed.
        clock.value = clock.value.advanced(by: .milliseconds(10))
        delegate.record(totalBytesSent: 1_200, totalBytesExpectedToSend: 1_000)
        delegate.record(totalBytesSent: 1_200, totalBytesExpectedToSend: 1_000)
        XCTAssertEqual(emitted.value, [0.0, 0.25, 1.0])

        // Zero total and zero fallback never divide by zero or emit NaN.
        let emptyEmitted = Locked<[Double]>([])
        let zeroDelegate = UploadProgressDelegate(
            totalBytes: 0, onProgress: { f in emptyEmitted.update { $0.append(f) } })
        zeroDelegate.record(totalBytesSent: 10, totalBytesExpectedToSend: NSURLSessionTransferSizeUnknown)
        XCTAssertTrue(emptyEmitted.value.isEmpty)
    }

    func testUploadAttachmentUsesUploadTaskAndReportsProgressWithIdenticalHeadersAndBody() async throws {
        let responseBody = Data(
            #"{"file": "/api/v1.0/documents/11111111-1111-4111-8111-111111111111/media-check/?key=k.jpg"}"#.utf8)
        MockURLProtocol.stubHandler = { request in
            if request.httpMethod == "POST" {
                return .init(
                    statusCode: 201, headers: [:], body: responseBody, error: nil,
                    uploadProgressSteps: [(sent: 30, total: 100), (sent: 100, total: 100)])
            }
            return .init(
                statusCode: 200, headers: [:], body: Data(#"{"status": "ready", "file": "/media/k.jpg"}"#.utf8),
                error: nil)
        }
        let cookie = HTTPCookie(properties: [
            .domain: "docs.example.org", .path: "/", .name: "csrftoken", .value: "tok999",
        ])!
        let client = DocsAPIClient(
            baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [cookie] })
        let payload = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x01, 0x02])
        let reported = Locked<[Double]>([])

        let path = try await client.uploadAttachment(
            documentID: documentID, fileName: "photo.jpg", contentType: "image/jpeg", data: payload,
            onProgress: { fraction in reported.update { $0.append(fraction) } })

        XCTAssertTrue(path.hasSuffix("key=k.jpg"))
        XCTAssertTrue(MockURLProtocol.lastTaskIsUpload, "uploadAttachment must run on a URLSessionUploadTask")
        XCTAssertEqual(reported.value, [0.3, 1.0])

        let request = try XCTUnwrap(MockURLProtocol.lastRequest)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-CSRFToken"), "tok999")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), "https://docs.example.org")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Referer"), "https://docs.example.org/")
        let body = try XCTUnwrap(bodyData(from: request))
        XCTAssertNotNil(body.range(of: payload))

        // Non-upload requests remain regular data tasks.
        _ = try await client.checkMedia(path: "/api/v1.0/documents/1/media-check/?key=k.jpg")
        XCTAssertFalse(MockURLProtocol.lastTaskIsUpload)
    }
}
