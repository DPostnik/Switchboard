import Foundation
import AgentContract

/// Native control uses a captured lease, checked under the runtime operation lock.
public enum BrowserProfileControl {
    public struct Result: Decodable, Sendable {
        public let running: Bool?
        public let pid: Int32?
        /// Set by `--close-if-idle` when a tab with an address kept Chrome running.
        public let kept: Bool?
        /// `ParkedTab` state after `--assist-check` or `--assist-close`.
        public let state: String?
        /// `busy`: a tool call holds the browser and nothing was sent.
        public let code: String?
        public let error: String?
    }
    public enum ParkedTabRequest: String, Sendable { case show = "--assist-show", check = "--assist-check", close = "--assist-close" }
    public static func status(environment: URL, runtime: URL, grant: BrowserProfileGrant?, close: Bool = false) throws -> Result {
        try run(environment: environment, runtime: runtime,
                arguments: (close ? ["--close"] : []) + lease(grant))
    }
    /// A profile the user controls is only shown, never closed. `code == "busy"` means that nothing was sent.
    public static func parkedTab(_ request: ParkedTabRequest, session: String, environment: UUID, profiles: BrowserProfileStore, runtime: URL) throws -> Result {
        try requireSent(environment: profiles.environment(environment), runtime: runtime, arguments: [request.rawValue, session],
                        grant: profiles.grant(environment: environment, allowHuman: request == .show))
    }
    /// Closes the task tabs an idle chat left open, then Chrome; tabs of the user and parked tabs stay.
    /// With `blankOnly` no tab is closed: Chrome quits only when nothing but blank tabs is left.
    public static func closeIdle(owner key: String, blankOnly: Bool, profiles: BrowserProfileStore, runtime: URL) throws -> Result {
        let grant = try profiles.ownedGrant(key: key)
        return try requireSent(environment: profiles.environment(grant.environment), runtime: runtime, arguments: [blankOnly ? "--close-if-idle" : "--close-task-tabs"], grant: grant)
    }
    private static func requireSent(environment: URL, runtime: URL, arguments: [String], grant: BrowserProfileGrant?) throws -> Result {
        let result = try launch(environment: environment, runtime: runtime, arguments: arguments + lease(grant))
        if let error = result.error, result.code != "busy" { throw ClientFailure(error) }
        return result
    }
    private static func lease(_ grant: BrowserProfileGrant?) -> [String] {
        grant.map { ["--profile-lease", $0.generation.uuidString.lowercased()] } ?? []
    }
    /// Caller holds the catalog and operation locks. This performs no mutation.
    public static func verifyClosed(environment: URL, runtime: URL) throws {
        let result = try run(environment: environment, runtime: runtime, arguments: ["--profile-idle"])
        guard result.running == false, result.error == nil else { throw BrowserProfileError.closeFirst }
    }
    private static func run(environment: URL, runtime: URL, arguments: [String]) throws -> Result {
        let result = try launch(environment: environment, runtime: runtime, arguments: arguments)
        if let error = result.error { throw ClientFailure(error) }
        return result
    }
    private static func launch(environment: URL, runtime: URL, arguments: [String]) throws -> Result {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-B", runtime.appendingPathComponent("chrome_host.py").path, "--root", environment.path,
                             "--language", L10n.language.rawValue] + arguments
        process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
        try process.run()
        let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard bytes.count <= 32_768, let result = try? JSONDecoder().decode(Result.self, from: bytes) else { throw BrowserProfileError.storage }
        guard process.terminationStatus == 0 || result.error != nil else { throw BrowserProfileError.storage }
        return result
    }
}
