import Foundation
import Testing
import AgentContract
@testable import ContextCore
@testable import ClaudeAdapter
@testable import CodexAdapter
@testable import ContextDesk

@Suite struct PlanReviewTests {
    @Test func onlyLeadingExplicitCommandEnablesReviewAndParsesArguments() {
        #expect(PlanReview.Invocation("mention /cross-review in a regular message") == nil)
        #expect(PlanReview.Invocation("/cross-review-more") == nil)
        #expect(PlanReview.Invocation("/cross-review")?.rounds == 2)
        #expect(PlanReview.Invocation("$cross-review --rounds=2 First step")?.task == "First step")
        let invocation = PlanReview.Invocation("/project:cross-review --rounds=3 Keep\nthis task")
        #expect(invocation?.rounds == 3)
        #expect(invocation?.task == "Keep\nthis task")
        #expect(invocation?.invalidOption == nil)

        let overridden = PlanReview.Invocation("/cross-review --executor=neon:x-high --reviewer=astra:high --rounds=3 Build\nmulti-line")
        #expect(overridden?.rounds == 3)
        #expect(overridden?.author == .init(model: "neon", effort: "xhigh"))
        #expect(overridden?.reviewer == .init(model: "astra", effort: "high"))
        #expect(overridden?.invalidOption == nil)
        #expect(overridden?.task == "Build\nmulti-line")

        let spaced = PlanReview.Invocation("/cross-review --author extra --reviewer opus --reviewer-effort max Draft plan")
        #expect(spaced?.author == .init(model: nil, effort: "xhigh"))
        #expect(spaced?.reviewer == .init(model: "opus", effort: "max"))
        #expect(spaced?.invalidOption == nil)
        #expect(spaced?.task == "Draft plan")

        let terminated = PlanReview.Invocation("/cross-review --reviewer=fable -- --rounds=3 Literal task")
        #expect(terminated?.rounds == 2)
        #expect(terminated?.reviewer == .init(model: "fable", effort: nil))
        #expect(terminated?.task == "--rounds=3 Literal task")

        #expect(PlanReview.Invocation("/cross-review --rounds=4 Task")?.invalidOption == "--rounds=4")
        #expect(PlanReview.Invocation("/cross-review --reviewer= Task")?.invalidOption == "--reviewer=")
        #expect(PlanReview.Invocation("/cross-review --author=neon:turbo Task")?.invalidOption == "--author=neon:turbo")
        #expect(PlanReview.Invocation("/cross-review --reviewer --rounds=3 Task")?.invalidOption == "--reviewer")
    }

    @Test func authorAndReviewerResolutionCoversAntigravityDefaultsAndOverrides() throws {
        let antigravity = AgentIntegrationFactory.antigravityProfile.connection
        let claude = AgentIntegrationFactory.claudeProfile.connection
        let codex = AgentIntegrationFactory.codexProfile.connection
        let modelsByConnection: [AgentConnectionID: [AgentModelInfo]] = [
            antigravity: [
                AgentModelInfo(id: "gemini-4-neon", displayName: "Gemini 4 Neon", efforts: ["low", "medium", "high", "xhigh"]),
                AgentModelInfo(id: "gemini-4-carbon", displayName: "Gemini 4 Carbon", efforts: ["low", "medium", "high", "xhigh"]),
                AgentModelInfo(id: "claude-opus-5-5", displayName: "Claude Opus 5.5", efforts: ["low", "medium", "high", "xhigh"])
            ],
            codex: [
                AgentModelInfo(id: "gpt-6.2-astra", displayName: "GPT-6.2 Astra", efforts: ["low", "medium", "high", "xhigh"]),
                AgentModelInfo(id: "gpt-6.2-sol", displayName: "GPT-6.2 Sol", efforts: ["low", "medium", "high", "xhigh"])
            ]
        ]
        let models: (AgentConnectionID) -> [AgentModelInfo] = { modelsByConnection[$0] ?? [] }
        let defaults: (AgentConnectionID) -> String = { $0 == antigravity ? "medium" : "medium" }

        // Defaults: Antigravity & Codex -> Fable 5.2 High; Claude -> GPT-6.2 Astra High.
        #expect(AgentIntegrationFactory.planReviewer(for: antigravity) == .init(connection: claude, model: "claude-fable-5-2", effort: "high"))
        #expect(AgentIntegrationFactory.planReviewer(for: codex) == .init(connection: claude, model: "claude-fable-5-2", effort: "high"))
        #expect(AgentIntegrationFactory.planReviewer(for: claude) == .init(connection: codex, model: "gpt-6.2-astra", effort: "high"))

        // Antigravity effort floor raises low/medium/empty to high, keeps high/xhigh, honors explicit medium.
        let bumped = try AgentIntegrationFactory.resolvePlanAuthor(
            existingChat: antigravity, currentConnection: antigravity, currentModel: "gemini-4-neon", currentEffort: "medium",
            spec: nil, defaultEffort: defaults, models: models, installed: { _ in true })
        #expect(bumped == .init(connection: antigravity, model: "gemini-4-neon", effort: "high"))

        let keptXHigh = try AgentIntegrationFactory.resolvePlanAuthor(
            existingChat: antigravity, currentConnection: antigravity, currentModel: "gemini-4-neon", currentEffort: "xhigh",
            spec: nil, defaultEffort: defaults, models: models, installed: { _ in true })
        #expect(keptXHigh == .init(connection: antigravity, model: "gemini-4-neon", effort: "xhigh"))

        let explicitMedium = try AgentIntegrationFactory.resolvePlanAuthor(
            existingChat: antigravity, currentConnection: antigravity, currentModel: "gemini-4-neon", currentEffort: "xhigh",
            spec: .init(model: "neon", effort: "medium"), defaultEffort: defaults, models: models, installed: { _ in true })
        #expect(explicitMedium == .init(connection: antigravity, model: "gemini-4-neon", effort: "medium"))

        // Existing chat keeps same-provider override and refuses switching providers.
        let sameProvider = try AgentIntegrationFactory.resolvePlanAuthor(
            existingChat: antigravity, currentConnection: antigravity, currentModel: "gemini-4-neon", currentEffort: "medium",
            spec: .init(model: "carbon", effort: "xhigh"), defaultEffort: defaults, models: models, installed: { _ in true })
        #expect(sameProvider == .init(connection: antigravity, model: "gemini-4-carbon", effort: "xhigh"))

        #expect(throws: ClientFailure.self) {
            _ = try AgentIntegrationFactory.resolvePlanAuthor(
                existingChat: antigravity, currentConnection: antigravity, currentModel: "gemini-4-neon", currentEffort: "high",
                spec: .init(model: "fable", effort: "high"), defaultEffort: defaults, models: models, installed: { _ in true })
        }

        // New chat can switch provider and bumps Antigravity default effort to high.
        let switchedToNeon = try AgentIntegrationFactory.resolvePlanAuthor(
            existingChat: nil, currentConnection: claude, currentModel: "claude-opus-5-5", currentEffort: "medium",
            spec: .init(model: "neon", effort: nil), defaultEffort: defaults, models: models, installed: { _ in true })
        #expect(switchedToNeon == .init(connection: antigravity, model: "gemini-4-neon", effort: "high"))

        let switchedToFable = try AgentIntegrationFactory.resolvePlanAuthor(
            existingChat: nil, currentConnection: antigravity, currentModel: "gemini-4-neon", currentEffort: "xhigh",
            spec: .init(model: "fable", effort: nil), defaultEffort: defaults, models: models, installed: { _ in true })
        #expect(switchedToFable == .init(connection: claude, model: "claude-fable-5-2", effort: "medium"))

        #expect(throws: ClientFailure.self) {
            _ = try AgentIntegrationFactory.resolvePlanAuthor(
                existingChat: nil, currentConnection: claude, currentModel: "claude-opus-5-5", currentEffort: "medium",
                spec: .init(model: "neon", effort: "high"), defaultEffort: defaults, models: models, installed: { $0 != antigravity })
        }
        #expect(throws: ClientFailure.self) {
            _ = try AgentIntegrationFactory.resolvePlanAuthor(
                existingChat: nil, currentConnection: antigravity, currentModel: "gemini-4-neon", currentEffort: "high",
                spec: .init(model: "neon", effort: "max"), defaultEffort: defaults, models: models, installed: { _ in true })
        }

        // Reviewer overrides: Claude Opus resolves to Claude even when Antigravity also lists it; Gemini as reviewer fails closed.
        let opusReviewer = try AgentIntegrationFactory.resolvePlanReviewer(
            for: antigravity, spec: .init(model: "claude-opus-5-5", effort: "xhigh"), models: models)
        #expect(opusReviewer == .init(connection: claude, model: "claude-opus-5-5", effort: "xhigh"))

        let astraReviewer = try AgentIntegrationFactory.resolvePlanReviewer(
            for: antigravity, spec: .init(model: "astra", effort: nil), models: models)
        #expect(astraReviewer == .init(connection: codex, model: "gpt-6.2-astra", effort: "high"))

        let effortOnly = try AgentIntegrationFactory.resolvePlanReviewer(
            for: antigravity, spec: .init(model: nil, effort: "max"), models: models)
        #expect(effortOnly == .init(connection: claude, model: "claude-fable-5-2", effort: "max"))

        #expect(throws: ClientFailure.self) {
            _ = try AgentIntegrationFactory.resolvePlanReviewer(
                for: claude, spec: .init(model: "gemini-4-neon", effort: "high"), models: models)
        }
        #expect(throws: ClientFailure.self) {
            _ = try AgentIntegrationFactory.resolvePlanReviewer(
                for: antigravity, spec: .init(model: "unknown-model", effort: "high"), models: models)
        }
    }

    @Test func claudeGenerationEffortHonorsPlanReviewEffortAndRejectsInvalidValues() {
        let context = AgentContext(connection: .appClaude, accountRevision: UUID())
        func request(recipe: AgentGenerationRequest.Recipe = .planReviewV1, effort: String?) -> AgentGenerationRequest {
            .init(source: nil, recipe: recipe, historicalInput: "fixture",
                  model: .init(context: context, model: "claude-fable-5-2", effort: effort), route: .direct, language: "en")
        }
        #expect(ClaudeIntegration.generationEffort(for: request(effort: nil)) == .high)
        #expect(ClaudeIntegration.generationEffort(for: request(effort: "")) == .high)
        #expect(ClaudeIntegration.generationEffort(for: request(effort: "xhigh")) == .xhigh)
        #expect(ClaudeIntegration.generationEffort(for: request(effort: "max")) == .max)
        #expect(ClaudeIntegration.generationEffort(for: request(effort: "turbo")) == nil)
        #expect(ClaudeIntegration.generationEffort(for: request(recipe: .chatTitleV1, effort: "xhigh")) == .low)
    }

    @Test(arguments: [AgentConnectionID.appClaude, .originalCodex])
    func isolatedReviewKeepsDirectAccountAndPayloadBoundaries(_ connection: AgentConnectionID) {
        let context = AgentContext(connection: connection, accountRevision: UUID())
        let external = AgentRoute.externalConfiguration
        let descriptor = AgentDescriptor(context: context, identityMode: .appOwnedHome,
            capabilities: [.isolatedGeneration], permissions: .init(roleProfiles: true, enforced: []), routes: [.direct, external])
        func request(route: AgentRoute = .direct, input: String = "fixture",
                     account: AgentContext? = nil) -> AgentGenerationRequest {
            .init(source: nil, recipe: .planReviewV1, historicalInput: input,
                  model: .init(context: account ?? context, model: "reviewer", effort: "high"), route: route, language: "en")
        }
        #expect(descriptor.validate(request()) == nil)
        #expect(descriptor.validate(request(route: external)) != nil)
        #expect(descriptor.validate(request(input: String(repeating: "я", count: 65_537))) == .invalidInput)
        #expect(descriptor.validate(request(account: .init(connection: connection, accountRevision: UUID()))) == .staleContext)
    }

    @MainActor @Test(arguments: [2, 3])
    func workerPublishesEachRoundAndTerminatesAfterReviewerCancellation(rounds: Int) async throws {
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let skills = root.appendingPathComponent("Skills")
        try FileManager.default.createDirectory(at: skills, withIntermediateDirectories: true)
        let bundled = skills.appendingPathComponent("cross-review")
        try FileManager.default.copyItem(at: project.appendingPathComponent(".agents/skills/cross-review"), to: bundled)
        let author = rounds == 2 ? AgentIntegrationFactory.antigravityProfile : AgentIntegrationFactory.claudeProfile
        let reviewer = try #require(AgentIntegrationFactory.planReviewer(for: author.connection))
        #expect(reviewer.model == (rounds == 2 ? "claude-fable-5-2" : "gpt-6.2-astra"))
        #expect(reviewer.effort == "high")
        let syntax = try #require(SkillSuggestions.syntax(for: author.connection.agent))
        let list = SkillSuggestions.skills(syntax, projectPath: root.path, userRoots: [], bundledReview: bundled)
        let item = try #require(list.first)
        #expect(item.name == "cross-review")
        let invocation = try #require(PlanReview.Invocation(syntax.invocation(item) + "--rounds=\(rounds) task"))
        let review = try CrossReview(invocation, reviewer: reviewer, resources: root)
        defer { review.stop() }
        var dispatched: [Int] = []
        review.start { request in
            dispatched.append(request.round)
            if rounds == 3 && request.round == rounds { throw CancellationError() }
            return CrossReview.RoundResponse(findings: "Finding \(request.round)", reviewer: reviewer.model, effort: reviewer.effort)
        }
        for number in 1...rounds {
            try Data(#"{"material":"revision"}"#.utf8).write(to: review.directory.appendingPathComponent("\(number).request"), options: .atomic)
            let result = review.directory.appendingPathComponent("\(number).result")
            let deadline = ContinuousClock.now + .seconds(5)
            while !FileManager.default.fileExists(atPath: result.path), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            let json = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: result))
            #expect(json["status"] == (rounds == 3 && number == rounds ? "failed" : "completed"))
            if json["status"] == "completed" {
                #expect(json["reviewer"] == reviewer.model)
                #expect(json["effort"] == reviewer.effort)
            }
        }
        #expect(dispatched == Array(1...rounds))
    }

    @MainActor @Test func dynamicReviewerOverrideStripsMetadataStaysStickyAndRespectsCommandLock() async throws {
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let skills = root.appendingPathComponent("Skills")
        try FileManager.default.createDirectory(at: skills, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: project.appendingPathComponent(".agents/skills/cross-review"),
                                         to: skills.appendingPathComponent("cross-review"))

        let antigravity = AgentIntegrationFactory.antigravityProfile.connection
        let codex = AgentIntegrationFactory.codexProfile.connection
        let models: (AgentConnectionID) -> [AgentModelInfo] = { connection in
            connection == codex ? [AgentModelInfo(id: "gpt-6.2-astra", displayName: "GPT-6.2 Astra", efforts: ["high", "xhigh"])] : []
        }

        // Unlocked review: round 1 overrides reviewer to Astra xhigh; round 2 omits override and stays sticky; input JSON keeps only `material`.
        let invocation = try #require(PlanReview.Invocation("/cross-review Plan"))
        let defaultReviewer = try #require(AgentIntegrationFactory.planReviewer(for: antigravity))
        let review = try CrossReview(invocation, reviewer: defaultReviewer, resources: root)
        defer { review.stop() }
        var seenInputs: [String] = []
        var resolvedPerRound: [AgentIntegrationFactory.PlanReviewer] = []
        review.start { request in
            seenInputs.append(request.input)
            let resolved = try review.resolveRoundReviewer(overrideModel: request.reviewer, overrideEffort: request.effort,
                                                           author: antigravity, models: models)
            resolvedPerRound.append(resolved)
            return CrossReview.RoundResponse(findings: "Round \(request.round) ok", reviewer: resolved.model, effort: resolved.effort)
        }
        try Data(#"{"material":"draft 1","reviewer":"astra","effort":"xhigh"}"#.utf8)
            .write(to: review.directory.appendingPathComponent("1.request"), options: .atomic)
        let firstResult = review.directory.appendingPathComponent("1.result")
        let deadline1 = ContinuousClock.now + .seconds(5)
        while !FileManager.default.fileExists(atPath: firstResult.path), ContinuousClock.now < deadline1 {
            try await Task.sleep(for: .milliseconds(25))
        }
        let json1 = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: firstResult))
        #expect(json1["status"] == "completed")
        #expect(json1["reviewer"] == "gpt-6.2-astra")
        #expect(json1["effort"] == "xhigh")

        try Data(#"{"material":"draft 2"}"#.utf8)
            .write(to: review.directory.appendingPathComponent("2.request"), options: .atomic)
        let secondResult = review.directory.appendingPathComponent("2.result")
        let deadline2 = ContinuousClock.now + .seconds(5)
        while !FileManager.default.fileExists(atPath: secondResult.path), ContinuousClock.now < deadline2 {
            try await Task.sleep(for: .milliseconds(25))
        }
        let json2 = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: secondResult))
        #expect(json2["status"] == "completed")
        #expect(json2["reviewer"] == "gpt-6.2-astra")
        #expect(json2["effort"] == "xhigh")
        #expect(seenInputs == [#"{"material":"draft 1"}"#, #"{"material":"draft 2"}"#])
        #expect(resolvedPerRound == [.init(connection: codex, model: "gpt-6.2-astra", effort: "xhigh"),
                                     .init(connection: codex, model: "gpt-6.2-astra", effort: "xhigh")])

        // Locked reviewer refuses a conflicting override in review_plan.
        let locked = try CrossReview(invocation, reviewer: defaultReviewer, resources: root,
                                     reviewerModelLocked: true, reviewerEffortLocked: true)
        defer { locked.stop() }
        #expect(throws: ClientFailure.self) {
            _ = try locked.resolveRoundReviewer(overrideModel: "astra", overrideEffort: "high", author: antigravity, models: models)
        }
        let matching = try locked.resolveRoundReviewer(overrideModel: "fable", overrideEffort: "high", author: antigravity, models: models)
        #expect(matching == defaultReviewer)
    }

    @MainActor @Test func stopPreservesDurableArtifactsAndResumeSeedsCompletedRounds() async throws {
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let artifactsRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: artifactsRoot)
        }
        let skills = root.appendingPathComponent("Skills")
        try FileManager.default.createDirectory(at: skills, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: project.appendingPathComponent(".agents/skills/cross-review"),
                                         to: skills.appendingPathComponent("cross-review"))

        let author = AgentIntegrationFactory.antigravityProfile.connection
        let reviewer = try #require(AgentIntegrationFactory.planReviewer(for: author))
        let invocation = try #require(PlanReview.Invocation("/cross-review Durable tracker"))
        var state = CrossReviewState.start(
            task: invocation.task, totalRounds: 2, authorModel: "gemini-4-neon", authorEffort: "high",
            reviewerModel: reviewer.model, reviewerEffort: reviewer.effort,
            reviewerModelLocked: false, reviewerEffortLocked: false
        )
        let chatID = "chat-durable-test"
        let first = try CrossReview(invocation, reviewer: reviewer, resources: root,
                                    reviewID: state.id, chatID: chatID, artifactsRoot: artifactsRoot)
        var capturedRequest: CrossReview.RoundRequest?
        first.start { request in
            capturedRequest = request
            return CrossReview.RoundResponse(findings: "Round 1 finding", reviewer: reviewer.model, effort: reviewer.effort)
        }
        try Data(#"{"material":"draft 1","summary":"Prepared draft 1","feedback_summary":"n/a"}"#.utf8)
            .write(to: first.directory.appendingPathComponent("1.request"), options: .atomic)
        let result1 = first.directory.appendingPathComponent("1.result")
        let deadline = ContinuousClock.now + .seconds(5)
        while !FileManager.default.fileExists(atPath: result1.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(capturedRequest?.input == #"{"material":"draft 1"}"#)
        #expect(capturedRequest?.summary == "Prepared draft 1")
        state.markDraftSubmitted(round: 1, material: "draft 1", explicitSummary: "Prepared draft 1",
                                 explicitFeedbackSummary: nil, reviewerModel: reviewer.model,
                                 reviewerEffort: reviewer.effort, requestArtifact: "1.request")
        state.markReviewCompleted(round: 1, reviewerModel: reviewer.model, reviewerEffort: reviewer.effort,
                                  findings: "Round 1 finding", resultArtifact: "1.result")

        // Stopping revokes ephemeral directory but keeps durable artifacts.
        let ephemeralPath = first.directory.path
        first.stop()
        #expect(!FileManager.default.fileExists(atPath: ephemeralPath))
        let durableFolder = CrossReview.artifactsFolder(chatID: chatID, reviewID: state.id, root: artifactsRoot)
        #expect(FileManager.default.fileExists(atPath: durableFolder.appendingPathComponent("1.request").path))
        #expect(FileManager.default.fileExists(atPath: durableFolder.appendingPathComponent("1.result").path))

        // Resuming pre-seeds round 1 in the new ephemeral folder and starts waiting at round 2.
        state.markInterrupted(reason: "Stopped by user")
        state.prepareResume()
        let resumed = try CrossReview(invocation, reviewer: reviewer, resources: root,
                                      reviewID: state.id, chatID: chatID, resuming: state, artifactsRoot: artifactsRoot)
        defer { resumed.stop() }
        #expect(resumed.startRound == 2)
        #expect(FileManager.default.fileExists(atPath: resumed.directory.appendingPathComponent("1.result").path))
        #expect(resumed.prompt.contains("Round 1 finding"))
    }

    @Test func emptyReviewIsNotAccepted() throws {
        #expect(try PlanReview.findings(#"{"findings": "  Verify the rollback path.  "}"#) == "Verify the rollback path.")
        #expect(throws: AgentOperationFailure.self) { try PlanReview.findings(#"{"findings": "  "}"#) }
    }

    @Test func generationTimeoutsAndLimitMessagesMatchPlanReviewBudget() {
        #expect(ClaudeIntegration.generationTimeout(for: .planReviewV1) == 600)
        #expect(ClaudeIntegration.generationTimeout(for: .archiveSummaryV1) == 180)
        #expect(ClaudeIntegration.generationTimeout(for: .contextHandoffV1) == 180)
        #expect(ClaudeIntegration.generationTimeout(for: .chatTitleV1) == 30)

        #expect(CodexIntegration.generationTimeout(for: .planReviewV1) == .seconds(600))
        #expect(CodexIntegration.generationTimeout(for: .archiveSummaryV1) == .seconds(180))
        #expect(CodexIntegration.generationTimeout(for: .chatTitleV1) == .seconds(30))

        let config = CodexClient.chatDirectoryConfiguration(.object([:]), arguments: ["server.py"])
        #expect(config["mcp_servers.switchboard_chats"]["tool_timeout_sec"] == .number(90))

        let timeoutEN = ClaudeGenerationRunner.limitMessage(for: .timedOut, language: .english)
        let timeoutRU = ClaudeGenerationRunner.limitMessage(for: .timedOut, language: .russian)
        let sizeEN = ClaudeGenerationRunner.limitMessage(for: .outputTooLarge, language: .english)
        let sizeRU = ClaudeGenerationRunner.limitMessage(for: .outputTooLarge, language: .russian)
        #expect(timeoutEN != sizeEN)
        #expect(timeoutRU != sizeRU)
        #expect(!timeoutEN.localizedCaseInsensitiveContains("summary"))
        #expect(!sizeEN.localizedCaseInsensitiveContains("summary"))
        #expect(!timeoutRU.localizedCaseInsensitiveContains("итог"))
        #expect(!sizeRU.localizedCaseInsensitiveContains("итог"))
    }

    @MainActor @Test func asyncWakeupQueuesOncePerRoundKeepsAliveAcrossTurnsAndRevokesOnFailure() async throws {
        let projectRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let artifactsRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: artifactsRoot)
        }
        let skills = root.appendingPathComponent("Skills")
        try FileManager.default.createDirectory(at: skills, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: projectRoot.appendingPathComponent(".agents/skills/cross-review"),
                                         to: skills.appendingPathComponent("cross-review"))

        // Verify across all 3 providers (Antigravity, Claude, Codex) — Invariant 14.
        let providers: [AgentConnectionID] = [
            AgentIntegrationFactory.antigravityProfile.connection,
            AgentIntegrationFactory.claudeProfile.connection,
            AgentIntegrationFactory.codexProfile.connection,
        ]
        for author in providers {
            let model = DeskModel()
            let project = Project(path: root.path)
            let chatID = "chat-\(author.agent.rawValue)"
            let reviewer = try #require(AgentIntegrationFactory.planReviewer(for: author))
            let invocation = try #require(PlanReview.Invocation("/cross-review --rounds=2 Async wakeup test"))
            let reviewState = CrossReviewState.start(
                task: invocation.task, totalRounds: 2, authorModel: "author-override", authorEffort: "xhigh",
                reviewerModel: reviewer.model, reviewerEffort: reviewer.effort,
                reviewerModelLocked: false, reviewerEffortLocked: false
            )
            var chat = Chat(session: .init(connection: author, nativeID: "native-\(chatID)"), projectID: project.id, title: "Test", model: "default-model")
            chat.id = chatID
            chat.crossReview = reviewState
            model.state.projects = [project]
            model.state.chats = [chat]

            let review = try CrossReview(invocation, reviewer: reviewer, resources: root,
                                         authorModel: "author-override", authorEffort: "xhigh",
                                         reviewID: reviewState.id, chatID: chatID, artifactsRoot: artifactsRoot)
            defer { model.stopCrossReview(chatID) }
            model.crossReviews[chatID] = review

            // Before submission: turn end should NOT keep review alive.
            #expect(model.shouldKeepCrossReviewAliveAfterTurnEnd(chatID: chatID, outcome: .completed, hasError: false) == false)
            #expect(model.hasInFlightCrossReview == false)

            // After submitting 1.request on disk: keep alive across clean turn end and block auto-restart.
            try Data(#"{"material":"draft 1"}"#.utf8).write(to: review.directory.appendingPathComponent("1.request"), options: .atomic)
            #expect(model.shouldKeepCrossReviewAliveAfterTurnEnd(chatID: chatID, outcome: .completed, hasError: false) == true)
            #expect(model.shouldKeepCrossReviewAliveAfterTurnEnd(chatID: chatID, outcome: .cancelled, hasError: false) == false)
            #expect(model.hasInFlightCrossReview == true)

            // Round 1 finishes -> queues exactly one wakeup preserving authorModel/authorEffort (idempotent on duplicate call).
            let response1 = CrossReview.RoundResponse(findings: "Round 1 finding", reviewer: reviewer.model, effort: reviewer.effort)
            model.handleCrossReviewRoundFinished(chatID: chatID, review: review, round: 1, outcome: .completed(response1))
            model.handleCrossReviewRoundFinished(chatID: chatID, review: review, round: 1, outcome: .completed(response1))
            let queuedAfterR1 = model.queuedMessages.filter { $0.threadID == chatID }
            #expect(queuedAfterR1.count == 1)
            #expect(queuedAfterR1[0].id == reviewState.wakeLocalID(for: 1))
            #expect(queuedAfterR1[0].model == "author-override")
            #expect(queuedAfterR1[0].effort == "xhigh")
            #expect(queuedAfterR1[0].text.contains("Round 1 finding"))
            #expect(model.chat(chatID)?.crossReview?.deliveredWakeRounds == [1])
            #expect(model.crossReviews[chatID] === review)

            // Round 2 fails -> queues one failure wakeup and immediately revokes `review_plan` folder (Invariant 13).
            let ephemeralPath = review.directory.path
            model.handleCrossReviewRoundFinished(chatID: chatID, review: review, round: 2, outcome: .failed("Reviewer timed out"))
            model.handleCrossReviewRoundFinished(chatID: chatID, review: review, round: 2, outcome: .failed("Reviewer timed out"))
            let queuedAfterR2 = model.queuedMessages.filter { $0.threadID == chatID }
            #expect(queuedAfterR2.count == 2)
            #expect(queuedAfterR2[1].id == reviewState.wakeLocalID(for: 2))
            #expect(queuedAfterR2[1].text.contains("Reviewer timed out"))
            #expect(model.crossReviews[chatID] == nil)
            #expect(!FileManager.default.fileExists(atPath: ephemeralPath))
            #expect(model.chat(chatID)?.crossReview?.status == .failed)
        }
    }
}
