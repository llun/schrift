import Foundation

/// BlockNote 0.56's inline styles as the native editor writes them: Yjs
/// format attributes beside the text, never characters in it. A boolean style
/// is `{}`, a colour `{"stringValue":"red"}` and a link `{"href":"…"}`.
public enum NativeMark {
    /// The boolean styles the formatting bar toggles.
    static let toggles = ["bold", "italic", "underline", "strike", "code"]
    /// BlockNote's colour names, in its palette order.
    public static let colors = ["gray", "brown", "red", "orange", "yellow", "green", "blue", "purple", "pink"]
    public static let textColor = "textColor"
    public static let backgroundColor = "backgroundColor"
    public static let link = "link"
    private static let known: Set<String> = Set(toggles + [textColor, backgroundColor, link])

    public static func colorValue(_ name: String) -> String { json(["stringValue": name]) }

    /// Built like the Markdown writer's link value (`JSONSerialization`, no
    /// escaped slashes), so the stored bytes match it.
    public static func linkValue(_ href: String) -> String { json(["href": href]) }

    public static func colorName(from valueJSON: String) -> String? {
        guard let data = valueJSON.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return object["stringValue"] as? String
    }

    /// BlockNote's link does not grow from its edges (`inclusive: false`).
    /// Marks this build does not know are treated the same way, so typing
    /// never spreads a mark whose behaviour is unknown.
    public static func isInclusive(_ key: String) -> Bool { key != link && known.contains(key) }

    private static func json(_ object: [String: String]) -> String {
        let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }
}
