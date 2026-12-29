import Foundation

/// The formulas of one page, read from the iPhone's replica of it: Docs leaves math blocks
/// out of its Markdown, so the cached body the watch is sent never holds them.
public struct WatchMathPage: Sendable {
    /// The replica's page as Docs exports it, canonical: what the cached body has to equal.
    private let exported: String
    private let withMath: String

    /// nil when the replica holds no math block that can be shown.
    public init?(_ restored: ReplicaRestore) {
        // The node's name is plain bytes in an update, so a page without math is never decoded.
        let name = Data(SourceBlock.mathBlock.utf8)
        guard ([restored.checkpoint] + restored.updates).contains(where: { $0.range(of: name) != nil }) else {
            return nil
        }
        let doc = YDoc(clientID: 0)
        defer { doc.destroy() }
        let origin = restored.manifest.scope.serverOrigin
        do {
            for update in [restored.checkpoint] + restored.updates {
                try doc.applyUpdate(YUpdateDecoder.decode(update), origin: .remote)
            }
        } catch {
            return nil
        }
        guard doc.store.pendingStructs == nil, doc.store.pendingDs == nil,
            let exported = NativeBlockProjection.markdownShadow(doc, interlinkingOrigin: origin),
            let withMath = NativeBlockProjection.markdownShadow(doc, interlinkingOrigin: origin, showingMath: true),
            withMath != exported
        else { return nil }
        self.exported = syncCanonicalMarkdown(exported)
        self.withMath = Self.unindentingFormulas(withMath)
    }

    /// The export indents what a toggle holds, and an indented fence is not read as code.
    private static func unindentingFormulas(_ markdown: String) -> String {
        var fence: (indent: Substring, close: Substring)?
        return markdown.components(separatedBy: "\n").map { line in
            let indent = line.prefix { $0 == " " }
            let body = line.dropFirst(indent.count)
            if let open = fence {
                if body == open.close { fence = nil }
                return line.hasPrefix(open.indent) ? String(line.dropFirst(open.indent.count)) : line
            }
            let ticks = body.prefix { $0 == "`" }
            guard ticks.count >= 3, body.dropFirst(ticks.count) == NativeBlockProjection.mathFence else { return line }
            fence = (indent, ticks)
            return String(body)
        }.joined(separator: "\n")
    }

    /// `cached` with the formulas in place, or `cached` itself when the replica and the
    /// cached body are not the same text (one is newer), so no words ever change.
    public func markdown(for cached: String) -> String {
        syncCanonicalMarkdown(cached) == exported ? withMath : cached
    }
}
