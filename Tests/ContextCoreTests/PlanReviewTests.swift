import Foundation
import Testing
@testable import ContextCore
@testable import ContextDesk

@Suite struct PlanReviewTests {
    @Test func onlyLeadingExplicitCommandEnablesReview() {
        #expect(PlanReview.Invocation("mention /cross-review in a regular message") == nil)
        #expect(PlanReview.Invocation("/cross-review-more") == nil)
        #expect(PlanReview.Invocation("/cross-review")?.rounds == 2)
        #expect(PlanReview.Invocation("$cross-review --rounds=2 First step")?.task == "First step")
        let invocation = PlanReview.Invocation("/project:cross-review --rounds=3 Keep\nthis task")
        #expect(invocation?.rounds == 3)
        #expect(invocation?.task == "Keep\nthis task")
    }

    @Test(arguments: [AgentConnectionID.appClaude, .originalCodex])
    func isolatedReviewKeepsDirectAccountAndPayloadBoundaries(_ connection: AgentConnectionID) {
        let context = AgentContext(connection: connection, accountRevision: UUID())
        let plugin = AgentRoute.optimizer(id: "fixture")
        let descriptor = AgentDescriptor(context: context, identityMode: .appOwnedHome,
            capabilities: [.isolatedGeneration], permissions: .init(roleProfiles: true, enforced: []), routes: [.direct, plugin])
        func request(route: AgentRoute = .direct, input: String = "fixture",
                     account: AgentContext? = nil) -> AgentGenerationRequest {
            .init(source: nil, recipe: .planReviewV1, historicalInput: input,
                  model: .init(context: account ?? context, model: "reviewer", effort: "high"), route: route, language: "en")
        }
        #expect(descriptor.validate(request()) == nil)
        #expect(descriptor.validate(request(route: plugin)) != nil)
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
        let author = rounds == 2 ? AgentIntegrationFactory.claudeProfile : AgentIntegrationFactory.codexProfile
        let reviewer = try #require(AgentIntegrationFactory.planReviewer(for: author.connection))
        #expect(reviewer.model == (rounds == 2 ? "gpt-6.2-astra" : "claude-fable-5-2"))
        #expect(reviewer.effort == "high")
        let syntax = try #require(SkillSuggestions.syntax(for: author.connection.agent))
        let list = SkillSuggestions.skills(syntax, projectPath: root.path, userRoots: [], bundledReview: bundled)
        let item = try #require(list.first)
        let invocation = try #require(PlanReview.Invocation(syntax.invocation(item) + "--rounds=\(rounds) task"))
        let review = try CrossReview(invocation, reviewer: reviewer, resources: root)
        defer { review.stop() }
        var dispatched: [Int] = []
        review.start { number, _ in
            dispatched.append(number)
            if rounds == 3 && number == rounds { throw CancellationError() }
            return "Finding \(number)"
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
        }
        #expect(dispatched == Array(1...rounds))
    }

    @Test func emptyReviewIsNotAccepted() throws {
        #expect(try PlanReview.findings(#"{"findings": "  Verify the rollback path.  "}"#) == "Verify the rollback path.")
        #expect(throws: AgentOperationFailure.self) { try PlanReview.findings(#"{"findings": "  "}"#) }
    }
}
