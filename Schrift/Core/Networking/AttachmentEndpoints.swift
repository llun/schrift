import Foundation
import Synchronization

// MARK: - Models

/// Response of `POST documents/{id}/attachment-upload/`. `file` is a
/// server-relative **media-check path** (`/api/v1.0/documents/{id}/media-check/?key=…`),
/// NOT a media URL — poll it until the attachment is ready.
private struct AttachmentUploadResponse: Decodable {
    let file: String
}

/// Response of the media-check poll. `file` (present once `status == "ready"`)
/// is the server-relative media path (`/media/{key}`).
struct MediaCheckResponse: Decodable, Equatable, Sendable {
    let status: String
    let file: String?

    static let readyStatus = "ready"
}

// MARK: - Pure helpers

/// A token safe to interpolate into a multipart header (and, for `contentType`,
/// into a real HTTP header value): no quote, CR or LF to break out with.
///
/// Compares **unicode scalars**, not `Character`s: Swift treats `"\r\n"` as a
/// single extended grapheme cluster, so `character == "\r"` never matches a CRLF
/// — the exact sequence a header-injection payload uses.
func isSafeMultipartToken(_ token: String) -> Bool {
    !token.unicodeScalars.contains { $0 == "\"" || $0 == "\r" || $0 == "\n" }
}

/// Builds a single-file `multipart/form-data` body. Pure and deterministic for a
/// given boundary so tests can assert exact bytes. Never derive the boundary from
/// user or server data.
///
/// Returns nil if any interpolated token could break out of its header. The only
/// caller passes app constants (`photo.jpg`, `image/jpeg`), but the signature
/// invites a future caller to pass the picked asset's real filename — which is
/// user-controlled — so the guard lives here rather than in a comment.
func multipartFormDataBody(
    boundary: String, fieldName: String, fileName: String, contentType: String, fileData: Data
) -> Data? {
    guard isSafeMultipartToken(boundary), isSafeMultipartToken(fieldName), isSafeMultipartToken(fileName),
        isSafeMultipartToken(contentType)
    else { return nil }
    var body = Data()
    body.append(Data("--\(boundary)\r\n".utf8))
    body.append(Data("Content-Disposition: form-data; name=\"\(fieldName)\"; filename=\"\(fileName)\"\r\n".utf8))
    body.append(Data("Content-Type: \(contentType)\r\n\r\n".utf8))
    body.append(fileData)
    body.append(Data("\r\n--\(boundary)--\r\n".utf8))
    return body
}

/// Extracts the storage key (`{doc-id}/attachments/{file-id}.{ext}`) from the
/// media-check path returned by the upload; `URLComponents` percent-decodes it.
func attachmentKey(fromMediaCheckPath path: String) -> String? {
    URLComponents(string: path)?.queryItems?.first(where: { $0.name == "key" })?.value
}

/// True for a **path-absolute reference** — the only shape of server-supplied
/// path we will turn into a request URL. `"/a/b"` yes; `"//evil.com/x"` (a
/// protocol-relative *authority*) and `"https://evil.com/x"` (a scheme) no,
/// because both escape the server origin when resolved against `baseURL`.
func isSameOriginPath(_ path: String) -> Bool {
    path.hasPrefix("/") && !path.hasPrefix("//") && URLComponents(string: path)?.scheme == nil
}

// MARK: - Upload progress

/// Turns `URLSessionTaskDelegate` send callbacks into clamped 0...1 fractions, throttled on
/// URLSession's delegate queue so fast uploads do not flood the main actor.
final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    private struct State {
        var lastFraction: Double?
        var lastEmitted: ContinuousClock.Instant?
    }

    private let fallbackTotalBytes: Int64
    private let minInterval: Duration
    private let minDelta: Double
    private let now: @Sendable () -> ContinuousClock.Instant
    private let onProgress: @Sendable (Double) -> Void
    private let state = Mutex(State())

    init(
        totalBytes: Int64,
        minInterval: Duration = .milliseconds(100),
        minDelta: Double = 0.01,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        onProgress: @escaping @Sendable (Double) -> Void
    ) {
        self.fallbackTotalBytes = totalBytes
        self.minInterval = minInterval
        self.minDelta = minDelta
        self.now = now
        self.onProgress = onProgress
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64, totalBytesExpectedToSend: Int64
    ) {
        record(totalBytesSent: totalBytesSent, totalBytesExpectedToSend: totalBytesExpectedToSend)
    }

    func record(totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        let expected = totalBytesExpectedToSend > 0 ? totalBytesExpectedToSend : fallbackTotalBytes
        guard expected > 0 else { return }
        let fraction = min(max(Double(totalBytesSent) / Double(expected), 0), 1)
        let shouldEmit = state.withLock { state -> Bool in
            let timestamp = now()
            let emit: Bool
            if let lastFraction = state.lastFraction, let lastEmitted = state.lastEmitted {
                emit =
                    (fraction >= 1.0 && lastFraction < 1.0)
                    || (abs(fraction - lastFraction) >= minDelta && (timestamp - lastEmitted) >= minInterval)
            } else {
                emit = true
            }
            if emit {
                state.lastFraction = fraction
                state.lastEmitted = timestamp
            }
            return emit
        }
        if shouldEmit {
            onProgress(fraction)
        }
    }

    /// A caller delegate replaces the client's own redirect guard, so this one carries it: an upload
    /// (and a confirmation's session cookie) never follows a redirect off the server.
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(serverMediaRedirectAllowed(task, to: request) ? request : nil)
    }
}

// MARK: - Endpoints

extension DocsAPIClient {
    /// Uploads a document attachment. The backend accepts exactly one multipart
    /// field, `file` — it sniffs the content type and derives the extension
    /// server-side, so the part's filename extension must match the real bytes
    /// (a mismatch stores the file under an `-unsafe` key that won't render
    /// inline). Returns the raw `file` string: a media-check path, not a URL.
    /// `isCurrent` (PR13a review V1): asked when the request is built; false sends nothing.
    func uploadAttachment(
        documentID: UUID, fileName: String, contentType: String, data: Data,
        isCurrent: (@Sendable () -> Bool)? = nil, onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> String {
        let boundary = "schrift-" + UUID().uuidString
        guard
            let body = multipartFormDataBody(
                boundary: boundary, fieldName: "file", fileName: fileName, contentType: contentType, fileData: data)
        else { throw DocsAPIError.network("Invalid multipart metadata") }
        let delegate = onProgress.map { UploadProgressDelegate(totalBytes: Int64(body.count), onProgress: $0) }
        let response: AttachmentUploadResponse = try await send(
            path: "documents/\(documentID.uuidString.lowercased())/attachment-upload/",
            method: "POST", body: body,
            contentType: "multipart/form-data; boundary=\(boundary)", isCurrent: isCurrent,
            delegate: delegate, useUploadTask: true)
        return response.file
    }

    /// Polls a media-check path exactly as the server returned it. That path is
    /// server-provided and already rooted (`/api/v1.0/…`), so — unlike every
    /// other endpoint here — it intentionally starts with `/` and resolves
    /// against the host root rather than re-prefixing the API base.
    ///
    /// This is the only endpoint whose path is **not** app-authored, so it must
    /// prove the server can't steer our HTTP client off-origin (`//evil.com/x`,
    /// `https://evil.com/x`). Keep that guard if this ever becomes a non-GET:
    /// `performRequest` would then send the CSRF token and `Origin` to that host.
    func checkMedia(path: String) async throws -> MediaCheckResponse {
        guard isSameOriginPath(path) else { throw DocsAPIError.network("Invalid media-check path") }
        return try await get(path)
    }

    /// Downloads an attachment's bytes from a rooted `/media/…` path, resolving
    /// against the host root exactly as `checkMedia` does.
    ///
    /// The path derives from a url embedded in document content — authored by a
    /// co-author, a web client or a live peer — so it carries the same guard for
    /// the same reason: an unchecked `//evil.com/x` would resolve off-origin and
    /// leak the reader's IP, User-Agent and reading time to a host they never
    /// chose. `attachmentMediaPath(for:serverOrigin:)` already proves the origin
    /// and rebuilds the path from validated parts; this re-checks because it is
    /// the layer that actually issues the request.
    ///
    /// Cookies authenticate it via the shared storage, like every other request. A redirect is
    /// followed only within the server, for the same reason: a same-origin path the server 302s
    /// elsewhere would leak the same things.
    func mediaData(path: String) async throws -> Data {
        guard isSameOriginPath(path) else { throw DocsAPIError.network("Invalid media path") }
        return try await getRawData(path)
    }

    /// `mediaData` for a video or audio file: streamed to `destination`, at most `byteLimit` bytes.
    func mediaFile(path: String, to destination: URL, byteLimit: Int) async throws {
        guard isSameOriginPath(path) else { throw DocsAPIError.network("Invalid media path") }
        try await getRawFile(path, to: destination, byteLimit: byteLimit)
    }

    /// Polls a media-check path until the upload reads ready, then answers the **absolute**
    /// media URL to embed — the form the web client persists and `extract_attachments()`
    /// regex-matches.
    ///
    /// The fallback is the point of the whole function: when readiness can't be confirmed within
    /// the budget, the URL is derived from the upload's own `?key=` rather than reporting
    /// failure. The upload has already succeeded by then, and treating a slow scanner as a lost
    /// photo would throw away bytes the server is holding. Only a media-check path with no
    /// usable key — which no successful upload produces — answers nil.
    ///
    /// Shared by the editor's interactive insert and the offline replay pass so the two can
    /// never disagree about when an upload counts as landed.
    func readyMediaURLString(
        fromMediaCheckPath path: String,
        maxAttempts: Int,
        retryInterval: Duration
    ) async -> String? {
        for attempt in 0..<maxAttempts {
            if attempt > 0 { try? await Task.sleep(for: retryInterval) }
            if let response = try? await checkMedia(path: path),
                response.status == MediaCheckResponse.readyStatus, let file = response.file,
                let absolute = absoluteServerURL(for: file)
            {
                return absolute.absoluteString
            }
        }
        guard let key = attachmentKey(fromMediaCheckPath: path),
            let absolute = absoluteServerURL(for: "/media/" + key)
        else { return nil }
        return absolute.absoluteString
    }
}
