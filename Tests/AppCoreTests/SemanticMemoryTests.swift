import Foundation
import Testing
@testable import AppCore
import AgentContract

@Suite("SemanticMemory")
struct SemanticMemoryTests {
    @Test("Scope slug validation and fail-closed Codable decoding")
    func scopeValidationAndCodable() throws {
        #expect(SemanticMemoryScope.normalizedSharedSlug("Acedia") == "acedia")
        #expect(SemanticMemoryScope.normalizedSharedSlug("client-acme_1") == "client-acme_1")
        #expect(SemanticMemoryScope.normalizedSharedSlug("isolated") == nil)
        #expect(SemanticMemoryScope.normalizedSharedSlug("personal") == nil)
        #expect(SemanticMemoryScope.normalizedSharedSlug("off") == nil)
        #expect(SemanticMemoryScope.normalizedSharedSlug("project-123") == nil)
        #expect(SemanticMemoryScope.normalizedSharedSlug("shared-foo") == nil)
        #expect(SemanticMemoryScope.normalizedSharedSlug("bad:slug") == nil)
        #expect(SemanticMemoryScope.normalizedSharedSlug("../escape") == nil)
        #expect(SemanticMemoryScope.normalizedSharedSlug("") == nil)

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for scope: SemanticMemoryScope in [.isolated, .personal, .shared("acedia"), .off] {
            let data = try encoder.encode(scope)
            let decoded = try decoder.decode(SemanticMemoryScope.self, from: data)
            #expect(decoded == scope)
        }
        // Unknown stored scope fails closed to `.isolated`, never a shared scope.
        let unknown = try decoder.decode(SemanticMemoryScope.self, from: Data(#"{"kind":"future-global"}"#.utf8))
        #expect(unknown == .isolated)
    }

    @Test("Policy enforces global opt-in, exclusions, isolated default, and coordinator personal-only access")
    func policyIsolation() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("funes-policy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let paths = SemanticMemoryPaths(appDataRoot: tmp)

        var clientProject = Project(path: "/tmp/acedia/client-a")
        clientProject.memoryScope = nil // defaults to isolated
        var agencyProject = Project(path: "/tmp/acedia/client-b")
        agencyProject.memoryScope = .shared("acedia")
        var offProject = Project(path: "/tmp/disabled")
        offProject.memoryScope = .off

        // Global off -> always nil
        #expect(SemanticMemoryPolicy.grant(
            enabled: false, project: clientProject, isCoordinator: false, scheduled: false,
            isAutonomousWorker: false, isAuditChat: false, isChatSearch: false, paths: paths,
            requireExecutableBinary: false
        ) == nil)

        // Excluded chat types -> nil
        #expect(SemanticMemoryPolicy.grant(
            enabled: true, project: clientProject, isCoordinator: false, scheduled: true,
            isAutonomousWorker: false, isAuditChat: false, isChatSearch: false, paths: paths,
            requireExecutableBinary: false
        ) == nil)
        #expect(SemanticMemoryPolicy.grant(
            enabled: true, project: clientProject, isCoordinator: false, scheduled: false,
            isAutonomousWorker: true, isAuditChat: false, isChatSearch: false, paths: paths,
            requireExecutableBinary: false
        ) == nil)
        #expect(SemanticMemoryPolicy.grant(
            enabled: true, project: clientProject, isCoordinator: false, scheduled: false,
            isAutonomousWorker: false, isAuditChat: true, isChatSearch: false, paths: paths,
            requireExecutableBinary: false
        ) == nil)
        #expect(SemanticMemoryPolicy.grant(
            enabled: true, project: offProject, isCoordinator: false, scheduled: false,
            isAutonomousWorker: false, isAuditChat: false, isChatSearch: false, paths: paths,
            requireExecutableBinary: false
        ) == nil)

        // Default project -> physically isolated directory
        let isolatedGrant = try #require(SemanticMemoryPolicy.grant(
            enabled: true, project: clientProject, isCoordinator: false, scheduled: false,
            isAutonomousWorker: false, isAuditChat: false, isChatSearch: false, paths: paths,
            requireExecutableBinary: false
        ))
        #expect(isolatedGrant.funesHome.path.contains("/scopes/project-\(clientProject.id.uuidString.lowercased())/home"))

        // Explicit shared scope -> shared-<slug>
        let sharedGrant = try #require(SemanticMemoryPolicy.grant(
            enabled: true, project: agencyProject, isCoordinator: false, scheduled: false,
            isAutonomousWorker: false, isAuditChat: false, isChatSearch: false, paths: paths,
            requireExecutableBinary: false
        ))
        #expect(sharedGrant.scopeID == "shared:acedia")
        #expect(sharedGrant.funesHome.path.contains("/scopes/shared-acedia/home"))
        #expect(sharedGrant.funesHome != isolatedGrant.funesHome)

        // Overview coordinator -> strictly `personal` even when its project is an agency/client project
        let coordGrant = try #require(SemanticMemoryPolicy.grant(
            enabled: true, project: agencyProject, isCoordinator: true, scheduled: false,
            isAutonomousWorker: false, isAuditChat: false, isChatSearch: false, paths: paths,
            requireExecutableBinary: false
        ))
        #expect(coordGrant.scopeID == "personal")
        #expect(coordGrant.funesHome.path.contains("/scopes/personal/home"))
    }

    @Test("Exporter writes redacted funes-jsonl, skips unchanged, and cleans up scope moves")
    func exporterSyncAndRedaction() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("funes-export-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let paths = SemanticMemoryPaths(appDataRoot: tmp)

        let chatID = "chat:123"
        let projectID = UUID()
        let snapshot = AgentTranscriptSnapshot(
            conversation: ConversationID(chatID),
            source: AgentSessionReference(connection: .appClaude, nativeID: "sess-1"),
            revision: "1",
            capturedAt: Date(timeIntervalSince1970: 1_780_000_000),
            completeness: .complete,
            items: [
                AgentTranscriptItem(id: "u:1", kind: .user, text: "Check token sk-secretvalue1234567890abcdef please"),
                AgentTranscriptItem(id: "a:1", kind: .assistant, text: "We decided to isolate scopes per project."),
            ]
        )
        let data = try JSONEncoder().encode(snapshot)
        let sourceA = SemanticMemoryExporter.ChatSource(
            chatID: chatID, projectID: projectID, projectPath: "/tmp/repo",
            scopeDirectory: "project-a", harness: "Claude", updatedAt: Date(timeIntervalSince1970: 1_780_000_000),
            transcriptData: data
        )

        let first = try SemanticMemoryExporter.sync(sources: [sourceA], paths: paths)
        #expect(first.exportedChats == 1)
        #expect(first.exportedScopes == ["project-a"])

        let exportedFileA = paths.exportFile(directoryName: "project-a", chatID: chatID)
        let raw = try String(contentsOf: exportedFileA, encoding: .utf8)
        #expect(!raw.contains("sk-secretvalue1234567890abcdef"))
        #expect(raw.contains(CodingWorkerRedaction.placeholder))
        let lines = raw.split(separator: "\n")
        #expect(lines.count == 2)
        let turn0 = try JSONDecoder().decode(SemanticMemoryExporter.FunesTurn.self, from: Data(lines[0].utf8))
        #expect(turn0.format == 1)
        #expect(!turn0.session_id.contains(":"))
        #expect(!turn0.turn_uuid.contains(":"))
        #expect(turn0.seq == 0)
        #expect(turn0.ts.hasSuffix("Z"))
        #expect(turn0.harness == "claude")

        // Second sync with unchanged transcript skips export.
        let second = try SemanticMemoryExporter.sync(sources: [sourceA], paths: paths)
        #expect(second.exportedChats == 0)
        #expect(second.skippedChats == 1)

        // A chat the caller did not read again keeps its export; without it the chat counts as deleted.
        let mark = SemanticMemoryExporter.loadWatermarks(at: paths.watermarksURL)[chatID]
        #expect(SemanticMemoryExporter.isCurrent(mark, scopeDirectory: "project-a", updatedAt: sourceA.updatedAt))
        #expect(!SemanticMemoryExporter.isCurrent(mark, scopeDirectory: "shared-acedia", updatedAt: sourceA.updatedAt))
        #expect(!SemanticMemoryExporter.isCurrent(mark, scopeDirectory: "project-a", updatedAt: sourceA.updatedAt + 1))
        let untouched = try SemanticMemoryExporter.sync(sources: [], unchanged: [chatID: "project-a"], paths: paths)
        #expect(untouched.removedChats == 0 && untouched.pendingScopes == ["project-a"])
        #expect(FileManager.default.fileExists(atPath: exportedFileA.path))

        // Moving the project to a new scope removes the old export file.
        let sourceB = SemanticMemoryExporter.ChatSource(
            chatID: chatID, projectID: projectID, projectPath: "/tmp/repo",
            scopeDirectory: "shared-acedia", harness: "Claude", updatedAt: Date(timeIntervalSince1970: 1_780_000_000),
            transcriptData: data
        )
        let moved = try SemanticMemoryExporter.sync(sources: [sourceB], paths: paths)
        #expect(moved.exportedChats == 1)
        #expect(!FileManager.default.fileExists(atPath: exportedFileA.path))
        #expect(FileManager.default.fileExists(atPath: paths.exportFile(directoryName: "shared-acedia", chatID: chatID).path))
    }

    @Test("Indexer respects heavy-task budget and passes offline env + nice/taskpolicy")
    func indexerBudgetAndOfflineEnv() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("funes-idx-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let paths = SemanticMemoryPaths(appDataRoot: tmp)
        let fm = FileManager.default
        try fm.createDirectory(at: paths.binaryURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: paths.binaryURL)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: paths.binaryURL.path)
        let exportsDir = paths.exportsDirectory(directoryName: "personal")
        try fm.createDirectory(at: exportsDir, withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: exportsDir.appendingPathComponent("c1.funes.jsonl"))

        // Busy Mac defers indexing.
        let busyIndexer = SemanticMemoryIndexer(
            paths: paths,
            loadProbe: { SemanticMemoryLoadSnapshot(heavyTasks: 1, liveCPUPercent: 10) },
            runner: { _, _, _, _ in (0, "") }
        )
        let deferred = await busyIndexer.indexScope(directoryName: "personal")
        #expect(deferred == .deferredBusy)

        // Idle Mac runs nice + taskpolicy with strict offline env.
        actor Capture {
            var exe: String = ""
            var args: [String] = []
            var env: [String: String] = [:]
            func record(_ e: String, _ a: [String], _ v: [String: String]) { exe = e; args = a; env = v }
        }
        let capture = Capture()
        let idleIndexer = SemanticMemoryIndexer(
            paths: paths,
            loadProbe: { SemanticMemoryLoadSnapshot(heavyTasks: 0, liveCPUPercent: 12) },
            runner: { exe, args, env, _ in
                await capture.record(exe, args, env)
                return (0, "")
            }
        )
        let ok = await idleIndexer.indexScope(directoryName: "personal")
        #expect(ok == .indexed(scopeDirectory: "personal"))
        #expect(await capture.exe == "/usr/bin/nice")
        let recordedArgs = await capture.args
        #expect(recordedArgs.contains("/usr/sbin/taskpolicy"))
        #expect(recordedArgs.suffix(4) == ["index", "--multilingual", "--yes", exportsDir.path])
        let recordedEnv = await capture.env
        #expect(recordedEnv["HF_HUB_OFFLINE"] == "1")
        #expect(recordedEnv["DO_NOT_TRACK"] == "1")
        #expect(recordedEnv["FUNES_NO_TELEMETRY"] == "1")
        #expect(recordedEnv["HF_HUB_DISABLE_IMPLICIT_TOKEN"] == "1")
        #expect(recordedEnv["FUNES_HOME"] == paths.funesHome(directoryName: "personal").path)
    }

    @Test("Exports stay pending until an index run covers them")
    func pendingScopesSurviveSkippedRuns() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("funes-pending-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let paths = SemanticMemoryPaths(appDataRoot: tmp)
        let fm = FileManager.default
        func source(_ text: String) throws -> SemanticMemoryExporter.ChatSource {
            let date = Date(timeIntervalSince1970: 1_780_000_000)
            let snapshot = AgentTranscriptSnapshot(
                conversation: ConversationID("chat:1"),
                source: AgentSessionReference(connection: .appClaude, nativeID: "sess-1"),
                revision: "1", capturedAt: date, completeness: .complete,
                items: [AgentTranscriptItem(id: "u:1", kind: .user, text: text)]
            )
            return .init(chatID: "chat:1", projectID: UUID(), projectPath: "/tmp/repo", scopeDirectory: "personal",
                         harness: "Claude", updatedAt: date, transcriptData: try JSONEncoder().encode(snapshot))
        }
        let first = try source("first")
        let idle: SemanticMemoryIndexer.LoadProbe = { SemanticMemoryLoadSnapshot(heavyTasks: 0, liveCPUPercent: 1) }

        // Enabled before the install: the chat is exported, but nothing can index it.
        #expect(try SemanticMemoryExporter.sync(sources: [first], paths: paths).pendingScopes == ["personal"])
        let notInstalled = SemanticMemoryIndexer(paths: paths, loadProbe: idle, runner: { _, _, _, _ in (0, "") })
        #expect(await notInstalled.indexScope(directoryName: "personal") == .skippedNotInstalled)

        try fm.createDirectory(at: paths.binaryURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: paths.binaryURL)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: paths.binaryURL.path)
        try fm.createDirectory(at: paths.funesHome(directoryName: "personal").appendingPathComponent("memory/chunks.lance"),
                               withIntermediateDirectories: true)

        // Busy and failed runs keep the unchanged chat pending.
        let busy = SemanticMemoryIndexer(paths: paths, loadProbe: { SemanticMemoryLoadSnapshot(heavyTasks: 1, liveCPUPercent: 1) },
                                         runner: { _, _, _, _ in (0, "") })
        #expect(await busy.indexScope(directoryName: "personal") == .deferredBusy)
        let failing = SemanticMemoryIndexer(paths: paths, loadProbe: idle, runner: { _, _, _, _ in (1, "boom") })
        #expect(await failing.indexScope(directoryName: "personal") == .failed("boom"))
        let retried = try SemanticMemoryExporter.sync(sources: [first], paths: paths)
        #expect(retried.exportedChats == 0)
        #expect(retried.pendingScopes == ["personal"])

        // An export that lands during a successful run stays pending for the next one.
        let second = try source("second")
        let overlapping = SemanticMemoryIndexer(paths: paths, loadProbe: idle, runner: { _, _, _, _ in
            _ = try SemanticMemoryExporter.sync(sources: [second], paths: paths)
            return (0, "")
        })
        #expect(await overlapping.indexScope(directoryName: "personal") == .indexed(scopeDirectory: "personal"))
        #expect(try SemanticMemoryExporter.sync(sources: [second], paths: paths).pendingScopes == ["personal"])

        let ok = SemanticMemoryIndexer(paths: paths, loadProbe: idle, runner: { _, _, _, _ in (0, "") })
        #expect(await ok.indexScope(directoryName: "personal") == .indexed(scopeDirectory: "personal"))
        #expect(try SemanticMemoryExporter.sync(sources: [second], paths: paths).pendingScopes.isEmpty)
    }

    @Test("Required models match the runtime lock and an English-only cache is not ready")
    func requiredModels() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let lock = try #require(JSONSerialization.jsonObject(
            with: Data(contentsOf: root.appendingPathComponent("FunesRuntime/runtime.lock.json"))) as? [String: Any])
        let models = try #require(lock["models"] as? [String: String])
        #expect(SemanticMemoryPaths.requiredModels == [models["embedder"], models["reranker"]])

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("funes-models-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let paths = SemanticMemoryPaths(appDataRoot: tmp)
        func cache(_ model: String) throws {
            let snapshot = paths.hfHomeURL.appendingPathComponent("hub/models--\(model.replacingOccurrences(of: "/", with: "--"))/snapshots/rev")
            try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
            try Data().write(to: snapshot.appendingPathComponent("model.safetensors"))
        }
        try cache("BAAI/bge-small-en-v1.5")
        try cache(SemanticMemoryPaths.requiredModels[1])
        #expect(!paths.modelsReady)
        try cache(SemanticMemoryPaths.requiredModels[0])
        #expect(paths.modelsReady)
    }

    @Test("The process runner reads long output while the process runs", .timeLimit(.minutes(1)))
    func runnerDrainsOutput() async throws {
        let script = "i=0; while [ $i -lt 4000 ]; do echo \"[$i/4000] sb-session - 1 new of 1 chunks\" >&2; i=$((i+1)); done; echo 'text: embedded 7/9  (1/s)' >&2; exit 3"
        let result = try await SemanticMemoryIndexer.defaultProcessRunner(
            executable: "/bin/sh", arguments: ["-c", script], environment: [:]) { _ in }
        #expect(result.exitCode == 3)
        #expect(result.stderr.utf8.count <= 16_384)
        let progress = try #require(SemanticMemoryIndexer.Progress(output: result.stderr))
        #expect(progress.embedded == 7 && progress.total == 9)
    }

    @Test("SwitchboardMCPServers wires switchboard_memory across Claude, Codex, and ACP and reserves name")
    func mcpServerWiring() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("funes-mcp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let funesRuntime = tmp.appendingPathComponent("FunesRuntime", isDirectory: true)
        try FileManager.default.createDirectory(at: funesRuntime, withIntermediateDirectories: true)
        try Data("#!/usr/bin/env python3\n".utf8).write(to: funesRuntime.appendingPathComponent("server.py"))

        let grant = AgentMemoryGrant(
            scopeID: "personal",
            binaryPath: tmp.appendingPathComponent("bin/funes"),
            funesHome: tmp.appendingPathComponent("scopes/personal/home"),
            hfHome: tmp.appendingPathComponent("hf-cache")
        )
        let args = try #require(SwitchboardMCPServers.memoryArguments(resources: tmp, grant: grant, maxObservationBytes: 9000))
        #expect(args.contains("--scope"))
        #expect(args.contains("personal"))
        #expect(args.contains("--max-observation-bytes"))
        #expect(args.contains("9000"))

        let claudeArgs = try SwitchboardMCPServers.claudeMCPArguments(memory: args)
        #expect(claudeArgs.contains("--allowedTools"))
        #expect(claudeArgs.contains("mcp__switchboard_memory"))

        let codexEnabled = SwitchboardMCPServers.codexMemoryConfiguration(.object([:]), resources: tmp, grant: grant)
        #expect(codexEnabled["mcp_servers.switchboard_memory"]["enabled"] == .bool(true))
        let codexDisabled = SwitchboardMCPServers.codexMemoryConfiguration(.object([:]), resources: tmp, grant: nil)
        #expect(codexDisabled["mcp_servers.switchboard_memory"]["enabled"] == .bool(false))

        let acpServers = SwitchboardMCPServers.externalSandboxServers(
            permissions: nil, scheduled: false, browserResources: nil, browserRoot: tmp, browserGrant: nil,
            resources: tmp, userChromeEnabled: false, userChromeGrant: nil, mailGrant: nil, memoryGrant: grant, chatDirectory: nil
        )
        #expect(acpServers[SwitchboardMCPServers.memory] != nil)
        #expect(!ProjectMCPServers.isValidName(SwitchboardMCPServers.memory))
    }
}
