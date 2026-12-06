import Foundation

public struct PaginatedResponse<T: Decodable & Sendable>: Decodable, Sendable {
    public let count: Int
    public let next: String?
    let previous: String?
    public let results: [T]
}
