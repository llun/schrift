import Foundation

/// Who a role is being chosen for: someone the search found, or a typed address it did not.
enum ShareInvitee: Equatable {
    case user(UserSearchResult)
    case email(String)

    var name: String {
        switch self {
        case .user(let user): return user.fullName
        case .email(let email): return email
        }
    }
}

/// The typed text as an address to invite, or nil. Only its shape: the server has the last word.
func shareInviteEmail(_ text: String) -> String? {
    let email = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return email.wholeMatch(of: /[^\s@]+@[^\s@.]+(\.[^\s@.]+)+/) == nil ? nil : email
}

@MainActor
@Observable
final class ShareViewModel {
    /// How a member removal ended, for the two cases the sheet has to act on itself.
    enum MemberRemovalOutcome: Equatable {
        /// Anyone's row but this account's: the members were reloaded, nothing else to do.
        case removed
        /// This account removed **itself**. The sheet and the page close either way; the page's
        /// copy is kept only while a link still opens it, since the access row was its own way in.
        case removedSelf(pageIsStillReadable: Bool)
        case failed
    }

    var members: [ShareMember] = []
    var linkReach: LinkReach
    var linkRole: LinkRole?
    /// Whether this account may invite new members (`DocumentAbilities.accessesCreate`). Seeded
    /// from the row the sheet opened with and refreshed on `load()`, because an older cached row
    /// may predate Docs 6.2's `accesses_create` key.
    var canCreateAccesses: Bool
    var searchQuery: String = ""
    var searchResults: [UserSearchResult] = []
    var isLoading = false
    var errorKey: L10nKey?
    /// A change is on its way to the server: the sheet's controls wait, so a second tap cannot
    /// race the first and the old value is not mistaken for a refusal.
    private(set) var isSaving = false

    /// Whether the members section has a count to show: only once a load has read the list, so
    /// "Shared with 0 people" never stands for a list still loading or one that failed to load.
    var showsMemberCount: Bool {
        hasLoadedMembers || !members.isEmpty
    }
    /// Placeholder member rows while the first load runs with nothing loaded yet; reloads keep
    /// the members already on screen, and a failed load shows only the error.
    var showsLoadingPlaceholder: Bool {
        isLoading && !hasLoadedMembers && members.isEmpty
    }
    /// Whether "No people found" may show: only when a finished search for the current trimmed
    /// text found nobody without failing.
    var showsNoSearchResults: Bool {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty
            && completedSearchQuery == trimmed
            && searchResults.isEmpty
            && errorKey != .share_error_search
    }
    private var hasLoadedMembers = false
    /// Moves when a change made here starts and again when it ends.
    private var linkChanges = 0
    /// The trimmed query whose search last completed successfully; reset whenever a new search
    /// starts, clears or fails so a newer text never inherits an older query's empty state.
    private var completedSearchQuery: String?

    private let client: DocsAPIClient
    private let documentID: UUID

    init(
        client: DocsAPIClient, documentID: UUID, linkReach: LinkReach, linkRole: LinkRole?,
        canCreateAccesses: Bool = false
    ) {
        self.client = client
        self.documentID = documentID
        self.linkReach = linkReach
        self.linkRole = linkRole
        self.canCreateAccesses = canCreateAccesses
    }

    func load() async {
        isLoading = true
        errorKey = nil
        // The link access the sheet opened with came from a list row and may be old. Best effort: the
        // sheet still shows its members when this fails.
        let changesBefore = linkChanges
        async let document = try? client.document(documentID: documentID)
        do {
            async let accessesList = client.listAccesses(documentID: documentID)
            async let invitationsPage = client.listInvitations(documentID: documentID)
            let accesses = try await accessesList
            let invitations = try await invitationsPage.results
            members = shareMembers(accesses: accesses, invitations: invitations)
            hasLoadedMembers = true
        } catch {
            // A cancelled load (a pull SwiftUI cancelled, or the sheet's `.task` as it closes)
            // learned nothing, so it must not claim the members couldn't be loaded.
            if !Task.isCancelled { errorKey = .share_error_load }
        }
        isLoading = false
        // Unlike `adoptServerLink`, only a change made while this was asked wins for link settings:
        // the sheet is loaded again long after one, and must not keep it over what the server says
        // now. `canCreateAccesses` always refreshes from the server's answer.
        if let document = await document {
            canCreateAccesses = document.abilities.accessesCreate
            if !canCreateAccesses {
                searchQuery = ""
                searchResults = []
                completedSearchQuery = nil
            }
            if changesBefore == linkChanges {
                linkReach = document.linkReach
                linkRole = document.linkRole
            }
        }
    }

    func search() async {
        // A new question: the previous search's failure is not its answer. Another action's error
        // stays: the sheet shares one message, and this runs on every keystroke.
        if errorKey == .share_error_search { errorKey = nil }
        completedSearchQuery = nil
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            searchResults = []
            return
        }
        // Debounce: driven by `.task(id: searchQuery)`, a newer keystroke cancels
        // this task, so a stale response can't overwrite fresher results.
        try? await Task.sleep(nanoseconds: 250_000_000)
        if Task.isCancelled { return }
        do {
            let results = try await client.searchUsers(query: trimmed, excludingDocumentID: documentID)
            if Task.isCancelled || trimmed != searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) { return }
            searchResults = results
            completedSearchQuery = trimmed
        } catch {
            if Task.isCancelled || trimmed != searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) { return }
            searchResults = []
            completedSearchQuery = nil
            errorKey = .share_error_search
        }
    }

    /// The typed address, when the finished search found nobody and it may be invited by email.
    var emailToInvite: String? {
        guard showsNoSearchResults, let email = shareInviteEmail(searchQuery),
            !members.contains(where: { $0.email.caseInsensitiveCompare(email) == .orderedSame })
        else { return nil }
        return email
    }

    func invite(_ invitee: ShareInvitee, role: DocumentRole) async {
        isSaving = true
        defer { isSaving = false }
        do {
            switch invitee {
            case .user(let user):
                _ = try await client.createAccess(documentID: documentID, userID: user.id, role: role)
            case .email(let email):
                _ = try await client.createInvitation(documentID: documentID, email: email, role: role)
            }
            searchQuery = ""
            searchResults = []
            completedSearchQuery = nil
            await load()
        } catch {
            errorKey = .share_error_invite
        }
    }

    func updateRole(accessID: UUID, role: DocumentRole) async {
        isSaving = true
        defer { isSaving = false }
        do {
            _ = try await client.updateAccess(documentID: documentID, accessID: accessID, role: role)
            await load()
        } catch {
            errorKey = .share_error_update_role
        }
    }

    func removeMember(_ member: ShareMember, currentUserID: UUID?) async -> MemberRemovalOutcome {
        isSaving = true
        defer { isSaving = false }
        do {
            switch member {
            case .access(let access):
                try await client.deleteAccess(documentID: documentID, accessID: access.id)
            case .invitation(let invitation):
                try await client.deleteInvitation(documentID: documentID, invitationID: invitation.id)
            }
        } catch {
            errorKey = .share_error_remove_member
            return .failed
        }
        // **Removing this account's own access takes the page with it**, so the member list it
        // would reload next is refused — an error over a sheet for a page that is already gone.
        // The sheet closes instead, and the presenter leaves the page the way a deletion does
        // when there is nothing left to read. A page still readable by link (organisation or
        // public reach) closes too, since the open screen holds the old rights, but keeps its copy.
        guard shareMemberIsCurrentUser(member, currentUserID: currentUserID) else {
            await load()
            return .removed
        }
        return .removedSelf(pageIsStillReadable: linkReach != .restricted)
    }

    /// The link access of the page's list row, or the server's, read when the page opened. An answer
    /// asked for before a change made here can land after it, so once the link was changed here only
    /// `load` replaces it.
    func adoptServerLink(reach: LinkReach, role: LinkRole?) {
        guard linkChanges == 0 else { return }
        linkReach = reach
        linkRole = role
    }

    func updateLinkConfiguration(reach: LinkReach, role: LinkRole?) async {
        isSaving = true
        linkChanges += 1
        defer {
            isSaving = false
            linkChanges += 1
        }
        if errorKey == .share_error_update_link { errorKey = nil }
        do {
            let result = try await client.setLinkConfiguration(documentID: documentID, linkReach: reach, linkRole: role)
            linkReach = result.linkReach
            linkRole = result.linkRole
        } catch {
            errorKey = .share_error_update_link
        }
    }
}
