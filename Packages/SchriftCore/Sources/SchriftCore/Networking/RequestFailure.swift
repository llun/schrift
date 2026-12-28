import Foundation

/// A non-2xx API response, captured so the failure can be diagnosed from the device.
///
/// `DocsAPIError` deliberately flattens every failure into a handful of cases, and the
/// view models turn those into one friendly sentence. That leaves a misconfigured server
/// (Django answering 403 from its CSRF check) indistinguishable from a client bug (a 400,
/// or a decoding failure) for anyone holding a phone rather than a debugger.
///
/// Safety: this type must never grow a field for request or response headers, for cookies,
/// or for the CSRF token — those are the live session credential. The method, the path, the
/// status, and a bounded prefix of the response body are the only things it may carry, and
/// none of them are written to disk.
public struct RequestFailure: Equatable, Sendable {
    /// Django's CSRF rejections are a single short sentence, but a misrouted request can
    /// answer with a whole HTML error page.
    static let maxBodyLength = 512

    public let method: String
    public let path: String
    public let statusCode: Int
    /// A bounded prefix of the response body; nil when the body is empty.
    let bodyPrefix: String?

    init(method: String, path: String, statusCode: Int, body: Data) {
        self.method = method
        self.path = path
        self.statusCode = statusCode
        self.bodyPrefix = boundedBodyPrefix(body)
    }

    /// The request's path with the query dropped and document/attachment ids elided, safe to show.
    var displayPath: String {
        let route = path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        return route.split(separator: "/", omittingEmptySubsequences: false)
            .map { UUID(uuidString: String($0)) == nil ? String($0) : "…" }.joined(separator: "/")
    }

    /// The detail the save-failure alert shows: which request, then what the server said.
    public var saveFailureDetail: String { "\(method) \(displayPath)\n\(displayText)" }

    /// The server's own plain-text message from a DRF JSON error body (`detail` or
    /// `target_document_id`), or nil when the body carried none — never raw JSON or HTML.
    public var serverMessage: String? {
        bodyPrefix.flatMap { structuredServerReason(fromBody: $0) }
    }

    /// One line for the UI: the status, plus whatever the server said about it.
    var displayText: String {
        guard let reason = bodyPrefix.flatMap({ serverReason(fromBody: $0) }) else {
            return "HTTP \(statusCode)"
        }
        return "HTTP \(statusCode): \(reason)"
    }
}

/// Truncates before decoding: a large error page costs nothing to cut down first, and a cut
/// landing mid-scalar decodes to a replacement character rather than failing outright.
func boundedBodyPrefix(_ body: Data, limit: Int = RequestFailure.maxBodyLength) -> String? {
    guard !body.isEmpty else { return nil }
    return String(decoding: body.prefix(limit), as: UTF8.self)
}

/// Lifts a human-readable message out of a DRF JSON error body (`{"detail": "…"}` or
/// `{"target_document_id": "…" | ["…"]}`). Returns nil for empty, HTML, non-JSON, truncated JSON,
/// or JSON carrying no recognised message field — never raw JSON or HTML.
func structuredServerReason(fromBody body: String) -> String? {
    let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
        let data = trimmed.data(using: .utf8),
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return nil }
    for key in ["detail", "target_document_id"] {
        if let message = firstNonEmptyString(object[key]) { return message }
    }
    return nil
}

private func firstNonEmptyString(_ value: Any?) -> String? {
    if let text = value as? String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
    if let list = value as? [Any] {
        for item in list {
            if let text = item as? String {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
    }
    return nil
}

/// Lifts DRF's structured error text out of an error body — `{"detail": "…"}` (where Django's CSRF
/// reason lives) or `{"target_document_id": "…"}`. Anything else (an HTML page, a bare string, or a
/// body the length cap truncated mid-JSON) falls back to the raw text for diagnostics.
func serverReason(fromBody body: String) -> String? {
    if let structured = structuredServerReason(fromBody: body) { return structured }
    let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    return trimmed
}
