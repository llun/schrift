import Foundation

public enum DocumentRole: String, Codable, Sendable {
    case reader
    case commenter
    case editor
    case administrator
    case owner
}

public enum LinkRole: String, Codable, Sendable {
    case reader
    case commenter
    case editor
}
