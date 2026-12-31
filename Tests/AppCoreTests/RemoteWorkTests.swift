import Foundation
import Testing
import AgentContract
@testable import AppCore

@Test func remoteWorkCompactionAppliesRetentionOrderingAndLimits() {
    let formatter = ISO8601DateFormatter()
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let agents: [AgentSubagent] = [
        AgentSubagent(id: "old-done", title: "Expired", type: nil, prompt: "", background: false, depth: 1, status: .completed,
                      startedAt: now.addingTimeInterval(-3600), endedAt: now.addingTimeInterval(-RemoteSubagent.finishedRetention - 60)),
        AgentSubagent(id: "recent-done", title: "Recent done", type: "research", prompt: "", background: false, depth: 1, status: .completed,
                      startedAt: now.addingTimeInterval(-600), endedAt: now.addingTimeInterval(-120)),
        AgentSubagent(id: "run-late", title: String(repeating: "a", count: 200), type: String(repeating: "t", count: 80), prompt: "", background: true, depth: 1, status: .running,
                      activity: String(repeating: "x", count: 200), startedAt: now.addingTimeInterval(-30), toolUses: 3, tokens: 1200,
                      pendingTools: (0..<6).map { .init(id: "p\($0)", name: "tool_\($0)") }),
        AgentSubagent(id: "run-early", title: "Running first", type: nil, prompt: "", background: false, depth: 1, status: .running,
                      startedAt: now.addingTimeInterval(-90)),
    ]

    let compact = RemoteSubagent.compact(agents, stalled: ["run-early"], now: now, formatDate: formatter.string(from:))
    #expect(compact.map(\.id) == ["run-early", "run-late", "recent-done"])
    #expect(compact[0].stalled == true)
    #expect(compact[1].title.count == RemoteSubagent.titleLimit)
    #expect(compact[1].type?.count == RemoteSubagent.typeLimit)
    #expect(compact[1].activity?.count == RemoteSubagent.activityLimit)
    #expect(compact[1].pendingTools?.count == RemoteSubagent.pendingToolLimit)
    #expect(compact[1].background == true)

    var progressed = compact[1]
    progressed.activity = "Reading another file"
    progressed.toolUses = 9
    progressed.tokens = 5000
    progressed.pendingTools = ["Read"]
    #expect(compact[1].sameLifecycle(as: progressed))

    var finished = progressed
    finished.status = "completed"
    finished.endedAt = formatter.string(from: now)
    #expect(!compact[1].sameLifecycle(as: finished))
}

@Test func remoteBackgroundTaskCompactionAppliesRetentionAndLifecycleComparison() {
    let formatter = ISO8601DateFormatter()
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let tasks: [AgentBackgroundTask] = [
        AgentBackgroundTask(id: "expired", kind: .shell, title: "Old build", command: "swift build", status: .completed,
                            startedAt: now.addingTimeInterval(-4000), endedAt: now.addingTimeInterval(-RemoteBackgroundTask.finishedRetention - 10)),
        AgentBackgroundTask(id: "running", kind: .shell, title: "Tests", command: String(repeating: "c", count: 300), status: .running,
                            activity: "Running 12/40", startedAt: now.addingTimeInterval(-45)),
        AgentBackgroundTask(id: "done", kind: .monitor, title: "Watcher", status: .failed,
                            startedAt: now.addingTimeInterval(-300), endedAt: now.addingTimeInterval(-60)),
    ]

    let compact = RemoteBackgroundTask.compact(tasks, stalled: ["running"], now: now, formatDate: formatter.string(from:))
    #expect(compact.map(\.id) == ["running", "done"])
    #expect(compact[0].stalled == true)
    #expect(compact[0].command?.count == RemoteBackgroundTask.commandLimit)
    #expect(compact[0].hasOutput == true)

    var progressed = compact[0]
    progressed.activity = "Running 25/40"
    #expect(compact[0].sameLifecycle(as: progressed))

    var unstalled = progressed
    unstalled.stalled = nil
    #expect(!compact[0].sameLifecycle(as: unstalled))
}

@Test func remoteWorkDetailEnforcesByteLimitForLargeSubagentAndTaskOutput() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let steps = (0..<80).map { index in
        AgentSubagent.Step(id: "s\(index)", kind: .text, text: String(repeating: "Step \(index) output text. ", count: 40))
    }
    let hugeAgent = AgentSubagent(
        id: "sub-big",
        title: "Large sub-agent",
        type: "general-purpose",
        prompt: String(repeating: "Prompt line.\n", count: 500),
        background: false,
        depth: 1,
        status: .completed,
        startedAt: now.addingTimeInterval(-120),
        endedAt: now,
        report: String(repeating: "Report line.\n", count: 1000),
        steps: steps,
        droppedSteps: 5
    )

    let subDetail = RemoteWorkDetail.forSubagent(hugeAgent)
    let subEncoded = subDetail.encodedJSON()
    #expect(subEncoded.utf8.count <= RemoteWorkDetail.maxEncodedBytes)
    #expect(subDetail.truncated == true)
    #expect((subDetail.droppedSteps ?? 0) >= 5)

    let hugeTask = AgentBackgroundTask(
        id: "task-big",
        kind: .shell,
        title: "Long log",
        command: String(repeating: "echo hi && ", count: 400),
        status: .running,
        startedAt: now.addingTimeInterval(-60)
    )
    let output = AgentTaskOutput(text: String(repeating: "log line 0123456789\n", count: 2500), totalBytes: 50_000, truncated: false)
    let taskDetail = RemoteWorkDetail.forBackgroundTask(hugeTask, output: output, outputError: nil)
    let taskEncoded = taskDetail.encodedJSON()
    #expect(taskEncoded.utf8.count <= RemoteWorkDetail.maxEncodedBytes)
    #expect(taskDetail.outputTruncated == true)
    #expect(taskDetail.truncated == true)
}

@Test func remoteSkillsListFitsOneLivePacket() throws {
    func skills(_ count: Int, name: String = "skill", description: String) -> [SkillInfo] {
        (0..<count).map { SkillInfo(name: "\(name)-\($0)", description: description, path: "/private/\($0)", origin: .project) }
    }
    let small = RemoteSkillsList(skills(2, description: String(repeating: "d", count: 500)), syntax: .slash)
    #expect(small.truncated == nil)
    #expect(small.skills[0].name == "project:skill-0" && small.skills[0].invocation == "/project:skill-0 " && small.skills[0].origin == "project")
    #expect(small.skills[0].description.count == RemoteSkillItem.descriptionLimit)
    #expect(!small.encodedJSON().contains("/private/"))
    #expect(RemoteSkillsList(skills(1, description: ""), syntax: .dollar).skills[0].invocation == "$skill-0 ")

    let many = RemoteSkillsList(skills(130, description: "short"), syntax: .slash)
    #expect(many.skills.count == RemoteSkillsList.maxSkills && many.truncated == true)

    let heavy = RemoteSkillsList(skills(100, description: String(repeating: "\u{1}", count: 160)), syntax: .slash).encodedJSON()
    #expect(heavy.utf8.count <= RemoteSkillsList.maxEncodedBytes)
    let decoded = try JSONDecoder().decode(RemoteSkillsList.self, from: Data(heavy.utf8))
    #expect(decoded.truncated == true && !decoded.skills.isEmpty && decoded.skills.count < 100)
}

private func archivedChat(_ index: Int = 0, snippet: String? = nil) -> RemoteArchiveChat {
    RemoteArchiveChat(id: "chat-\(index)", project: "p", title: String(repeating: "t", count: 500), updated: "2026-12-30T00:00:00Z",
                      agent: "claude", snippet: snippet, canSend: true, canDelete: true)
}

@Test func remoteArchiveListMovesWhatDoesNotFitToTheNextPage() throws {
    let last = RemoteArchiveList(chats: [archivedChat()], offset: 50, total: 51)
    #expect(last.nextOffset == nil && last.chats[0].title.count == RemoteArchiveChat.titleLimit)

    let heavy = RemoteArchiveList(chats: (0..<50).map { archivedChat($0, snippet: String(repeating: "\u{1}", count: 900)) }, offset: 50, total: 200)
    #expect(heavy.nextOffset == 100)
    let encoded = heavy.encodedJSON()
    #expect(encoded.utf8.count <= RemoteArchiveList.maxEncodedBytes)
    let decoded = try JSONDecoder().decode(RemoteArchiveList.self, from: Data(encoded.utf8))
    #expect(!decoded.chats.isEmpty && decoded.chats.count < 50 && decoded.total == 200)
    #expect(decoded.nextOffset == 50 + decoded.chats.count)
}

@Test func remoteArchiveChatDetailPagesBackThroughEveryMessageWithinOnePacket() throws {
    let history = (0..<95).map { RemoteMessage(id: "m\($0)", role: $0 % 2 == 0 ? "user" : "assistant", text: String(repeating: "ж", count: 1000)) }
    var read: [String] = [], cursor: String?, pages = 0
    repeat {
        let encoded = RemoteArchiveChatDetail(chat: archivedChat(), history: history, before: cursor).encodedJSON()
        #expect(encoded.utf8.count <= RemoteArchiveChatDetail.maxEncodedBytes)
        let page = try JSONDecoder().decode(RemoteArchiveChatDetail.self, from: Data(encoded.utf8))
        read = page.messages.map(\.id) + read
        cursor = page.before; pages += 1
    } while cursor != nil && pages < 100
    #expect(read == history.map(\.id))

    let unknown = RemoteArchiveChatDetail(chat: archivedChat(), history: history, before: "gone")
    #expect(unknown.messages.isEmpty && unknown.before == nil)

    let huge = RemoteArchiveChatDetail(chat: archivedChat(), history: [RemoteMessage(id: "big", role: "assistant", text: String(repeating: "\u{1}", count: 50_000))])
    #expect(huge.messages[0].truncated == true)
    let cut = try JSONDecoder().decode(RemoteArchiveChatDetail.self, from: Data(huge.encodedJSON().utf8))
    #expect(cut.messages.count == 1 && cut.messages[0].truncated == true && !cut.messages[0].text.isEmpty)
}

@Test func remoteDeleteCommandCarriesItsConfirmationAndOlderPayloadsStillDecode() throws {
    let command = try RemoteCommand.deleteChat(owner: "o", device: "d", project: "p", chat: "c", confirmed: true)
    let control = try command.control()
    #expect(command.chat == "delete-chat:c" && control.action == "delete_chat" && control.chat == "c" && control.confirmed == true)
    #expect(try JSONDecoder().decode(RemoteControl.self, from: Data(#"{"action":"delete_chat","chat":"c"}"#.utf8)).confirmed == nil)
    let old = try JSONDecoder().decode(RemoteChat.self, from: Data(#"{"id":"c","project":"p","title":"t","running":false,"messages":[],"approvals":[]}"#.utf8))
    #expect(old.canArchive == nil && old.archiveBlockReason == nil && old.canDelete == nil)
}

@Test func remoteProjectChatsPageMovesWhatDoesNotFitToTheNextPage() throws {
    let all = (0..<120).map { index in
        var chat = RemoteSidebarChat(id: "chat-\(index)", project: "p", title: String(repeating: "t", count: 500), updated: "2026-12-30T00:00:00Z", running: false)
        chat.state = RemoteChatState(section: "done", summary: String(repeating: "\u{1}", count: 300))
        return chat
    }
    var read: [String] = [], offset: Int? = 0, pages = 0
    while let start = offset, pages < 120 {
        let encoded = RemoteProjectChatsPage(chats: Array(all[start...].prefix(RemoteProjectChatsPage.pageSize)), offset: start, total: all.count).encodedJSON()
        #expect(encoded.utf8.count <= RemoteProjectChatsPage.maxEncodedBytes)
        let page = try JSONDecoder().decode(RemoteProjectChatsPage.self, from: Data(encoded.utf8))
        #expect(page.offset == start && page.total == all.count && page.chats.count < RemoteProjectChatsPage.pageSize)
        read += page.chats.map(\.id); offset = page.nextOffset; pages += 1
    }
    #expect(read == all.map(\.id))
}

@Test func remoteProjectHiddenCommandNamesItsProjectAndOlderPayloadsStillDecode() throws {
    let project = UUID().uuidString
    let command = try RemoteCommand.setProjectHidden(owner: "o", device: "d", project: project, hidden: true)
    try command.validate()
    #expect(command.chat == "project-hidden:" + project.lowercased())
    #expect(try command.control().action == "set_project_hidden" && command.control().hidden == true)
    var foreign = command
    foreign.chat = RemoteControl.projectHiddenPrefix + UUID().uuidString.lowercased()
    #expect(throws: RemoteFailure.self) { try foreign.validate() }
    var incomplete = command
    incomplete.text = #"{"action":"set_project_hidden"}"#
    #expect(throws: RemoteFailure.self) { try incomplete.validate() }

    let old = try JSONDecoder().decode(RemoteProject.self, from: Data(#"{"id":"p","name":"P"}"#.utf8))
    #expect(old.git == nil && old.folderMissing == nil && old.chatCount == nil)
    let clean = RemoteGitStatus(GitStatus(branch: "main", commit: "0123456789"))
    #expect(clean.branch == "main" && clean.detached == nil && clean.ahead == nil && clean.behind == nil && clean.changed == nil)
    let detached = RemoteGitStatus(GitStatus(commit: "0123456789", ahead: 1, behind: 2, changedFiles: 3))
    #expect(detached.branch == "0123456" && detached.detached == true && detached.ahead == 1 && detached.behind == 2 && detached.changed == 3)
}

@Test func remotePlanCommandsValidateAndNeverLookLikeMessages() throws {
    let plan = UUID().uuidString, step = UUID().uuidString
    for action in ["reset_uncertain", "restore_dismissed", "skip", "unskip"] {
        let command = try RemoteCommand.handoffPlanStepAction(owner: "o", device: "d", project: UUID().uuidString, chat: "c",
                                                              payload: .init(planID: plan, stepID: step, action: action))
        try command.validate()
        #expect(command.kind == "queue" && RemoteCommand.isQueueControlText(command.text))
        #expect(try command.handoffPlanStepActionPayload() == .init(planID: plan.lowercased(), stepID: step.lowercased(), action: action))
    }
    #expect(throws: RemoteFailure.self) { try RemoteHandoffPlanStepAction(planID: plan, stepID: step, action: "launch").validate() }
    #expect(throws: RemoteFailure.self) { try RemoteHandoffPlanStepAction(planID: "../x", stepID: step, action: "skip").validate() }
    for policy in ["plan_branch", "per_step"] {
        var command = try RemoteCommand.handoffPlanDeliveryPolicy(owner: "o", device: "d", project: UUID().uuidString, chat: "c", payload: .init(planID: plan, deliveryPolicy: policy))
        try command.validate()
        #expect(RemoteCommand.isQueueControlText(command.text))
        #expect(try command.handoffPlanDeliveryPolicyPayload() == .init(planID: plan.lowercased(), deliveryPolicy: policy))
        command.turn = "t"
        #expect(throws: RemoteFailure.self) { try command.validate() }
    }
    #expect(throws: RemoteFailure.self) { try RemoteHandoffPlanDeliveryPolicy(planID: plan, deliveryPolicy: "other").validate() }
    #expect(throws: RemoteFailure.self) { try RemoteHandoffPlanDeliveryPolicy(planID: "../x", deliveryPolicy: "per_step").validate() }
    for command in [RemoteCommand.handoffPlanDequeue(owner: "o", device: "d", project: UUID().uuidString, chat: "c", planID: plan),
                    RemoteCommand.handoffPlanClose(owner: "o", device: "d", project: UUID().uuidString, chat: "c", planID: plan)] {
        try command.validate()
        #expect(RemoteCommand.isQueueControlText(command.text))
        var broken = command
        broken.text += "x"
        #expect(throws: RemoteFailure.self) { try broken.validate() }
        broken = command
        broken.turn = "t"
        #expect(throws: RemoteFailure.self) { try broken.validate() }
    }
}

@Test func remotePlanFieldsAreOptionalForOlderPayloads() throws {
    func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T { try JSONDecoder().decode(type, from: Data(json.utf8)) }
    let project = try decode(RemoteProject.self, #"{"id":"p","name":"P"}"#)
    #expect(project.activePlans == nil && project.recentDone == nil)
    let chat = try decode(RemoteChat.self, #"{"id":"c","project":"p","title":"C","running":false,"messages":[],"approvals":[]}"#)
    #expect(chat.handoffParentChatID == nil && chat.handoffChildren == nil && chat.handoffProposalID == nil)
    let plan = try decode(RemoteHandoffPlan.self, #"{"id":"p","title":"P","sourceChatID":"c","completedCount":0,"totalSteps":0,"planImmutableDigest":"d","steps":[]}"#)
    #expect(plan.projectID == nil && plan.queueState == nil && plan.canClose == nil)
    let control = try decode(RemoteControl.self, #"{"action":"card_action"}"#)
    #expect(control.bodyLoaded == nil)
}

@Test func remoteDetailPayloadsFitOneLivePacket() throws {
    // Quotes and line breaks grow in JSON.
    let long = String(repeating: "\"Строка\"\n", count: 20_000), files = (0..<3_000).map { "Sources/File\($0).swift" }
    let small = RemoteBacklogDetail(project: "p", item: "i", sourceText: "Text", file: "BACKLOG.md")
    #expect(try JSONDecoder().decode(RemoteBacklogDetail.self, from: Data(small.encodedJSON().utf8)) == small)
    let encoded = RemoteBacklogDetail(project: "p", item: "i", summary: long, sourceText: long, predictedFiles: files, protectedFiles: files).encodedJSON()
    #expect(encoded.utf8.count <= RemoteBacklogDetail.maxEncodedBytes)
    let cut = try JSONDecoder().decode(RemoteBacklogDetail.self, from: Data(encoded.utf8))
    #expect(cut.project == "p" && cut.item == "i" && cut.truncated == true && cut.sourceText?.isEmpty == false && cut.predictedFiles?.isEmpty == false)

    let body = RemoteOverviewCardBody(project: "p", card: "c", digest: "d", body: long).encodedJSON()
    #expect(body.utf8.count <= RemoteOverviewCardBody.maxEncodedBytes)
    let cutBody = try JSONDecoder().decode(RemoteOverviewCardBody.self, from: Data(body.utf8))
    #expect(cutBody.digest == "d" && cutBody.truncated == true && cutBody.body?.isEmpty == false)
}

@Test func remoteChatContextUsesTheSharedThresholds() throws {
    func context(_ usage: UsageSnapshot?, nudge: String? = nil) -> RemoteChatContext? {
        RemoteChatContext(usage: usage, canCompact: true, nudgeNewChat: nudge != nil, nudgeTokensText: nudge, formatDate: { "\(Int($0.timeIntervalSince1970))" })
    }
    #expect(context(nil) == nil)
    #expect(context(UsageSnapshot(lastRequestAt: Date(), cacheTTL: 300)) == nil)

    let below = try #require(context(UsageSnapshot(last: 649, window: 1_000)))
    #expect(below.percent == 65 && below.suggestCompact == nil && below.high == nil && below.canCompact == true)
    let suggested = try #require(context(UsageSnapshot(last: 650, window: 1_000)))
    #expect(suggested.suggestCompact == true && suggested.high == nil)
    let high = try #require(context(UsageSnapshot(last: 800, window: 1_000)))
    #expect(high.percent == 80 && high.suggestCompact == true && high.high == true)

    let noWindow = try #require(context(UsageSnapshot(last: 900_000), nudge: "900k"))
    #expect(noWindow.percent == nil && noWindow.last == 900_000 && noWindow.suggestCompact == nil && noWindow.high == nil)
    #expect(noWindow.nudgeNewChat == true && noWindow.nudgeTokensText == "900k")

    let measured = Date(timeIntervalSince1970: 100)
    let full = try #require(context(UsageSnapshot(last: 1, window: 10, input: 200, cached: 150, output: 5, measuredAt: measured,
                                                  lastRequestAt: measured.addingTimeInterval(-10), cacheTTL: 300)))
    #expect(full.cachedPercent == 75 && full.input == 200 && full.cached == 150 && full.output == 5)
    #expect(full.measuredAt == "100" && full.lastRequestAt == "90" && full.cacheTTL == 300)
    #expect(try JSONDecoder().decode(RemoteChatContext.self, from: JSONEncoder().encode(full)) == full)
}

@Test func remoteCompactionMarkersFollowTheMessageBeforeThem() {
    func compaction(_ id: String, phase: String = "completed", _ value: ContextCompaction? = nil) -> TranscriptItem {
        var item = TranscriptItem(id: id, kind: "compaction", text: "", phase: phase)
        item.compaction = value
        return item
    }
    let items = [compaction("c0"), TranscriptItem(id: "u1", kind: "user", text: "Go"), TranscriptItem(id: "a1", kind: "assistant", text: "Done"),
                 TranscriptItem(id: "t1", kind: "tool", text: "ls"), compaction("c1", ContextCompaction(before: 120_000, after: 30_000, trigger: "auto")),
                 TranscriptItem(id: "u2", kind: "user", text: "More"), compaction("c2", phase: "inProgress")]
    #expect(RemoteCompactionMarker.extract(from: items) == [
        .init(id: "c0"),
        .init(id: "c1", afterMessageID: "a1", before: 120_000, after: 30_000, trigger: "auto"),
        .init(id: "c2", afterMessageID: "u2", inProgress: true),
    ])
    let many = RemoteCompactionMarker.extract(from: (0..<25).map { compaction("m\($0)") })
    #expect(many.count == RemoteCompactionMarker.chatLimit && many.first?.id == "m5" && many.last?.id == "m24")
}

@Test func remoteCompactAndDefaultModelCommandsValidate() throws {
    let project = UUID().uuidString
    let compact = try RemoteCommand.compactChat(owner: "o", device: "d", project: project, chat: "c1")
    try compact.validate()
    #expect(compact.chat == "compact-chat:c1")
    #expect(try compact.control() == RemoteControl(action: "compact_chat", chat: "c1"))
    var broken = compact
    broken.chat = "compact-chat:c2"
    #expect(throws: RemoteFailure.self) { try broken.validate() }
    for text in [#"{"action":"compact_chat"}"#, #"{"action":"compact_chat","chat":""}"#] {
        broken = compact
        broken.chat = "compact-chat:"; broken.text = text
        #expect(throws: RemoteFailure.self) { try broken.validate() }
    }

    func setDefault(_ model: String, effort: String? = nil) throws -> RemoteCommand {
        try RemoteCommand.setDefaultModel(owner: "o", device: "d", project: project, model: model, effort: effort, projectOnly: true)
    }
    let valid = try setDefault(String(repeating: "m", count: 200), effort: String(repeating: "e", count: 64))
    try valid.validate()
    #expect(valid.chat == "default-model:" + project.lowercased())
    try setDefault("m").validate()
    for command in [try setDefault(" "), try setDefault(String(repeating: "m", count: 201)), try setDefault("m", effort: String(repeating: "e", count: 65))] {
        #expect(throws: RemoteFailure.self) { try command.validate() }
    }
    broken = valid
    broken.chat = "default-model:" + UUID().uuidString.lowercased()
    #expect(throws: RemoteFailure.self) { try broken.validate() }
    broken = valid
    broken.text = #"{"action":"set_default_model","model":"m"}"#
    #expect(throws: RemoteFailure.self) { try broken.validate() }
}

@Test func remoteCodingWorkersStayCompactAndTheirDetailFitsOnePacket() throws {
    let start = Date(timeIntervalSince1970: 1_800_000_000), format = ISO8601DateFormatter().string(from:)
    let running = CodingWorkerState(id: "w1", goal: String(repeating: "g", count: 280), model: "m", effort: "high", maxTurns: 40, timeoutSeconds: 60,
                                    currentTurn: 3, activity: "Edit A.swift", startedAt: start)
    let done = CodingWorkerState(id: "w0", goal: "Fix", model: "m", effort: "low", maxTurns: 10, timeoutSeconds: 60, status: .failed, startedAt: start,
                                 finishedAt: start.addingTimeInterval(5), summary: "Report", diffStat: "2 files", changedFiles: [" M a", " M b"],
                                 error: String(repeating: "e", count: 270), verificationStatus: .passedThenModified)
    #expect(RemoteCodingWorker.compact([], formatDate: format) == nil)
    let compact = try #require(RemoteCodingWorker.compact([running, done] + Array(repeating: done, count: 9), formatDate: format))
    #expect(compact.count == RemoteCodingWorker.chatLimit && compact[0].goal.count == RemoteCodingWorker.goalLimit)
    #expect(compact[0].status == "running" && compact[0].currentTurn == 3 && compact[0].activity == "Edit A.swift" && compact[0].finishedAt == nil)
    #expect(compact[1].changedFilesCount == 2 && compact[1].error?.count == RemoteCodingWorker.errorLimit && compact[1].verificationStatus == "passed_then_modified")
    var next = compact[0]
    next.currentTurn = 4; next.activity = "Read"
    #expect(next.sameLifecycle(as: compact[0]))
    next.status = "completed"
    #expect(!next.sameLifecycle(as: compact[0]))

    let work = RemoteLiveWork(codingWorkers: compact)
    #expect(!work.isEmpty && RemoteLiveWork(codingWorkers: nil).isEmpty)
    #expect(try JSONDecoder().decode(RemoteLiveWork.self, from: Data(try #require(work.encodedJSON()).utf8)) == work)
    // A payload of an older host.
    #expect(try JSONDecoder().decode(RemoteLiveWork.self, from: Data(#"{"subagents":[],"backgroundTasks":[]}"#.utf8)).codingWorkers == nil)

    let steps = (0..<60).map { AgentSubagent.Step(id: "s\($0)", kind: .text, text: String(repeating: "я", count: 900)) }
    let timeline = CodingWorkerTimeline(CodingWorkerProgress(turn: 3, activity: nil, steps: steps, droppedSteps: 2))
    let live = RemoteWorkDetail.forCodingWorker(running, timeline: timeline)
    #expect(live.prompt == running.goal && live.report == nil && live.steps?.last?.id == "s59" && live.truncated == true)
    #expect((live.droppedSteps ?? 0) + (live.steps?.count ?? 0) == 62)
    #expect(live.encodedJSON().utf8.count <= RemoteWorkDetail.maxEncodedBytes)
    // After a restart of the app only the outcome is left.
    let finished = RemoteWorkDetail.forCodingWorker(done, timeline: nil)
    #expect(finished.report == "Report" && finished.diffStat == "2 files" && finished.changedFiles == [" M a", " M b"] && finished.steps == [])
    #expect(finished.error == done.error && finished.verificationStatus == "passed_then_modified")
    #expect(try JSONDecoder().decode(RemoteWorkDetail.self, from: Data(finished.encodedJSON().utf8)) == finished)
    var wide = done
    wide.changedFiles = Array(repeating: String(repeating: "\u{1F600}", count: 400), count: 40)
    #expect(RemoteWorkDetail.forCodingWorker(wide, timeline: nil).encodedJSON().utf8.count <= RemoteWorkDetail.maxEncodedBytes)
}

@Test func remoteStopRetryAndDismissCommandsValidate() throws {
    let project = "AAAAAAAA-1111-2222-3333-444444444444", column = project.lowercased()
    let commands: [(RemoteCommand, String, String)] = [
        (try .stopCrossReview(owner: "o", device: "d", project: project, chat: "c"), "cross-review-stop:c", "stop_cross_review"),
        (try .retryStuckTurn(owner: "o", device: "d", project: project, chat: "c", turn: "t"), "retry-stuck-turn:c", "retry_stuck_turn"),
        (try .limitResume(owner: "o", device: "d", project: project, chat: "c", choice: "arm"), "limit-resume:c", "limit_resume"),
        (try .stopBackgroundTask(owner: "o", device: "d", project: project, chat: "c"), "stop-task:c", "stop_background_task"),
        (try .stopCodingWorker(owner: "o", device: "d", project: project, chat: "c"), "stop-coding-worker:c", "stop_coding_worker"),
        (try .setTurnProgressAutoSummary(owner: "o", device: "d", project: project, enabled: false), "turn-progress-auto:" + column, "set_turn_progress_auto_summary"),
        (try .dismissHostNotice(owner: "o", device: "d", project: project, notice: "error", text: "x"), "host-notice-dismiss:" + column, "dismiss_host_notice"),
        (try .dismissHostHealthAlert(owner: "o", device: "d", project: project, id: "e"), "host-health-dismiss:" + column, "dismiss_host_health_alert"),
        (try .setLanguage(owner: "o", device: "d", project: project, language: .english), "app-language:" + column, "set_language"),
        (try .flushVerificationPool(owner: "o", device: "d", project: project, poolDigest: String(repeating: "a", count: 64)), "flush-verification-pool:" + column, "flush_verification_pool"),
        (try .dismissPoolFailure(owner: "o", device: "d", project: project, id: "f"), "pool-failure-dismiss:" + column, "dismiss_pool_failure"),
    ]
    for (command, chat, action) in commands {
        try command.validate()
        #expect(command.chat == chat)
        #expect(try command.control().action == action)
        var broken = command
        broken.chat += "x"
        #expect(throws: RemoteFailure.self) { try broken.validate() }
        // Without its parameters each one is refused.
        broken = command
        broken.text = "{\"action\":\"\(action)\"}"
        #expect(throws: RemoteFailure.self) { try broken.validate() }
    }
    #expect(throws: RemoteFailure.self) { try RemoteCommand.limitResume(owner: "o", device: "d", project: project, chat: "c", choice: "send").validate() }
    #expect(throws: RemoteFailure.self) { try RemoteCommand.dismissHostNotice(owner: "o", device: "d", project: project, notice: "all", text: nil).validate() }
}

@Test func aModelRefusalIsAMessageButNoReplyEnd() {
    let at = Date(timeIntervalSince1970: 1_800_000_000)
    let items = [TranscriptItem(id: "u", kind: "user", text: "Go"), TranscriptItem(id: "a", kind: "assistant", text: "Hm"),
                 TranscriptItem(id: "r", kind: "refusal", text: "Declined", createdAt: at)]
    let page = RemoteChatHistoryPage(items: items)
    #expect(page.messages.map(\.role) == ["user", "assistant", "refusal"] && page.total == 3 && page.messages.last?.at == ISO8601DateFormatter().string(from: at))
    #expect(RemoteMessage.resolveTimestamps(for: items, formatDate: { "\(Int($0.timeIntervalSince1970))" }).last?.at == "1800000000")
    var chat = RemoteChat(id: "c", project: "p", title: "t", running: false, messages: page.messages, approvals: [])
    #expect(chat.answerEnds == ["a"])
    // The cloud table stores it as an agent message.
    let rows = [RemoteWebMessage(id: "r", seq: 1, role: "assistant", fullText: "Declined", origin: nil, at: nil, duration: nil)]
    #expect(chat.transcript(full: rows).first?.role == "refusal")
    chat.messages = [page.messages[0], page.messages[2]]
    #expect(chat.answerEnds.isEmpty)
}

@Test func hostNoticesAreClippedAndAbsentWhenEmpty() {
    #expect(RemoteHostNotices(error: nil, warning: "") == nil)
    let notices = RemoteHostNotices(error: String(repeating: "x", count: 900), warning: nil)
    #expect(notices?.error?.count == RemoteHostNotices.textLimit && notices?.warning == nil)
}
