import Foundation

public enum DocsAPIError: Error, Equatable {
    case sessionExpired
    case forbidden
    case notFound
    /// A 404 for the **route**, not the object: Django serves a plain HTML page when no view
    /// is registered for the path (and a reverse proxy does the same when it swallows one).
    /// Deliberately *not* `.notFound`, which every caller reads as "this document was
    /// deleted" — a missing route is not evidence about any document.
    case routeNotFound
    case rateLimited(retryAfter: TimeInterval?)
    case network(String)
    /// The payload is a `safeErrorSummary` (never a raw `DecodingError` description, which embeds
    /// the server's values); the save-failure alert quotes it.
    case decoding(String)
    case server(statusCode: Int)
}

/// How the native write gate reads a `documents/{id}/` answer (PR13b review R1), shared by the
/// editor open (`NativeEditorOpen.serverAbility`) and the headless media gate
/// (`DocumentSaveCoordinator.nativeMayWrite`).
///
/// Only the server's own answer about the document is evidence: a 403, an API 404, and a decoded
/// body that says `abilities.update == false` or names another document. Everything else — a
/// missing route (an HTML 404 from a proxy during a rollout), an unreadable body, a timeout, a
/// 408, a 5xx, offline, an expired session — is **no answer**: the row and any earlier answer
/// stand, and nothing is remembered as a denial.
public enum DocumentAbilityAnswer: Equatable {
    case writer
    case reader
    case noAnswer

    /// `true` writer, `false` reader, nil no answer.
    public var writer: Bool? {
        switch self {
        case .writer: return true
        case .reader: return false
        case .noAnswer: return nil
        }
    }

    /// The decoded answer for `documentID`: another document's answer says nothing about this
    /// one, so it is a denial (review Z3).
    public static func classify(_ document: Document, asked documentID: UUID) -> DocumentAbilityAnswer {
        guard document.id == documentID else { return .reader }
        return document.abilities.update ? .writer : .reader
    }

    /// A failed fetch: only a 403 and an API 404 are the server's answer about the document.
    public static func classify(_ error: Error) -> DocumentAbilityAnswer {
        guard let error = error as? DocsAPIError else { return .noAnswer }
        switch error {
        case .forbidden, .notFound: return .reader
        case .sessionExpired, .routeNotFound, .rateLimited, .network, .decoding, .server: return .noAnswer
        }
    }
}

enum DocsAPIErrorMapper {
    /// `requiresJSONRefusal` (a read whose 404/403 may forget a page, `DocsAPIClient.refusalRead`):
    /// Django (DRF) and the collaboration server refuse with JSON, so only an `application/json`
    /// 403/404 is a refusal. Any other 403/404 — a proxy's, WAF's or SSO gateway's HTML page, a
    /// router's plain-text 404 during a deploy, an empty body — is no answer about the document
    /// (`.server`; an HTML 404 stays `.routeNotFound`, which the route detection reads). Everywhere
    /// else a 403 stays `.forbidden` (a CSRF failure on a mutating route is an HTML 403 too).
    static func map(statusCode: Int, headers: [String: String], requiresJSONRefusal: Bool = false)
        -> DocsAPIError
    {
        switch statusCode {
        case 401:
            return .sessionExpired
        case 403:
            return requiresJSONRefusal && !isJSON(headers) ? .server(statusCode: 403) : .forbidden
        case 404:
            // DRF answers a missing *object* with JSON (`{"detail": "Not found."}`); Django
            // answers a missing *route* with its HTML 404 page. Only positive evidence of
            // HTML downgrades to `.routeNotFound` — elsewhere an empty or unlabelled 404 stays
            // `.notFound`, because the delete and cache-purge paths key off it and must not
            // silently stop firing; on a refusal read only JSON counts.
            if isHTML(headers) { return .routeNotFound }
            return requiresJSONRefusal && !isJSON(headers) ? .server(statusCode: 404) : .notFound
        case 429:
            let retryAfter = headers["Retry-After"].flatMap(TimeInterval.init)
            return .rateLimited(retryAfter: retryAfter)
        default:
            return .server(statusCode: statusCode)
        }
    }

    private static func isHTML(_ headers: [String: String]) -> Bool {
        contentType(headers).contains("html")
    }

    private static func isJSON(_ headers: [String: String]) -> Bool {
        contentType(headers).hasPrefix("application/json")
    }

    /// HTTP header names are case-insensitive, and `HTTPURLResponse` does not normalize them.
    private static func contentType(_ headers: [String: String]) -> String {
        headers.first { $0.key.caseInsensitiveCompare("Content-Type") == .orderedSame }?
            .value.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
    }
}
