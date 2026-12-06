import Foundation
import UniformTypeIdentifiers

/// An uploaded file attachment a document links to, recognised in the markdown
/// the server exports.
///
/// The web editor stores an attachment as a BlockNote `file` block (a download
/// chip) or as docs' own `pdf` block; the server's markdown export flattens both
/// to a standalone `[name](url)` line, indistinguishable from a link the user
/// typed. Nothing in the markdown marks it as an attachment — only the URL shape
/// does, and only the server's own storage layout gives that shape meaning:
/// `{origin}/media/{document-uuid}/attachments/{file-uuid}(-unsafe)?.{ext}`
/// (the backend's `MEDIA_STORAGE_URL_PATTERN`).
///
/// `urlString` is the author's byte-for-byte spelling and must stay so — the
/// backend's `extract_attachments()` matches the embedded url exactly, and a
/// full-overwrite save re-serializes whatever we hold.
public struct AttachmentDisplay: Equatable, Sendable {
    /// The markdown link label. May legitimately be empty (`[](url)`), which is
    /// what a `file` block with no `name` exports.
    public let name: String
    /// The url exactly as authored — never re-normalized through `URL`.
    public let urlString: String
    let url: URL
    /// The owning document's id, as spelled in the path.
    public let documentUUID: String
    /// The attachment's own id, as spelled in the path.
    let fileUUID: String
    /// The server stored this under an `-unsafe` key: its declared extension and
    /// its sniffed bytes disagreed, or its mime type is on the blocklist (a
    /// `.docx` sniffing as `zip` is the routine case). Only the server's
    /// `Content-Disposition` differs; the bytes download and preview normally.
    let isUnsafeKey: Bool
    /// Lowercase-preserved as authored; validated ASCII-alphanumeric.
    public let fileExtension: String
}

// MARK: - Classification

/// The whole of `text` is a single markdown link pointing at an attachment
/// uploaded to the user's own server, or nil.
///
/// Deliberately conservative in the same way `parseImageLine` is — anything
/// ambiguous declines and renders as ordinary link text, which is lossless.
/// Three independent gates must all pass:
///
/// 1. **Shape**: the trimmed text is exactly `[label](url)` with nothing before
///    or after it. A `]` or `[` in the label, whitespace or unbalanced parens in
///    the url, or a second link on the line all decline.
/// 2. **Origin**: `siteOrigin(for: url) == serverOrigin`, the same true origin
///    comparison `imageLoadPolicy` makes (scheme + host + port, host read via
///    `URL.host` so `https://origin@evil.com/x` and `origin.evil.com` cannot
///    pass). Fail-closed on an empty `serverOrigin`. This is what makes the
///    auto-download safe without a consent flow: an off-origin url is never an
///    attachment, so no request is ever issued for one.
/// 3. **Path**: the decoded path is *exactly* the server's storage layout —
///    five components, two of them UUIDs, and an ASCII-alphanumeric extension.
///    Because `URL.pathComponents` percent-decodes, a `%2e%2e` traversal or an
///    encoded separator decodes into extra or non-UUID components and is
///    rejected there, so nothing that reaches the cache's file naming can be
///    anything but a UUID and an extension. Re-composing the path from those
///    parts must then reproduce the url's own decoded path, which is what
///    additionally rejects a trailing slash or a doubled separator.
///    Percent-encoding that decodes to the same path is accepted and
///    canonicalized — provably harmless, since every part has been validated.
public func parseAttachmentLink(_ text: String, serverOrigin: String) -> AttachmentDisplay? {
    guard let shape = attachmentLinkShape(text.trimmingCharacters(in: .whitespaces)) else { return nil }
    let name = shape.name
    let urlString = shape.urlString

    guard !serverOrigin.isEmpty, let url = URL(string: urlString), siteOrigin(for: url) == serverOrigin else {
        return nil
    }
    guard let parts = attachmentPathParts(of: url) else { return nil }

    return AttachmentDisplay(
        name: name,
        urlString: urlString,
        url: url,
        documentUUID: parts.documentUUID,
        fileUUID: parts.fileUUID,
        isUnsafeKey: parts.isUnsafeKey,
        fileExtension: parts.fileExtension)
}

/// Gate 1 of `parseAttachmentLink` on its own: whether `text` — exactly as
/// given, not trimmed — is a single `[label](url)` link and nothing else, with
/// the label and url it splits into.
///
/// **Origin-free on purpose.** The parser decides a nested leaf's *structure*
/// (whether an indented link line under a list item becomes a child block at
/// all) from this shape alone, and only then asks `parseAttachmentLink` whether
/// the child is an `.attachment` or a `.paragraph` carrying the link. Structure
/// that depended on the origin would make an origin-aware parse and an
/// origin-less one serialize differently — the identity
/// `testAttachmentClassificationNeverChangesSerializedMarkdown` holds.
func attachmentLinkShape(_ text: String) -> (name: String, urlString: String)? {
    guard text.hasPrefix("["), text.hasSuffix(")") else { return nil }
    guard let separator = text.range(of: "](") else { return nil }

    let name = String(text[text.index(after: text.startIndex)..<separator.lowerBound])
    let urlString = String(text[separator.upperBound..<text.index(before: text.endIndex)])
    // A bracket in the label would mean the `](` we split on isn't the link's
    // own separator (`[a[b](url)` is not a link at all in CommonMark).
    guard !name.contains("]"), !name.contains("["), !urlString.isEmpty else { return nil }
    // Two links on one line (`[a](u1)[b](u2)`) leave an unbalanced `)` in what
    // we took for the url; a space leaves trailing prose. Either way, decline.
    guard !urlString.contains(where: \.isWhitespace), hasBalancedAttachmentParentheses(urlString) else { return nil }
    return (name, urlString)
}

// MARK: - Derived values

/// The rooted `/media/…` path to download the attachment's bytes from, or nil
/// when it does not belong to `serverOrigin`.
///
/// Re-derived from the validated path parts rather than sliced out of the
/// authored url, so nothing author-controlled reaches the request path: every
/// component here has been proven to be a UUID, the literal `attachments`, or an
/// ASCII-alphanumeric extension. The result always satisfies `isSameOriginPath`,
/// which `DocsAPIClient.mediaData(path:)` re-checks before issuing the request.
///
/// The origin is re-tested rather than assumed: an `AttachmentDisplay` is
/// `Equatable` and freely constructible, so this stays correct if one is ever
/// built by hand or carried across a session change.
public func attachmentMediaPath(for display: AttachmentDisplay, serverOrigin: String) -> String? {
    guard !serverOrigin.isEmpty, siteOrigin(for: display.url) == serverOrigin else { return nil }
    // The parts are re-validated, not trusted. This function's contract is that
    // it holds for a *freely constructed* value, and origin alone does not give
    // that: a hand-built `documentUUID` of `../../api/v1.0/documents` composes a
    // path that still satisfies `isSameOriginPath` (leading `/`, no `//`, no
    // scheme) yet resolves outside `/media/` once dot segments are removed.
    guard isAttachmentUUID(display.documentUUID), isAttachmentUUID(display.fileUUID),
        isAttachmentExtension(display.fileExtension)
    else { return nil }
    return canonicalAttachmentPath(
        documentUUID: display.documentUUID, fileName: attachmentFileName(for: display))
}

/// The attachment's on-server file name (`{uuid}[-unsafe].{ext}`). Built from
/// validated parts, never from `display.name`, so an author-chosen label can
/// never influence a path.
func attachmentFileName(for display: AttachmentDisplay) -> String {
    "\(display.fileUUID)\(display.isUnsafeKey ? "-unsafe" : "").\(display.fileExtension)"
}

/// The name this attachment is cached under, which must identify the **server
/// resource** and not just the file.
///
/// The server's identity for an attachment is `{document}/attachments/{file}` —
/// the document id is part of it, and the access check is per document. Keying
/// the cache on the file id alone let a co-author of document B write a link
/// naming a `fileUUID` the reader had already cached from document C: the cache
/// hit answered with C's bytes and **no request was issued at all**, so the
/// server never got to say whether B has that attachment. Two ids, one name.
func attachmentCacheFileName(for display: AttachmentDisplay) -> String {
    "\(display.documentUUID)_\(attachmentFileName(for: display))"
}

/// What to show as the attachment's title. An empty label is legitimate (a
/// `file` block whose `name` was never set), and the server's own file name is
/// the only other thing that identifies it — the same fallback the web editor
/// makes when it renders `name || url`, just shorter.
public func attachmentDisplayTitle(_ display: AttachmentDisplay) -> String {
    display.name.isEmpty ? attachmentFileName(for: display) : display.name
}

/// True for a file type this app must not hand to QuickLook.
///
/// QuickLook renders HTML through WebKit, which loads remote subresources — so
/// previewing a co-author's `.html` would disclose the reader's IP, User-Agent
/// and reading time to a host the *author* chose. That is exactly the leak the
/// origin gate above and `imageLoadPolicy` exist to prevent, reached by another
/// route, and the server agrees: it serves these with `Content-Disposition:
/// attachment` precisely so they are never rendered in its own origin.
///
/// Keyed on the extension rather than the `-unsafe` flag, which is far too
/// broad — a `.docx` sniffs as `zip` and is flagged routinely.
///
/// This is a **denylist**, and a denylist is a judgement rather than a proof:
/// the set of types QuickLook renders is open-ended, and one that fetches remote
/// subresources and is not named here would not be caught. It is the right shape
/// anyway, because the alternative — allowing only types named here — would
/// refuse the long tail of perfectly ordinary documents (`.pages`, `.epub`,
/// `.heic`, …) and make the feature useless for them. What is listed is
/// everything that renders as web content: HTML and its variants, the archive
/// formats that wrap it, SVG/XML, which carry external references, and
/// playlists, whose entries the player fetches itself. Any other extension the
/// system types as HTML, XML or a playlist is refused too.
public func attachmentIsPreviewable(_ display: AttachmentDisplay) -> Bool {
    attachmentExtensionIsPreviewable(display.fileExtension)
}

/// `attachmentIsPreviewable` by file extension alone: also gates a native media
/// block's pending upload, which has a picked file name but no server url yet,
/// and every file handed to the player.
public func attachmentExtensionIsPreviewable(_ fileExtension: String) -> Bool {
    let fileExtension = fileExtension.lowercased()
    guard
        ![
            "html", "htm", "shtml", "shtm", "xhtml", "xhtm", "xht", "svg", "svgz", "xml", "xsl", "xslt",
            "mht", "mhtml", "webarchive", "epub", "webloc", "url", "eml", "emlx", "m3u", "m3u8",
        ].contains(fileExtension)
    else { return false }
    guard !fileExtension.isEmpty, let type = UTType(filenameExtension: fileExtension) else { return true }
    return !type.conforms(to: .html) && !type.conforms(to: .xml) && !type.conforms(to: .playlist)
}

// MARK: - Private

private func canonicalAttachmentPath(documentUUID: String, fileName: String) -> String {
    "/media/\(documentUUID)/attachments/\(fileName)"
}

private func isAttachmentUUID(_ value: String) -> Bool { UUID(uuidString: value) != nil }

private func isAttachmentExtension(_ value: String) -> Bool {
    (1...10).contains(value.count) && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
}

private func attachmentPathParts(
    of url: URL
) -> (documentUUID: String, fileUUID: String, isUnsafeKey: Bool, fileExtension: String)? {
    // A query or fragment means this isn't the plain storage url the server's
    // `$`-anchored pattern matches.
    guard url.query == nil, url.fragment == nil else { return nil }

    let components = url.pathComponents
    guard components.count == 5, components[0] == "/", components[1] == "media", components[3] == "attachments" else {
        return nil
    }
    let documentUUID = components[2]
    let fileName = components[4]
    guard isAttachmentUUID(documentUUID) else { return nil }

    guard let dot = fileName.lastIndex(of: ".") else { return nil }
    let fileExtension = String(fileName[fileName.index(after: dot)...])
    guard isAttachmentExtension(fileExtension) else { return nil }

    var base = String(fileName[fileName.startIndex..<dot])
    let isUnsafeKey = base.hasSuffix("-unsafe")
    if isUnsafeKey { base.removeLast("-unsafe".count) }
    guard isAttachmentUUID(base) else { return nil }

    // `pathComponents` drops a trailing slash and collapses doubled separators,
    // so the component checks alone would accept paths the server's own
    // `$`-anchored pattern does not. Requiring the re-composed path to equal the
    // url's decoded path closes that gap.
    guard url.path(percentEncoded: false) == canonicalAttachmentPath(documentUUID: documentUUID, fileName: fileName)
    else { return nil }

    return (documentUUID, base, isUnsafeKey, fileExtension)
}

/// The url's parentheses must balance, for the same reason
/// `parseImageLine` checks: the closing `)` is taken to be the line's last
/// character, but CommonMark ends the destination at the first *unbalanced* one.
private func hasBalancedAttachmentParentheses(_ text: String) -> Bool {
    var depth = 0
    for character in text {
        if character == "(" {
            depth += 1
        } else if character == ")" {
            depth -= 1
            if depth < 0 { return false }
        }
    }
    return depth == 0
}
