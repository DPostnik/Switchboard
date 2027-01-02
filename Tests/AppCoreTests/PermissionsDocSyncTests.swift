import CryptoKit
import Foundation
import SwitchboardShared
import Testing
import AgentContract
@testable import AppCore

/// Bidirectional contract checks between `PERMISSIONS.md`, `guides/permissions/*.md`, and Swift code.
/// Fails when either the documentation or the code drifts in either direction.
@Suite("PermissionsDocSync")
struct PermissionsDocSyncTests {
    static let expectedSection3SHA256 = "af7d53c0332ed0297eed1e9e336e9a49bb3ed890e100fc88103570cbbe1989c9"
    static let expectedInvariantCount = 16
    static let maxCoreLineCount = 260
    static let transportChatDirectoryFlags: Set<String> = ["--chat", "--language", "--max-observation-bytes"]
    static let topicGuidePaths = [
        "guides/permissions/nono-mediation.md",
        "guides/permissions/providers-and-gaps.md",
        "guides/permissions/channel3-tools.md",
    ]

    static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    // MARK: - Validators (reused by both live-repo tests and synthetic mismatch tests)

    struct RoleRow: Equatable {
        let id: String
        let files: String
        let shell: String
        let network: String
    }

    static func sha256Hex(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func extractSection3Block(from markdown: String) -> String? {
        let normalizedNewlines = markdown.replacingOccurrences(of: "\r\n", with: "\n")
        guard let start = normalizedNewlines.range(of: "## 3. Invariants"),
              let end = normalizedNewlines.range(of: "## 4.", range: start.upperBound..<normalizedNewlines.endIndex)
        else { return nil }
        let slice = String(normalizedNewlines[start.lowerBound..<end.lowerBound])
        let lines = slice.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.replacingOccurrences(of: #"[ \t]+$"#, with: "", options: .regularExpression) }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func validateSection3(in markdown: String) -> [String] {
        guard let block = extractSection3Block(from: markdown) else {
            return ["Missing ## 3. Invariants ..< ## 4. section"]
        }
        var errors: [String] = []
        let actualHash = sha256Hex(block)
        if actualHash != expectedSection3SHA256 {
            errors.append("Section 3 SHA-256 mismatch: expected \(expectedSection3SHA256), got \(actualHash)")
        }
        let numbered = block.split(separator: "\n").compactMap { line -> Int? in
            guard let match = line.firstMatch(of: /^(\d+)\.\s+/) else { return nil }
            return Int(match.output.1)
        }
        let expectedNumbers = Array(1...expectedInvariantCount)
        if numbered != expectedNumbers {
            errors.append("Expected invariants 1...\(expectedInvariantCount), got \(numbered)")
        }
        return errors
    }

    static func validateLineCount(of markdown: String, limit: Int = maxCoreLineCount) -> [String] {
        let count = markdown.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false).count
        let trimmedCount = markdown.hasSuffix("\n") ? count - 1 : count
        return trimmedCount <= limit ? [] : ["PERMISSIONS.md has \(trimmedCount) lines (limit \(limit))"]
    }

    static func firstBacktickToken(in cell: String) -> String {
        if let match = cell.firstMatch(of: /`([^`]+)`/) {
            return String(match.output.1)
        }
        return cell.trimmingCharacters(in: .whitespaces)
    }

    /// Parses the first Markdown table appearing after `headingPrefix`.
    static func parseTable(after headingPrefix: String, in markdown: String) -> [[String]] {
        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let headingIndex = lines.firstIndex(where: { $0.hasPrefix(headingPrefix) }) else { return [] }
        var rows: [[String]] = []
        var inTable = false
        for line in lines[(headingIndex + 1)...] {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("|") && trimmed.hasSuffix("|") {
                inTable = true
                let cells = trimmed.dropFirst().dropLast().split(separator: "|", omittingEmptySubsequences: false)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                rows.append(cells)
            } else if inTable {
                break
            }
        }
        guard rows.count >= 2 else { return [] }
        // Drop header + separator rows.
        return Array(rows.dropFirst(2))
    }

    static func validateRolesTable(in markdown: String, expectedPresets: [AgentRole]) -> [String] {
        let rows = parseTable(after: "## 4. Decisions already taken", in: markdown)
        if rows.isEmpty { return ["Missing roles table in section 4"] }
        var docRoles: [String: RoleRow] = [:]
        var errors: [String] = []
        for row in rows {
            guard row.count >= 5 else {
                errors.append("Malformed role row: \(row)")
                continue
            }
            let id = firstBacktickToken(in: row[0])
            docRoles[id] = RoleRow(
                id: id,
                files: firstBacktickToken(in: row[2]),
                shell: firstBacktickToken(in: row[3]),
                network: firstBacktickToken(in: row[4])
            )
        }
        let expectedByID = Dictionary(uniqueKeysWithValues: expectedPresets.map { ($0.id, $0) })
        let missingInDoc = Set(expectedByID.keys).subtracting(docRoles.keys).sorted()
        let extraInDoc = Set(docRoles.keys).subtracting(expectedByID.keys).sorted()
        if !missingInDoc.isEmpty { errors.append("Roles in code but missing from PERMISSIONS.md: \(missingInDoc)") }
        if !extraInDoc.isEmpty { errors.append("Roles in PERMISSIONS.md but missing from code: \(extraInDoc)") }

        for (id, role) in expectedByID.sorted(by: { $0.key < $1.key }) {
            guard let doc = docRoles[id] else { continue }
            let expectedFiles: String = switch role.profile.filesystem {
            case .readOnly: "readOnly"
            case .project: "project"
            case .unrestricted: "unrestricted"
            }
            let expectedShell = role.profile.shell.rawValue
            let expectedNetwork = role.profile.network ? "on" : "off"
            if doc.files != expectedFiles {
                errors.append("Role \(id) files mismatch: doc=\(doc.files), code=\(expectedFiles)")
            }
            if doc.shell != expectedShell {
                errors.append("Role \(id) shell mismatch: doc=\(doc.shell), code=\(expectedShell)")
            }
            if doc.network != expectedNetwork {
                errors.append("Role \(id) network mismatch: doc=\(doc.network), code=\(expectedNetwork)")
            }
        }
        return errors
    }

    static func validateFirstColumnSet(in markdown: String, after headingPrefix: String, expected: Set<String>, label: String) -> [String] {
        let rows = parseTable(after: headingPrefix, in: markdown)
        if rows.isEmpty { return ["Missing \(label) table under \(headingPrefix)"] }
        let docValues = Set(rows.compactMap { $0.first.map(firstBacktickToken) })
        var errors: [String] = []
        let missingInDoc = expected.subtracting(docValues).sorted()
        let extraInDoc = docValues.subtracting(expected).sorted()
        if !missingInDoc.isEmpty { errors.append("\(label) in code but missing from doc: \(missingInDoc)") }
        if !extraInDoc.isEmpty { errors.append("\(label) in doc but missing from code: \(extraInDoc)") }
        return errors
    }

    static func parseChatDirectoryFlagsFromSource(_ swiftSource: String) -> Set<String> {
        guard let enumStart = swiftSource.range(of: "public enum Flag {"),
              let enumEnd = swiftSource.range(of: "\n    }", range: enumStart.upperBound..<swiftSource.endIndex)
        else { return [] }
        let body = String(swiftSource[enumStart.upperBound..<enumEnd.lowerBound])
        var flags: Set<String> = []
        for match in body.matches(of: /public static let \w+\s*=\s*"(--[a-z0-9-]+)"/) {
            flags.insert(String(match.output.1))
        }
        return flags
    }

    static func slugifyHeading(_ heading: String) -> String {
        let stripped = heading.replacingOccurrences(of: #"^#+\s*"#, with: "", options: .regularExpression)
            .lowercased()
        var out = ""
        for ch in stripped {
            if ch.isLetter || ch.isNumber { out.append(ch) }
            else if ch == " " || ch == "-" { out.append("-") }
        }
        return out
    }

    static func validateMarkdownLinks(in fileURL: URL, markdown: String) -> [String] {
        var errors: [String] = []
        let dir = fileURL.deletingLastPathComponent()
        for match in markdown.matches(of: /\[[^\]]+\]\(([^)]+)\)/) {
            let rawTarget = String(match.output.1).trimmingCharacters(in: .whitespaces)
            if rawTarget.hasPrefix("http://") || rawTarget.hasPrefix("https://") || rawTarget.hasPrefix("mailto:") {
                continue
            }
            let parts = rawTarget.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
            let pathPart = String(parts[0])
            let anchorPart = parts.count > 1 ? String(parts[1]) : nil
            let targetURL = pathPart.isEmpty ? fileURL : dir.appendingPathComponent(pathPart).standardizedFileURL
            guard FileManager.default.fileExists(atPath: targetURL.path) else {
                errors.append("Broken link in \(fileURL.lastPathComponent): \(rawTarget)")
                continue
            }
            if let anchorPart, !anchorPart.isEmpty,
               let targetText = try? String(contentsOf: targetURL, encoding: .utf8) {
                let anchors = Set(targetText.split(separator: "\n")
                    .filter { $0.hasPrefix("#") }
                    .map { slugifyHeading(String($0)) })
                if !anchors.contains(anchorPart.lowercased()) {
                    errors.append("Broken anchor in \(fileURL.lastPathComponent): \(rawTarget)")
                }
            }
        }
        return errors
    }

    static func validateSectionReferences(in permissionsMarkdown: String) -> [String] {
        let headings = Set(permissionsMarkdown.split(separator: "\n").compactMap { line -> Int? in
            guard let match = line.firstMatch(of: /^##\s+(\d+)\./) else { return nil }
            return Int(match.output.1)
        })
        var errors: [String] = []
        for match in permissionsMarkdown.matches(of: /\bsection\s+(\d+)\b/) {
            if let num = Int(match.output.1), !headings.contains(num) {
                errors.append("Reference to missing section \(num) in PERMISSIONS.md")
            }
        }
        return errors
    }

    static func scanSwiftForPermissionsLeak(_ source: String) -> [Int] {
        var hits: [Int] = []
        var inBlockComment = false
        for (idx, rawLine) in source.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if inBlockComment {
                if trimmed.contains("*/") { inBlockComment = false }
                continue
            }
            if trimmed.hasPrefix("/*") {
                if !trimmed.contains("*/") { inBlockComment = true }
                continue
            }
            if trimmed.hasPrefix("//") || trimmed.hasPrefix("*") { continue }
            // Strip inline // comment before checking code/string literals.
            let codePart = rawLine.components(separatedBy: "//").first ?? String(rawLine)
            if codePart.contains("PERMISSIONS.md") {
                hits.append(idx + 1)
            }
        }
        return hits
    }

    static func scanPythonForPermissionsLeak(_ source: String) -> [Int] {
        var hits: [Int] = []
        var inDocstring = false
        var docDelimiter = "\"\"\""
        for (idx, rawLine) in source.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if inDocstring {
                if trimmed.contains(docDelimiter) { inDocstring = false }
                continue
            }
            if trimmed.hasPrefix("#") { continue }
            if trimmed.hasPrefix("\"\"\"") || trimmed.hasPrefix("'''") {
                let delim = String(trimmed.prefix(3))
                let rest = trimmed.dropFirst(3)
                if !rest.contains(delim) {
                    inDocstring = true
                    docDelimiter = delim
                }
                continue
            }
            let codePart = rawLine.components(separatedBy: "#").first ?? String(rawLine)
            if codePart.contains("PERMISSIONS.md") {
                hits.append(idx + 1)
            }
        }
        return hits
    }

    // MARK: - Live repository sync tests

    @Test func permissionsCoreInvariantsAndLineCeiling() throws {
        let url = Self.repoRoot.appendingPathComponent("PERMISSIONS.md")
        let markdown = try String(contentsOf: url, encoding: .utf8)
        #expect(Self.validateSection3(in: markdown) == [])
        #expect(Self.validateLineCount(of: markdown) == [])
        #expect(Self.validateSectionReferences(in: markdown) == [])
    }

    @Test func rolesPresetsMediatedCommandsAndChannel3StayInTwoWaySync() throws {
        let core = try String(contentsOf: Self.repoRoot.appendingPathComponent("PERMISSIONS.md"), encoding: .utf8)
        let nonoGuide = try String(contentsOf: Self.repoRoot.appendingPathComponent("guides/permissions/nono-mediation.md"), encoding: .utf8)
        let channel3Guide = try String(contentsOf: Self.repoRoot.appendingPathComponent("guides/permissions/channel3-tools.md"), encoding: .utf8)
        let chatDirectorySource = try String(contentsOf: Self.repoRoot.appendingPathComponent("Sources/AppCore/ChatDirectory.swift"), encoding: .utf8)

        // 1. Roles table in PERMISSIONS.md §4 == AgentRoleCatalog.presets
        #expect(Self.validateRolesTable(in: core, expectedPresets: AgentRoleCatalog.presets) == [])

        // 2. Access sets in nono-mediation.md == AccessPresetCatalog.all
        let expectedPresets = Set(AccessPresetCatalog.all.map(\.id))
        #expect(Self.validateFirstColumnSet(
            in: nonoGuide,
            after: "## Access sets",
            expected: expectedPresets,
            label: "Access presets"
        ) == [])

        // 3. Mediated commands in nono-mediation.md == ExternalSandboxPlanner.mediatedCommandNames
        let expectedMediated = Set(ExternalSandboxPlanner.mediatedCommandNames)
        #expect(Self.validateFirstColumnSet(
            in: nonoGuide,
            after: "## Mediated commands",
            expected: expectedMediated,
            label: "Mediated commands"
        ) == [])

        // 4. Channel 3 servers in channel3-tools.md == SwitchboardMCPServers.allAppServers
        #expect(Self.validateFirstColumnSet(
            in: channel3Guide,
            after: "## App-owned MCP servers",
            expected: SwitchboardMCPServers.allAppServers,
            label: "Channel 3 servers"
        ) == [])

        // 5. Channel 3 ChatDirectory.Flag in channel3-tools.md == functional flags in ChatDirectory.swift
        let allFlags = Self.parseChatDirectoryFlagsFromSource(chatDirectorySource)
        #expect(!allFlags.isEmpty)
        let expectedFunctionalFlags = allFlags.subtracting(Self.transportChatDirectoryFlags)
        #expect(Self.validateFirstColumnSet(
            in: channel3Guide,
            after: "## `switchboard_chats` CLI flags",
            expected: expectedFunctionalFlags,
            label: "ChatDirectory.Flag"
        ) == [])

        // 6. Every DirectDangerousAction raw value is documented in providers-and-gaps.md
        let providersGuide = try String(contentsOf: Self.repoRoot.appendingPathComponent("guides/permissions/providers-and-gaps.md"), encoding: .utf8)
        let missingDirectActions = DirectDangerousAction.allCases
            .map(\.rawValue)
            .filter { !providersGuide.contains("`\($0)`") }
        #expect(missingDirectActions == [], "DirectDangerousAction missing from providers-and-gaps.md: \(missingDirectActions)")
    }

    @Test func topicGuidesLinksAndCodeMapPathsExist() throws {
        let fm = FileManager.default
        let coreURL = Self.repoRoot.appendingPathComponent("PERMISSIONS.md")
        let coreText = try String(contentsOf: coreURL, encoding: .utf8)
        #expect(Self.validateMarkdownLinks(in: coreURL, markdown: coreText) == [])

        for relPath in Self.topicGuidePaths {
            let guideURL = Self.repoRoot.appendingPathComponent(relPath)
            #expect(fm.fileExists(atPath: guideURL.path), "Missing topic guide: \(relPath)")
            let text = try String(contentsOf: guideURL, encoding: .utf8)
            #expect(Self.validateMarkdownLinks(in: guideURL, markdown: text) == [])
        }

        // Verify every backticked path in the Code map table exists on disk.
        let providersURL = Self.repoRoot.appendingPathComponent("guides/permissions/providers-and-gaps.md")
        let providersText = try String(contentsOf: providersURL, encoding: .utf8)
        let rows = Self.parseTable(after: "## Code map", in: providersText)
        #expect(!rows.isEmpty)
        var missingPaths: [String] = []
        for row in rows where row.count >= 2 {
            for match in row[1].matches(of: /`([^`]+)`/) {
                let path = String(match.output.1)
                let full = Self.repoRoot.appendingPathComponent(path)
                if !fm.fileExists(atPath: full.path) {
                    missingPaths.append(path)
                }
            }
        }
        #expect(missingPaths == [], "Missing Code map paths: \(missingPaths)")
    }

    @Test func runtimeCodeAndSkillsDoNotLeakPermissionsDocName() throws {
        let fm = FileManager.default
        var leaks: [String] = []

        // 1. Swift files under Sources/
        let sourcesDir = Self.repoRoot.appendingPathComponent("Sources")
        if let enumerator = fm.enumerator(at: sourcesDir, includingPropertiesForKeys: nil) {
            for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
                let text = try String(contentsOf: fileURL, encoding: .utf8)
                let hits = Self.scanSwiftForPermissionsLeak(text)
                if !hits.isEmpty {
                    let rel = fileURL.path.replacingOccurrences(of: Self.repoRoot.path + "/", with: "")
                    leaks.append("\(rel):\(hits)")
                }
            }
        }

        // 2. All files under Skills/
        let skillsDir = Self.repoRoot.appendingPathComponent("Skills")
        if fm.fileExists(atPath: skillsDir.path),
           let enumerator = fm.enumerator(at: skillsDir, includingPropertiesForKeys: [.isRegularFileKey]) {
            for case let fileURL as URL in enumerator {
                let isFile = (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
                guard isFile, let text = try? String(contentsOf: fileURL, encoding: .utf8) else { continue }
                if text.contains("PERMISSIONS.md") {
                    let rel = fileURL.path.replacingOccurrences(of: Self.repoRoot.path + "/", with: "")
                    leaks.append(rel)
                }
            }
        }

        // 3. Python files under *Runtime/
        let topLevel = try fm.contentsOfDirectory(at: Self.repoRoot, includingPropertiesForKeys: [.isDirectoryKey])
        for dir in topLevel where dir.lastPathComponent.hasSuffix("Runtime") {
            guard let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: nil) else { continue }
            for case let fileURL as URL in enumerator where fileURL.pathExtension == "py" {
                let text = try String(contentsOf: fileURL, encoding: .utf8)
                let hits = Self.scanPythonForPermissionsLeak(text)
                if !hits.isEmpty {
                    let rel = fileURL.path.replacingOccurrences(of: Self.repoRoot.path + "/", with: "")
                    leaks.append("\(rel):\(hits)")
                }
            }
        }

        #expect(leaks == [], "Runtime/skill leaks of PERMISSIONS.md: \(leaks)")
    }

    // MARK: - Proof that sync checks fail in both directions

    /// The files that keep agents inside their limits and take a bad build back must never change without the user.
    @Test func protectedPathsCoverEveryEnforcementFile() throws {
        let paths = try AutonomyProtectedPaths(url: Self.repoRoot.appendingPathComponent(AutonomyProtectedPaths.repositoryPath))
        #expect(paths.isThreeZone)
        let redNamed = [
            "PERMISSIONS.md", "AGENTS.md", "app-identity.json", AutonomyProtectedPaths.repositoryPath,
            "Sources/AppUI/AppEntry.swift", "Sources/AppCore/AppStore.swift", "Sources/AppCore/CapabilityLedger.swift",
            "Sources/AppCore/CoordinatorApprovalClassifier.swift", "Sources/AppCore/HostResourceConfig.swift", "Sources/AppCore/HostGitReadOnlyHandler.swift",
            "Sources/AppCore/AssistantPolicy.swift", "Sources/AppCore/AssistantActionGate.swift",
            "Sources/AppUI/AssistantInvestigator.swift", "Sources/AppUI/AssistantEngine.swift",
            "Sources/AppCore/AssistantEvalFixture.swift", "Sources/AppUI/AssistantEvalRig.swift", "scripts/eval-assistant.py",
            "Tests/AppCoreTests/AssistantGateSecurityEvalTests.swift",
            "Sources/AppCore/AutonomyLedger.swift", "Sources/AppCore/AutonomyModels.swift",
            "Sources/AppCore/AutonomyProtectedPaths.swift", "Sources/AppCore/AutonomyPathZonePolicy.swift", "Sources/AppCore/AutonomyWatchdog.swift",
            "Sources/AppCore/AutonomyLaunchGate.swift", "Sources/AppCore/AutonomyBacklogGroomer.swift", "Sources/AppCore/AutonomyFixEvaluator.swift",
            "Sources/AppCore/AgentRoles.swift", "Sources/AppUI/AppRestart.swift", "Sources/AppUI/WorkspaceApp.swift",
            "Sources/AppUI/AutonomyIncidentIntake.swift", "Sources/AppUI/AutonomySelfHealingEngine.swift", "Sources/AppUI/AutonomySelfCheckRig.swift",
            "Sources/AppUI/AutonomyVerificationRunner.swift", "Sources/AppUI/AutonomyWatchdogHandling.swift",
            "Sources/AppUI/AutonomyBacklogGroomingHandling.swift",
            "ChatDirectoryRuntime/host_locks.py", "ChatDirectoryRuntime/host_resources.py", "ChatDirectoryRuntime/server.py",
            "WatchdogRuntime/switchboard-watchdog.sh", "Tests/AppCoreTests/PermissionsDocSyncTests.swift",
            "Tests/AppCoreTests/AutonomyProtectedPathsTests.swift", "Tests/AppCoreTests/AutonomyWatchdogTests.swift",
            "Tests/AppUITests/AutonomyWatchdogTests.swift", "Tests/AppUITests/AutonomyVerificationIsolationTests.swift",
        ]
        let yellowNamed = [
            "Sources/AppUI/VerificationQueueObserver.swift", "Sources/AppUI/WorkspaceModel+ChatDirectory.swift",
            "Sources/AppUI/MobileRemoteHost.swift", "Sources/AppUI/CoordinatorPlanControlHandling.swift",
            "Sources/AppUI/CoordinatorChatControlHandling.swift", "Sources/AppCore/CoordinatorChatControlRequests.swift",
            "Sources/AppCore/HandoffPlan.swift", "Sources/AppCore/HandoffPlanAutoAdvance.swift",
            "Sources/AppUI/HandoffPlanHandling.swift", "Sources/AppUI/HandoffPlanView.swift", "Sources/AppUI/HandoffProposalHandling.swift",
            "Sources/AppCore/AutonomyConflictGraph.swift", "Sources/AppUI/AutonomyPlanQueueReconciler.swift",
            "ChatDirectoryRuntime/backlog.py", "Sources/AppUI/CoordinatorAccessHandling.swift",
            "Sources/AppUI/AutonomyBacklogExecutor.swift", "Sources/AppUI/AutonomyDeploymentCoordinator.swift",
            "Sources/AppUI/BacklogStore.swift", "Sources/AppUI/WorkspaceModel+AssistantBriefing.swift",
        ]
        let greenNamed = [
            "Sources/AppCore/Models.swift", "Sources/AppCore/MobileRemote.swift",
            "Sources/AgentContract/AgentRuntimeEvents.swift", "Sources/AppUI/RootSettingsView.swift",
            "Tests/AppCoreTests/HostGitReadOnlyHandlerTests.swift",
            "Tests/AppCoreTests/AssistantActionGateTests.swift", "Tests/AppUITests/AssistantEngineTests.swift",
            "Tests/AppUITests/AssistantEvalRigTests.swift",
        ]
        for (expected, group) in [(AutonomyPathZone.red, redNamed), (.yellow, yellowNamed), (.green, greenNamed)] {
            for path in group {
                #expect(FileManager.default.fileExists(atPath: Self.repoRoot.appendingPathComponent(path).path), "\(path) moved: update this list and protected-paths.json")
                #expect(paths.zone(for: path) == expected, "\(path) expected \(expected)")
            }
        }
        let prefix = Self.repoRoot.path + "/"
        func files(in folder: String) throws -> [String] {
            try #require(FileManager.default.enumerator(at: Self.repoRoot.appendingPathComponent(folder), includingPropertiesForKeys: nil))
                .compactMap { ($0 as? URL)?.path }.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
        }
        let adapters = try files(in: "Sources").filter { $0.hasSuffix("Integration.swift") && $0.contains("Adapter/") }
        #expect(adapters.count >= 3)
        for path in adapters { #expect(paths.zone(for: path) == .yellow, "\(path)") }
        let folders = try ["scripts", "WatchdogRuntime", "NonoRuntime", "SandboxRuntime", "guides/permissions", ".agents/skills/access-review",
                           "Tests/Fixtures/AssistantEvals"].flatMap(files)
        for path in folders { #expect(paths.zone(for: path) == .red, "\(path)") }
    }

    @Test func syncValidatorsFailWhenDocOrCodeDriftsInEitherDirection() throws {
        let core = try String(contentsOf: Self.repoRoot.appendingPathComponent("PERMISSIONS.md"), encoding: .utf8)
        let nonoGuide = try String(contentsOf: Self.repoRoot.appendingPathComponent("guides/permissions/nono-mediation.md"), encoding: .utf8)

        // 1. Invariant tamper fails SHA-256 check.
        let tamperedCore = core.replacingOccurrences(of: "No `--allow-cwd`.", with: "Allow `--allow-cwd`.")
        #expect(!Self.validateSection3(in: tamperedCore).isEmpty)

        // 2. Line count overflow fails ceiling check.
        let bloated = core + String(repeating: "\n", count: 100)
        #expect(!Self.validateLineCount(of: bloated).isEmpty)

        // 3. Role drift in doc (extra row) fails.
        let extraRoleDoc = core.replacingOccurrences(
            of: "| `operator` | Operator | `unrestricted` | `on` | `on` | never; no boundary |",
            with: "| `operator` | Operator | `unrestricted` | `on` | `on` | never; no boundary |\n| `ghost` | Ghost | `readOnly` | `off` | `off` | never |"
        )
        #expect(!Self.validateRolesTable(in: extraRoleDoc, expectedPresets: AgentRoleCatalog.presets).isEmpty)

        // 4. Role drift in code (missing from doc) fails.
        var extraCodePresets = AgentRoleCatalog.presets
        extraCodePresets.append(AgentRole(
            id: "new-code-role", titleRU: "Тест", titleEN: "Test",
            summaryRU: "", summaryEN: "", profile: .workspace()
        ))
        #expect(!Self.validateRolesTable(in: core, expectedPresets: extraCodePresets).isEmpty)

        // 5. Role cell drift (network flipped) fails.
        let flippedNetworkDoc = core.replacingOccurrences(
            of: "| `editor` | Editor | `project` (no extra roots) | `sandboxed` (off for Claude) | `off` |",
            with: "| `editor` | Editor | `project` (no extra roots) | `sandboxed` (off for Claude) | `on` |"
        )
        #expect(!Self.validateRolesTable(in: flippedNetworkDoc, expectedPresets: AgentRoleCatalog.presets).isEmpty)

        // 6. Preset drift in BOTH directions fails.
        let expectedPresets = Set(AccessPresetCatalog.all.map(\.id))
        let docMissingPreset = nonoGuide.replacingOccurrences(of: "| `docker` |", with: "| `removed-docker` |")
        #expect(!Self.validateFirstColumnSet(in: docMissingPreset, after: "## Access sets", expected: expectedPresets, label: "Access presets").isEmpty)
        let codeAddedPreset = expectedPresets.union(["brand-new-preset"])
        #expect(!Self.validateFirstColumnSet(in: nonoGuide, after: "## Access sets", expected: codeAddedPreset, label: "Access presets").isEmpty)

        // 7. Mediated command drift in BOTH directions fails.
        let expectedMediated = Set(ExternalSandboxPlanner.mediatedCommandNames)
        #expect(!Self.validateFirstColumnSet(in: nonoGuide, after: "## Mediated commands", expected: expectedMediated.union(["curl"]), label: "Mediated commands").isEmpty)
        #expect(!Self.validateFirstColumnSet(in: nonoGuide, after: "## Mediated commands", expected: expectedMediated.subtracting(["pgrep"]), label: "Mediated commands").isEmpty)

        // 8. Broken link & runtime leak scanners catch violations.
        let brokenLinkDoc = "See [missing](guides/permissions/does-not-exist.md)."
        #expect(!Self.validateMarkdownLinks(in: Self.repoRoot.appendingPathComponent("PERMISSIONS.md"), markdown: brokenLinkDoc).isEmpty)
        #expect(Self.scanSwiftForPermissionsLeak("// comment PERMISSIONS.md\nlet s = \"See PERMISSIONS.md\"") == [2])
        #expect(Self.scanPythonForPermissionsLeak("# comment PERMISSIONS.md\nmsg = 'See PERMISSIONS.md'") == [2])
    }
}
