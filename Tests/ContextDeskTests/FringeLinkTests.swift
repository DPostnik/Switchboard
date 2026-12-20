import Foundation
import Testing
import AgentContract
@testable import ContextCore
@testable import ContextDesk
import FringeProtocol

private func action(_ kind: AgentInteraction.Kind, details: String = "ls", turnOption: Bool = false) -> PendingAction {
    PendingAction(interaction: AgentInteraction(id: UUID(), session: AgentSessionReference(connection: .originalCodex, nativeID: "n"),
                                                turn: nil, kind: kind, reason: "Run a command", details: details, canAllowTurn: turnOption), threadID: "chat")
}

@Test func fringeRequestsKeepOnlyWhatThePanelNeeds() {
    let approval = action(.approval(canAllow: true), details: String(repeating: "x", count: 5_000))
    let request = FringeLinkMapping.request(approval)
    #expect(request.id == approval.id)
    #expect(request.chatID == "chat")
    #expect(request.kind == .approval)
    #expect(request.canAllow)
    #expect(!request.canAllowTurn)
    #expect(FringeLinkMapping.request(action(.approval(canAllow: true), turnOption: true)).canAllowTurn)
    #expect(!FringeLinkMapping.request(action(.approval(canAllow: false), turnOption: true)).canAllowTurn)
    #expect(request.reason == "Run a command")
    #expect(request.details.count == FringeLinkMapping.detailsLimit)
    #expect(FringeLinkMapping.request(action(.questions([]))).kind == .question)
    #expect(FringeLinkMapping.request(action(.unsupported(message: "?"))).kind == .other)
}

@Test func fringeAnswersOnlyApprovalsTheAgentAllows() {
    let allowed = action(.approval(canAllow: true))
    let denyOnly = action(.approval(canAllow: false))
    let question = action(.questions([]))
    #expect(FringeLinkMapping.response(for: .allowOnce, to: allowed).map { "\($0)" } == "allowOnce")
    #expect(FringeLinkMapping.response(for: .deny, to: denyOnly).map { "\($0)" } == "deny")
    #expect(FringeLinkMapping.response(for: .allowOnce, to: denyOnly) == nil)
    #expect(FringeLinkMapping.response(for: .deny, to: question) == nil)
    // "For this turn" needs the agent to offer it; Codex interactions never do.
    #expect(FringeLinkMapping.response(for: .allowTurn, to: allowed) == nil)
    #expect(FringeLinkMapping.response(for: .allowTurn, to: action(.approval(canAllow: true), turnOption: true)).map { "\($0)" } == "allowTurn")
    #expect(FringeLinkMapping.response(for: .allowTurn, to: action(.approval(canAllow: false), turnOption: true)) == nil)
}

private func subagent(_ id: String, _ status: AgentSubagent.Status, background: Bool = false, started: TimeInterval, ended: TimeInterval? = nil) -> AgentSubagent {
    AgentSubagent(id: id, title: "Task \(id)", type: "Explore", prompt: "p", background: background, depth: 1, status: status,
                  activity: status == .running ? "Reading" : nil, startedAt: Date(timeIntervalSince1970: started),
                  endedAt: ended.map { Date(timeIntervalSince1970: $0) })
}

@Test func fringeSubagentsFollowTheirChatRunningFirst() {
    let agents = [subagent("old", .completed, started: 10, ended: 20), subagent("bg", .running, background: true, started: 40),
                  subagent("new", .failed, started: 30, ended: 50), subagent("fg", .running, started: 35)]
    let sent = FringeLinkMapping.subagents(agents, chatID: "chat")
    #expect(sent.map(\.id) == ["fg", "bg", "new", "old"])
    #expect(sent.allSatisfy { $0.chatID == "chat" })
    #expect(sent.map(\.status) == [.running, .running, .failed, .completed])
    #expect(sent.map(\.background) == [false, true, false, false])
    #expect(sent[0].activity == "Reading" && sent[0].type == "Explore" && sent[0].ended == nil)
    #expect(sent[3].ended == Date(timeIntervalSince1970: 20))
    #expect(FringeLinkMapping.subagents(agents, chatID: "chat", limit: 2).map(\.id) == ["fg", "bg"])
    // Only sub-agents of the chats the panel shows travel with the snapshot.
    let now = Date()
    let chat = NotchChat(id: "chat", title: "T", project: "P", phase: .working, updated: now)
    let hidden = NotchChat(id: "hidden", title: "H", project: "P", phase: .working, updated: now)
    let snapshot = NotchIslandController.Snapshot(chats: [chat, hidden], ordered: [chat], actions: [], working: ["chat"], waitingChats: [],
                                                  subagents: ["chat": [agents[1]], "hidden": [agents[3]]])
    #expect(FringeLinkMapping.snapshot(snapshot).subagents.map(\.id) == ["bg"])
}

@Test func fringeChatsMapEveryPhase() {
    let now = Date()
    let phases: [NotchChat.Phase] = [.waiting, .working, .finished, .background]
    let modern = phases.map {
        FringeLinkMapping.chat(NotchChat(id: "c", title: "T", project: "P", phase: $0, activity: "a", since: now, updated: now),
                               supportsBackgroundPhase: true).phase
    }
    #expect(modern == [.waiting, .working, .finished, .background])
    // Older Fringe builds without `.backgroundTasks` receive `.working` instead of `.background` so decoding never fails.
    let legacy = phases.map {
        FringeLinkMapping.chat(NotchChat(id: "c", title: "T", project: "P", phase: $0, activity: "a", since: now, updated: now),
                               supportsBackgroundPhase: false).phase
    }
    #expect(legacy == [.waiting, .working, .finished, .working])
}

@Test func fringeBackgroundTasksFollowTheirChatRunningFirstAndRoundTrip() throws {
    let tasks = [
        AgentBackgroundTask(id: "done-old", kind: .shell, title: "Old build", command: "npm run build", status: .completed,
                            startedAt: Date(timeIntervalSince1970: 10), endedAt: Date(timeIntervalSince1970: 20)),
        AgentBackgroundTask(id: "dev", kind: .shell, title: "Dev server", command: "npm run dev", status: .running,
                            activity: "Listening on :3000", startedAt: Date(timeIntervalSince1970: 30)),
        AgentBackgroundTask(id: "mon", kind: .monitor, title: "Watcher", status: .running,
                            startedAt: Date(timeIntervalSince1970: 25))
    ]
    let sent = FringeLinkMapping.backgroundTasks(tasks, chatID: "chat")
    #expect(sent.map(\.id) == ["mon", "dev", "done-old"])
    #expect(sent.map(\.status) == [.running, .running, .completed])
    #expect(sent.map(\.kind) == [.monitor, .shell, .shell])
    #expect(sent[1].command == "npm run dev" && sent[1].activity == "Listening on :3000")
    #expect(FringeLinkMapping.backgroundTasks(tasks, chatID: "chat", limit: 2).map(\.id) == ["mon", "dev"])

    let now = Date(timeIntervalSince1970: 100)
    let chat = NotchChat(id: "chat", title: "Web", project: "P", phase: .background, activity: "Background tasks: 1 running", since: Date(timeIntervalSince1970: 30), updated: now)
    let hidden = NotchChat(id: "hidden", title: "H", project: "P", phase: .background, updated: now)
    let snapshot = NotchIslandController.Snapshot(chats: [chat, hidden], ordered: [chat], actions: [], working: [], waitingChats: [],
                                                  backgroundTasks: ["chat": [tasks[1]], "hidden": [tasks[0]]])
    let wire = FringeLinkMapping.snapshot(snapshot, supportsBackgroundPhase: true)
    #expect(wire.chats.first?.phase == .background)
    #expect(wire.backgroundTasks.map(\.id) == ["dev"])
    let encoded = try FringeCodec.encode(.snapshot(wire))
    let decoded = try FringeCodec.decode(encoded.dropLast())
    #expect(decoded == .snapshot(wire))
}

@Test func fringeSnapshotWirePayloadMatchesGoldenJSON() throws {
    let t0 = Date(timeIntervalSince1970: 1_700_000_000) // 2023-11-14T22:13:20.000Z
    let t1 = Date(timeIntervalSince1970: 1_700_000_060) // 2023-11-14T22:14:20.000Z
    let t2 = Date(timeIntervalSince1970: 1_700_000_120) // 2023-11-14T22:15:20.000Z
    let t3 = Date(timeIntervalSince1970: 1_700_000_180) // 2023-11-14T22:16:20.000Z

    let waitingChat = NotchChat(id: "chat-wait", title: "Deploy", project: "Switchboard", phase: .waiting, activity: nil, since: nil, updated: t0)
    let workingChat = NotchChat(id: "chat-work", title: "Refactor", project: "Switchboard", phase: .working, activity: "Editing", since: t1, updated: t2)
    let finishedChat = NotchChat(id: "chat-done", title: "Audit", project: "Fringe", phase: .finished, activity: nil, since: nil, updated: t1)
    let bgChat = NotchChat(id: "chat-bg", title: "Web Dev", project: "Fringe", phase: .background, activity: "Dev server", since: t0, updated: t3)
    let hiddenChat = NotchChat(id: "chat-hidden", title: "Hidden", project: "Other", phase: .working, activity: "Hidden", since: t0, updated: t0)

    let approvalID = try #require(UUID(uuidString: "11111111-2222-3333-4444-555555555555"))
    let approval = PendingAction(
        interaction: AgentInteraction(
            id: approvalID,
            session: AgentSessionReference(connection: .originalCodex, nativeID: "native-1"),
            turn: "turn-1",
            kind: .approval(canAllow: true),
            reason: "Run tests",
            details: "swift test",
            canAllowTurn: true
        ),
        threadID: "chat-wait"
    )
    let subRunning = AgentSubagent(
        id: "sub-run", title: "Explore", type: "research", prompt: "Inspect", background: true,
        depth: 1, status: .running, activity: "Reading", startedAt: t1, endedAt: nil
    )
    let subHidden = AgentSubagent(
        id: "sub-hidden", title: "Ignored", type: "research", prompt: "Ignore", background: false,
        depth: 1, status: .running, activity: nil, startedAt: t0, endedAt: nil
    )
    let bgTask = AgentBackgroundTask(
        id: "bg-dev", kind: .shell, title: "Dev server", command: "npm run dev", status: .running,
        activity: "Listening", startedAt: t0, endedAt: nil
    )
    let bgHidden = AgentBackgroundTask(
        id: "bg-hidden", kind: .monitor, title: "Hidden watcher", command: nil, status: .running,
        activity: nil, startedAt: t0, endedAt: nil
    )

    let ordered = [waitingChat, workingChat, finishedChat, bgChat]
    let snapshot = NotchIslandController.Snapshot(
        chats: ordered + [hiddenChat],
        ordered: ordered,
        actions: [approval],
        working: ["chat-work"],
        waitingChats: ["chat-wait"],
        subagents: ["chat-work": [subRunning], "chat-hidden": [subHidden]],
        backgroundTasks: ["chat-bg": [bgTask], "chat-hidden": [bgHidden]]
    )

    let wire = FringeLinkMapping.snapshot(snapshot, supportsBackgroundPhase: true)
    let encoded = try String(decoding: FringeCodec.encode(.snapshot(wire)), as: UTF8.self)
    let expectedTitle = approval.title
    let expected = "{\"payload\":{\"backgroundTasks\":[{\"activity\":\"Listening\",\"chatID\":\"chat-bg\",\"command\":\"npm run dev\",\"id\":\"bg-dev\",\"kind\":\"shell\",\"since\":\"2023-11-14T22:13:20.000\",\"status\":\"running\",\"title\":\"Dev server\"}],\"chats\":[{\"id\":\"chat-wait\",\"phase\":\"waiting\",\"project\":\"Switchboard\",\"title\":\"Deploy\",\"updated\":\"2023-11-14T22:13:20.000\"},{\"activity\":\"Editing\",\"id\":\"chat-work\",\"phase\":\"working\",\"project\":\"Switchboard\",\"since\":\"2023-11-14T22:14:20.000\",\"title\":\"Refactor\",\"updated\":\"2023-11-14T22:15:20.000\"},{\"id\":\"chat-done\",\"phase\":\"finished\",\"project\":\"Fringe\",\"title\":\"Audit\",\"updated\":\"2023-11-14T22:14:20.000\"},{\"activity\":\"Dev server\",\"id\":\"chat-bg\",\"phase\":\"background\",\"project\":\"Fringe\",\"since\":\"2023-11-14T22:13:20.000\",\"title\":\"Web Dev\",\"updated\":\"2023-11-14T22:16:20.000\"}],\"requests\":[{\"canAllow\":true,\"canAllowTurn\":true,\"chatID\":\"chat-wait\",\"details\":\"swift test\",\"id\":\"11111111-2222-3333-4444-555555555555\",\"kind\":\"approval\",\"reason\":\"Run tests\",\"title\":\"\(expectedTitle)\"}],\"subagents\":[{\"activity\":\"Reading\",\"background\":true,\"chatID\":\"chat-work\",\"id\":\"sub-run\",\"since\":\"2023-11-14T22:14:20.000\",\"status\":\"running\",\"title\":\"Explore\",\"type\":\"research\"}]},\"type\":\"snapshot\",\"version\":1}\n"
    #expect(encoded == expected)
    #expect(try FringeCodec.decode(Data(encoded.utf8).dropLast()) == .snapshot(wire))
}

@MainActor @Test func fringeSnapshotFromDeskModelMatchesGoldenPipeline() async throws {
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    let t1 = Date(timeIntervalSince1970: 1_700_000_060)
    let t2 = Date(timeIntervalSince1970: 1_700_000_120)

    let model = DeskModel()
    let project = Project(path: "/tmp/switchboard")
    var waitChat = Chat(id: "c-wait", projectID: project.id, title: "Approve", model: "")
    waitChat.updated = t0
    var workChat = Chat(id: "c-work", projectID: project.id, title: "Subagent", model: "")
    workChat.updated = t1
    var doneChat = Chat(id: "c-done", projectID: project.id, title: "Finished", model: "")
    doneChat.updated = t1
    doneChat.unreadCompletionID = "turn:c-done:1"
    var bgChat = Chat(id: "c-bg", projectID: project.id, title: "Server", model: "")
    bgChat.updated = t2
    var archivedChat = Chat(id: "c-arch", projectID: project.id, title: "Archived", model: "")
    archivedChat.updated = t2
    archivedChat.archived = true
    archivedChat.unreadCompletionID = "turn:c-arch:1"

    model.state.projects = [project]
    model.state.chats = [bgChat, doneChat, workChat, waitChat, archivedChat]

    let waitSession = try #require(waitChat.nativeSession)
    let workSession = try #require(workChat.nativeSession)
    let bgSession = try #require(bgChat.nativeSession)

    let approvalID = try #require(UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"))
    model.pending = [
        PendingAction(
            interaction: AgentInteraction(
                id: approvalID,
                session: waitSession,
                turn: "t-wait",
                kind: .approval(canAllow: true),
                reason: "Approve build",
                details: "zsh scripts/build-app.sh",
                canAllowTurn: false
            ),
            threadID: waitChat.id
        )
    ]
    await model.receive(.init(session: workSession, payload: .subagents([
        AgentSubagent(id: "sub-1", title: "Researcher", type: "research", prompt: "Check", background: true,
                      depth: 1, status: .running, activity: "Scanning", startedAt: t1)
    ])))
    await model.receive(.init(session: bgSession, payload: .backgroundTasks([
        AgentBackgroundTask(id: "bg-1", kind: .shell, title: "Dev server", command: "npm run dev",
                            status: .running, activity: "Ready", startedAt: t0)
    ])))

    let snapshot = NotchIslandController.snapshot(model: model)
    #expect(snapshot.ordered.map(\.id) == ["c-wait", "c-work", "c-done", "c-bg"])
    #expect(snapshot.working == ["c-work"])
    #expect(snapshot.waitingChats == ["c-wait"])
    #expect(!snapshot.chats.contains { $0.id == "c-arch" })

    let wire = FringeLinkMapping.snapshot(snapshot, supportsBackgroundPhase: true)
    #expect(wire.chats.map(\.id) == ["c-wait", "c-work", "c-done", "c-bg"])
    #expect(wire.chats.map(\.phase) == [.waiting, .working, .finished, .background])
    #expect(wire.requests.map(\.id) == [approvalID.uuidString])
    #expect(wire.subagents.map(\.id) == ["sub-1"])
    #expect(wire.backgroundTasks.map(\.id) == ["bg-1"])

    let encoded = try FringeCodec.encode(.snapshot(wire))
    let decoded = try FringeCodec.decode(encoded.dropLast())
    #expect(decoded == .snapshot(wire))
}
