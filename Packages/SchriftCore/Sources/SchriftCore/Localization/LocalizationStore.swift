import Foundation

/// Dispatches to the string table for a given language.
enum Strings {
    static func table(for language: AppLanguage) -> [L10nKey: String] {
        switch language {
        case .english: Strings_en.table
        case .french: Strings_fr.table
        case .spanish: Strings_es.table
        case .german: Strings_de.table
        case .italian: Strings_it.table
        case .dutch: Strings_nl.table
        case .portuguese: Strings_pt.table
        case .slovene: Strings_sl.table
        case .thai: Strings_th.table
        case .chineseSimplified: Strings_zhHans.table
        case .chineseTraditional: Strings_zhHant.table
        }
    }
}

/// Owns the app's current language, persists it, and resolves `L10nKey`s
/// against the current language's table (falling back to English for any
/// key a language's table doesn't cover).
@MainActor
@Observable
public final class LocalizationStore {
    public var language: AppLanguage { didSet { userDefaults.set(language.code, forKey: Self.key) } }
    private let userDefaults: UserDefaults
    private static let key = "schrift.language"

    public init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        if let code = userDefaults.string(forKey: Self.key),
            let saved = AppLanguage.allCases.first(where: { $0.code == code })
        {
            language = saved
        } else {
            language = AppLanguage.bestMatch(preferred: Locale.preferredLanguages)
        }
    }

    public subscript(_ key: L10nKey) -> String {
        Self.resolve(key, language: language, clickWording: Self.usesClickWording)
    }

    /// Mac says "click" where iOS says "tap" (`ClickStrings`).
    #if targetEnvironment(macCatalyst)
        static let usesClickWording = true
    #else
        static let usesClickWording = false
    #endif

    nonisolated static func resolve(_ key: L10nKey, language: AppLanguage, clickWording: Bool) -> String {
        if clickWording, let click = ClickStrings.table(for: language)[key] { return click }
        return resolve(key, in: Strings.table(for: language))
    }

    /// A key `table` omits reads in English, and one English lacks too reads as its raw key, so a
    /// missing translation never shows as an empty string.
    public nonisolated static func resolve(_ key: L10nKey, in table: [L10nKey: String]) -> String {
        table[key] ?? Strings_en.table[key] ?? key.rawValue
    }

    public func format(_ key: L10nKey, _ args: CVarArg...) -> String {
        String(format: self[key], locale: locale, arguments: args)
    }

    /// A document's title as a list row, a sheet or a window title shows it.
    ///
    /// A new document is created with **no** title (`createDocument(title: "")`), so an empty
    /// — or whitespace-only, which reads as empty — title is the localized "Untitled document"
    /// rather than a blank line. Rows that split a leading emoji off the title
    /// (`docTitleParts`) apply the same rule to what is left.
    public func documentTitle(_ title: String?) -> String {
        let trimmed = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? self[.common_untitled] : trimmed
    }

    /// Resolves the correct plural form for `count` in the current language
    /// (see `pluralCategory(_:language:)`) and substitutes it into the
    /// matching key's format string.
    ///
    /// `two` and `few` are the dual/few forms that only Slovene resolves; they
    /// are optional and fall back to `other`, so callers whose phrase has no
    /// distinct dual/few form — and every non-Slovene language — need only
    /// pass `one`/`other`.
    public func plural(_ count: Int, one: L10nKey, other: L10nKey, two: L10nKey? = nil, few: L10nKey? = nil)
        -> String
    {
        let key: L10nKey
        switch pluralCategory(count, language: language) {
        case .one: key = one
        case .two: key = two ?? other
        case .few: key = few ?? other
        case .other: key = other
        }
        return String(format: self[key], locale: locale, arguments: [count])
    }

    public var locale: Locale { language.locale }
}
