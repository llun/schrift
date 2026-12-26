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
    public mutating func remove(_ documentID: UUID) {
        guard let page = pages.first(where: { $0.id == documentID }) else { return }
        let subpages = Set(
            pages.filter { $0.depth > page.depth && $0.path.hasPrefix(page.path) }.map(\.id))
        pages.removeAll { $0.id == documentID || subpages.contains($0.id) }
        dropped.formUnion(subpages.union([documentID]))
        done = min(done, pages.count)
        missing = min(missing, pages.count)
    }
}
