import Foundation

/// One stretch of editing in a page's history, and the page as it was at the end of it.
public struct PageVersion: Equatable, Sendable, Identifiable {
    /// The server's own clock, in whole milliseconds: what names the version to it.
    public let from: Int
    public let to: Int
    /// Who edited: account ids, or whatever else the server writes there.
    public let authors: [String]

    /// What the server writes for its own changes, instead of an account.
    static let system = "system"

    /// `authors` without the server itself: nobody, for a version it imported.
    public var people: [String] { authors.filter { $0 != Self.system } }

    public var id: Int { to }
    public var date: Date { Date(timeIntervalSince1970: Double(to) / 1000) }

    public init(from: Int, to: Int, authors: [String]) {
        (self.from, self.to, self.authors) = (from, to, authors)
    }
}

struct PageActivity: Decodable {
    struct Entry: Decodable {
        let from: Int
        let to: Int
        let by: String?
    }
    let activity: [Entry]
}

/// The server's entries as versions, newest first. It groups per person, so edits that follow
/// each other closely are joined here, whoever made them, as the Docs web app does. A `system` entry
/// (an older version Docs brought along when it moved to Docs 6) is never joined by time: those lie
/// about a minute apart, and joining them would leave most out of reach.
func pageVersions(from entries: [PageActivity.Entry], granularity: Int) -> [PageVersion] {
    var versions: [PageVersion] = []
    for entry in entries.sorted(by: { ($0.from, $0.to) < ($1.from, $1.to) }) {
        let authors = entry.by.map { [$0] } ?? []
        if let last = versions.last,
            entry.to <= last.to
                || (entry.by != PageVersion.system && !last.authors.contains(PageVersion.system)
                    && entry.from - last.to < granularity && entry.to - last.from < granularity)
        {
            versions[versions.count - 1] = PageVersion(
                from: last.from, to: max(last.to, entry.to),
                authors: last.authors + authors.filter { !last.authors.contains($0) })
        } else {
            versions.append(PageVersion(from: entry.from, to: entry.to, authors: authors))
        }
    }
    return versions.reversed()
}

private struct PageChangeset: Decodable {
    let ydoc: String?
}

private struct PageRollback: Encodable {
    struct Attribution: Encodable {
        let k: String
        let v: String
    }
    let from: Int
    /// Marks the change this rollback makes, so that it alone can be undone.
    var customAttributions: [Attribution]?
    /// Undoes only the changes marked so.
    var withCustomAttributions: [Attribution]?
}

extension DocsAPIClient {
    /// The page's versions, newest first; the first is the page as the server has it now.
    public func pageHistory(documentID: UUID) async throws -> [PageVersion] {
        let config = try await serverConfig()
        let granularity = config.versionGranularity
        let path =
            collaborationPath("activity", org: config.collaborationOrg, documentID: documentID)
            + "?group=true&groupMaxGap=\(granularity)&groupMaxDuration=\(granularity)&groupExclude=system"
        let response: PageActivity = try await get(path, accept: "application/json")
        return pageVersions(from: response.activity, granularity: granularity)
    }

    /// The whole page, as Yjs state, as it was at the end of `version`.
    public func pageState(documentID: UUID, at version: PageVersion) async throws -> Data {
        let org = try await serverConfig().collaborationOrg
        let path =
            collaborationPath("changeset", org: org, documentID: documentID) + "?to=\(version.to)&ydoc=true"
        let changeset: PageChangeset = try await get(path, accept: "application/json")
        guard let bytes = changeset.ydoc.flatMap({ Data(base64Encoded: $0) }), !bytes.isEmpty else {
            throw DocsAPIError.decoding("page version has no content")
        }
        return bytes
    }

    /// Undoes everything after `version` on the server, as one more change: what is undone stays
    /// in the history. `restoreID` marks that change for `undoRestore`.
    public func restorePage(documentID: UUID, to version: PageVersion, restoreID: UUID) async throws {
        try await rollBack(
            documentID: documentID,
            PageRollback(from: version.to + 1, customAttributions: [Self.restoreMark(restoreID)]))
    }

    /// Undoes the change `restorePage` made with `restoreID`, and nothing anyone wrote before or since.
    public func undoRestore(documentID: UUID, to version: PageVersion, restoreID: UUID) async throws {
        // `from` too: the server refuses a member's rollback that names no start.
        try await rollBack(
            documentID: documentID,
            PageRollback(from: version.to + 1, withCustomAttributions: [Self.restoreMark(restoreID)]))
    }

    private static func restoreMark(_ restoreID: UUID) -> PageRollback.Attribution {
        .init(k: "schrift-restore", v: restoreID.uuidString.lowercased())
    }

    private func rollBack(documentID: UUID, _ rollback: PageRollback) async throws {
        let org = try await serverConfig().collaborationOrg
        try await sendVoid(
            path: collaborationPath("rollback", org: org, documentID: documentID), method: "POST",
            body: try JSONEncoder().encode(rollback))
    }
}
