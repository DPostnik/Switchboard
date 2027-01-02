import Foundation
import Testing
import TestSupport
import AgentContract
@testable import AppCore
@testable import ClaudeAdapter
@testable import CodexAdapter
@testable import AppUI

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

        let single = PlanReview.Invocation("/cross-review --rounds=1 Task")
        #expect(single?.rounds == 1)
        #expect(single?.invalidOption == nil)
        #expect(PlanReview.Invocation("/cross-review --rounds=0 Task")?.invalidOption == "--rounds=0")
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
        #expect(AgentIntegrationFactory.planReview.defaultReviewer(for: antigravity) == .init(connection: claude, model: "claude-fable-5-2", effort: "high"))
        #expect(AgentIntegrationFactory.planReview.defaultReviewer(for: codex) == .init(connection: claude, model: "claude-fable-5-2", effort: "high"))
        #expect(AgentIntegrationFactory.planReview.defaultReviewer(for: claude) == .init(connection: codex, model: "gpt-6.2-astra", effort: "high"))

        // Antigravity effort floor raises low/medium/empty to high, keeps high/xhigh, honors explicit medium.
        let bumped = try AgentIntegrationFactory.planReview.resolveAuthor(
            existingChat: antigravity, currentConnection: antigravity, currentModel: "gemini-4-neon", currentEffort: "medium",
            spec: nil, defaultEffort: defaults, models: models, installed: { _ in true })
        #expect(bumped == .init(connection: antigravity, model: "gemini-4-neon", effort: "high"))

        let keptXHigh = try AgentIntegrationFactory.planReview.resolveAuthor(
            existingChat: antigravity, currentConnection: antigravity, currentModel: "gemini-4-neon", currentEffort: "xhigh",
            spec: nil, defaultEffort: defaults, models: models, installed: { _ in true })
        #expect(keptXHigh == .init(connection: antigravity, model: "gemini-4-neon", effort: "xhigh"))

        let explicitMedium = try AgentIntegrationFactory.planReview.resolveAuthor(
            existingChat: antigravity, currentConnection: antigravity, currentModel: "gemini-4-neon", currentEffort: "xhigh",
            spec: .init(model: "neon", effort: "medium"), defaultEffort: defaults, models: models, installed: { _ in true })
        #expect(explicitMedium == .init(connection: antigravity, model: "gemini-4-neon", effort: "medium"))

        // Existing chat keeps same-provider override and refuses switching providers.
        let sameProvider = try AgentIntegrationFactory.planReview.resolveAuthor(
            existingChat: antigravity, currentConnection: antigravity, currentModel: "gemini-4-neon", currentEffort: "medium",
            spec: .init(model: "carbon", effort: "xhigh"), defaultEffort: defaults, models: models, installed: { _ in true })
        #expect(sameProvider == .init(connection: antigravity, model: "gemini-4-carbon", effort: "xhigh"))

        #expect(throws: ClientFailure.self) {
            _ = try AgentIntegrationFactory.planReview.resolveAuthor(
                existingChat: antigravity, currentConnection: antigravity, currentModel: "gemini-4-neon", currentEffort: "high",
                spec: .init(model: "fable", effort: "high"), defaultEffort: defaults, models: models, installed: { _ in true })
        }

        // New chat can switch provider and bumps Antigravity default effort to high.
        let switchedToNeon = try AgentIntegrationFactory.planReview.resolveAuthor(
            existingChat: nil, currentConnection: claude, currentModel: "claude-opus-5-5", currentEffort: "medium",
            spec: .init(model: "neon", effort: nil), defaultEffort: defaults, models: models, installed: { _ in true })
        #expect(switchedToNeon == .init(connection: antigravity, model: "gemini-4-neon", effort: "high"))

        let switchedToFable = try AgentIntegrationFactory.planReview.resolveAuthor(
            existingChat: nil, currentConnection: antigravity, currentModel: "gemini-4-neon", currentEffort: "xhigh",
            spec: .init(model: "fable", effort: nil), defaultEffort: defaults, models: models, installed: { _ in true })
        #expect(switchedToFable == .init(connection: claude, model: "claude-fable-5-2", effort: "medium"))

        #expect(throws: ClientFailure.self) {
            _ = try AgentIntegrationFactory.planReview.resolveAuthor(
                existingChat: nil, currentConnection: claude, currentModel: "claude-opus-5-5", currentEffort: "medium",
                spec: .init(model: "neon", effort: "high"), defaultEffort: defaults, models: models, installed: { $0 != antigravity })
        }
        #expect(throws: ClientFailure.self) {
            _ = try AgentIntegrationFactory.planReview.resolveAuthor(
                existingChat: nil, currentConnection: antigravity, currentModel: "gemini-4-neon", currentEffort: "high",
                spec: .init(model: "neon", effort: "max"), defaultEffort: defaults, models: models, installed: { _ in true })
        }

        // Reviewer overrides: Claude Opus resolves to Claude even when Antigravity also lists it.
        let opusReviewer = try AgentIntegrationFactory.planReview.resolveReviewer(
            for: antigravity, spec: .init(model: "claude-opus-5-5", effort: "xhigh"), models: models)
        #expect(opusReviewer == .init(connection: claude, model: "claude-opus-5-5", effort: "xhigh"))
        let opusAliasReviewer = try AgentIntegrationFactory.planReview.resolveReviewer(
            for: antigravity, spec: .init(model: "opus", effort: "high"), models: models)
        #expect(opusAliasReviewer == .init(connection: claude, model: "claude-opus-5-6", effort: "high"))

        let astraReviewer = try AgentIntegrationFactory.planReview.resolveReviewer(
            for: antigravity, spec: .init(model: "astra", effort: nil), models: models)
        #expect(astraReviewer == .init(connection: codex, model: "gpt-6.2-astra", effort: "high"))

        let effortOnly = try AgentIntegrationFactory.planReview.resolveReviewer(
            for: antigravity, spec: .init(model: nil, effort: "max"), models: models)
        #expect(effortOnly == .init(connection: claude, model: "claude-fable-5-2", effort: "max"))

        for (raw, effort) in [("gemini-4-neon", "high"), ("neon", nil), ("gemini", "high")] {
            let geminiReviewer = try AgentIntegrationFactory.planReview.resolveReviewer(
                for: claude, spec: .init(model: raw, effort: effort), models: models)
            #expect(geminiReviewer == .init(connection: antigravity, model: "gemini-4-neon", effort: "high"))
        }
        #expect(throws: ClientFailure.self) {
            _ = try AgentIntegrationFactory.planReview.resolveReviewer(
                for: claude, spec: .init(model: "neon", effort: "max"), models: models)
        }
        #expect(throws: ClientFailure.self) {
            _ = try AgentIntegrationFactory.planReview.resolveReviewer(
                for: antigravity, spec: .init(model: "unknown-model", effort: "high"), models: models)
        }
    }

    /// The registered providers against the contract a new one must meet.
    @Test func registeredProvidersAreCompleteAndDoNotConflict() throws {
        let directory = AgentIntegrationFactory.planReview
        #expect(directory.providers.map(\.connection) == AgentIntegrationFactory.profiles.filter { !$0.legacy }.map(\.connection))
        var owners: [String: String] = [:]
        for provider in directory.providers {
            #expect(provider.defaultReviewer.connection != provider.connection)
            #expect(directory.providers.contains { $0.connection == provider.defaultReviewer.connection })
            #expect(!provider.names.isEmpty && !provider.examples.isEmpty && provider.examples.allSatisfy { provider.aliases[$0] != nil })
            for name in provider.names { #expect(owners.updateValue(provider.name, forKey: name + "/") == nil, "\(name) names two providers") }
            for (alias, model) in provider.aliases {
                #expect(alias == alias.lowercased())
                #expect(owners.updateValue(provider.name, forKey: alias) == nil, "\(alias) names models of two providers")
                #expect(try directory.resolveReviewer(for: provider.connection, spec: .init(model: alias), models: { _ in [] })
                    == .init(connection: provider.connection, model: model))
            }
        }
    }

    /// One more provider value is enough: nothing else names providers.
    @Test func anUnknownProviderJoinsWithItsOwnValueOnly() throws {
        let fourth = AgentConnectionID(agent: AgentID(rawValue: "fourth"), id: UUID())
        let provider = PlanReviewProvider(connection: fourth, name: "Fourth", defaultReviewer: .init(connection: .appClaude, model: "claude-fable-5-2"),
                                          names: ["fourth"], aliases: ["quark": "fourth-quark"], examples: ["quark"], modelPrefix: "fourth-",
                                          fallbackEfforts: ["high"], titles: ["fourth-quark": "Fourth Quark"])
        let directory = PlanReviewDirectory(providers: AgentIntegrationFactory.planReview.providers + [provider])
        func reviewer(_ raw: String, effort: String? = nil) throws -> PlanReviewer {
            try directory.resolveReviewer(for: .appClaude, spec: .init(model: raw, effort: effort), models: { _ in [] })
        }
        for raw in ["quark", "fourth/quark", "fourth-quark"] { #expect(try reviewer(raw) == .init(connection: fourth, model: "fourth-quark")) }
        #expect(throws: ClientFailure.self) { try reviewer("quark", effort: "max") }
        #expect(try reviewer("neon").model == "gemini-4-neon")
        #expect(directory.defaultReviewer(for: fourth)?.model == "claude-fable-5-2" && directory.title(of: "fourth-quark") == "Fourth Quark")
        do { _ = try reviewer("nothing"); Issue.record("Expected an unknown model") } catch { #expect(error.localizedDescription.contains("quark")) }
        #expect(throws: ClientFailure.self) {
            try AgentIntegrationFactory.planReview.resolveReviewer(for: .appClaude, spec: .init(model: "quark"), models: { _ in [] })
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

    @Test(arguments: [AgentConnectionID.appClaude, .originalCodex, AgentIntegrationFactory.antigravityProfile.connection])
    func isolatedReviewKeepsDirectAccountAndPayloadBoundaries(_ connection: AgentConnectionID) {
        let context = AgentContext(connection: connection, accountRevision: UUID())
        let external = AgentRoute.externalConfiguration
        let descriptor = AgentDescriptor(context: context, identityMode: .appOwnedHome,
            capabilities: [.planReview], permissions: .init(roleProfiles: true, enforced: []), routes: [.direct, external])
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

    @MainActor @Test(arguments: [1, 2, 3])
    func workerPublishesEachRoundAndTerminatesAfterReviewerCancellation(rounds: Int) async throws {
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let skills = root.appendingPathComponent("Skills")
        try FileManager.default.createDirectory(at: skills, withIntermediateDirectories: true)
        let bundled = skills.appendingPathComponent("cross-review")
        try FileManager.default.copyItem(at: project.appendingPathComponent(".agents/skills/cross-review"), to: bundled)
        let author = rounds == 2 ? AgentIntegrationFactory.antigravityProfile : AgentIntegrationFactory.claudeProfile
        let reviewer = try #require(AgentIntegrationFactory.planReview.defaultReviewer(for: author.connection))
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
        let defaultReviewer = try #require(AgentIntegrationFactory.planReview.defaultReviewer(for: antigravity))
        let review = try CrossReview(invocation, reviewer: defaultReviewer, resources: root)
        defer { review.stop() }
        var seenInputs: [String] = []
        var resolvedPerRound: [PlanReviewer] = []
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
        let reviewer = try #require(AgentIntegrationFactory.planReview.defaultReviewer(for: author))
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
            let model = WorkspaceModel()
            let project = Project(path: root.path)
            let chatID = "chat-\(author.agent.rawValue)"
            let reviewer = try #require(AgentIntegrationFactory.planReview.defaultReviewer(for: author))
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

    @Test func startCrossReviewToolValidatesDeduplicatesAndRejectsDuringActiveReview() throws {
        let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = repoRoot.appendingPathComponent("ChatDirectoryRuntime/server.py")
        let inbox = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let activeDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: activeDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: inbox)
            try? FileManager.default.removeItem(at: activeDir)
        }

        func callServer(args: [String], requests: [[String: Any]]) throws -> [[String: Any]] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = ["-I", script.path] + args
            let input = Pipe(), output = Pipe()
            process.standardInput = input
            process.standardOutput = output
            try process.run()
            for req in requests {
                input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: req) + Data("\n".utf8))
            }
            try input.fileHandleForWriting.close()
            process.waitUntilExit()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            return try String(decoding: data, as: UTF8.self)
                .split(separator: "\n")
                .compactMap { try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        }

        // Without --cross-review-inbox, start_cross_review is not exposed.
        let withoutFlag = try callServer(
            args: ["--chat", "c1"],
            requests: [
                ["jsonrpc": "2.0", "id": 1, "method": "tools/list"],
                ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "start_cross_review", "arguments": [:]]],
            ]
        )
        let toolsNoFlag = ((withoutFlag[0]["result"] as? [String: Any])?["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
        #expect(!toolsNoFlag.contains("start_cross_review"))
        #expect(((withoutFlag[1]["result"] as? [String: Any])?["isError"] as? Bool) == true)

        // With --cross-review-inbox: first call writes request, second call deduplicates, invalid args fail.
        let replies = try callServer(
            args: ["--chat", "c1", "--cross-review-inbox", inbox.path],
            requests: [
                ["jsonrpc": "2.0", "id": 1, "method": "tools/list"],
                ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": [
                    "name": "start_cross_review",
                    "arguments": ["task": "Audit auth", "rounds": 3, "reviewer": "opus", "reviewer_effort": "xhigh"]
                ]],
                ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": [
                    "name": "start_cross_review",
                    "arguments": ["task": "Second call"]
                ]],
                ["jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": [
                    "name": "start_cross_review",
                    "arguments": ["rounds": 4]
                ]],
                ["jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": [
                    "name": "start_cross_review",
                    "arguments": ["reviewer": "opus --author=sol"]
                ]],
            ]
        )
        let listedNames = ((replies[0]["result"] as? [String: Any])?["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
        #expect(listedNames.contains("start_cross_review"))

        func decodeResult(_ reply: [String: Any]) throws -> [String: Any] {
            let result = try #require(reply["result"] as? [String: Any])
            let content = try #require((result["content"] as? [[String: Any]])?.first)
            let text = try #require(content["text"] as? String)
            return try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        }

        let first = try decodeResult(replies[1])
        #expect(first["requested"] as? Bool == true)
        #expect(first["status"] as? String == "queued_for_turn_end")
        #expect(first["rounds"] as? Int == 3)
        #expect(first["reviewer"] as? String == "opus")

        let second = try decodeResult(replies[2])
        #expect(second["requested"] as? Bool == false)
        #expect(second["alreadyRequested"] as? Bool == true)
        #expect(second["status"] as? String == "already_queued")

        #expect(((replies[3]["result"] as? [String: Any])?["isError"] as? Bool) == true)
        #expect(((replies[4]["result"] as? [String: Any])?["isError"] as? Bool) == true)

        // A single round is accepted; the values just outside 1...3 are not.
        let bounds = try callServer(
            args: ["--chat", "c3", "--cross-review-inbox", inbox.path],
            requests: [
                ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "start_cross_review", "arguments": ["rounds": 0]]],
                ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "start_cross_review", "arguments": ["rounds": 4]]],
                ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "start_cross_review", "arguments": ["rounds": 1]]],
            ]
        )
        for reply in bounds.prefix(2) {
            let result = try #require(reply["result"] as? [String: Any])
            #expect(result["isError"] as? Bool == true)
            let message = ((result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
            #expect(message.contains("rounds must be 1, 2, or 3"))
        }
        let single = try decodeResult(bounds[2])
        #expect(single["requested"] as? Bool == true)
        #expect(single["rounds"] as? Int == 1)

        // A one-round review accepts round 1 and refuses round 2.
        let oneRound = try callServer(
            args: ["--chat", "c4", "--plan-review", activeDir.path, "--plan-review-rounds", "1"],
            requests: [
                ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "review_plan", "arguments": ["round": 1, "material": "Plan"]]],
                ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "review_plan", "arguments": ["round": 2, "material": "Plan"]]],
            ]
        )
        let submitted = try decodeResult(oneRound[0])
        #expect(submitted["status"] as? String == "pending")
        #expect(submitted["round"] as? Int == 1)
        let refused = try #require(oneRound[1]["result"] as? [String: Any])
        #expect(refused["isError"] as? Bool == true)
        #expect(((refused["content"] as? [[String: Any]])?.first?["text"] as? String)?.contains("Invalid review round") == true)

        // When --plan-review is active, start_cross_review refuses and directs the agent to review_plan.
        let duringActive = try callServer(
            args: ["--chat", "c2", "--cross-review-inbox", inbox.path, "--plan-review", activeDir.path],
            requests: [
                ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "start_cross_review", "arguments": [:]]]
            ]
        )
        let activeResult = try #require(duringActive[0]["result"] as? [String: Any])
        #expect(activeResult["isError"] as? Bool == true)
        let activeError = ((activeResult["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        #expect(activeError.contains("review_plan"))
    }

    @MainActor @Test func workspaceModelProcessesDeduplicatesAndDiscardsAgentCrossReviewRequests() throws {
        let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = repoRoot.appendingPathComponent("ChatDirectoryRuntime/server.py")
        let inbox = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: inbox) }

        let providers: [AgentConnectionID] = [
            AgentIntegrationFactory.antigravityProfile.connection,
            AgentIntegrationFactory.claudeProfile.connection,
            AgentIntegrationFactory.codexProfile.connection,
        ]
        for author in providers {
            let model = WorkspaceModel()
            model.crossReviewRequestDirectory = inbox
            let project = Project(path: "/tmp/demo-\(author.agent.rawValue)")
            let chatID = "chat-agent-\(author.agent.rawValue)"
            var chat = Chat(session: .init(connection: author, nativeID: "native-\(chatID)"), projectID: project.id, title: "Test", model: "default-model")
            chat.id = chatID
            var searchChat = Chat(session: .init(connection: author, nativeID: "native-search-\(chatID)"), projectID: project.id, title: "Search", model: "default-model")
            searchChat.id = "search-\(chatID)"
            searchChat.chatSearch = true
            model.state.projects = [project]
            model.state.chats = [chat, searchChat]

            // Interactive chat gets --cross-review-inbox; scheduled and chat-search do not.
            let interactiveArgs = try #require(model.chatDirectoryArguments(for: chatID, scheduled: false, script: script))
            #expect(interactiveArgs.contains(ChatDirectory.Flag.crossReviewInbox))
            let scheduledArgs = try #require(model.chatDirectoryArguments(for: chatID, scheduled: true, script: script))
            #expect(!scheduledArgs.contains(ChatDirectory.Flag.crossReviewInbox))
            let searchArgs = try #require(model.chatDirectoryArguments(for: searchChat.id, scheduled: false, script: script))
            #expect(!searchArgs.contains(ChatDirectory.Flag.crossReviewInbox))

            // A send in flight holds the queue: `queueContinuation` records the message without attempting network delivery.
            model.runs[chatID] = ChatRunState(sending: true)
            let req1 = CrossReviewRequest(id: "r1-\(author.agent.rawValue)", sourceChatID: chatID, task: "Review architecture", rounds: 3, reviewer: "opus", reviewerEffort: "high")
            let req2 = CrossReviewRequest(id: "r2-\(author.agent.rawValue)", sourceChatID: chatID, task: "Duplicate", rounds: 2)
            try CrossReviewRequestInbox.write(req1, directory: inbox)
            try CrossReviewRequestInbox.write(req2, directory: inbox)

            model.processCrossReviewRequests(for: chatID)
            let queued = model.queuedMessages.filter { $0.threadID == chatID }
            #expect(queued.count == 1)
            #expect(queued[0].id == req1.queueLocalID)
            #expect(queued[0].text == "/cross-review --rounds=3 --reviewer=opus --reviewer-effort=high -- Review architecture")
            #expect(CrossReviewRequestInbox.load(state: model.state, chatID: chatID, directory: inbox).isEmpty)

            // User's own queued message survives `discardCrossReviewRequests`, while the cross-review request is removed.
            model.state.queuedMessages = model.queuedMessages + [
                QueuedMessage(id: "local-user:keep", threadID: chatID, projectID: project.id, text: "Keep me", model: "default-model", effort: "high")
            ]
            let req3 = CrossReviewRequest(id: "r3-\(author.agent.rawValue)", sourceChatID: chatID, task: "Cancelled", rounds: 2)
            try CrossReviewRequestInbox.write(req3, directory: inbox)
            model.discardCrossReviewRequests(for: chatID)
            #expect(model.queuedMessages.filter { $0.threadID == chatID }.map(\.id) == ["local-user:keep"])
            #expect(CrossReviewRequestInbox.load(state: model.state, chatID: chatID, directory: inbox).isEmpty)

            // Launch normalization clears orphaned pre-crash request files.
            let orphan = CrossReviewRequest(id: "orphan-\(author.agent.rawValue)", sourceChatID: chatID, task: "Stale", rounds: 2)
            try CrossReviewRequestInbox.write(orphan, directory: inbox)
            model.normalizeInterruptedCrossReviewsOnLaunch()
            #expect(CrossReviewRequestInbox.load(state: model.state, directory: inbox).isEmpty)
        }
    }

    @MainActor @Test func aCrossReviewRequestWaitsForACleanTurnEnd() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("state.sqlite")), summaryResources: nil)
        let inbox = root.appendingPathComponent("requests", isDirectory: true)
        model.crossReviewRequestDirectory = inbox
        model.codingWorkerInboxRoot = root.appendingPathComponent("coding-workers", isDirectory: true)
        let project = Project(path: root.path)
        let chat = Chat(session: .init(connection: .appClaude, nativeID: UUID().uuidString), projectID: project.id, title: "Test", model: "m")
        model.state.projects = [project]; model.state.chats = [chat]; model.claudeConnected = true
        func files() -> [CrossReviewRequest] { CrossReviewRequestInbox.load(state: model.state, chatID: chat.id, directory: inbox) }

        // The two-second poll during the turn leaves the file, and a turn that the user stopped discards it even when it ends as completed.
        try CrossReviewRequestInbox.write(CrossReviewRequest(id: "r1", sourceChatID: chat.id, task: "Review", rounds: 2), directory: inbox)
        model.runs[chat.id] = ChatRunState(running: true, turnID: "t1")
        model.processCrossReviewRequests()
        #expect(files().count == 1 && model.queuedMessages.isEmpty)
        model.runs[chat.id]?.stopRequested = true
        model.finishActiveTurn(threadID: chat.id, turnID: "t1", status: .completed, hasError: false)
        #expect(files().isEmpty && model.queuedMessages.isEmpty)

        try CrossReviewRequestInbox.write(CrossReviewRequest(id: "r2", sourceChatID: chat.id, task: "Review", rounds: 2), directory: inbox)
        model.runs[chat.id] = ChatRunState(running: true, turnID: "t2")
        model.processCrossReviewRequests()
        #expect(files().count == 1)
        model.finishActiveTurn(threadID: chat.id, turnID: "t2", status: .completed, hasError: false)
        #expect(files().isEmpty && model.queuedMessages.count == 1)
        model.stopTurnChecks()
    }

    @Test func reviewerInstructionsCoverFivePlanningChecklistGates() {
        for phrase in [
            "working end-to-end user flow",
            "wait and gather data",
            "end-to-end user scenario gaps",
            "waiting state has a timeout or recovery exit",
            "compact layout, overflow, click count",
            "blast radius"
        ] {
            #expect(PlanReview.instructions.contains(phrase), "Missing reviewer checklist gate: \(phrase)")
        }
    }

    @Test func readOnlyToolsModeAddsBoundedAccessToTheSharedChecks() {
        let closed = PlanReview.instructions(readOnlyTools: false), open = PlanReview.instructions(readOnlyTools: true)
        #expect(PlanReview.instructions == closed)
        #expect(!closed.contains("read-only access") && !closed.contains("list_backlog"))
        for phrase in ["mixes unrelated tasks", "not a rigid file count", "what happens to the next item", "producer and consumer", "isBusy predicates"] {
            #expect(closed.contains(phrase) && open.contains(phrase), "Missing reviewer check: \(phrase)")
        }
        #expect(PlanReview.maxReadOnlyTurns == 15)
        for phrase in ["read-only access to the project root", "at most 15 tool turns", "guides/permissions/", "protected-paths.json",
                       "1-2 targeted greps", "list_backlog", "Do not scan the whole repository, edit files or run commands"] {
            #expect(open.contains(phrase), "Missing read-only tools rule: \(phrase)")
        }
    }

    @Test(arguments: [(AppLanguage.english, "Write in English."), (.russian, "Write in Russian.")])
    func plainTextInstructionsForbidToolsOnlyWithoutReadOnlyAccess(_ language: AppLanguage, _ line: String) {
        let closed = PlanReview.plainTextInstructions(language: language)
        let open = PlanReview.plainTextInstructions(language: language, readOnlyTools: true)
        #expect(closed == PlanReview.plainTextInstructions(language: language, readOnlyTools: false))
        #expect(closed.hasPrefix(PlanReview.instructions(readOnlyTools: false)) && closed.contains("Do not call any tools"))
        #expect(open.hasPrefix(PlanReview.instructions(readOnlyTools: true)) && !open.contains("Do not call any tools"))
        #expect(open.contains("Do not search the web or spawn subagents."))
        #expect(open.contains("under 20 read_file calls total"))
        for text in [closed, open] { #expect(text.contains("at most 3000 words") && text.hasSuffix(line)) }
    }

    @MainActor @Test func reviewerProjectAccessUsesTheChatFolderAndAReadOnlyBacklogServer() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let script = root.appendingPathComponent("server.py")
        try Data().write(to: script)
        let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("store.sqlite")))
        let project = Project(path: root.path)
        let chat = Chat(id: "author", projectID: project.id, title: "Author", model: "")
        model.state.projects = [project]; model.state.chats = [chat]
        let access = try #require(model.planReviewProjectAccess(chatID: chat.id, script: script))
        #expect(access.projectDirectory.path == root.path && access.maxTurns == 15)
        let arguments = try #require(access.backlogServerArguments)
        #expect(Array(arguments.prefix(7)) == [script.path, "--chat", "", "--backlog-project", root.path, "--backlog-project-name", project.name])
        #expect(Set(arguments.filter { $0.hasPrefix("--") }).isSubset(of: ["--chat", "--backlog-project", "--backlog-project-name",
                                                                          "--backlog-hub", "--backlog-hub-file", "--backlog-hub-inbox"]))
        var backlogOnly = ChatDirectory.Capabilities()
        backlogOnly.backlogRead = true
        #expect(ChatDirectory.Capabilities.from(serverArguments: arguments) == backlogOnly)
        #expect(model.planReviewProjectAccess(chatID: chat.id, script: root.appendingPathComponent("missing.py"))?.backlogServerArguments == nil)
        #expect(model.planReviewProjectAccess(chatID: "gone", script: script) == nil)
        // Every other recipe takes the same environment without project access.
        #expect(model.generationEnvironment(connection: .appClaude, workspace: "w").readOnlyProject == nil)
    }

    @Test func claudeReadOnlyReviewArgumentsAndBoundaryAreStrict() throws {
        let project = FileManager.default.temporaryDirectory
        func arguments(_ access: AgentReadOnlyProjectAccess?) throws -> [String] {
            try ClaudeGenerationRunner.arguments(model: "m", instructions: "i", schema: PlanReview.schema, readOnly: access)
        }
        func value(_ flag: String, _ arguments: [String]) -> String? { arguments.firstIndex(of: flag).map { arguments[$0 + 1] } }
        let open = try arguments(.init(projectDirectory: project, backlogServerArguments: ["/server.py", "--chat", ""]))
        #expect(value("--tools", open) == "Read,Glob,Grep")
        #expect(value("--allowedTools", open) == "Read,Glob,Grep,mcp__switchboard_chats__list_backlog")
        #expect(value("--max-turns", open) == "15" && value("--setting-sources", open) == "" && value("--permission-mode", open) == "dontAsk")
        #expect(open.contains("--strict-mcp-config") && open.contains("--disable-slash-commands") && open.contains("--no-chrome"))
        #expect(!open.contains("--safe-mode"))
        let servers = try JSONDecoder().decode(JSONValue.self, from: Data(#require(value("--mcp-config", open)).utf8))["mcpServers"]
        #expect(Array(servers.object.keys) == ["switchboard_chats"])
        #expect(servers["switchboard_chats"]["args"].array.compactMap(\.string) == ["-I", "/server.py", "--chat", ""])

        let filesOnly = try arguments(.init(projectDirectory: project))
        #expect(value("--allowedTools", filesOnly) == "Read,Glob,Grep" && value("--mcp-config", filesOnly) == #"{"mcpServers":{}}"#)
        let closed = try arguments(nil)
        #expect(value("--tools", closed) == "" && closed.contains("--safe-mode") && value("--mcp-config", closed) == #"{"mcpServers":{}}"#)
        #expect(!closed.contains("--allowedTools") && !closed.contains("--max-turns"))

        let input = ClaudeReadOnlyReview.boundaryInput(.init(projectDirectory: project), home: project, executable: project, resources: nil, userHome: project)
        #expect(input.project == project.path && input.profile.filesystem == .readOnly && input.profile.shell == .off && input.profile.approvals == .blocked)
        #expect(input.profile.extraRoots.isEmpty && input.profile.scratch == nil && input.profile.developmentEnvFiles == nil && input.profile.commandSandbox == nil)
        #expect(input.extraReads.isEmpty && input.extraWrites.isEmpty && input.attachmentDirectories.isEmpty && input.workflowDirectories.isEmpty)
        // The token launcher is a zsh script.
        #expect(!input.denyShellExecution)
    }

    enum ClaudeReviewCase: CaseIterable { case bounded, refreshed, tokenMissing, tokenExpiring, noHelper, boundaryOff }

    @Test(arguments: ClaudeReviewCase.allCases)
    func claudeReviewReadsTheProjectOnlyInsideTheBoundary(_ mode: ClaudeReviewCase) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home"), project = root.appendingPathComponent("project")
        let resources = root.appendingPathComponent("resources"), workspace = root.appendingPathComponent(".plan-review-workspace")
        for folder in [home, project, resources] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let sandboxRuntime = resources.appendingPathComponent("SandboxRuntime", isDirectory: true)
        try FileManager.default.createDirectory(at: sandboxRuntime, withIntermediateDirectories: true)
        try Data("# relay\n".utf8).write(to: sandboxRuntime.appendingPathComponent("mcp_relay.py"))
        // Stub the MCP host so this test stays independent of AF_UNIX bind() under --block-net sandboxes.
        try Data("import time\nprint('ready', flush=True)\ntime.sleep(300)\n".utf8).write(to: sandboxRuntime.appendingPathComponent("mcp_host.py"))
        let nono = root.appendingPathComponent("nono"), binary = root.appendingPathComponent("claude.py")
        try Data(#"""
        #!\#(fixturePython)
        import os,sys,json
        a=sys.argv; i=a.index('--')
        open(os.environ['CLAUDE_CONFIG_DIR']+'/nono-args','w').write(json.dumps(a[1:i]))
        os.execv(a[i+1], a[i+1:])
        """#.utf8).write(to: nono)
        try Data(#"""
        #!\#(fixturePython)
        import os,sys,json
        a=sys.argv
        if '--version' in a: print('2.1.292 (Claude Code)'); sys.exit(0)
        if a[1:3]==['auth','status']:
            print(json.dumps({'loggedIn':True,'apiProvider':'firstParty','authMethod':'oauth','email':'fixture'})); sys.exit(0)
        try: token=os.read(3,4096).decode().strip() if 'CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR' in os.environ else None
        except OSError: token=None
        text=sys.stdin.read()
        json.dump({'args':a,'cwd':os.getcwd(),'input':text,'token':token,'bounded':os.environ.get('SWITCHBOARD_EXTERNAL_SANDBOX'),
            'leaked':bool(token) and (any(token in v for v in list(os.environ.values())+a) or token in text)},
            open(os.environ['CLAUDE_CONFIG_DIR']+'/review','w'))
        print(json.dumps({'type':'result','subtype':'success','is_error':False,'structured_output':{'findings':'Finding'},'permission_denials':[]}))
        """#.utf8).write(to: binary)
        for file in [nono, binary] { try installFixtureExecutable(at: file) }
        let runtime = ClaudeBoundaryRuntime(
            helper: { mode == .noHelper ? .failure(.missing("test")) : .success(ExternalSandboxHelper(executable: nono, version: "0.83.0")) },
            tokens: ClaudeBoundaryToken.source({ _ in
                switch mode {
                case .tokenMissing: .missing
                case .tokenExpiring, .refreshed: .expiring
                default: .valid(value: "fixture-token")
                }
            }, refresher: { _, _ in
                mode == .refreshed ? .success(.init(value: "fixture-token", expiresAt: Date().addingTimeInterval(3600))) : .failure(.httpStatus(400))
            }),
            home: root, binary: { $0 })
        let adapter = ClaudeIntegration(boundary: mode == .boundaryOff ? nil : runtime)
        let context = try await adapter.connect(.init(executable: binary, home: home, resources: resources)).value().context
        // Larger than a pipe's buffer.
        let input = #"{"material":""# + String(repeating: "x", count: 100_000) + #""}"#
        let request = AgentGenerationRequest(source: nil, recipe: .planReviewV1, historicalInput: input,
                                             model: .init(context: context, model: "claude-test", effort: "high"), route: .direct, language: "en")
        let environment = AgentGenerationEnvironment(executable: binary, home: home, workspace: workspace,
            readOnlyProject: .init(projectDirectory: project, backlogServerArguments: ["/server.py", "--chat", ""]), resources: resources)
        guard case .planReview(let findings) = try await adapter.generate(request, environment: environment, willStart: {}).value() else {
            Issue.record("No review"); return
        }
        await adapter.disconnect()
        #expect(findings == "Finding")
        let call = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: home.appendingPathComponent("review")))
        let arguments = call["args"].array.compactMap(\.string), bounded = mode == .bounded || mode == .refreshed
        #expect(call["input"].string == input && call["leaked"] == .bool(false))
        #expect(call["token"].string == (bounded ? "fixture-token" : nil) && call["bounded"].string == (bounded ? "1" : nil))
        #expect(call["cwd"].string.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } == (bounded ? project : workspace).path)
        #expect(arguments.contains("--safe-mode") == !bounded && arguments.contains("Read,Glob,Grep") == bounded)
        #expect(arguments.contains { $0.contains(PlanReview.instructions(readOnlyTools: bounded) + "\nWrite in") })
        guard bounded else {
            #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent("nono-args").path))
            return
        }
        // The backlog server runs behind the relay, and the project is granted read-only.
        let config = try JSONDecoder().decode(JSONValue.self, from: Data(arguments[#require(arguments.firstIndex(of: "--mcp-config")) + 1].utf8))
        let server = config["mcpServers"]["switchboard_chats"]["args"].array.compactMap(\.string)
        #expect(config["mcpServers"].object.count == 1 && server.contains { $0.hasSuffix("mcp_relay.py") } && !server.contains("/server.py"))
        let grants = try JSONDecoder().decode([String].self, from: Data(contentsOf: home.appendingPathComponent("nono-args")))
        #expect(grants[try #require(grants.firstIndex(of: project.path)) - 1] == ExternalSandboxPlan.Mode.read.rawValue)
        #expect(grants.filter { $0 == project.path }.count == 1)
    }

    enum CodexReviewCase: CaseIterable {
        case bounded, filesOnly, noHelper, resourcesMissing
        case overCap, otherTool, otherServer, noServerCall, shell, fileChange, webSearch, approval, extraServer
        var runsBounded: Bool { self != .noHelper && self != .resourcesMissing }
        var succeeds: Bool { [.bounded, .filesOnly, .noHelper, .resourcesMissing].contains(self) }
        var attachesBacklog: Bool { runsBounded && self != .filesOnly && self != .noServerCall }
        /// The thread items and server requests the fixture sends before its answer.
        var events: [[String: Any]] {
            func mcp(_ id: String, server: String = "switchboard_chats", tool: String = "list_backlog") -> [String: Any] {
                ["item": ["id": id, "type": "mcpToolCall", "server": server, "tool": tool]]
            }
            switch self {
            case .bounded: return (0..<15).map { mcp("c\($0)") }
            case .overCap: return (0..<16).map { mcp("c\($0)") }
            case .otherTool: return [mcp("c", tool: "add_backlog_item")]
            case .otherServer: return [mcp("c", server: "configured")]
            case .noServerCall: return [mcp("c")]
            case .shell: return [["item": ["id": "c", "type": "commandExecution", "command": "ls"]]]
            case .fileChange: return [["item": ["id": "c", "type": "fileChange"]]]
            case .webSearch: return [["item": ["id": "c", "type": "webSearch"]]]
            case .approval: return [["request": "mcpServer/elicitation/request"]]
            case .filesOnly, .noHelper, .resourcesMissing, .extraServer: return []
            }
        }
    }

    @Test(arguments: CodexReviewCase.allCases)
    func codexReviewUsesOnlyTheBacklogInsideTheBoundary(_ mode: CodexReviewCase) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home"), project = root.appendingPathComponent("project")
        let resources = root.appendingPathComponent("resources"), workspace = root.appendingPathComponent(".plan-review-workspace")
        for folder in [home, project, resources] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        if mode != .resourcesMissing {
            let sandboxRuntime = resources.appendingPathComponent("SandboxRuntime", isDirectory: true)
            try FileManager.default.createDirectory(at: sandboxRuntime, withIntermediateDirectories: true)
            try Data("# relay\n".utf8).write(to: sandboxRuntime.appendingPathComponent("mcp_relay.py"))
            // Stub the MCP host so this test stays independent of AF_UNIX bind() under --block-net sandboxes.
            try Data("import time\nprint('ready', flush=True)\ntime.sleep(300)\n".utf8).write(to: sandboxRuntime.appendingPathComponent("mcp_host.py"))
        }
        try JSONSerialization.data(withJSONObject: ["events": mode.events, "extra": mode == .extraServer]).write(to: home.appendingPathComponent("fixture.json"))
        let nono = root.appendingPathComponent("nono"), binary = root.appendingPathComponent("codex.py")
        try Data(#"""
        #!\#(fixturePython)
        import os,sys,json
        a=sys.argv; i=a.index('--')
        open(os.environ['CODEX_HOME']+'/nono-args','w').write(json.dumps(a[1:i]))
        os.environ['FIXTURE_NONO']='1'
        os.execv(a[i+1], a[i+1:])
        """#.utf8).write(to: nono)
        try Data(#"""
        #!\#(fixturePython)
        import json,sys,os,pathlib
        home=pathlib.Path(os.environ['CODEX_HOME']); config=json.loads((home/'fixture.json').read_text()); servers=[]
        def out(value): print(json.dumps(value),flush=True)
        for line in sys.stdin:
            m=json.loads(line)
            if 'id' not in m or 'method' not in m: continue
            method=m['method']; p=m.get('params',{}); result={}
            with (home/'requests.jsonl').open('a') as f:
                f.write(json.dumps({'method':method,'params':p,'args':sys.argv[1:],'bounded':os.environ.get('FIXTURE_NONO')})+'\n')
            if method=='initialize': result={'userAgent':'codex/0.160.0 fixture'}
            if method=='account/read': result={'account':{'planType':'fixture'}}
            if method=='config/read': result={'config':{'mcp_servers':{'configured':{},'switchboard_chats':{}}}}
            if method=='thread/start':
                servers=[k[len('mcp_servers.'):] for k,v in p['config'].items() if isinstance(v,dict) and v.get('enabled')]
                result={'thread':{'id':'iso','ephemeral':p['ephemeral'],'environments':p['environments']},'sandbox':{'type':'readOnly'},
                        'modelProvider':p['modelProvider'],'model':p['model']}
            if method=='mcpServerStatus/list':
                result={'data':[{'name':n} for n in servers+(['configured'] if config['extra'] else [])],'nextCursor':None}
            if method=='turn/start': result={'turn':{'id':'turn'}}
            out({'id':m['id'],'result':result})
            if method!='turn/start': continue
            for event in config['events']:
                if 'request' in event: out({'id':'ask','method':event['request'],'params':{'threadId':'iso','turnId':'turn'}}); continue
                for step in ['item/started','item/completed']: out({'method':step,'params':{'threadId':'iso','turnId':'turn','item':event['item']}})
            out({'method':'item/completed','params':{'threadId':'iso','turnId':'turn','item':{'id':'a','type':'agentMessage','text':json.dumps({'findings':'Finding'})}}})
            out({'method':'turn/completed','params':{'threadId':'iso','turn':{'id':'turn','status':'completed','error':None}}})
        """#.utf8).write(to: binary)
        for file in [nono, binary] { try installFixtureExecutable(at: file) }
        let adapter = CodexIntegration(boundaryHelper: {
            mode == .noHelper ? .failure(.missing("test")) : .success(ExternalSandboxHelper(executable: nono, version: "0.83.0"))
        })
        let context = try await adapter.connect(.init(executable: binary, home: home, resources: resources)).value().context
        let request = AgentGenerationRequest(source: nil, recipe: .planReviewV1, historicalInput: #"{"material":"plan"}"#,
                                             model: .init(context: context, model: "fixture", effort: "high"), route: .direct, language: "en")
        let backlog = mode == .filesOnly || mode == .noServerCall ? nil : ["/server.py", "--chat", ""]
        let result = await adapter.generate(request, environment: .init(executable: binary, home: home, workspace: workspace,
            readOnlyProject: .init(projectDirectory: project, backlogServerArguments: backlog), resources: resources), willStart: {})
        await adapter.disconnect()

        let calls = try String(contentsOf: home.appendingPathComponent("requests.jsonl"), encoding: .utf8).split(separator: "\n")
            .map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
        // An unexpected server stops the review before anything is sent; a prohibited action stops it after.
        #expect(calls.contains { $0["method"].string == "turn/start" } == (mode != .extraServer))
        switch result {
        case .success(.planReview(let findings)): #expect(mode.succeeds && findings == "Finding")
        case .failed(let failure): #expect(!mode.succeeds && failure.delivery == (mode == .extraServer ? .confirmed : .uncertain))
        default: Issue.record("\(mode): \(result)")
        }

        let start = try #require(calls.last { $0["method"].string == "thread/start" }), thread = start["params"], bounded = mode.runsBounded
        #expect(start["bounded"].string == (bounded ? "1" : nil))
        #expect(thread["cwd"].string == (bounded ? project : workspace).path)
        #expect(thread["sandbox"].string == "read-only" && thread["approvalPolicy"].string == "untrusted" && thread["environments"] == .array([]))
        #expect(thread["developerInstructions"].string == PlanReview.instructions(readOnlyTools: bounded, projectFiles: false) + "\nWrite in English.")
        #expect(thread["baseInstructions"].string == (bounded ? ArchiveSummaryRunner.readOnlyInstructions : ArchiveSummaryRunner.baseInstructions))
        let arguments = start["args"].array.compactMap(\.string)
        #expect(arguments.contains("features.shell_tool=false") && arguments.contains("features.unified_exec=false"))
        let config = thread["config"].object
        #expect(config["mcp_servers.\"configured\".enabled"] == .bool(false))
        #expect(config["mcp_servers.\"switchboard_chats\".enabled"] == (mode.attachesBacklog ? nil : .bool(false)))
        let server = config["mcp_servers.switchboard_chats"]
        #expect((server != nil) == mode.attachesBacklog)
        if let server {
            let relay = server["args"].array.compactMap(\.string)
            #expect(relay.contains { $0.hasSuffix("mcp_relay.py") } && !relay.contains("/server.py"))
        }
        guard bounded else {
            #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent("nono-args").path))
            return
        }
        #expect(!FileManager.default.fileExists(atPath: workspace.path))
        let grants = try JSONDecoder().decode([String].self, from: Data(contentsOf: home.appendingPathComponent("nono-args")))
        #expect(grants[try #require(grants.firstIndex(of: project.path)) - 1] == ExternalSandboxPlan.Mode.read.rawValue)
        #expect(grants.filter { $0 == project.path }.count == 1)
    }

    @Test func codexReadOnlyReviewBoundaryIsStrict() {
        let folder = FileManager.default.temporaryDirectory
        let input = CodexReadOnlyReview.boundaryInput(.init(projectDirectory: folder), home: folder, executable: folder, resources: nil)
        #expect(input.project == folder.path && input.denyShellExecution && input.modelDomains == CodexIntegration.modelDomains)
        #expect(input.profile == AgentPermissionProfile(filesystem: .readOnly, network: true, webSearch: false, shell: .off,
                                                        browser: .off, connectors: .off, approvals: .blocked))
        #expect(input.profile.extraRoots.isEmpty && input.profile.scratch == nil && input.profile.developmentEnvFiles == nil && input.profile.commandSandbox == nil)
        #expect(input.extraReads.isEmpty && input.extraWrites.isEmpty && input.attachmentDirectories.isEmpty && input.workflowDirectories.isEmpty)
    }

    enum ReviewQuotaCase: CaseIterable {
        /// Codex is known to have no quota, or refuses the request with a typed limit or with another error.
        case low, refused, otherFailure
        case locked, lockedRefused, namedForTheRound, noOtherReviewer
    }

    @MainActor @Test(arguments: ReviewQuotaCase.allCases)
    func anUnlockedReviewLeavesAReviewerWithoutQuota(_ mode: ReviewQuotaCase) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let antigravityID = AgentIntegrationFactory.antigravityProfile.connection, codexID = AgentConnectionID.originalCodex
        #expect(AgentIntegrationFactory.planReview.defaultReviewers(for: .appClaude)
            == [.init(connection: codexID, model: "gpt-6.2-astra"), .init(connection: antigravityID, model: "gemini-4-neon")])
        let claude = PlanModelTestAgent(connection: .appClaude, models: [])
        let codex = PlanModelTestAgent(connection: codexID, models: [.init(id: "gpt-6.2-astra", displayName: "Astra", efforts: ["high"])])
        let antigravity = PlanModelTestAgent(connection: antigravityID, models: [.init(id: "gemini-4-neon", displayName: "Neon", efforts: ["high"])])
        let model = try await quotaFallbackModel(root, agents: [claude, codex, antigravity])
        let refuses = [.refused, .lockedRefused].contains(mode)
        model.coordinatorAutomation.quotaOverride = { connection, _ in
            switch connection {
            case codexID: refuses || mode == .otherFailure ? .allowed : .low(until: nil)
            case antigravityID: mode == .noOtherReviewer ? .low(until: nil) : .allowed
            default: .allowed
            }
        }
        await codex.setGenerateReply(refuses ? .failed(.init(delivery: .confirmed, stopReason: .usageLimit))
            : mode == .otherFailure ? .failed(.init(delivery: .confirmed, diagnostic: "usageLimitExceeded")) : .success(.planReview("By Codex")))
        await antigravity.setGenerateReply(.success(.planReview("By Neon")))

        let chat = Chat(session: .init(connection: .appClaude, nativeID: "n"), projectID: try #require(model.projectID), title: "T", model: "claude-opus-5-6")
        model.state.chats = [chat]
        let review = try testCrossReview(chatID: chat.id, root: root, reviewerModelLocked: mode == .locked || mode == .lockedRefused)
        model.crossReviews[chat.id] = review
        defer { model.stopCrossReview(chat.id) }
        let request = CrossReview.RoundRequest(round: 1, input: #"{"material":"plan"}"#, rawMaterial: "plan", summary: nil, feedbackSummary: nil,
                                               reviewer: mode == .namedForTheRound ? "astra" : nil, effort: nil)
        let context = model.agentState(.appClaude).descriptor?.context
        let response = try? await model.runPlanReview(request, author: .appClaude, authorContext: context, chatID: chat.id, review: review)

        let fallsBack = mode == .low || mode == .refused
        switch mode {
        case .low, .refused: #expect(response == .init(findings: "By Neon", reviewer: "gemini-4-neon", effort: "high"))
        case .otherFailure, .lockedRefused: #expect(response == nil)
        case .locked, .namedForTheRound, .noOtherReviewer: #expect(response == .init(findings: "By Codex", reviewer: "gpt-6.2-astra", effort: "high"))
        }
        #expect(await codex.generations.count == (mode == .low ? 0 : 1))
        #expect(await antigravity.generations.count == (fallsBack ? 1 : 0))
        #expect(review.activeReviewer.connection == (fallsBack ? antigravityID : codexID))
        #expect(ChatEventLog.events(chat: chat.id).contains { $0.kind == "plan-review" && $0.text.hasPrefix("Reviewer fallback: gpt-6.2-astra") } == fallsBack)
        await model.shutdown()
    }

    @Test(arguments: [(#""error":"rate_limit","num_turns":1"#, true), (#""rate_limit_info":{"status":"rejected","resetsAt":1791630000}"#, true),
                      (#""error":"rate_limit","num_turns":2"#, false), (#""error":"overloaded""#, false), (#""num_turns":1"#, false)])
    func claudeReportsATypedLimitBeforeItsFirstTurnEnds(_ fields: String, _ limited: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let binary = root.appendingPathComponent("claude.py")
        try Data(#"""
        #!\#(fixturePython)
        print('{"type":"result","subtype":"success","is_error":true,"result":"You have hit your limit: rate_limit",\#(fields)}')
        """#.utf8).write(to: binary)
        try installFixtureExecutable(at: binary)
        let failure = await #expect(throws: ClaudeGenerationFailure.self) {
            try await ClaudeGenerationRunner().run(executable: binary, home: root, workspace: root.appendingPathComponent("work"), input: "{}",
                                                   instructions: "i", schema: PlanReview.schema, model: "haiku", willStart: {})
        }
        #expect(failure?.delivery == .confirmed && (failure?.usageLimit != nil) == limited && (failure?.stopReason == .usageLimit) == limited)
        #expect(failure?.usageLimit?.resetsAt == (fields.contains("resetsAt") ? Date(timeIntervalSince1970: 1_791_630_000) : nil))
    }
}
