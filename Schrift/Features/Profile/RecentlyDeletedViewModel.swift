import Foundation
import Observation

/// One page the server still keeps in its trash.
///
/// `deletedAt` is the server's earliest deletion among the page and the pages above it, and nil
/// when it did not send one — a row is still worth restoring without a date.
struct RecentlyDeletedRow: Identifiable, Equatable {
    let id: UUID
    let title: String?
    let deletedAt: Date?

    init(document: Document) {
        self.id = document.id
        self.title = document.title
        self.deletedAt = document.deletedAt
    }
}

/// Newest deletion first: the server promises no order for the trash list. A row it gave no date
/// for goes last, since there is nothing to place it by.
func sortedRecentlyDeleted(_ rows: [RecentlyDeletedRow]) -> [RecentlyDeletedRow] {
    rows.sorted { lhs, rhs in
        switch (lhs.deletedAt, rhs.deletedAt) {
        case (let left?, let right?):
            return left == right ? lhs.id.uuidString < rhs.id.uuidString : left > right
        case (nil, .some): return false
        case (.some, nil): return true
        case (nil, nil): return lhs.id.uuidString < rhs.id.uuidString
        }
    }
}

/// Whole days from the deletion to `now`, never negative — the day it happened is 0.
func recentlyDeletedWholeDays(_ deletedAt: Date?, now: Date, calendar: Calendar = .current) -> Int {
    guard let deletedAt else { return 0 }
    let days = calendar.dateComponents([.day], from: deletedAt, to: now).day ?? 0
    return max(0, days)
}

/// The days the server still has the page for: its cutoff minus the whole days since it went.
func recentlyDeletedDaysLeft(
    deletedAt: Date?, now: Date, cutoffDays: Int, calendar: Calendar = .current
) -> Int {
    max(0, cutoffDays - recentlyDeletedWholeDays(deletedAt, now: now, calendar: calendar))
}

/// A row's second line — "Deleted 2 days ago · 28 days left", or only the days left when the
/// server sent no date.
@MainActor
func recentlyDeletedSubtitle(
    deletedAt: Date?, now: Date, cutoffDays: Int, loc: LocalizationStore, calendar: Calendar = .current
) -> String {
    let days = recentlyDeletedWholeDays(deletedAt, now: now, calendar: calendar)
    let left = recentlyDeletedDaysLeft(deletedAt: deletedAt, now: now, cutoffDays: cutoffDays, calendar: calendar)
    let leftText = loc.plural(
        left, one: .recently_deleted_days_left_one, other: .recently_deleted_days_left_other)
    guard deletedAt != nil else { return leftText }
    let deleted =
        days == 0
        ? loc[.recently_deleted_deleted_today]
        : loc.plural(days, one: .recently_deleted_deleted_days_one, other: .recently_deleted_deleted_days_other)
    return deleted + " · " + leftText
}

/// The pages the server's trash still keeps, each restorable in one tap.
///
/// Server-backed and never written to disk: the list is only as good as the last fetch, which is
/// why every request here is dropped when it lands after a sign-in changed.
@MainActor
@Observable
final class RecentlyDeletedViewModel {
    var rows: [RecentlyDeletedRow] = []
    /// False until the first fetch lands, so the skeleton never flashes for an empty trash.
    private(set) var hasLoaded = false
    private(set) var isLoading = false
    var errorKey: L10nKey?
    /// The server's own number of days, from `config/`; 30 when it does not advertise one.
    private(set) var cutoffDays = ServerConfig.defaultTrashbinCutoffDays
    /// The row whose Restore is on the wire: it shows progress and cannot be tapped twice.
    private(set) var restoringID: UUID?
    /// The page a restore brought back. The screen offers to open it.
    var restoredDocument: Document?
    /// A page that came back but sits under a page that is still deleted, so it stays
    /// unreachable until that one is restored too. The screen says so.
    var parentStillDeletedID: UUID?

    let availability: OnlineAvailability
    private let client: DocsAPIClient
    private let saveCoordinator: DocumentSaveCoordinator?
    /// Latest-wins guard: the screen reloads on every appearance and after a sign-in, and a fetch
    /// that started earlier may finish later.
    private var loadGeneration = 0

    init(
        client: DocsAPIClient, availability: OnlineAvailability = OnlineAvailability(),
        saveCoordinator: DocumentSaveCoordinator? = nil
    ) {
        self.client = client
        self.availability = availability
        self.saveCoordinator = saveCoordinator
    }

    /// The server does not order the trash list, so the sort is the app's.
    func load() async {
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = false
        guard !availability.isOffline else { return }
        let token = availability.token
        isLoading = true
        errorKey = nil
        do {
            let fetched = try await client.deletedDocuments()
            // The cutoff only decides what the rows say, so a config read that fails leaves the
            // list alone rather than failing it.
            let config = try? await client.serverConfig()
            guard generation == loadGeneration else { return }
            isLoading = false
            guard availability.permitsResponse(for: token), !Task.isCancelled else { return }
            if let config { cutoffDays = config.trashbinCutoff }
            rows = sortedRecentlyDeleted(fetched.map(RecentlyDeletedRow.init(document:)))
            hasLoaded = true
        } catch {
            guard generation == loadGeneration else { return }
            isLoading = false
            guard availability.permitsResponse(for: token), !Task.isCancelled else { return }
            errorKey = .recently_deleted_error
        }
    }

    /// One tap, and the row leaves. A page whose ancestor is still deleted stays unreachable, so
    /// the screen says the page above it has to come back first.
    func restore(_ row: RecentlyDeletedRow) async {
        guard restoringID == nil, !availability.isOffline else { return }
        restoringID = row.id
        defer { restoringID = nil }
        // Only a sign-in change makes the answer someone else's: a reload or a dropped connection
        // while it was on the wire does not undo what the server did.
        let isCurrent = saveCoordinator?.signInIsCurrent?()
        // This device's own deletion may still be queued, with unsent edits kept for its undo. Held
        // like an open page, it is not sent and those edits are not cleared; one already on the wire
        // has to be answered first, or it would land on the restored page.
        let queuedDeletion = saveCoordinator?.pendingDelete(documentID: row.id)
        if queuedDeletion != nil { saveCoordinator?.retainOpenEditor(documentID: row.id, isWritable: false) }
        defer {
            if let queuedDeletion {
                // However this ends, and whoever is signed in by then: the page was in the trash
                // already, so the deletion has nothing left to do, and after a lost answer it would
                // take the restored page again.
                saveCoordinator?.cancelPendingDelete(documentID: row.id, owner: queuedDeletion.ownerUserID)
                saveCoordinator?.releaseOpenEditor(documentID: row.id, wasWritable: false)
                Task { [saveCoordinator] in await saveCoordinator?.syncPendingDrafts() }
            }
        }
        if queuedDeletion != nil {
            await saveCoordinator?.syncPendingDraftsAndAwaitCompletion()
            guard isCurrent?() != false else { return }
        }
        var isRestored = true
        do {
            try await DocsAPIClient.$saveIsCurrent.withValue(isCurrent) {
                try await client.restoreDocument(documentID: row.id)
            }
        } catch {
            isRestored = false
        }
        guard isCurrent?() != false else { return }
        guard isRestored else {
            errorKey = .recently_deleted_error_restore
            return
        }
        errorKey = nil
        saveCoordinator?.documentWasRestored(row.id)
        // The restore has landed, so a failure from here on is not a failed restore: the row
        // leaves, and there is only nothing to open.
        let document = try? await client.document(documentID: row.id)
        guard isCurrent?() != false else { return }
        if document?.isInTrash == true {
            parentStillDeletedID = row.id
            await load()
            return
        }
        // A list fetched before the restore landed would bring the row back.
        loadGeneration += 1
        isLoading = false
        rows.removeAll { $0.id == row.id }
        restoredDocument = document
    }

    /// A re-login may be another account, whose trash this is not. The shell calls it, because the
    /// rows outlive the screen; a list still on the wire belongs to the old sign-in too.
    func signInChanged() {
        loadGeneration += 1
        isLoading = false
        rows = []
        hasLoaded = false
        restoredDocument = nil
        parentStillDeletedID = nil
        errorKey = nil
    }
}
