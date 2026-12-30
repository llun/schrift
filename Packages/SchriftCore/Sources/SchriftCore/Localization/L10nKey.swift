import Foundation

/// A key into the app's localized string tables (`Strings_en`, …). Raw values
/// are stable, human-readable identifiers (never shown to users) that double
/// as documentation of which screen/purpose each string serves.
public enum L10nKey: String, CaseIterable, Sendable {
    // Common
    case common_cancel = "common.cancel"
    case common_retry = "common.retry"
    case common_close = "common.close"  // "Close" — sheet close-button accessibility label
    case common_untitled = "common.untitled_document"
    case editor_title_field_a11y = "editor.title_field_a11y"  // "Title": the page title field's name
    case common_profile = "common.profile"  // "Profile"
    case common_clear_search = "common.clear_search"  // "Clear search"
    case common_you = "common.you"  // "(you)" — suffix after the current user's name
    case common_loading = "common.loading"  // "Loading" — placeholder-list accessibility label
    case common_load_more_failed = "common.load_more_failed"  // "Couldn't load more" — a paged list's end row
    case common_try_again = "common.try_again"  // "Try again" — retries the next page from that row
    // Creating a page while no server config is cached
    case create_needs_online = "create.needs_online"  // "Go online to create a document."
    // Search results plural
    case search_results_one = "search.results.one"  // "%d result"
    case search_results_other = "search.results.other"  // "%d results"
    // Slovene dual/few forms (see PluralRule); only the Slovene table defines these.
    case search_results_two = "search.results.two"  // "%d rezultata"
    case search_results_few = "search.results.few"  // "%d rezultati"

    // Offline banner (common chrome)
    case offline_status = "offline.status"  // "Offline"
    case offline_note = "offline.note"  // "Opened documents are available offline"

    // Home
    case home_title = "home.title"  // "Schrift"
    case home_search_placeholder = "home.search_placeholder"  // "Search %@"
    case home_search_documents = "home.search_documents"  // "Search documents"
    case home_section_pinned = "home.section.pinned"  // "Pinned"
    case home_section_recent = "home.section.recent"  // "Recent"
    case home_empty_title = "home.empty.title"  // "No documents yet"
    case home_empty_body = "home.empty.body"  // "Documents you create or that are shared with you will appear here."
    case watch_empty_body = "watch.empty.body"  // "Open Schrift on your iPhone to sync documents."
    case watch_reader_synced = "watch.reader.synced"  // "Synced %@ from iPhone"
    case watch_reader_not_synced = "watch.reader.not_synced"  // "This document hasn't synced to your watch yet."
    case watch_reader_attachment = "watch.reader.attachment"  // "Attachment" — an unnamed attachment line
    case watch_reader_pending = "watch.reader.pending"  // "Pending" — a tick waiting for the iPhone
    case watch_reader_read_only = "watch.reader.read_only"  // "Read-only" — a checkbox the watch cannot tick
    case home_newdoc = "home.new_document"  // "New document"
    case home_dismiss_error = "home.dismiss_error"  // "Dismiss error"
    case home_select_document = "home.select_document"  // "Select a document"
    // The regular-width split view's document trail (toolbar Back/Forward, ⌘[ and ⌘])
    case history_back = "history.back"  // "Back"
    case history_forward = "history.forward"  // "Forward"
    case home_error_load = "home.error.load"  // "Couldn't load documents. Pull to refresh to try again."
    case mac_home_error_load = "mac.home.error.load"  // "Couldn't load documents." — the Mac retries with a button
    case home_error_search = "home.error.search"  // "Search failed. Please try again."
    case home_error_create = "home.error.create"  // "Couldn't create a document. Please try again."

    // Search
    case search_title = "search.title"  // "Search"
    case search_placeholder = "search.placeholder"  // "Search all documents"
    case search_recent = "search.recent"  // "Recent searches"
    case search_recent_clear = "search.recent_clear"  // "Clear"
    case search_recent_clear_label = "search.recent_clear_label"  // "Clear recent searches"
    case search_quick = "search.quick"  // "Quick access"
    case search_quick_empty = "search.quick_empty"  // "Pinned documents will appear here."
    case search_empty_title = "search.empty.title"  // "No documents found"
    case search_empty_body = "search.empty.body"  // "Nothing matches \u{201C}%@\u{201D}. Try another title or keyword."
    case search_offline_local_only = "search.offline.local_only"  // "Results from this device only"
    case search_on_this_device = "search.on_this_device"  // "On this device"
    case versions_offline_explanation = "versions.offline.explanation"
    case move_offline_explanation = "move.offline.explanation"
    case editor_offline_read_only_native = "editor.offline.read_only_native"
    case editor_offline_cached_read_only = "editor.offline_cached_read_only"
    case search_error_quick = "search.error.quick"  // "Couldn't load quick access. Please try again."
    case search_error_search = "search.error.search"  // "Search failed. Please try again."

    // Shared
    case shared_title = "shared.title"  // "Shared"
    case mac_sidebar_documents = "mac.sidebar.documents"  // "Documents" — the Mac sidebar's own-documents source
    case mac_sidebar_toggle = "mac.sidebar.toggle"  // "Toggle sidebar" — the Mac title bar's sidebar button
    case mac_reload = "mac.reload"  // "Reload" — View menu, ⌘R
    case shared_count_one = "shared.count.one"  // "%d document"
    case shared_count_other = "shared.count.other"  // "%d documents"
    // Slovene dual/few forms (see PluralRule); only the Slovene table defines these.
    case shared_count_two = "shared.count.two"  // "%d dokumenta"
    case shared_count_few = "shared.count.few"  // "%d dokumenti"
    case shared_subtitle_with = "shared.subtitle_with"  // "Shared · %@"
    case shared_subtitle_shared_by = "shared.subtitle_shared_by"  // "Shared by %@ · %@"
    case shared_footer_with = "shared.footer_with"
    // "Documents other people have invited you to. Your access depends on your role on each one."
    case shared_empty_title = "shared.empty_title"  // "Nothing shared with you yet"
    case shared_error_load = "shared.error.load"
    // "Couldn't load shared documents. Check your connection and try again."
    case reach_restricted = "reach.restricted"  // "Restricted"
    case reach_connected = "reach.connected"  // "Organization"
    case reach_public = "reach.public"  // "Public"

    // DocRow (design-system component)
    case docrow_pinned = "docrow.pinned"  // "Pinned"
    case docrow_shared_with_organization = "docrow.shared_with_organization"  // "Shared with organization"
    case docrow_public = "docrow.public"  // "Public"
    case docrow_pages_one = "docrow.pages.one"  // "%d page"
    case docrow_pages_other = "docrow.pages.other"  // "%d pages"
    // Slovene dual/few forms (see PluralRule); only the Slovene table defines these.
    case docrow_pages_two = "docrow.pages.two"  // "%d strani"
    case docrow_pages_few = "docrow.pages.few"  // "%d strani"
    case docrow_available_offline = "docrow.available_offline"  // "Available offline"
    case docrow_on_this_device = "docrow.on_this_device"  // "On this device, waiting to sync"
    /// Spoken and shown for a row whose deletion is queued but unsent, and reused as the
    /// undo alert's title — the same fact stated once. Deliberately not phrased as an error:
    /// the deletion is waiting, and is still cancellable from any list that shows it.
    case docrow_pending_delete = "docrow.pending_delete"  // "Waiting to be deleted"
    case pending_delete_alert_message = "pending_delete.alert_message"  // "This document will be deleted the next time it can reach the server."
    /// The alert's keep action. Deliberately **not** "Undo delete": it sits beside a
    /// `.cancel` button, and "Cancel" is the natural word for cancelling a deletion — in
    /// French the two were literally "Annuler la suppression" and "Annuler", so a user
    /// reaching for the one that keeps their document could get the opposite. Naming the
    /// outcome instead makes the pair a choice rather than two spellings of the same word.
    case pending_delete_undo = "pending_delete.undo"  // "Keep this document"

    // LinkReachPill hints (design-system component; labels reuse reach.*)
    case linkreach_hint_restricted = "linkreach.hint.restricted"  // "Only invited people"
    case linkreach_hint_authenticated = "linkreach.hint.authenticated"  // "Anyone in the org"
    case linkreach_hint_public = "linkreach.hint.public"  // "Anyone with the link"

    // ShareMemberRow (design-system component)
    case sharemember_role_a11y = "sharemember.role_a11y"  // "Role: %@"
    case sharemember_role_hint = "sharemember.role_hint"  // "Double tap to change role"

    // Connect
    case connect_hero_title = "connect.hero_title"  // "Welcome to Schrift"
    case connect_hero_subtitle = "connect.hero_subtitle"
    // "Connect to any server to write, organize and collaborate — in real time."
    case connect_server_label = "connect.server_label"  // "Server"
    case connect_server_placeholder = "connect.server_placeholder"  // "schrift.example.org"
    case connect_server_helper = "connect.server_helper"
    // "The app signs in with your existing session — no password stored."
    case connect_sign_in = "connect.sign_in"  // "Sign in"
    case connect_sign_in_to = "connect.sign_in_to"  // "Sign in to %@"
    case connect_recent_servers = "connect.recent_servers"  // "Recent servers"
    case connect_error_invalid_server = "connect.error.invalid_server"  // "Enter a valid server address."
    case connect_error_sign_in_failed = "connect.error.sign_in_failed"
    // "Sign-in couldn't be confirmed. Please try again."
    case connect_open_app_title = "connect.open_app.title"
    case connect_open_app_message = "connect.open_app.message"  // %@ = page host, %@ = link scheme
    case connect_error_login_page_failed = "connect.error.login_page_failed"
    // "Couldn't load the sign-in page. Check the server address and try again."

    // Server support (Schrift requires Docs 6+)
    case server_unsupported = "server.unsupported"  // "This server needs Docs 6 or later"

    // Reauthentication
    case reauth_title = "reauth.title"  // "Sign in again"
    case reauth_error_sign_in_failed = "reauth.error.sign_in_failed"
    // "Sign-in couldn't be confirmed. Please try again."

    // Options sheet
    case options_title = "options.title"  // "Options"
    case options_pin = "options.pin"  // "Pin"
    case options_unpin = "options.unpin"  // "Unpin"
    case options_pinned = "options.pinned"  // "Pinned"
    case options_copy_link = "options.copy_link"  // "Copy link"
    case options_share = "options.share"  // "Share"
    case options_delete_document = "options.delete_document"  // "Delete document"
    case options_delete_confirm_title = "options.delete_confirm_title"  // "Delete this document?"
    // Shown only when sub-pages created on this device are filed under the document, since
    // those are deleted with it and exist nowhere else. Count-free deliberately: a number here
    // would need the plural machinery in all eleven tables to say nothing the user acts on.
    case options_delete_confirm_subpages = "options.delete_confirm_subpages"
    // Shown when the server holds sub-pages under the document (`numchild > 0`): the delete
    // takes them too. Wins over the local-subpages line when both apply, because the general
    // sentence covers both kinds. Count-free for the same reason as its sibling.
    case options_delete_confirm_server_subpages = "options.delete_confirm_server_subpages"
    case options_delete = "options.delete"  // "Delete"
    case options_error_toggle_favorite = "options.error.toggle_favorite"
    // "Couldn't update pin. Please try again."
    case options_error_delete = "options.error.delete"  // "Couldn't delete document. Please try again."

    // Duplicate, the row just above Delete. Copying a page with sub-pages asks first; one
    // without them is copied on the tap, so the confirmation only exists for the first case.
    case options_duplicate = "options.duplicate"  // "Duplicate"
    case options_duplicate_offline_explanation = "options.duplicate.offline.explanation"
    // "Duplicating is available when online."
    case options_duplicate_confirm_title = "options.duplicate.confirm_title"  // "Copy the subpages too?"
    case options_duplicate_confirm_message = "options.duplicate.confirm_message"
    // "Subpages under this page can be copied with it."
    case options_duplicate_with_subpages = "options.duplicate.with_subpages"  // "With subpages"
    case options_duplicate_this_page = "options.duplicate.this_page"  // "Only this page"
    case options_duplicate_in_progress = "options.duplicate.in_progress"  // "Duplicating…"
    case options_error_duplicate = "options.error.duplicate"
    // "Couldn't duplicate this page. Please try again."
    case options_error_duplicate_unsaved = "options.error.duplicate_unsaved"
    // "Your latest changes are not on the server yet. Try again when they are saved."

    // Move sheet. `options_move` is the row and the swipe label both, so the two routes to the
    // same verb read identically — the rule the delete copy already follows.
    case options_move = "options.move"  // "Move"
    case move_title = "move.title"  // "Move to"
    // "Top level", not "Home": the first tab is labelled with the app's own name
    // (`home_title` is "Schrift"), so "Home" would name a destination the user never sees.
    case move_home = "move.home"  // "Top level"
    case move_search = "move.search"  // "Search pages"
    case options_share_link = "options.share_link"  // "Share link"
    case move_empty = "move.empty"  // "No destinations available."
    case move_error = "move.error"  // "Couldn't move document. Please try again."
    case move_error_load = "move.error.load"  // "Couldn't load destinations. Please try again."

    // "In this document" outline-and-find sheet (opened from Options or Command-F). The
    // per-section match count is spoken as a number, never a plural phrase, so it needs no
    // plural keys in the eleven tables.
    case outline_title = "outline.title"  // "In this document"
    case outline_find_placeholder = "outline.find_placeholder"  // "Find in this document"
    case outline_match_position = "outline.match_position"  // "2 of 5" (current, total)
    case outline_no_matches = "outline.no_matches"  // "No matches"
    case outline_previous = "outline.previous"  // "Previous match"
    case outline_next = "outline.next"  // "Next match"
    case outline_empty = "outline.empty"  // "No headings in this document"
    case outline_section_matches_a11y = "outline.section_matches_a11y"  // "Matches in this section: 2"

    // Share sheet
    case share_title = "share.title"  // "Share"
    case share_invite_placeholder = "share.invite_placeholder"  // "Invite by name or email"
    case share_members_one = "share.members.one"  // "Shared with %d person"
    case share_members_other = "share.members.other"  // "Shared with %d people"
    // Slovene dual/few forms (see PluralRule); only the Slovene table defines these.
    case share_members_two = "share.members.two"  // "Deljeno z %d osebama"
    case share_members_few = "share.members.few"  // "Deljeno s %d osebami"
    case share_add_people = "share.add_people"  // "Add people"
    case share_invite_role_title = "share.invite_role_title"  // "Invite %@" — pick the role they get
    case share_no_people_found = "share.no_people_found"  // "No people found"
    case share_invite_email_hint = "share.invite_email_hint"  // Under "Invite nora@example.org"
    case share_link_role = "share.link_role"  // "People with the link can" — then Read, Comment or Edit
    case share_link_role_read = "share.link_role.read"  // "Read"
    case share_link_role_comment = "share.link_role.comment"  // "Comment"
    case share_link_role_edit = "share.link_role.edit"  // "Edit"
    case share_link_parameters = "share.link_parameters"  // "Link access"
    case share_change_link_access = "share.change_link_access"  // "Link access"
    case share_copy_link = "share.copy_link"  // "Copy link"
    case share_change_role = "share.change_role"  // "Change role"
    case share_remove = "share.remove"  // "Remove"
    case share_remove_confirm_title = "share.remove_confirm_title"  // "Remove %@?"
    case share_remove_self_message = "share.remove_self_message"  // shown when removing yourself
    case share_link_access = "share.link_access"  // "Link access"
    case share_reach_authenticated = "share.reach.authenticated"  // "Anyone in the organization"
    case share_reach_public = "share.reach.public"  // "Anyone with the link"
    case share_role_reader = "share.role.reader"  // "Reader"
    case share_role_commenter = "share.role.commenter"  // "Commenter"
    case share_role_editor = "share.role.editor"  // "Editor"
    case share_role_administrator = "share.role.administrator"  // "Administrator"
    case share_role_owner = "share.role.owner"  // "Owner"
    case share_role_pending = "share.role.pending"  // "%@ (Pending)"
    case share_error_load = "share.error.load"  // "Couldn't load members. Pull to refresh to try again."
    case mac_share_error_load = "mac.share.error.load"  // "Couldn't load members." — as above
    case share_error_search = "share.error.search"  // "Search failed. Please try again."
    case share_error_invite = "share.error.invite"  // "Couldn't add member. Please try again."
    case share_error_update_role = "share.error.update_role"  // "Couldn't update role. Please try again."
    case share_error_remove_member = "share.error.remove_member"  // "Couldn't remove member. Please try again."
    case share_error_update_link = "share.error.update_link"  // "Couldn't update link settings. Please try again."

    // Editor - save bar
    case editor_save = "editor.save"  // "Save"
    case editor_save_now_a11y = "editor.save_now_a11y"  // "Save now"
    case editor_saving = "editor.saving"  // "Saving…"
    case editor_saved = "editor.saved"  // "Saved"
    case editor_save_failed = "editor.save_failed"  // "Couldn't save · Retry"
    case editor_save_failed_title = "editor.save_failed_title"  // "Couldn't save" — alert title
    case editor_save_failed_a11y = "editor.save_failed_a11y"  // "Save failed. Retry"

    // Editor - reading surface / chrome
    case editor_offline_local_copy = "editor.offline_local_copy"  // "Working on the copy saved on this device"
    case editor_back_to_top = "editor.back_to_top"  // "Back to top"
    case editor_back_to_top_a11y = "editor.back_to_top_a11y"  // "Back to top of the document"
    case editor_attachment_pending = "editor.attachment_pending"  // "Waiting to upload"
    case editor_attachment_pending_a11y = "editor.attachment_pending_a11y"  // "Photo waiting to upload"
    case editor_attachment_failed = "editor.attachment_failed"  // "Couldn't upload this photo."
    case editor_attachment_missing = "editor.attachment_missing"  // "This photo is no longer on this device."
    case editor_attachment_unattributable = "editor.attachment_unattributable"  // "This photo will appear once this device knows which account you're signed in to."
    case editor_attachment_retry = "editor.attachment_retry"  // "Retry"
    case editor_attachment_remove = "editor.attachment_remove"  // "Remove"
    case editor_empty_title = "editor.empty_title"  // "Empty document"
    case editor_empty_body = "editor.empty_body"  // "This document doesn't have any content yet."
    case editor_start_writing = "editor.start_writing"  // "Start writing"
    case editor_subpages_title_count = "editor.subpages_title_count"  // "Subpages · %d"
    case editor_add_subpage = "editor.add_subpage"  // "Add a subpage"
    case editor_action_done = "editor.action.done"  // "Done"
    case editor_action_edit = "editor.action.edit"  // "Edit"
    case editor_action_share = "editor.action.share"  // "Share"
    case editor_action_options = "editor.action.options"  // "Options"

    // Editor - sync caption (reading-surface header)
    case editor_sync_save_failed = "editor.sync.save_failed"  // "Couldn't save · tap to retry"
    case editor_sync_save_failed_a11y = "editor.sync.save_failed_a11y"  // "Couldn't save. Tap to retry."
    case editor_sync_saved_on_device = "editor.sync.saved_on_device"  // "Saved on this device"
    case editor_sync_pending_sync = "editor.sync.pending_sync"  // "Saved on this device · syncs when online"
    case editor_sync_edited_just_now = "editor.sync.edited_just_now"  // "Edited just now"
    case editor_sync_just_now = "editor.sync.just_now"  // "Synced just now"
    case editor_sync_ago = "editor.sync.ago"  // "Synced %@"
    case editor_sync_not_synced_yet = "editor.sync.not_synced_yet"  // "Not synced yet"

    // Editor - sync conflict (detect & ask)
    case editor_conflict_pill = "editor.conflict.pill"  // "Sync conflict · tap to review"
    case editor_conflict_pill_a11y = "editor.conflict.pill_a11y"  // "Sync conflict. Tap to review."
    case editor_conflict_title = "editor.conflict.title"  // "Sync conflict"
    case editor_conflict_body = "editor.conflict.body"
    // "This document changed elsewhere while your edits were waiting to sync. Choose which version to keep."
    case editor_conflict_server_changed = "editor.conflict.server_changed"
    // "The server copy changed %@."
    case editor_conflict_keep_mine = "editor.conflict.keep_mine"  // "Keep my version"
    case editor_conflict_keep_mine_detail = "editor.conflict.keep_mine_detail"  // "Overwrites the server copy"
    case editor_conflict_keep_mine_merged_detail = "editor.conflict.keep_mine.merged_detail"  // "Keeps your title and adds your text to the page"
    case editor_merged_notice = "editor.merged_notice"  // "Changes made elsewhere were added"
    case editor_conflict_keep_server = "editor.conflict.keep_server"  // "Keep the server version"
    case editor_conflict_keep_server_detail = "editor.conflict.keep_server_detail"
    // "Discards the changes on this device"
    case editor_conflict_restore_hint = "editor.conflict.restore_hint"
    // "Overwritten versions can be restored from version history."

    // Editor - errors
    /// Shown instead of the body when a document whose deletion is queued is opened anyway —
    /// an in-document link, a pushed navigation value, or the iPad detail column still holding
    /// it. Not a failure: the deletion is waiting, and the screen carries its own undo, so the
    /// copy says what is pending rather than what went wrong. It deliberately does not promise
    /// "when you're back online" — `retryableSaveFailure` also queues on a 5xx or a rate limit,
    /// which a perfectly online user can hit.
    case editor_pending_delete = "editor.pending_delete"  // "This document is waiting to be deleted."
    case editor_error_refresh = "editor.error.refresh"  // "Couldn't refresh. Please try again."
    case editor_error_add_subpage = "editor.error.add_subpage"  // "Couldn't add the subpage. Please try again."
    case editor_error_open_link = "editor.error.open_link"  // "Couldn't open that link. Please try again."
    // Refused before upload: the picked file is past the app's own read limit,
    // so "please try again" would be useless advice.
    case editor_error_file_too_large = "editor.error.file_too_large"
    case editor_unavailable = "editor.unavailable"  // "This document is no longer available."
    case editor_unavailable_with_draft = "editor.unavailable_with_draft"
    // "This document is no longer available. Your unsaved changes are kept on this device."

    // Editor - slash menu (display labels; matching/filtering uses the
    // stable English `SlashMenuItem.title`, never these keys — see SlashMenu.swift)
    case editor_slash_menu_a11y = "editor.slash.menu_a11y"  // "Block type menu"
    case editor_slash_menu_empty = "editor.slash.menu_empty"  // "No matching block types"
    case editor_slash_text = "editor.slash.text"  // "Text"
    case editor_slash_heading1 = "editor.slash.heading1"  // "Heading 1"
    case editor_slash_heading2 = "editor.slash.heading2"  // "Heading 2"
    case editor_slash_heading3 = "editor.slash.heading3"  // "Heading 3"
    case editor_slash_bulleted_list = "editor.slash.bulleted_list"  // "Bulleted list"
    case editor_slash_numbered_list = "editor.slash.numbered_list"  // "Numbered list"
    case editor_slash_checklist = "editor.slash.checklist"  // "Checklist"
    case editor_slash_quote = "editor.slash.quote"  // "Quote"
    case editor_slash_code_block = "editor.slash.code_block"  // "Code block"
    case editor_slash_toggle_list = "editor.slash.toggle_list"  // "Toggle list"
    case editor_slash_toggle_heading = "editor.slash.toggle_heading"  // "Toggle heading"
    case editor_slash_two_columns = "editor.slash.two_columns"  // "Two columns"
    case editor_slash_three_columns = "editor.slash.three_columns"  // "Three columns"
    case editor_slash_table = "editor.slash.table"  // "Table"
    case editor_slash_divider = "editor.slash.divider"  // "Divider"
    case editor_slash_photo = "editor.slash.photo"  // "Photo"
    case editor_slash_file = "editor.slash.file"  // "File"
    case editor_slash_math_block = "editor.slash.math_block"  // "Math block"
    case editor_slash_inline_math = "editor.slash.inline_math"  // "Inline math"
    case editor_slash_diagram = "editor.slash.diagram"  // "Diagram"
    case editor_slash_link_page = "editor.slash.link_page"  // "Link a page"

    // Editor - `[[` page-link picker (see PageLinkPicker.swift)
    case editor_page_link_title = "editor.page_link.title"  // "Link a page"
    case editor_page_link_empty = "editor.page_link.empty"  // "No matching pages"

    // Editor - `@` mention picker (see NativeInlinePicker.swift)
    case editor_mention_title = "editor.mention.title"  // "Mention"
    case editor_mention_empty = "editor.mention.empty"  // "No matching people"
    case editor_mention_loading = "editor.mention.loading"  // "Loading people…"

    // Editor - formatting bar (icon-only buttons; accessibility labels)
    case editor_format_bold = "editor.format.bold"  // "Bold"
    case editor_format_italic = "editor.format.italic"  // "Italic"
    case editor_format_link = "editor.format.link"  // "Link"
    case editor_format_attach = "editor.format.attach"  // "Attach"
    case editor_format_indent = "editor.format.indent"  // "Indent"
    case editor_format_outdent = "editor.format.outdent"  // "Outdent"
    case editor_format_undo = "editor.format.undo"  // "Undo" — the bar's, or the iPad's toolbar's
    case editor_format_redo = "editor.format.redo"  // "Redo"
    // The bar's "Aa" menu: the slash menu's types and inserts over one list (see
    // `NativeTextStyleMenu`), and the same submenus in the Mac's Format menu.
    case editor_format_style = "editor.format.style"  // "Text style"
    case editor_format_turn_into = "editor.format.turn_into"  // "Turn into"
    case editor_format_insert = "editor.format.insert"  // "Insert"
    case editor_format_more = "editor.format.more"  // "More"

    // Editor - link editor sheet
    case editor_link_add_title = "editor.link.add_title"  // "Add link"
    case editor_link_edit_title = "editor.link.edit_title"  // "Edit link"
    case editor_link_text_label = "editor.link.text_label"  // "Text"
    case editor_link_text_placeholder = "editor.link.text_placeholder"  // "Link text"
    case editor_link_text_helper = "editor.link.text_helper"  // "Leave empty to show the address itself."
    case editor_link_address_label = "editor.link.address_label"  // "Address"
    case editor_link_address_placeholder = "editor.link.address_placeholder"  // "example.com/page"
    case editor_link_address_error = "editor.link.address_error"  // "That address can't be used as a link."
    case editor_link_remove = "editor.link.remove"  // "Remove link"
    case editor_link_save = "editor.link.save"  // "Save"
    case editor_link_add = "editor.link.add"  // "Add"

    // Editor - version history (VersionHistorySheetView)
    case versions_title = "versions.title"  // "Version history"
    case versions_current = "versions.current"  // "Current version"
    case versions_error = "versions.error"  // "Couldn't load versions. Please try again."
    case versions_empty = "versions.empty"  // "No earlier versions yet."
    case versions_restore_confirm_title = "versions.restore_confirm_title"  // "Restore this version?"
    case versions_restore_confirm_message = "versions.restore_confirm_message"  // "The page goes back to how it was then. What was written since stays in the history."
    case versions_restored = "versions.restored"  // "Version restored"
    case versions_restore_undone = "versions.restore_undone"  // "Restore undone"
    case versions_error_undo_restore = "versions.error_undo_restore"  // "Couldn't undo the restore."
    case versions_error_open = "versions.error_open"  // "Couldn't open this version. Please try again."
    case versions_error_restore = "versions.error_restore"  // "Couldn't restore this version. Please try again."
    case versions_error_restore_unsaved = "versions.error_restore_unsaved"  // "Your latest changes are still being saved. Try again in a moment."
    case versions_author_you = "versions.author_you"  // "You"
    case versions_author_other = "versions.author_other"  // "Someone else"

    // Editor - inline image (MarkdownImageView). The image alt text and the
    // image's host are document content and are never localized; these are the
    // chrome around them. `external*` label the tap-to-load placeholder shown for
    // anything but an uploaded file on the user's own server — see `imageLoadPolicy`.
    case editor_image_offline = "editor.image.offline"
    case editor_image_failed = "editor.image.failed"
    case editor_image_retry = "editor.image.retry"
    case editor_image_open = "editor.image.open"
    case editor_image_a11y = "editor.image.a11y"  // "Image"
    case editor_image_loading_a11y = "editor.image.loading_a11y"  // "Loading image"
    case editor_image_loading_named_a11y = "editor.image.loading_named_a11y"  // "Loading image: %@"
    case editor_image_external = "editor.image.external"  // "External image · Tap to load"
    case editor_image_external_a11y = "editor.image.external_a11y"  // "External image from %@. Tap to load."
    case editor_video_offline = "editor.video.offline"  // "Video available when online"
    case editor_video_external = "editor.video.external"  // "External video · tap to load"
    case editor_video_external_a11y = "editor.video.external_a11y"  // "External video from %@. Tap to load."

    // Editor - file attachment cards (AttachmentCardView). The file's name is
    // document content and is never localized; these are the state line beneath
    // it. `a11y` takes the name and whichever state phrase is showing (or the
    // file type, e.g. "PDF", once the bytes are cached).
    case editor_attachment_downloading = "editor.attachment.downloading"  // "Downloading…"
    case editor_attachment_download_failed = "editor.attachment.download_failed"  // "Couldn't download" — the alert beside its Retry
    case editor_attachment_failed_retry = "editor.attachment.failed_retry"  // "Couldn't download · Tap to retry"
    case editor_attachment_offline = "editor.attachment.offline"  // "Available when online"
    case editor_attachment_a11y = "editor.attachment.a11y"  // "Attachment: %@. %@"
    // Cached, but deliberately never handed to QuickLook: it renders HTML
    // through WebKit, which would fetch remote subresources chosen by the
    // document's author (see `attachmentIsPreviewable`).
    case editor_attachment_not_previewable = "editor.attachment.not_previewable"  // "Can't be previewed here"

    // Editor - block canvas accessibility labels
    case editor_divider_a11y = "editor.divider_a11y"  // "Divider"
    case editor_checklist_hide_completed = "editor.checklist.hide_completed"  // "Hide completed"
    case editor_checklist_hidden_count_one = "editor.checklist.hidden_count_one"  // "%d completed item hidden"
    case editor_checklist_hidden_count = "editor.checklist.hidden_count"  // "%d completed items hidden"
    case editor_checklist_show_completed = "editor.checklist.show_completed"  // "Show completed"
    case editor_checklist_show = "editor.checklist.show"  // "Show"
    case editor_checklist_done_a11y = "editor.checklist.done_a11y"  // "Mark as done"
    case editor_checklist_not_done_a11y = "editor.checklist.not_done_a11y"  // "Mark as not done"
    // The two above are *actions* — what tapping the editing checkbox will do.
    // These two are the *state* the reading surface announces, where nothing is
    // tappable and the checked glyph is `accessibilityHidden`.
    case editor_checklist_state_done_a11y = "editor.checklist.state_done_a11y"  // "Done"
    case editor_checklist_state_not_done_a11y = "editor.checklist.state_not_done_a11y"  // "Not done"

    // Live-collaboration presence: the accessibility label for the avatars of
    // peers currently in the document (count excludes the local user). `two`/`few`
    // are Slovene-only (its dual/paucal forms); other languages fall back to
    // `other`, so those two keys live only in the Slovene table.
    case editor_presence_count_one = "editor.presence.count.one"  // "%d person here"
    case editor_presence_count_other = "editor.presence.count.other"  // "%d people here"
    case editor_presence_count_two = "editor.presence.count.two"  // Slovene dual
    case editor_presence_count_few = "editor.presence.count.few"  // Slovene paucal

    // Profile
    case profile_title = "profile.title"  // "Profile"
    case settings_title = "settings.title"  // "Settings" — the Mac Settings sheet and its ⌘, menu item
    case profile_user = "profile.user"  // "User"
    case profile_prefs = "profile.prefs"  // "Preferences"
    case profile_theme = "profile.theme"
    case theme_white = "theme.white"
    case theme_mist = "theme.mist"
    case theme_paper = "theme.paper"
    case theme_white_description = "theme.white.description"
    case theme_mist_description = "theme.mist.description"
    case theme_paper_description = "theme.paper.description"
    case theme_footer = "theme.footer"
    case theme_specimen_title = "theme.specimen.title"
    case theme_specimen_chip = "theme.specimen.chip"
    case profile_appearance = "profile.appearance"  // "Appearance"
    case profile_language = "profile.language"  // "Language"
    case profile_work_offline = "profile.work_offline"  // "Work offline"
    case profile_offline_footer = "profile.offline_footer"
    case offline_download = "offline.download"
    case offline_download_hint = "offline.download_hint"
    case offline_finding = "offline.finding"
    case offline_downloading = "offline.downloading"
    case offline_paused = "offline.paused"
    case offline_downloaded = "offline.downloaded"
    case offline_page_count = "offline.page_count"  // "128 of 342" (pages here, total)
    case offline_stop = "offline.stop"
    case offline_continue = "offline.continue"
    case offline_update = "offline.update"
    case offline_mobile_title = "offline.mobile_title"
    case offline_mobile_message = "offline.mobile_message"
    case offline_mobile_confirm = "offline.mobile_confirm"
    case native_editor_preserved_block = "native.editor.preserved_block"
    case native_editor_unknown_block = "native.editor.unknown_block"
    case native_editor_attachment_named = "native.editor.attachment_named"
    case native_editor_video = "native.editor.video"
    case native_editor_audio = "native.editor.audio"
    case native_editor_file = "native.editor.file"
    case native_editor_pdf = "native.editor.pdf"
    case native_editor_table = "native.editor.table"
    case native_editor_table_more = "native.editor.table_more"
    case native_editor_table_cell = "native.editor.table_cell"
    case native_editor_table_row = "native.editor.table_row"
    case native_editor_table_column = "native.editor.table_column"
    case native_editor_table_cell_menu = "native.editor.table_cell_menu"
    case native_editor_table_row_above = "native.editor.table_row_above"
    case native_editor_table_row_below = "native.editor.table_row_below"
    case native_editor_table_row_delete = "native.editor.table_row_delete"
    case native_editor_table_header_row = "native.editor.table_header_row"
    case native_editor_table_column_left = "native.editor.table_column_left"
    case native_editor_table_column_right = "native.editor.table_column_right"
    case native_editor_table_column_delete = "native.editor.table_column_delete"
    case native_editor_table_header_column = "native.editor.table_header_column"
    case native_editor_table_wider = "native.editor.table_wider"
    case native_editor_table_narrower = "native.editor.table_narrower"
    case native_editor_table_merge_right = "native.editor.table_merge_right"
    case native_editor_table_merge_down = "native.editor.table_merge_down"
    case native_editor_table_merge_cells = "native.editor.table_merge_cells"
    case native_editor_table_copy_cells = "native.editor.table_copy_cells"
    case native_editor_table_cut_cells = "native.editor.table_cut_cells"
    case native_editor_table_paste_cells = "native.editor.table_paste_cells"
    case native_editor_table_clear_cells = "native.editor.table_clear_cells"
    case native_editor_table_selected = "native.editor.table_selected"
    case native_editor_table_split = "native.editor.table_split"
    case native_editor_table_align_left = "native.editor.table_align_left"
    case native_editor_table_align_center = "native.editor.table_align_center"
    case native_editor_table_align_right = "native.editor.table_align_right"
    case native_editor_table_format = "native.editor.table_format"
    case native_editor_columns = "native.editor.columns"
    case native_editor_column = "native.editor.column"
    case native_editor_columns_rotor = "native.editor.columns_rotor"
    case native_editor_column_move_left = "native.editor.column_move_left"
    case native_editor_column_move_right = "native.editor.column_move_right"
    case native_editor_math = "native.editor.math"
    case native_editor_diagram = "native.editor.diagram"
    case native_editor_math_source = "native.editor.math_source"  // "Math text"
    case native_editor_diagram_source = "native.editor.diagram_source"  // "Diagram text"
    case native_editor_source_empty = "native.editor.source_empty"  // "Nothing here yet"
    case native_editor_open_math_source = "native.editor.open_math_source"  // "Open math source"
    case native_editor_source_gone = "native.editor.source_gone"  // "This source is no longer in the document."
    case native_editor_chip_page = "native.editor.chip_page"  // "Page"
    case native_editor_chip_mention = "native.editor.chip_mention"  // "Mention"
    case native_editor_chip_untitled = "native.editor.chip_untitled"  // "Untitled page"
    case native_editor_open_link = "native.editor.open_link"  // "Open link"
    case native_editor_empty_hint = "native.editor.empty_hint"  // "Type '/' for commands"
    case native_editor_preserved_title = "native.editor.preserved_title"
    case native_editor_preserved_body = "native.editor.preserved_body"
    case native_editor_owned_unavailable_title = "native.editor.owned_unavailable_title"
    case native_editor_owned_unavailable_body = "native.editor.owned_unavailable_body"
    case native_editor_open_failed_title = "native.editor.open_failed_title"
    case native_editor_open_failed_body = "native.editor.open_failed_body"
    case native_editor_unreadable_title = "native.editor.unreadable_title"
    case native_editor_unreadable_body = "native.editor.unreadable_body"
    case native_editor_seed_failed_title = "native.editor.seed_failed_title"
    case native_editor_seed_failed_body = "native.editor.seed_failed_body"
    case native_editor_offline_never_opened_title = "native.editor.offline_never_opened_title"
    case native_editor_offline_never_opened_body = "native.editor.offline_never_opened_body"
    case native_editor_input_unavailable = "native.editor.input_unavailable"
    case native_editor_input_busy = "native.editor.input_busy"
    case native_editor_range_unavailable = "native.editor.range_unavailable"
    case native_editor_paste_too_large = "native.editor.paste_too_large"
    case native_editor_marked_unavailable = "native.editor.marked_unavailable"
    case native_editor_composition_orphaned = "native.editor.composition_orphaned"
    case native_editor_recovery_interrupted = "native.editor.recovery_interrupted"
    case native_editor_recovery_insert = "native.editor.recovery_insert"  // "Insert at cursor"
    case native_editor_recovery_copy = "native.editor.recovery_copy"  // "Copy"
    case native_editor_recovery_discard = "native.editor.recovery_discard"  // "Discard"
    case native_editor_storage_failed = "native.editor.storage_failed"
    case native_editor_format_underline = "native.editor.format_underline"
    case native_editor_format_strike = "native.editor.format_strike"
    case native_editor_format_code = "native.editor.format_code"
    case native_editor_format_text_color = "native.editor.format_text_color"
    case native_editor_format_background_color = "native.editor.format_background_color"
    case native_editor_color_default = "native.editor.color_default"
    case native_editor_color_gray = "native.editor.color_gray"
    case native_editor_color_brown = "native.editor.color_brown"
    case native_editor_color_red = "native.editor.color_red"
    case native_editor_color_orange = "native.editor.color_orange"
    case native_editor_color_yellow = "native.editor.color_yellow"
    case native_editor_color_green = "native.editor.color_green"
    case native_editor_color_blue = "native.editor.color_blue"
    case native_editor_color_purple = "native.editor.color_purple"
    case native_editor_color_pink = "native.editor.color_pink"
    case native_editor_page_break = "native.editor.page_break"  // "Page break"
    case native_editor_code_language = "native.editor.code_language"  // "Code language"
    case native_editor_toggle = "native.editor.toggle"  // "Expand or collapse"
    case native_editor_peer_cursor = "native.editor.peer_cursor"  // "%@, cursor"
    case native_editor_peer_selection = "native.editor.peer_selection"  // "%@, selection"
    case native_editor_peer_folded = "native.editor.peer_folded"  // "%@, collaborator in folded content"
    case native_editor_toggle_expanded = "native.editor.toggle_expanded"  // "Expanded"
    case native_editor_toggle_collapsed = "native.editor.toggle_collapsed"  // "Collapsed"
    case native_editor_block_actions = "native.editor.block_actions"  // "Block actions"
    case native_editor_attach_photos = "native.editor.attach_photos"  // "Photos & videos"
    case native_editor_block_move_up = "native.editor.block_move_up"  // "Move up"
    case native_editor_block_move_down = "native.editor.block_move_down"  // "Move down"
    case native_editor_block_duplicate = "native.editor.block_duplicate"  // "Duplicate"
    case native_editor_block_copy = "native.editor.block_copy"  // "Copy block"
    case native_editor_block_delete = "native.editor.block_delete"  // "Delete block"
    case native_editor_block_insert_above = "native.editor.block_insert_above"  // "Insert block above"
    case native_editor_block_insert_below = "native.editor.block_insert_below"  // "Insert block below"
    case native_editor_paste_unavailable = "native.editor.paste_unavailable"
    case native_editor_paste_and_match_style = "native.editor.paste_and_match_style"  // "Paste and match style"
    // Native media (PR13a)
    case editor_slash_image = "editor.slash.image"  // "Image"
    case editor_slash_video = "editor.slash.video"  // "Video"
    case editor_slash_audio = "editor.slash.audio"  // "Audio"
    case editor_slash_pdf = "editor.slash.pdf"  // "PDF"
    case native_editor_media_empty = "native.editor.media_empty"  // "Empty · tap to add"
    case native_editor_media_uploading = "native.editor.media_uploading"  // "Uploading…"
    case native_editor_upload_elsewhere = "native.editor.upload_elsewhere"  // "Upload in progress elsewhere"
    case native_editor_media_upload_offline = "native.editor.media_upload_offline"  // "Uploading needs a document saved to the server."
    case native_editor_media_upload_failed = "native.editor.media_upload_failed"  // "Couldn't upload the file. Please try again."
    // "That file is too large to upload. The limit on this server is %@."
    case native_editor_media_upload_too_large = "native.editor.media_upload_too_large"
    case native_editor_media_upload_dropped = "native.editor.media_upload_dropped"  // "The block changed while the file uploaded, so the file wasn't added."
    case native_editor_media_upload_stopped = "native.editor.media_upload_stopped"  // "Upload failed · tap to retry"
    case native_editor_media_upload_waiting = "native.editor.media_upload_waiting"  // "Uploads when you're back online."
    case native_editor_media_upload_queued = "native.editor.media_upload_queued"  // "Waiting to upload"
    case native_editor_media_drop_limit = "native.editor.media_drop_limit"  // "Drop up to 10 items at once"
    case native_media_retry_upload = "native.media.retry_upload"  // "Retry upload"
    case native_media_discard_upload = "native.media.discard_upload"  // "Discard upload"
    case native_media_name = "native.media.name"  // "Name"
    case native_media_caption = "native.media.caption"  // "Caption"
    case native_media_width = "native.media.width"  // "Width"
    case native_media_width_auto = "native.media.width_auto"  // "Original"
    case native_media_alignment = "native.media.alignment"  // "Alignment"
    case native_media_align_left = "native.media.align_left"  // "Left"
    case native_media_align_center = "native.media.align_center"  // "Center"
    case native_media_align_right = "native.media.align_right"  // "Right"
    case native_media_show_preview = "native.media.show_preview"  // "Show preview"
    case native_media_upload_photo = "native.media.upload_photo"  // "Upload photo"
    case native_media_upload_video = "native.media.upload_video"  // "Upload video"
    case native_media_upload_file = "native.media.upload_file"  // "Upload file"
    case native_media_link = "native.media.link"  // "Link"
    case native_media_link_apply = "native.media.link_apply"  // "Use a link"
    case native_media_details = "native.media.details"  // "Details"
    case native_media_link_error = "native.media.link_error"  // "Use an address that starts with https:// or http://."
    case native_media_open = "native.media.open"  // "Open"
    case native_media_gone = "native.media.gone"  // "This block is no longer in the document."
    case native_media_empty = "native.media.empty"  // "Nothing added yet"
    case profile_server = "profile.server"  // "Server"
    case profile_server_footer = "profile.server_footer"
    // "The app connects to any Docs server using your existing web session."
    case profile_connected = "profile.connected"  // "Connected"
    case profile_offline = "profile.offline"  // "Offline"
    case profile_server_version = "profile.server_version"  // "Server version"
    case profile_about = "profile.about"  // "About"
    case profile_files = "profile.files"  // "Files"
    case profile_attachments = "profile.attachments"  // "Attachments"
    case profile_recover_drafts = "profile.recover_drafts"
    case profile_recover_drafts_footer = "profile.recover_drafts_footer"
    case profile_recover_drafts_title = "profile.recover_drafts_title"
    case profile_recover_drafts_success = "profile.recover_drafts_success"
    case profile_recover_drafts_failure = "profile.recover_drafts_failure"
    case profile_recover_drafts_set_aside = "profile.recover_drafts_set_aside"
    case profile_recover_drafts_set_aside_message = "profile.recover_drafts_set_aside_message"
    case profile_recover_drafts_set_aside_success = "profile.recover_drafts_set_aside_success"
    // Recently deleted, the row under Attachments and the list it opens.
    case profile_recently_deleted = "profile.recently_deleted"  // "Recently deleted"
    case recently_deleted_offline_explanation = "recently_deleted.offline.explanation"
    // "Recently deleted is available when online."
    case recently_deleted_intro_one = "recently_deleted.intro.one"
    // "Deleted pages stay on the server for %d day. Restoring one brings its subpages back too."
    case recently_deleted_intro_other = "recently_deleted.intro.other"
    // "Deleted pages stay on the server for %d days. Restoring one brings its subpages back too."
    case recently_deleted_deleted_today = "recently_deleted.deleted_today"  // "Deleted today"
    case recently_deleted_deleted_days_one = "recently_deleted.deleted_days.one"  // "Deleted %d day ago"
    case recently_deleted_deleted_days_other = "recently_deleted.deleted_days.other"  // "Deleted %d days ago"
    case recently_deleted_days_left_one = "recently_deleted.days_left.one"  // "%d day left"
    case recently_deleted_days_left_other = "recently_deleted.days_left.other"  // "%d days left"
    case recently_deleted_restore = "recently_deleted.restore"  // "Restore"
    case recently_deleted_restore_a11y = "recently_deleted.restore_a11y"  // "Restore %@"
    case recently_deleted_restored = "recently_deleted.restored"  // "%@ was restored"
    case recently_deleted_open = "recently_deleted.open"  // "Open"
    case recently_deleted_parent_deleted_title = "recently_deleted.parent_deleted.title"
    // "Restore the page above it first"
    case recently_deleted_parent_deleted_message = "recently_deleted.parent_deleted.message"
    // "This page is back, but a page above it is still deleted, so it can't be opened yet."
    case recently_deleted_empty_title = "recently_deleted.empty.title"  // "No deleted pages"
    case recently_deleted_empty_body = "recently_deleted.empty.body"
    // "Pages you delete appear here for as long as the server keeps them."
    case recently_deleted_error = "recently_deleted.error"  // "Couldn't load deleted pages. Please try again."
    case recently_deleted_error_restore = "recently_deleted.error.restore"
    // "Couldn't restore this page. Please try again."
    case attachments_empty_title = "attachments.empty_title"  // "No attachments"
    case attachments_error_open_page = "attachments.error_open_page"  // "Couldn't open that page…"
    case attachments_empty_body = "attachments.empty_body"  // "Files attached to documents you've opened…"
    case profile_version = "profile.version"  // "Version"
    case profile_sign_out = "profile.sign_out"  // "Sign out"
    case profile_disconnect_title = "profile.disconnect_title"  // "Sign out of Schrift and %@?"
    case profile_disconnect = "profile.disconnect"  // "Sign out in both places"
    case profile_disconnect_body = "profile.disconnect_body"  // "You'll need to sign in again to reconnect."

    // Appearance picker (values shared by the Profile row and the sheet)
    case appearance_system = "appearance.system"  // "System"
    case appearance_light = "appearance.light"  // "Light"
    case appearance_dark = "appearance.dark"  // "Dark"
    // Account screen (pushed from Profile's user row)
    case account_title = "account.title"  // "Account"
    case account_section_profile = "account.section_profile"  // "Profile"
    case account_section_signin = "account.section_signin"  // "Sign-in"
    case account_signin_footer = "account.signin_footer"
    case account_manage_on_web = "account.manage_on_web"  // "Manage account on the web"
    case account_unavailable_title = "account.unavailable_title"  // "Account unavailable"
    case account_unavailable_body = "account.unavailable_body"
    // Pages tree drawer (the editor's document tree)
    case pages_title = "pages.title"  // "Pages"
    case pages_open = "pages.open"  // "Show pages" — toolbar button
    case pages_close = "pages.close"  // "Close pages"
    case pages_expand = "pages.expand"  // "Expand"
    case pages_collapse = "pages.collapse"  // "Collapse"
    case pages_empty = "pages.empty"
    case pages_error_load = "pages.error_load"
    case pages_error_create = "pages.error_create"
    case account_language_footer = "account.language_footer"
    // Transient confirmation toast
    case toast_link_copied = "toast.link_copied"  // "Link copied"
    case profile_native_editor_diagnostics = "profile.native_editor_diagnostics"  // "Copy editor diagnostics"
    case toast_diagnostics_copied = "toast.diagnostics_copied"  // "Diagnostics copied"
    case toast_text_copied = "toast.text_copied"  // "Text copied"
    // Native read-only unavailability reasons
    case native_editor_read_only_unfamiliar_block = "native.editor.read_only_unfamiliar_block"
    // "Read-only: this document has a block that can't be edited here yet (%@)"
    case native_editor_unfamiliar_detail_format = "native.editor.unfamiliar_detail_format"
    // "%@: %@"
    case native_editor_unfamiliar_unknown_block_type = "native.editor.unfamiliar_unknown_block_type"
    // "a block type Schrift doesn't know"
    case native_editor_unfamiliar_category_block_type = "native.editor.unfamiliar_category_block_type"
    // "unsupported block type"
    case native_editor_unfamiliar_category_block_setting = "native.editor.unfamiliar_category_block_setting"
    // "unsupported block setting"
    case native_editor_unfamiliar_category_nested_content = "native.editor.unfamiliar_category_nested_content"
    // "nested content"
    case native_editor_unfamiliar_category_link = "native.editor.unfamiliar_category_link"
    // "unsupported link"
    case native_editor_unfamiliar_category_oversized = "native.editor.unfamiliar_category_oversized"
    // "oversized content"
    case native_editor_unfamiliar_category_other = "native.editor.unfamiliar_category_other"
    // "other"
    case native_editor_read_only_details = "native.editor.read_only_details"
    // "Details: %@"
    case native_editor_read_only_no_access = "native.editor.read_only_no_access"
    // "Read-only: you don't have edit access"
    case native_editor_read_only_pending_sync = "native.editor.read_only_pending_sync"
    // "Waiting for this document to finish syncing — reopen it to edit"
    case native_editor_read_only_classic_draft = "native.editor.read_only_classic_draft"
    // "Read-only: waiting for an offline draft to finish syncing — reopen it to edit"
    case editor_read_only_account_unconfirmed = "editor.read_only_account_unconfirmed"
    // "Checking your account…"
    case editor_read_only_another_account = "editor.read_only_another_account"
    // "This page has unsent changes from another account on this device. You can edit it after they sync."
    case native_editor_block_callout = "native.editor.block_callout"  // "Callout"
    case native_editor_block_table = "native.editor.block_table"  // "Table"
    case native_editor_block_columns = "native.editor.block_columns"  // "Columns"
    case native_editor_block_heading = "native.editor.block_heading"  // "Heading"
    case native_editor_block_paragraph = "native.editor.block_paragraph"  // "Paragraph"
    // Waiting classic edits route in the native shell
    case native_editor_waiting_classic_offline = "native.editor.waiting_classic_offline"
    // "Waiting to sync your offline edits"
    case native_editor_waiting_classic_syncing = "native.editor.waiting_classic_syncing"
    // "Syncing…"
    case native_editor_waiting_classic_failed = "native.editor.waiting_classic_failed"
    // "Couldn't sync"
    case native_editor_waiting_classic_copy_text = "native.editor.waiting_classic_copy_text"
    // "Copy text"
    case native_editor_waiting_classic_discard_title = "native.editor.waiting_classic_discard_title"
    // "Discard offline edits?"
    case native_editor_waiting_classic_discard_message = "native.editor.waiting_classic_discard_message"
    // "Your unsynced changes on this device will be permanently deleted."
    // Native drag-to-reorder
    case native_editor_drag_handle = "native.editor.drag_handle"  // "Drag to reorder"
    case native_editor_drag_moved_to_top = "native.editor.drag_moved_to_top"  // "Moved to top"
    case native_editor_drag_moved_before = "native.editor.drag_moved_before"  // "Moved before %@"
    case native_editor_drag_moved_after = "native.editor.drag_moved_after"  // "Moved after %@"
    case native_editor_drag_moved_inside = "native.editor.drag_moved_inside"  // "Moved inside %@"
    case native_editor_drag_nested_count = "native.editor.drag_nested_count"  // "+%d nested"
    // (screen-specific keys are added by B9, B11, Phase C, Phase F)
}
