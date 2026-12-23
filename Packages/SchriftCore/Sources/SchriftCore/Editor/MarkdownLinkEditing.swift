import Foundation

/// The allowlist. Anything else — `javascript:`, `data:`, `file:` — never
/// becomes a link.
private let allowedLinkSchemes: Set<String> = ["http", "https", "mailto", "tel"]

/// Validates a user-typed destination, returning the exact string to embed, or
/// nil when it cannot be made safe.
///
/// The rejections are not fussiness; each one is a URL that `InlineMarkdown`
/// would read back differently from what was written:
///
/// * **`(` and `)`** — `matchLink` ends the destination at the *first* `)` and,
///   unlike `parseImageLine`, does not balance parentheses. It also never
///   unescapes the destination, so `\)` would be stored *with* its backslash.
///   So they are written `%28` and `%29`, the same address spelled safely.
/// * **`\`** — `matchLink` honours escapes while hunting for the closing `)`,
///   so a trailing backslash would swallow it.
/// * **whitespace** — ends the destination in CommonMark.
///
/// A scheme-less input gets `https://`, matching what the web editor does.
/// The result is returned verbatim rather than through `URL.absoluteString`:
/// the backend matches the embedded destination byte for byte.
public func sanitizedLinkURL(_ input: String) -> String? {
    let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: "(", with: "%28").replacingOccurrences(of: ")", with: "%29")
    guard !trimmed.isEmpty,
        !trimmed.contains(where: \.isWhitespace),
        !trimmed.contains("\\")
    else { return nil }

    let candidate = URL(string: trimmed)?.scheme == nil ? "https://" + trimmed : trimmed
    guard let url = URL(string: candidate), let scheme = url.scheme?.lowercased(),
        allowedLinkSchemes.contains(scheme)
    else { return nil }
    // `https://` on its own parses, with no host to go to.
    if scheme == "http" || scheme == "https" {
        guard let host = url.host, !host.isEmpty else { return nil }
    }
    return candidate
}

/// Whether a stored link may be tappable: one of the schemes the editor writes
/// (`allowedLinkSchemes`) and, for http(s), a host. A peer's or a pasted
/// `javascript:`, custom-scheme or deep link renders as plain text instead.
public func isOpenableLink(_ href: String) -> Bool {
    guard let url = URL(string: href), let scheme = url.scheme?.lowercased(), allowedLinkSchemes.contains(scheme)
    else { return false }
    if scheme == "http" || scheme == "https" { return !(url.host ?? "").isEmpty }
    return true
}
