import Foundation
import os

/// A failure the app noticed in its own work, as typed metadata plus an already redacted detail.
public struct AutonomyDiagnostic: Sendable, Equatable {
    public enum Severity: String, Sendable { case warning, error, fault }
    public let category: String
    public let severity: Severity
    public let code: String
    public let projectID: UUID?
    public let chatID: String?
    public let redactedDetail: String?
    public let metadataOnly: Bool
}

/// Typed channel beside `AppLog`: call sites keep their own `OSLogMessage` with its privacy marks and emit here as well.
/// The code is a `StaticString`, so no runtime text can enter as an identifier.
public final class AutonomyDiagnostics: Sendable {
    public typealias Handler = @Sendable (AutonomyDiagnostic) -> Void
    /// The log category of the autonomy code itself; its failures never become incidents, or they would feed themselves.
    public static let category = "autonomy"
    public static let log = Logger(subsystem: AppIdentity.logSubsystem, category: category)
    public static let shared = AutonomyDiagnostics()
    private let handler = OSAllocatedUnfairLock<Handler?>(initialState: nil)
    public init() {}

    public func setHandler(_ handler: Handler?) { self.handler.withLock { $0 = handler } }

    public func emit(category: StaticString, severity: AutonomyDiagnostic.Severity, code: StaticString, projectID: UUID? = nil,
                     chatID: String? = nil, redactedDetail: String? = nil) {
        guard "\(category)" != Self.category, let handler = handler.withLock({ $0 }) else { return }
        // Redacted here again: a caller's word is not a proof.
        handler(AutonomyDiagnostic(category: "\(category)", severity: severity, code: "\(code)", projectID: projectID, chatID: chatID,
                                   redactedDetail: projectID == nil ? nil : AutonomySignal.sanitized(redactedDetail), metadataOnly: projectID == nil))
    }
}
