import Foundation

/// Persisted request route. Optimizer plugins were removed; any legacy persisted optimizer or
/// external-configuration value decodes to `.direct` so historical chats and jobs remain readable.
public struct RequestRoute: RawRepresentable, Codable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let direct = Self(rawValue: "direct")
    public init(from decoder: Decoder) throws {
        _ = try decoder.singleValueContainer().decode(String.self)
        self = .direct
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}
