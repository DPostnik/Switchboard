import Foundation
import SwitchboardShared

/// The version the bridge shows and compares with the server's.
public struct BridgeVersionInfo: Equatable, Sendable {
    public let version: String
    public let build: String
    public let protocolVersion: Int

    public init(version: String, build: String, protocolVersion: Int = DirectRemoteProtocol.protocolVersion) {
        self.version = version
        self.build = build
        self.protocolVersion = protocolVersion
    }

    /// The running bundle's version; a bare executable without an Info.plist reports "dev".
    public static func current(bundle: Bundle = .main) -> Self {
        func value(_ key: String) -> String? { bundle.object(forInfoDictionaryKey: key) as? String }
        return Self(version: value("CFBundleShortVersionString") ?? "dev", build: value("CFBundleVersion") ?? "0")
    }
}
