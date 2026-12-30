import Foundation
import XCTest

@testable import SchriftCore

final class StringsCompletenessTests: XCTestCase {
    /// New UI copy lands in reviewed English first, per the localization convention: its key is
    /// listed here until a translation pass fills the other ten tables.
    private static let englishOnlyKeys: Set<L10nKey> = [
        .move_search, .options_share_link,
        .versions_restore_confirm_title,
        .versions_restore_confirm_message,
        .versions_restored,
        .versions_restore_undone,
        .versions_error_undo_restore,
        .versions_error_open,
        .versions_error_restore,
        .versions_error_restore_unsaved,
        .versions_author_you,
        .versions_author_other,
        .editor_conflict_keep_mine_merged_detail,
        .editor_merged_notice,
        .watch_reader_read_only,
        .native_media_details,
        .options_duplicate,
        .options_duplicate_offline_explanation,
        .options_duplicate_confirm_title,
        .options_duplicate_confirm_message,
        .options_duplicate_with_subpages,
        .options_duplicate_this_page,
        .options_duplicate_in_progress,
        .options_error_duplicate,
        .options_error_duplicate_unsaved,
        .profile_recently_deleted,
        .recently_deleted_offline_explanation,
        .recently_deleted_intro_one,
        .recently_deleted_intro_other,
        .recently_deleted_deleted_today,
        .recently_deleted_deleted_days_one,
        .recently_deleted_deleted_days_other,
        .recently_deleted_days_left_one,
        .recently_deleted_days_left_other,
        .recently_deleted_restore,
        .recently_deleted_restore_a11y,
        .recently_deleted_restored,
        .recently_deleted_open,
        .recently_deleted_parent_deleted_title,
        .recently_deleted_parent_deleted_message,
        .recently_deleted_empty_title,
        .recently_deleted_empty_body,
        .recently_deleted_error,
        .recently_deleted_error_restore,
        .native_media_empty,
        .attachments_error_open_page,
    ]

    /// Dual/few plural forms that only Slovene resolves (see PluralRule). Every
    /// other language never reaches these keys, so its table legitimately omits
    /// them; `plural(_:one:other:two:few:)` falls back to `other`.
    private static let extendedPluralKeys: Set<L10nKey> = [
        .search_results_two, .search_results_few,
        .shared_count_two, .shared_count_few,
        .share_members_two, .share_members_few,
        .editor_presence_count_two, .editor_presence_count_few,
        .docrow_pages_two, .docrow_pages_few,
    ]

    /// The English `other` form each extended key is a plural sibling of — used
    /// to check placeholder parity, since English has no dual/few counterpart.
    private static let extendedPluralOtherSibling: [L10nKey: L10nKey] = [
        .search_results_two: .search_results_other, .search_results_few: .search_results_other,
        .shared_count_two: .shared_count_other, .shared_count_few: .shared_count_other,
        .share_members_two: .share_members_other, .share_members_few: .share_members_other,
        .editor_presence_count_two: .editor_presence_count_other,
        .editor_presence_count_few: .editor_presence_count_other,
        .docrow_pages_two: .docrow_pages_other, .docrow_pages_few: .docrow_pages_other,
    ]

    /// The argument list a string implies — which position takes an object, an
    /// integer, a double. See `formatSpecifiers(in:)`.
    ///
    /// This used to be a *count* of `%` occurrences with the conversion
    /// character thrown away, which made the gate blind to the one mismatch that
    /// actually crashes: a table writing `%d` where English has `%@` passed,
    /// and `String(format:)` then dereferenced an integer as an object pointer.
    /// Counting also cannot tell a reordered positional translation (correct)
    /// from a reordered plain one (not).
    private func argumentList(_ s: String) -> [Int: FormatArgumentKind] {
        formatArgumentList(of: s)
    }

    func testEveryLanguageHasEveryBaseKey() {
        // Every language defines every non-extended key (extended dual/few forms
        // are Slovene-only; see `testSloveneDefinesExtendedPluralForms`).
        for language in AppLanguage.allCases {
            let table = Strings.table(for: language)
            for key in L10nKey.allCases where !Self.extendedPluralKeys.contains(key) {
                if language != .english, Self.englishOnlyKeys.contains(key) { continue }
                XCTAssertNotNil(table[key], "\(language.code) missing \(key.rawValue)")
                XCTAssertFalse((table[key] ?? "").isEmpty, "\(language.code) empty \(key.rawValue)")
            }
        }
    }

    func testTheServerNoteNamesDocsInEveryLanguage() {
        // The servers this app signs in to run Docs; Schrift is only the app.
        for language in AppLanguage.allCases {
            let note = LocalizationStore.resolve(.profile_server_footer, language: language, clickWording: false)
            XCTAssertTrue(note.contains("Docs"), "\(language.code) \(note)")
            XCTAssertFalse(note.contains("Schrift"), "\(language.code) \(note)")
        }
    }

    func testEveryLanguageSaysClickOnTheSameKeys() {
        // Each Mac "click" string replaces a base string: same keys in every language and the
        // same format arguments as the base. Only English must differ: Simplified Chinese's
        // base already uses the Mac word 点按 for some keys.
        let englishKeys = Set(ClickStrings.table(for: .english).keys)
        XCTAssertFalse(englishKeys.isEmpty)
        for language in AppLanguage.allCases {
            let click = ClickStrings.table(for: language)
            XCTAssertEqual(Set(click.keys), englishKeys, "\(language.code) click keys differ from English")
            for (key, text) in click {
                let base = LocalizationStore.resolve(key, language: language, clickWording: false)
                if language == .english {
                    XCTAssertNotEqual(text, base, "click wording unchanged for \(key.rawValue)")
                }
                XCTAssertEqual(
                    argumentList(text), argumentList(base),
                    "\(language.code) click format-argument mismatch on \(key.rawValue)")
            }
        }
        XCTAssertEqual(
            LocalizationStore.resolve(.editor_image_external, language: .english, clickWording: true),
            "External image · click to load")
        XCTAssertEqual(
            LocalizationStore.resolve(.editor_image_external, language: .english, clickWording: false),
            "External image · tap to load")
    }

    @MainActor
    func testTheStoreServesTheWordingForThisPlatform() {
        let defaults = UserDefaults(suiteName: #function)!
        defaults.removePersistentDomain(forName: #function)
        let store = LocalizationStore(userDefaults: defaults)
        store.language = .english
        #if targetEnvironment(macCatalyst)
            XCTAssertEqual(store[.editor_image_external], "External image · click to load")
        #else
            XCTAssertEqual(store[.editor_image_external], "External image · tap to load")
        #endif
    }

    func testNoEnglishStringSaysTapOutsideTheClickTable() {
        // A new "tap" string would still say "tap" on Mac unless ClickStrings overrides it.
        let click = ClickStrings.table(for: .english)
        // VoiceOver's own gesture name, not an instruction to tap.
        let allowed: Set<L10nKey> = [.sharemember_role_hint]
        for (key, text) in Strings_en.table where click[key] == nil && !allowed.contains(key) {
            XCTAssertNil(
                text.range(of: #"\btap"#, options: [.regularExpression, .caseInsensitive]),
                "\(key.rawValue) says tap but has no Mac click wording")
        }
    }

    func testSloveneDefinesExtendedPluralForms() {
        // Slovene is the one language whose plural rules produce two/few, so it
        // must define those forms; ship them or dual/few silently fall back to other.
        let table = Strings.table(for: .slovene)
        for key in Self.extendedPluralKeys {
            XCTAssertNotNil(table[key], "sl missing \(key.rawValue)")
            XCTAssertFalse((table[key] ?? "").isEmpty, "sl empty \(key.rawValue)")
        }
    }

    func testNonSloveneTablesOmitExtendedPluralForms() {
        // Guards the invariant the completeness split relies on: only Slovene
        // carries dual/few forms, so no other language can resolve one.
        for language in AppLanguage.allCases where language != .slovene {
            let table = Strings.table(for: language)
            for key in Self.extendedPluralKeys {
                XCTAssertNil(table[key], "\(language.code) unexpectedly defines \(key.rawValue)")
            }
        }
    }

    func testFormatSpecifierParityWithEnglish() {
        // Same arguments per key across languages — same positions, same kinds —
        // so String(format:) can't be handed an arg list the string won't take.
        let en = Strings_en.table
        for language in AppLanguage.allCases where language != .english {
            let table = Strings.table(for: language)
            // A missing key renders the English string (LocalizationStore's fallback), so only present
            // translations can disagree; which keys may be missing is testEveryLanguageHasEveryBaseKey's job.
            for key in L10nKey.allCases where !Self.extendedPluralKeys.contains(key) {
                guard let translated = table[key] else { continue }
                XCTAssertEqual(
                    argumentList(translated), argumentList(en[key] ?? ""),
                    "\(language.code) format-argument mismatch on \(key.rawValue)")
            }
        }
    }

    func testNoStringUsesOnePositionWithTwoArgumentKinds() {
        // Independent of the English comparison, and that is the point: a
        // self-contradictory string (`"%1$d … %1$@"`) renders garbage whatever
        // it is compared against, and if the contradiction were in *English*
        // every parity test would happily agree with it.
        for language in AppLanguage.allCases {
            let table = Strings.table(for: language)
            for key in L10nKey.allCases {
                guard let string = table[key] else { continue }
                for (position, kind) in argumentList(string) {
                    XCTAssertNotEqual(
                        kind, .conflicted,
                        "\(language.code) uses argument \(position) with two kinds in \(key.rawValue): \(string)")
                }
            }
        }
    }

    func testSloveneExtendedPluralPlaceholderParity() {
        // Extended forms take the same arguments as their English `other`
        // sibling (English has no dual/few form of its own to compare against).
        let en = Strings_en.table
        let sl = Strings.table(for: .slovene)
        for (key, sibling) in Self.extendedPluralOtherSibling {
            XCTAssertEqual(
                argumentList(sl[key] ?? ""), argumentList(en[sibling] ?? ""),
                "sl format-argument mismatch on \(key.rawValue)")
        }
    }

    /// There is one editor: a string naming "the native editor", "the native reader" or "the classic editor" names a
    /// split the person using the app never sees.
    func testNoEnglishStringNamesTheNativeOrClassicEditor() {
        for (key, value) in Strings_en.table {
            for phrase in ["native editor", "native reader", "classic editor", "native document"] {
                XCTAssertFalse(value.lowercased().contains(phrase), "\(key) says \"\(phrase)\": \(value)")
            }
        }
    }
}
