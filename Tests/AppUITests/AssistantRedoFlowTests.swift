@testable import AppCore
import Foundation
import Testing
@testable import AppUI

@MainActor @Suite struct AssistantRedoFlowTests {
    private static let feedback = "Keep the old name"
    private struct Published { let decision: AssistantDecisionRecord, commit: String, digest: String }

    /// A decision of the assistant with its item and its run.
    private func decide(_ fixture: BatchPoolFixture, _ key: String = "Item", _ state: AutonomyBacklogExecutionState = .queued, commit: String? = nil, chatID: String? = nil) async throws
        -> (decision: AssistantDecisionRecord, run: AutonomyBacklogRun) {
        let project = fixture.model.state.projects[0].id, ledger = fixture.model.autonomyIntake.ledger, hash = String(repeating: "c", count: 64), start = Date().addingTimeInterval(-60)
        let decision = AssistantDecisionRecord(episodeKey: "episode:" + key, projectID: project, mode: .live, action: AssistantActionKind.makeReversibleDecisionAndEnqueue.rawValue, title: key,
                                               itemKey: key, chatID: chatID, createdAt: start)
        try await ledger.insertAssistantDecision(decision)
        try await ledger.upsertBacklogWorkItem(.init(itemKey: key, projectID: project, source: "local", section: nil, title: key, contentHash: hash, backlogStatus: .ready,
                                                     statusProvenance: .assistantReversible, spec: .init(summary: key, predictedFiles: ["Sources/App/Base.swift"]), updatedAt: start))
        var run = AutonomyBacklogRun(itemKey: key, projectID: project, contentHash: hash, state: commit == nil ? state : .publishing, baseBranch: "main", baseSHA: try await fixture.main(),
                                     createdAt: start.addingTimeInterval(1))
        run.isAssistantReversible = true; run.deliveryMode = .fullCycle
        #expect(try await ledger.claimBacklogRun(run, allowAssistantReversible: true) == .claimed)
        if let commit {
            run.state = .published; run.publishedCommit = commit
            #expect(try await ledger.updateBacklogRun(run, from: .publishing))
        }
        await fixture.model.autonomyBacklogExecutor.reload()
        return (decision, run)
    }
    /// The assistant changed `Base.swift` on `main`, and another change followed.
    private func publish(_ fixture: BatchPoolFixture) async throws -> Published {
        try await fixture.git(["config", "user.name", "T"]); try await fixture.git(["config", "user.email", "t@example.invalid"])
        let commit = try await fixture.commit(["Sources/App/Base.swift": "let base = 2\n"])
        try await fixture.commit(["Sources/App/Later.swift": "let later = 1\n"])
        let decision = try await decide(fixture, commit: commit).decision
        return .init(decision: decision, commit: commit, digest: try await digest(fixture, decision))
    }
    /// What the page shows.
    private func digest(_ fixture: BatchPoolFixture, _ decision: AssistantDecisionRecord) async throws -> String {
        try #require(await fixture.model.assistantBriefing().decisionsMade.first { $0.decisionID == decision.id }?.redoDigest)
    }
    private func confirmed(_ fixture: BatchPoolFixture, _ published: Published) async throws -> AssistantRedoOutcome {
        let session = UUID(), target = AssistantRedoPolicy.confirmationTarget(decisionID: published.decision.id, expectedDigest: published.digest)
        let token = fixture.model.directConfirmationGate.issue(sessionID: session, action: AssistantRedoPolicy.confirmationAction, target: target).token
        return try await fixture.model.redoAssistantDecision(decisionID: published.decision.id, feedback: Self.feedback, expectedDigest: published.digest, origin: .direct(sessionID: session), confirmationToken: token)
    }
    private func stored(_ fixture: BatchPoolFixture, _ decision: AssistantDecisionRecord) async throws -> AssistantDecisionRecord {
        try #require(try await fixture.model.autonomyIntake.ledger.assistantDecision(decision.id))
    }

    @Test(arguments: [DangerousActionOrigin.supabase, .direct(sessionID: UUID())]) func unpublishedWorkEndsAndTheItemIsOpenAgain(origin: DangerousActionOrigin) async throws {
        let fixture = try await BatchPoolFixture(), model = fixture.model, ledger = model.autonomyIntake.ledger
        let (decision, run) = try await decide(fixture), digest = try await digest(fixture, decision)
        let outcome = try await model.redoAssistantDecision(decisionID: decision.id, feedback: Self.feedback, expectedDigest: digest, origin: origin)
        #expect(outcome == .init(decisionID: decision.id, state: .redoReopened))
        #expect(try await ledger.backlogRun(run.runID)?.state == .superseded)
        let item = try #require(try await ledger.backlogWorkItem(key: "Item")), saved = try await stored(fixture, decision)
        #expect(item.backlogStatus == .needsDecision && item.userDecision?.note == Self.feedback)
        #expect(saved.redoState == "redo_reopened" && saved.userFeedback == Self.feedback && saved.redoTargetSHA == nil)

        // A repeated click gets the first answer; another request does not start a second redo.
        #expect(try await model.redoAssistantDecision(decisionID: decision.id, feedback: "Other", expectedDigest: digest, origin: origin)
            == .init(decisionID: decision.id, state: .redoReopened, isRepeated: true))
        #expect(try await stored(fixture, decision).userFeedback == Self.feedback)
        await #expect(throws: AssistantBriefingFailure.alreadyRedone) {
            try await model.redoAssistantDecision(decisionID: decision.id, feedback: "Other", expectedDigest: "other", origin: origin)
        }
        await fixture.finish()
    }

    @Test func aFinishedBranchLeavesThePool() async throws {
        let fixture = try await BatchPoolFixture(), model = fixture.model, ledger = model.autonomyIntake.ledger
        let (decision, run) = try await decide(fixture, "Pooled", .branchReady), entryID = UUID()
        let entry = BatchPoolEntry(entryID: entryID, projectID: run.projectID, ownerID: SlotOwnerID.backlog(run.runID), sourceKind: .backlogAuto, pinnedHeadSHA: run.baseSHA, baseSHA: run.baseSHA,
                                   title: "Pooled", needsManualLive: false)
        guard case .parked = try await ledger.parkBatchPoolEntry(entry) else { Issue.record("not parked"); return }
        var pooled = run
        pooled.poolEntryID = entryID
        #expect(try await ledger.updateBacklogRun(pooled, from: .branchReady))
        await model.autonomyBacklogExecutor.reload()
        let digest = try await digest(fixture, decision)
        _ = try await model.redoAssistantDecision(decisionID: decision.id, feedback: Self.feedback, expectedDigest: digest, origin: .supabase)
        #expect(try await ledger.batchPoolEntry(entryID)?.status == .withdrawn)
        await fixture.finish()
    }

    @Test func aPublishedChangeIsTakenBackThroughThePool() async throws {
        let fixture = try await BatchPoolFixture(), model = fixture.model, ledger = model.autonomyIntake.ledger
        let published = try await publish(fixture), main = try await fixture.main()
        // The release of the revert would end on `main`, which a client's project never allows.
        model.state.projects[0].deliveryBoundary = .client
        await #expect(throws: AssistantBriefingFailure.notRedoable) {
            _ = try await model.validatePublishedRedo(decisionID: published.decision.id, feedback: Self.feedback, expectedDigest: published.digest)
        }
        await #expect(throws: AssistantBriefingFailure.notRedoable) { _ = try await confirmed(fixture, published) }
        model.state.projects[0].deliveryBoundary = .own
        let outcome = try await confirmed(fixture, published)
        #expect(outcome.state == .redoRunning && outcome.targetSHA == published.commit && !outcome.isRepeated)
        let entryID = try #require(outcome.poolEntryID), entry = try #require(try await ledger.batchPoolEntry(entryID))
        #expect(entry.status == .ready && entry.baseSHA == main && entry.sourceKind == .fixMerge && !entry.fastLane)
        // One commit on top of `main`, which itself did not move.
        #expect(try await fixture.main() == main)
        #expect(try await fixture.git(["rev-parse", entry.pinnedHeadSHA + "^"]) == main)
        #expect(try await fixture.git(["show", entry.pinnedHeadSHA + ":Sources/App/Base.swift"]) == "let base = 1")
        #expect(try await fixture.git(["diff", "--name-only", main, entry.pinnedHeadSHA]) == "Sources/App/Base.swift")
        #expect(try await fixture.git(["log", "-1", "--format=%B", entry.pinnedHeadSHA]).contains(published.commit))
        #expect(try await fixture.git(["worktree", "list", "--porcelain"]).components(separatedBy: "\n").count { $0.hasPrefix("worktree ") } == 1)
        #expect(try await fixture.git(["status", "--porcelain"]).isEmpty)
        let reference = AssistantRedoWorktree.reference(published.decision.id)
        #expect(try await fixture.git(["rev-parse", reference]) == entry.pinnedHeadSHA)

        // The same request again, also without its used token.
        let again = try await model.redoAssistantDecision(decisionID: published.decision.id, feedback: Self.feedback, expectedDigest: published.digest, origin: .direct(sessionID: UUID()))
        #expect(again.isRepeated && again.poolEntryID == entry.entryID)
        #expect(try await ledger.batchPoolEntries().count == 1)
        #expect(await model.assistantStatus().activeRedoCount == 1)

        #expect(try await ledger.updateBatchPoolStatus(entry.entryID, from: .ready, to: .building))
        await model.reconcileAssistantRedos()
        #expect(try await stored(fixture, published.decision).redoState == "redo_running")
        #expect(try await ledger.recordBatchPoolShipped(entry.entryID, shippedSHA: entry.pinnedHeadSHA))
        await model.reconcileAssistantRedos()
        #expect(try await stored(fixture, published.decision).redoState == "redo_shipped")
        #expect(try await ledger.backlogWorkItem(key: "Item")?.userDecision?.note == Self.feedback)
        #expect(try await fixture.git(["for-each-ref", reference]).isEmpty)
        #expect(await model.assistantStatus().activeRedoCount == 0)
        await fixture.finish()
    }

    /// The release writes the changelog, and later releases have changed it.
    @Test func theChangelogIsLeftToTheRelease() async throws {
        let fixture = try await BatchPoolFixture()
        try await fixture.git(["config", "user.name", "T"]); try await fixture.git(["config", "user.email", "t@example.invalid"])
        try await fixture.commit(["CHANGELOG.md": "# Changes\n"])
        let commit = try await fixture.commit(["CHANGELOG.md": "# Changes\n- one\n", "Sources/App/Base.swift": "let base = 2\n"])
        let main = try await fixture.commit(["CHANGELOG.md": "# Changes\n- two\n- one, edited\n"]), id = UUID()
        let candidate = try await AssistantRedoWorktree.revert(.init(decisionID: id, repository: fixture.repository, commit: commit))
        #expect(candidate.baseSHA == main)
        #expect(Set(candidate.files) == ["Sources/App/Base.swift", "changelog.d/assistant-redo-\(id.uuidString.lowercased().prefix(8)).md"])
        #expect(try await fixture.git(["rev-list", "--count", "\(main)..\(candidate.headSHA)"]) == "1")
        await #expect(throws: AssistantRedoWorktree.Failure.notPublished) {
            try await AssistantRedoWorktree.revert(.init(decisionID: id, repository: fixture.repository, commit: String(repeating: "a", count: 40)))
        }
        await fixture.finish()
    }

    @Test func aNewerChangeOfTheSameLinesStopsTheRedo() async throws {
        let fixture = try await BatchPoolFixture(), published = try await publish(fixture)
        let main = try await fixture.commit(["Sources/App/Base.swift": "let base = 3\n"])
        #expect(try await confirmed(fixture, published).state == .redoFailed)
        #expect(try await stored(fixture, published.decision).redoState == "redo_failed")
        #expect(try await fixture.main() == main)
        #expect(try await fixture.model.autonomyIntake.ledger.batchPoolEntries().isEmpty)
        #expect(try await fixture.git(["worktree", "list", "--porcelain"]).components(separatedBy: "\n").count { $0.hasPrefix("worktree ") } == 1)
        try await fixture.eventually { try await fixture.event("assistant-redo-failed:" + published.decision.id.uuidString)?.needsAttention == true }
        await fixture.finish()
    }

    @Test func aPublishedChangeNeedsAConfirmedRequestOverTheDirectConnection() async throws {
        let fixture = try await BatchPoolFixture(), model = fixture.model, published = try await publish(fixture), session = UUID()
        var reverts = 0
        model.assistantRedoRevert = { _ in await MainActor.run { reverts += 1 }; throw CancellationError() }
        func redo(_ origin: DangerousActionOrigin, token: String? = nil, digest: String? = nil) async throws {
            _ = try await model.redoAssistantDecision(decisionID: published.decision.id, feedback: Self.feedback, expectedDigest: digest ?? published.digest, origin: origin, confirmationToken: token)
        }
        let target = AssistantRedoPolicy.confirmationTarget(decisionID: published.decision.id, expectedDigest: published.digest)
        func token(_ target: String, action: String = AssistantRedoPolicy.confirmationAction) -> String { model.directConfirmationGate.issue(sessionID: session, action: action, target: target).token }
        let valid = token(target)
        await #expect(throws: AssistantBriefingFailure.confirmation(.supabaseOrigin)) { try await redo(.supabase, token: valid) }
        await #expect(throws: AssistantBriefingFailure.confirmation(.missingToken)) { try await redo(.direct(sessionID: session)) }
        await #expect(throws: AssistantBriefingFailure.confirmation(.mismatched)) { try await redo(.direct(sessionID: UUID()), token: valid) }
        for wrong in [token(target, action: "publish_unpublished"), token(UUID().uuidString)] {
            await #expect(throws: AssistantBriefingFailure.confirmation(.mismatched)) { try await redo(.direct(sessionID: session), token: wrong) }
        }
        await #expect(throws: AssistantBriefingFailure.digestMismatch) { try await redo(.direct(sessionID: session), token: valid, digest: "stale") }
        #expect(reverts == 0)
        #expect(try await stored(fixture, published.decision).redoState == nil)
        #expect(try await fixture.model.autonomyIntake.ledger.batchPoolEntries().isEmpty)
        await fixture.finish()
    }

    @Test func aRedoThatIsNotReleasedInTimeFails() async throws {
        let fixture = try await BatchPoolFixture(), model = fixture.model, published = try await publish(fixture)
        let entryID = try #require(try await confirmed(fixture, published).poolEntryID), start = try #require(try await stored(fixture, published.decision).redoStartedAt)
        await model.reconcileAssistantRedos(now: start.addingTimeInterval(AssistantRedoPolicy.redoTimeout - 1))
        #expect(try await stored(fixture, published.decision).redoState == "redo_running")
        await model.reconcileAssistantRedos(now: start.addingTimeInterval(AssistantRedoPolicy.redoTimeout))
        #expect(try await stored(fixture, published.decision).redoState == "redo_failed")
        #expect(try await model.autonomyIntake.ledger.batchPoolEntry(entryID)?.status == .withdrawn)
        await fixture.finish()
    }

    @Test func aFailedReleaseAndAnInterruptedRedoFail() async throws {
        let fixture = try await BatchPoolFixture(), model = fixture.model, ledger = model.autonomyIntake.ledger, published = try await publish(fixture)
        let entryID = try #require(try await confirmed(fixture, published).poolEntryID)
        #expect(try await ledger.updateBatchPoolStatus(entryID, from: .ready, to: .failed))
        await model.reconcileAssistantRedos()
        #expect(try await stored(fixture, published.decision).redoState == "redo_failed")

        // The app closed before the commit was in the pool.
        let interrupted = try await decide(fixture, "Interrupted").decision
        #expect(try await ledger.beginAssistantRedo(interrupted.id, idempotencyKey: "key", to: "redo_queued", targetSHA: published.commit, runID: nil, now: Date()))
        await model.reconcileAssistantRedos()
        #expect(try await stored(fixture, interrupted).redoState == "redo_failed")
        await fixture.finish()
    }

    @Test func theBriefingWorksWhileTheAssistantIsOff() async throws {
        let fixture = try await BatchPoolFixture(), model = fixture.model, project = model.state.projects[0].id, ledger = model.autonomyIntake.ledger
        #expect(model.state.resolvedAssistantMode == .off)
        var child = Chat(id: "child", projectID: project, title: "Child", model: "")
        child.launchedByCoordinator = true; child.lastTurnOutcome = .completed; child.updated = Date()
        model.state.chats = [child, Chat(id: "own", projectID: project, title: "Own", model: "")]
        let key = AssistantBriefingBuilder.childChatEpisodeKey(chatID: "child")
        let shipped = await model.assistantBriefing().shipped
        #expect(shipped.map(\.episodeKey) == [key] && shipped.first?.recapBullets == ["Child"] && shipped.first?.hasVideoGuide == nil)
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("briefing-video-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        try (Data([0, 0, 0, 24]) + Data("ftypisom0".utf8)).write(to: work.appendingPathComponent("a.mp4"))
        let report = #"{"streams":[{"codec_type":"video","codec_name":"h264","pix_fmt":"yuv420p"}],"format":{"format_name":"mov,mp4","duration":"1"}}"#
        let video = try await AssistantVideoGuideRunner(dataRoot: model.backupDataRoot) { _ in try .init(json: Data(report.utf8)) }
            .publish(output: "a.mp4", in: work, projectID: project, episodeKey: key)
        let shown = try #require(await model.assistantBriefing().shipped.first)
        #expect(shown.hasVideoGuide == true && shown.videoGuideID == video.id)
        for id in ["child", "own"] { model.recordCompletedCoordinatorChildChatIfNeeded(id) }
        try await fixture.eventually { try await ledger.assistantBriefingItems().map(\.episodeKey) == [key] }
        try await ledger.upsertBacklogWorkItem(.init(itemKey: "Open", projectID: project, source: "local", section: nil, title: "Open", contentHash: "hash", backlogStatus: .needsDecision,
                                                     statusProvenance: .groomerReady, spec: .init(summary: "S"), updatedAt: Date()))
        _ = await model.autonomyIntake.recordOverviewEvent(.init(episodeKey: BatchPoolEntry.revertedEpisodePrefix + UUID().uuidString, kind: .batchFailure, tone: .warning, title: "Rolled back", projectID: project,
                                                                 needsAttention: true))
        let briefing = await model.assistantBriefing()
        #expect(briefing.shipped.map(\.episodeKey) == [key], "the record and the chat are one entry")
        #expect(briefing.trulyNeedsYou.first?.kind == .rollback && briefing.needsYouByProject[project.uuidString] == briefing.needsYouCount)
        #expect(await model.assistantBriefing(projectIDs: [UUID()]).needsYouCount == 0)
        #expect(await model.assistantStatus().mode == .off)

        try await model.dismissAssistantBriefing(scope: .item, id: nil, episodeKey: key, projectID: nil)
        try await model.dismissAssistantBriefing(scope: .item, id: nil, episodeKey: key, projectID: nil)
        #expect(await model.assistantBriefing().shipped.isEmpty)
        await #expect(throws: AssistantBriefingFailure.notFound) { try await model.dismissAssistantBriefing(scope: .item, id: nil, episodeKey: "unknown", projectID: nil) }
        await fixture.finish()
    }

    @Test func aPlanIsAnsweredWithTheDigestThatTheUserSaw() async throws {
        let fixture = try await BatchPoolFixture(), model = fixture.model, project = model.state.projects[0].id, ledger = model.autonomyIntake.ledger
        let plan = AssistantRefactorPlan(projectID: project, steps: [.init(title: "Step", instructions: "Do it", files: ["Sources/App/Base.swift"])], workerRoleID: AgentRoleID.autonomyBacklogWorker,
                                         baseSHA: try await fixture.main())
        let run = AssistantRunRecord(episodeKey: "plan", projectID: project, mode: .live, trigger: "test", state: .waitingUserPlan, intentPhase: AssistantEngine.planPhase,
                                     intentJSON: String(decoding: try JSONEncoder().encode(plan), as: UTF8.self))
        #expect(try await ledger.insertAssistantRun(run))
        let item = try #require(await model.assistantBriefing().trulyNeedsYou.first { $0.kind == .planGate })
        #expect(item.digest == plan.digest && item.planSteps == plan.steps && item.runID == run.id.uuidString)
        for action in [AssistantPlanUserAction.approve, .dismiss] {
            await #expect(throws: AssistantBriefingFailure.digestMismatch) { try await model.handleAssistantPlanAction(runID: run.id, action: action, expectedDigest: "stale") }
        }
        // The assistant is off, so nothing may start.
        await #expect(throws: AssistantBriefingFailure.planUnavailable) { try await model.handleAssistantPlanAction(runID: run.id, action: .approve, expectedDigest: plan.digest) }
        #expect(try await ledger.assistantRun(run.id)?.state == .waitingUserPlan)
        #expect(try await model.handleAssistantPlanAction(runID: run.id, action: .dismiss, expectedDigest: plan.digest) == .dismissed)
        await #expect(throws: AssistantBriefingFailure.planUnavailable) { try await model.handleAssistantPlanAction(runID: run.id, action: .dismiss, expectedDigest: plan.digest) }
        await fixture.finish()
    }

    private func approve(_ plan: AssistantRefactorPlan, _ model: WorkspaceModel) async throws -> (run: UUID, outcome: String?) {
        let ledger = model.autonomyIntake.ledger
        model.state.coordinatorAutonomyEnabled = true; model.state.assistantMode = .live; model.state.assistantEnabledProjects = [plan.projectID]
        model.assistantEngine.baseCommit = { _ in plan.baseSHA }
        let run = AssistantRunRecord(episodeKey: "plan", projectID: plan.projectID, mode: .live, trigger: "test", state: .waitingUserPlan, intentPhase: AssistantEngine.planPhase,
                                     intentJSON: String(decoding: try JSONEncoder().encode(plan), as: UTF8.self))
        #expect(try await ledger.insertAssistantRun(run))
        try await ledger.insertAssistantDecision(.init(id: run.id, runID: run.id, episodeKey: "plan", projectID: plan.projectID, mode: .live,
                                                       action: AssistantActionKind.proposeRefactorPlanForSignoff.rawValue, title: "Plan"))
        #expect(try await model.handleAssistantPlanAction(runID: run.id, action: .approve, expectedDigest: plan.digest) == .approved)
        return (run.id, try await ledger.assistantDecision(run.id)?.outcomeStatus)
    }

    @Test(arguments: [nil, "Gone"]) func anApprovedPlanThatCannotStartStaysInACard(itemKey: String?) async throws {
        let fixture = try await BatchPoolFixture()
        let approved = try await approve(.init(projectID: fixture.model.state.projects[0].id, steps: [.init(title: "Step", instructions: "Do it")], workerRoleID: AgentRoleID.autonomyBacklogWorker,
                                               baseSHA: "base", itemKey: itemKey), fixture.model)
        #expect(approved.outcome == "approved_not_started")
        let card = try #require(try await fixture.event("assistant-plan-approved:" + approved.run.uuidString))
        #expect(card.needsAttention && card.detail?.contains("Do it") == true)
        await fixture.finish()
    }

    @Test func anApprovedPlanMakesItsItemReady() async throws {
        let fixture = try await CoordinatorAutomationFixture(), model = fixture.model, runtime = model.autonomyBacklogGrooming
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../..").standardizedFileURL, file = URL(fileURLWithPath: fixture.project.path).appendingPathComponent("BACKLOG.md")
        try Data("- [ ] **Decide** [needs_decision] — text\n".utf8).write(to: file)
        runtime.script = repository.appendingPathComponent("ChatDirectoryRuntime/backlog.py")
        runtime.protectedPathsOverride = { try AutonomyProtectedPaths(url: repository.appendingPathComponent(AutonomyProtectedPaths.repositoryPath)) }
        model.state.projects[0].autonomyMode = .groomingOnly
        model.reconcileAutonomyBacklogGrooming()
        try await fixture.eventually { runtime.isSettled && !runtime.decisions.isEmpty }
        let item = try #require(runtime.decisions.first).item
        let approved = try await approve(.init(projectID: fixture.project.id, steps: [.init(title: "Step", instructions: "Do it")], workerRoleID: AgentRoleID.autonomyBacklogWorker,
                                               baseSHA: "base", itemKey: item.itemKey, itemContentHash: item.contentHash), model)
        #expect(approved.outcome == "approved_queued")
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.contains("**Decide** [ready]") && text.contains("Do it"))
        let rows = try await model.autonomyIntake.ledger.backlogWorkItems(projectID: fixture.project.id)
        #expect(rows.map(\.statusProvenance) == [.userUI] && rows.map(\.backlogStatus) == [.ready])
        await fixture.remove()
    }

    @Test func shadowFeedbackExportsSanitizedEvalWith0600Permissions() async throws {
        let fixture = try await BatchPoolFixture(), model = fixture.model, ledger = model.autonomyIntake.ledger
        let projectID = model.state.projects[0].id
        let decision = AssistantDecisionRecord(
            episodeKey: "shadow-episode-1", projectID: projectID, mode: .shadow, action: AssistantActionKind.makeReversibleDecisionAndEnqueue.rawValue,
            title: "Choose label with sk-1234567890abcdefghijklmnop", rationale: "Bearer eyJhbGciOiJIUzI1NiJ9.abcdef0123456789.sig", itemKey: "item-shadow")
        try await ledger.insertAssistantDecision(decision)

        try await model.recordAssistantDecisionFeedback(decisionID: decision.id, feedback: "needs_plan", overrideReason: "Keep ghp_123456789012345678901234567890123456 out")

        let exported = model.backupDataRoot.appendingPathComponent("assistant-eval-exports/shadow-\(decision.id.uuidString.lowercased()).json")
        #expect(FileManager.default.fileExists(atPath: exported.path))
        var info = stat()
        #expect(lstat(exported.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)
        let text = try String(contentsOf: exported, encoding: .utf8)
        #expect(!text.contains("sk-1234567890"))
        #expect(!text.contains("ghp_1234567890"))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(object["schemaVersion"] as? Int == 1)
        #expect(object["mode"] as? String == "shadow")
        #expect(object["userFeedback"] as? String == "needs_plan")
        #expect(try await fixture.git(["status", "--porcelain"]).isEmpty)
        await fixture.finish()
    }
}
