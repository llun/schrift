import Foundation

/// What "Download all pages" keeps besides the page bodies: one account's pages on one server, and
/// how far the download got. `DocumentContentCacheStore` stores it beside the bodies, so it is
/// scoped, wiped at sign-out and kept out of backups exactly as they are.
public struct OfflineLibrary: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        /// Under way: it goes on by itself whenever the app is open and online.
        case running
        /// Stopped by the user, part way.
        case stopped
        case finished
    }

    public var state: State
    /// Every page and subpage the account could see when they were last listed. While an update is
    /// still listing (`isListed` false) these are the previous download's.
    public var pages: [Document] = []
    public var isListed = false
    /// Pages deleted or moved in the app before the listing under way was done: it starts over then.
    public private(set) var changesWhileListing = 0
    /// How many of `pages` were settled when the download last paused.
    public var done = 0
    /// The pages the last finished download could not get.
    public var missing = 0
    public var finishedAt: Date?
    /// Pages that left the library while copies of them may still be on the device. An update
    /// deletes the copies, and an id stays here until that has worked.
    public var dropped: Set<UUID> = []
    /// The user agreed to this download using mobile data or Low Data Mode.
    public var allowsCostlyNetwork = false

    public init(state: State) {
        self.state = state
    }

    /// The subpages of `parentID` in the tree's order, or nil when it is not one of `pages`.
    public func children(of parentID: UUID) -> [Document]? {
        guard let parent = pages.first(where: { $0.id == parentID }) else { return nil }
        return
            pages
            .filter { $0.depth == parent.depth + 1 && $0.path.hasPrefix(parent.path) }
            .sorted { $0.path < $1.path }
    }

    /// Moves a deleted page and everything under it to `dropped`.
    // shortcut: a subpage shared with the account on its own goes too; the next update brings it
    // back, and only the server could tell it apart sooner.
    public mutating func remove(_ documentID: UUID) {
        if !isListed { changesWhileListing += 1 }
        let gone = subtree(of: documentID)
        guard !gone.isEmpty else { return }
        pages.removeAll { gone.contains($0.id) }
        dropped.formUnion(gone)
        done = min(done, pages.count)
        missing = min(missing, pages.count)
    }

    /// Files a page and everything under it below `parentID` (nil: at the top), so deleting its old
    /// parent leaves it alone. The next update brings the server's own paths.
    // shortcut: a parent newer than `pages` is known by its id alone, so what moved under it stays
    // here, as after a deletion on the web, when a page further up is deleted before the next
    // update; keep rows for new pages if that matters.
    public mutating func move(_ documentID: UUID, under parentID: UUID?) {
        if !isListed { changesWhileListing += 1 }
        guard let page = pages.first(where: { $0.id == documentID }) else { return }
        let parent = pages.first { $0.id == parentID }
        let path = "\(parent?.path ?? parentID?.uuidString ?? "")-\(documentID.uuidString)"
        let deeper = (parent?.depth ?? 0) + 1 - page.depth
        let moved = subtree(of: documentID)
        for index in pages.indices where moved.contains(pages[index].id) {
            pages[index].path = path + pages[index].path.dropFirst(page.path.count)
            pages[index].depth += deeper
        }
    }

    /// The page and everything under it. A parent newer than `pages` is found by its id (`move`).
    private func subtree(of documentID: UUID) -> Set<UUID> {
        let path = pages.first { $0.id == documentID }?.path ?? documentID.uuidString
        return Set(pages.filter { $0.path.hasPrefix(path) }.map(\.id))
    }
}
