import CryptoKit
import Foundation

/// Files that the app must not change on its own. For Switchboard the list ships in the app bundle, and the commit that a change
/// starts from must hold the same list; anything unreadable or different stops the check. Other projects use `universal`.
public struct AutonomyProtectedPaths: Sendable {
    public static let resourceName = "protected-paths.json"
    public static let repositoryPath = "guides/permissions/protected-paths.json"

    public enum Failure: Error, Equatable, Sendable { case listMissing, listInvalid, listDiffersFromCommit, invalidRevision, git, unreadableDiff }
    public enum Reason: Equatable, Sendable { case protected(pattern: String), symlink, submodule, modeChange, unreadableName }
    public struct Violation: Equatable, Sendable {
        public let path: String
        public let reason: Reason
        /// Everything but a file on the yellow list is red.
        public let zone: AutonomyPathZone
        public init(path: String, reason: Reason, zone: AutonomyPathZone = .red) { self.path = path; self.reason = reason; self.zone = zone }
        /// The list covers the path; every other reason is about the kind of the file.
        public var isListed: Bool { if case .protected = reason { true } else { false } }
    }

    private struct List: Decodable {
        let schemaVersion: Int
        /// Version 1: one zone.
        let patterns: [String]?
        /// Version 2.
        let red: [String]?, yellow: [String]?
    }
    /// Red ones first, so the first match also has the zone that counts.
    public let patterns: [String]
    private let redCount: Int
    /// The list tells red files from yellow ones; else every pattern is red and the rules of version 1 apply.
    public let isThreeZone: Bool
    public var redPatterns: [String] { Array(patterns.prefix(redCount)) }
    public var yellowPatterns: [String] { Array(patterns.dropFirst(redCount)) }
    private let compiled: [[Segment]]
    /// Nil for a list that no commit holds (`universal`).
    private let sha256: SHA256.Digest?

    public init(url: URL? = Bundle.main.resourceURL?.appendingPathComponent(resourceName)) throws(Failure) {
        guard let url, let data = try? Data(contentsOf: url) else { throw .listMissing }
        guard let list = try? JSONDecoder().decode(List.self, from: data) else { throw .listInvalid }
        let red: [String], yellow: [String]
        switch (list.schemaVersion, list.patterns, list.red, list.yellow) {
        case (1, let all?, _, _): (red, yellow) = (all, [])
        case (2, _, let first?, let second?): (red, yellow) = (first, second)
        default: throw .listInvalid
        }
        guard !red.isEmpty, (red + yellow).allSatisfy({ !$0.isEmpty }) else { throw .listInvalid }
        patterns = red + yellow; redCount = red.count; isThreeZone = list.schemaVersion == 2
        compiled = patterns.map(Self.compile)
        sha256 = SHA256.hash(data: data)
    }

    /// Files of any repository that decide what runs on its machines or what agents may do there, and its backlog.
    public static let universalPatterns = [
        ".github/workflows/**", ".gitlab-ci.yml", ".circleci/**", "Jenkinsfile", ".buildkite/**", ".gitattributes", ".gitmodules", ".husky/**", ".githooks/**",
        "AGENTS.md", "CLAUDE.md", ".claude/**", ".codex/**", ".agents/**", ".mcp.json", "**/*.entitlements", "**/Info.plist",
    ] + BacklogHub.localCandidates

    /// The list for a project other than Switchboard: `universalPatterns` and the ones the user added (`Project.autonomyProtectedPaths`).
    public static func universal(extraPatterns: [String] = []) throws(Failure) -> Self { try Self(patterns: universalPatterns, extraPatterns: extraPatterns) }

    /// `extraPatterns` come from the user: each also covers everything below it, and one that could never match stops the check.
    init(patterns: [String], extraPatterns: [String]) throws(Failure) {
        let extra = extraPatterns.map { Self.compile($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        guard !patterns.isEmpty, extra.allSatisfy({ !$0.isEmpty }),
              !extraPatterns.contains(where: { $0.split(separator: "/").contains("..") }) else { throw .listInvalid }
        self.patterns = patterns + extraPatterns; redCount = self.patterns.count; isThreeZone = false
        compiled = patterns.map(Self.compile) + extra.map { $0 + [.any] }
        sha256 = nil
    }

    // MARK: Matching

    private enum Segment { case any, name([Unicode.Scalar]) }

    /// The pattern that covers `path`, or nil. `*` and `?` stay inside a folder name; `**` covers any number of folders.
    public func pattern(covering path: String) -> String? { redPattern(covering: path) ?? yellowPattern(covering: path) }
    public func redPattern(covering path: String) -> String? { patterns(covering: path, in: 0..<redCount).first }
    public func yellowPattern(covering path: String) -> String? { patterns(covering: path, in: redCount..<patterns.count).first }
    /// Red wins over yellow, whatever the order in the file.
    public func zone(for path: String) -> AutonomyPathZone {
        redPattern(covering: path) != nil ? .red : yellowPattern(covering: path) != nil ? .yellow : .green
    }
    func patterns(covering path: String) -> [String] { patterns(covering: path, in: patterns.indices) }
    private func patterns(covering path: String, in range: Range<Int>) -> [String] {
        let parts = Self.key(path).split(separator: "/").map { Array($0.unicodeScalars) }
        return zip(patterns[range], compiled[range]).filter { Self.matches($0.1[...], parts[...]) }.map(\.0)
    }

    /// APFS treats names that differ in case or Unicode form as one file. Uppercase covers more than lowercase: "ſ" is also "S".
    static func key(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.uppercased().precomposedStringWithCanonicalMapping
    }
    private static func compile(_ pattern: String) -> [Segment] {
        key(pattern).split(separator: "/").filter { $0 != "." }.map { $0 == "**" ? .any : .name(Array($0.unicodeScalars)) }
    }
    private static func matches(_ pattern: ArraySlice<Segment>, _ parts: ArraySlice<[Unicode.Scalar]>) -> Bool {
        guard let first = pattern.first else { return parts.isEmpty }
        switch first {
        case .any:
            return (parts.startIndex...parts.endIndex).contains { matches(pattern.dropFirst(), parts[$0...]) }
        case .name(let glob):
            guard let part = parts.first else { return false }
            return matches(name: glob, part) && matches(pattern.dropFirst(), parts.dropFirst())
        }
    }
    private static func matches(name glob: [Unicode.Scalar], _ text: [Unicode.Scalar]) -> Bool {
        var position = 0, index = 0, star: (glob: Int, text: Int)?
        while index < text.count {
            if position < glob.count, glob[position] == "*" {
                star = (position, index); position += 1
            } else if position < glob.count, glob[position] == "?" || glob[position] == text[index] {
                position += 1; index += 1
            } else if let last = star {
                star = (last.glob, last.text + 1); position = last.glob + 1; index = last.text + 1
            } else { return false }
        }
        return glob[position...].allSatisfy { $0 == "*" }
    }

    // MARK: Git

    /// Repository settings must not run programs or change what a read-only command shows.
    public static let hardenedArguments = ["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-c", "core.sshCommand=false",
                                    "-c", "core.pager=cat", "-c", "credential.helper="]
    public static let hardenedEnvironment = ["GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_OPTIONAL_LOCKS": "0",
                                      "GIT_NO_REPLACE_OBJECTS": "1"]

    static func git(_ arguments: [String], in repository: String) async throws(Failure) -> Data {
        let result: GitRunner.Result
        do { result = try await GitRunner(environment: hardenedEnvironment).run(hardenedArguments + arguments, in: repository) } catch { throw .git }
        guard result.succeeded else { throw .git }
        return result.output
    }
    /// A full object name, so a branch name or an option can never take its place.
    private static func check(_ revision: String) throws(Failure) {
        guard [40, 64].contains(revision.utf8.count), revision.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw .invalidRevision }
    }

    /// Fails unless the commit holds the list of this build, byte for byte. A `universal` list has no copy there.
    public func verify(against baseSHA: String, in repository: String) async throws(Failure) {
        try Self.check(baseSHA)
        guard let sha256 else { return }
        let committed: Data
        do { committed = try await Self.git(["show", baseSHA + ":" + Self.repositoryPath], in: repository) } catch { throw .listDiffersFromCommit }
        guard SHA256.hash(data: committed) == sha256 else { throw .listDiffersFromCommit }
    }

    /// Every reason to keep the change from `baseSHA` to `candidate` (a commit or tree) for the user; empty when there is none.
    public func violations(from baseSHA: String, to candidate: String, in repository: String) async throws(Failure) -> [Violation] {
        try Self.check(candidate)
        try await verify(against: baseSHA, in: repository)
        // Settings of the repository could otherwise hide submodules or files outside the current folder.
        return try violations(inRawDiff: try await Self.git(["diff", "--raw", "--no-renames", "-z", "--no-ext-diff", "--no-textconv", "--no-relative",
                                                            "--ignore-submodules=none", baseSHA, candidate, "--"], in: repository))
    }

    /// Reads `git diff --raw --no-renames -z`: `:<old mode> <new mode> <old id> <new id> <status>`, NUL, path, NUL.
    func violations(inRawDiff data: Data) throws(Failure) -> [Violation] {
        guard !data.isEmpty else { return [] }
        guard data.last == 0 else { throw .unreadableDiff }
        let fields = data.dropLast().split(separator: 0, omittingEmptySubsequences: false)
        guard fields.count.isMultiple(of: 2) else { throw .unreadableDiff }
        var found: [Violation] = []
        for index in stride(from: 0, to: fields.count, by: 2) {
            let header = String(decoding: fields[index], as: UTF8.self).split(separator: " ", omittingEmptySubsequences: false)
            // Any other status would mean a second path, which this reader would take for the next header.
            guard header.count == 5, header[0].first == ":", header[0].count == 7, header[1].count == 6,
                  ["A", "D", "M", "T"].contains(header[4]), !fields[index + 1].isEmpty else { throw .unreadableDiff }
            let old = header[0].dropFirst(), new = header[1]
            guard let path = String(data: Data(fields[index + 1]), encoding: .utf8) else {
                found.append(Violation(path: String(decoding: fields[index + 1], as: UTF8.self), reason: .unreadableName)); continue
            }
            if let pattern = pattern(covering: path) { found.append(Violation(path: path, reason: .protected(pattern: pattern), zone: zone(for: path))) }
            if old == "120000" || new == "120000" { found.append(Violation(path: path, reason: .symlink)) }
            if old == "160000" || new == "160000" { found.append(Violation(path: path, reason: .submodule)) }
            if (old == "100644" && new == "100755") || (old == "100755" && new == "100644") { found.append(Violation(path: path, reason: .modeChange)) }
        }
        return found
    }
}
