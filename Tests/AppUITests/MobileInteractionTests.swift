@_spi(NativeProtocol) import CodexAdapter
import AgentContract
import AppCore
import Foundation
import Testing
import TestSupport
@testable import AppUI

// Phone answers to questions and forms, messages for a working chat, and role add-ons (Stage 2).

private func question(_ id: String, _ text: String, options: [AgentInteraction.Field.Option] = [], secret: Bool = false, header: String? = nil) -> AgentInteraction.Field {
    .init(id: id, text: text, options: options, secret: secret, required: true, header: header)
}
private func interaction(_ kind: AgentInteraction.Kind) -> AgentInteraction {
    AgentInteraction(id: UUID(), session: .init(connection: .originalCodex, nativeID: "t"), turn: "v1", kind: kind, reason: nil, details: "")
}

@Test func phoneQuestionsKeepEveryAnswerableDetailAndMarkTheRestMacOnly() throws {
    let pick = question("pick", "Which approach?", options: [.init(label: "A", description: "First", preview: "code A"), .init(label: "B")], header: " Approach ")
    let published = try #require(RemoteInteraction(interaction(.questions([pick, question("name", "Name it")]))))
    #expect(published.kindValue == .questions && published.canAnswer && !published.canDecline && published.macOnly == nil)
    #expect(published.questions[0].header == "Approach" && published.questions[0].allowsOther && published.questions[0].multiSelect == nil)
    #expect(published.questions[0].options == [RemoteQuestionOption(label: "A", description: "First", preview: "code A"), RemoteQuestionOption(label: "B")])
    // Every question needs an answer; an option is sent by its exact label, free text is allowed as on the desktop.
    try published.validate(answers: ["pick": "A", "name": "Свой ответ / own answer"])
    try published.validate(answers: ["pick": "Something else", "name": "x"])
    #expect(throws: RemoteFailure.self) { try published.validate(answers: ["pick": "A"]) }
    #expect(throws: RemoteFailure.self) { try published.validate(answers: ["pick": "A", "name": "  "]) }
    #expect(throws: RemoteFailure.self) { try published.validate(answers: ["pick": "A", "name": "x", "extra": "y"]) }
    #expect(throws: RemoteFailure.self) { try published.validate(answers: ["pick": "A", "name": String(repeating: "x", count: RemoteInteraction.answerBytes + 1)]) }
    var closed = published
    closed.questions[0].allowsOther = false
    #expect(throws: RemoteFailure.self) { try closed.validate(answers: ["pick": "C", "name": "x"]) }

    // Lossy or unsafe requests are published for reading only.
    let secret = try #require(RemoteInteraction(interaction(.questions([question("token", "Token", secret: true)]))))
    #expect(!secret.canAnswer && secret.macOnlyReason == .secret && secret.macOnlyMessage != nil)
    #expect(throws: RemoteFailure.self) { try secret.validate(answers: ["token": "value"]) }
    let longLabel = try #require(RemoteInteraction(interaction(.questions([question("q", "Q", options: [.init(label: String(repeating: "l", count: RemoteInteraction.labelLimit + 1))])]))))
    #expect(!longLabel.canAnswer && longLabel.macOnlyReason == .tooLarge && longLabel.questions[0].options[0].label.count == RemoteInteraction.labelLimit)
    let many = try #require(RemoteInteraction(interaction(.questions((0..<(RemoteInteraction.questionLimit + 1)).map { question("q\($0)", "Q\($0)") }))))
    #expect(!many.canAnswer && many.questions.count == RemoteInteraction.questionLimit)
    let wordy = (0..<8).map { index in
        question("q\(index)", String(repeating: "t", count: 1500), options: (0..<12).map { .init(label: "o\($0)", description: String(repeating: "d", count: 600), preview: String(repeating: "p", count: 1500)) })
    }
    let budget = try #require(RemoteInteraction(interaction(.questions(wordy))))
    #expect(!budget.canAnswer && budget.macOnlyReason == .tooLarge)
    #expect(budget.questions.allSatisfy { $0.options.allSatisfy { $0.description == nil && $0.preview == nil } })
    #expect(try JSONEncoder().encode(budget).count < 40_000)

    let form = try #require(RemoteInteraction(interaction(.form(message: "Fill in", fields: [.init(id: "name", text: "Name", options: [], secret: false, required: false)]))))
    #expect(form.kindValue == .form && form.canAnswer && form.canDecline && form.message == "Fill in")
    try form.validate(answers: [:])
    let link = try #require(RemoteInteraction(interaction(.link(message: "Sign in", url: URL(string: "https://example.com")!))))
    #expect(!link.canAnswer && link.canDecline && link.macOnlyReason == .link)
    let unsupported = try #require(RemoteInteraction(interaction(.unsupported(message: "Enum form"))))
    #expect(!unsupported.canAnswer && unsupported.canDecline && unsupported.macOnlyReason == .unsupported)
    #expect(RemoteInteraction(interaction(.approval(canAllow: true))) == nil)
    var stripped = published
    stripped.requireMac(.setup)
    #expect(!stripped.canAnswer && stripped.macOnlyReason == .setup)
    // Both languages carry wording for every reason.
    for reason in RemoteInteraction.MacOnly.allCases {
        #expect(!reason.message(language: .russian).isEmpty && reason.message(language: .english) != reason.message(language: .russian))
    }
}

@Test func phoneProtocolAdditionsDecodeBothWaysAndCommandsFailClosed() throws {
    // Snapshots and settings from older hosts decode with every addition absent.
    let old = try JSONDecoder().decode(RemoteChat.self, from: Data(#"{"id":"c","project":"p","title":"t","running":true,"messages":[],"approvals":[],"settings":{"options":{"model":"m"},"projectAccess":"standard","canEdit":true}}"#.utf8))
    #expect(old.interactions == nil && old.queue == nil && old.canQueue == nil && old.canInterrupt == nil && old.queuePaused == nil)
    #expect(old.settings?.addOns == nil && old.settings?.options.addOns == nil)
    // A kind or reason from a newer host never breaks decoding.
    let future = try JSONDecoder().decode(RemoteInteraction.self, from: Data(#"{"id":"x","kind":"poll","questions":[],"canAnswer":false,"canDecline":false,"macOnly":"future"}"#.utf8))
    #expect(future.kindValue == nil && future.macOnlyReason == nil && future.macOnlyMessage != nil)

    let owner = UUID().uuidString, device = UUID().uuidString, project = UUID().uuidString
    let handle = UUID().uuidString
    let answer = RemoteCommand.answer(owner: owner, device: device, project: project, chat: "c", interaction: handle, answers: ["q": "A"])
    try answer.validate()
    #expect(answer.needsInteractionSchema && answer.kind == "answer")
    let decoded = try JSONDecoder().decode(RemoteCommand.self, from: JSONEncoder().encode(answer))
    #expect(decoded.answers == ["q": "A"] && decoded.approval == handle)
    var broken = answer; broken.approval = "not-a-uuid"
    #expect(throws: RemoteFailure.self) { try broken.validate() }
    broken = answer; broken.answers = nil
    #expect(throws: RemoteFailure.self) { try broken.validate() }
    broken = answer; broken.text = "text"
    #expect(throws: RemoteFailure.self) { try broken.validate() }
    broken = answer; broken.kind = "send"; broken.text = "hi"
    #expect(throws: RemoteFailure.self) { try broken.validate() } // only answer carries answers
    // Sends that do not use the new fields keep the old envelope and need no new schema.
    let send = RemoteCommand(owner: owner, device: device, project: project, chat: "c", kind: "send", text: "hi")
    let sendJSON = String(decoding: try JSONEncoder().encode(send), as: UTF8.self)
    #expect(!send.needsInteractionSchema && !sendJSON.contains("answers"))

    let queue = RemoteCommand.queue(owner: owner, device: device, project: project, chat: "c", text: "Next")
    try queue.validate()
    #expect(queue.needsInteractionSchema && queue.turn == nil)
    #expect(throws: RemoteFailure.self) { try RemoteCommand.queue(owner: owner, device: device, project: project, chat: "c", text: " ").validate() }
    let interrupt = RemoteCommand.interruptAndSend(owner: owner, device: device, project: project, chat: "c", turn: "turn-1", text: "Instead")
    try interrupt.validate()
    broken = interrupt; broken.turn = nil
    #expect(throws: RemoteFailure.self) { try broken.validate() }
    broken = interrupt; broken.turn = ""
    #expect(throws: RemoteFailure.self) { try broken.validate() }
    let decline = RemoteCommand.decline(owner: owner, device: device, project: project, chat: "c", interaction: handle)
    try decline.validate()
    #expect(decline.kind == "deny" && !decline.needsInteractionSchema)
    var unknown = queue; unknown.kind = "steer"
    #expect(throws: RemoteFailure.self) { try unknown.validate() }

    // Settings: a role or add-ons need the new schema; an add-on change must say which add-ons the phone saw.
    let seen = RemoteChatSettings(options: RemoteChatOptions(model: "m", role: "editor", addOns: []), projectAccess: .standard, canEdit: true,
                                  addOns: [RemoteAddOnOption(id: "mail", name: "Mail")], projectAddOns: [])
    let configure = RemoteCommand.configure(owner: owner, device: device, project: project, chat: "c",
                                            options: RemoteChatOptions(model: "m", role: "reader", addOns: ["mail"]), expected: seen)
    try configure.validate()
    #expect(configure.needsInteractionSchema && configure.settings?.options.addOns == ["mail"] && configure.settings?.expected?.addOns == [])
    var blind = configure; blind.settings?.expected?.addOns = nil
    #expect(throws: RemoteFailure.self) { try blind.validate() }
    // Unchanged add-ons, or a host that offers none, are left out on both sides: the Mac keeps the chat's add-ons.
    var modelOnly = RemoteChatSettings(options: RemoteChatOptions(model: "m", addOns: ["mail"]), projectAccess: .standard, canEdit: true,
                                       addOns: [RemoteAddOnOption(id: "mail", name: "Mail")])
    var unchanged = RemoteCommand.configure(owner: owner, device: device, project: project, chat: "c", options: RemoteChatOptions(model: "n", addOns: ["mail"]), expected: modelOnly)
    try unchanged.validate()
    #expect(unchanged.settings?.options.addOns == nil && unchanged.settings?.expected?.addOns == nil && !unchanged.needsInteractionSchema)
    modelOnly.addOns = nil
    unchanged = RemoteCommand.configure(owner: owner, device: device, project: project, chat: "c", options: RemoteChatOptions(model: "m", addOns: []), expected: modelOnly)
    #expect(unchanged.settings?.options.addOns == nil && unchanged.settings?.expected?.addOns == nil)
    let plain = RemoteCommand.configure(owner: owner, device: device, project: project, chat: "c", options: RemoteChatOptions(model: "m"),
                                        expected: RemoteChatSettings(options: RemoteChatOptions(model: "m"), projectAccess: .standard, canEdit: true))
    #expect(!plain.needsInteractionSchema)
    let promote = RemoteCommand.interruptQueued(owner: owner, device: device, project: project, chat: "c", turn: "turn-1", queuedID: "q-1")
    try promote.validate()
    #expect(promote.kind == "interrupt" && promote.text == RemoteCommand.queuePromotePrefix + "q-1" && promote.turn == "turn-1")
    let editQueued = RemoteCommand.editQueued(owner: owner, device: device, project: project, chat: "c", queuedID: "q-1", text: "Updated")
    try editQueued.validate()
    #expect(editQueued.kind == "queue" && RemoteCommand.isQueueControlText(editQueued.text))
    let editFull = RemoteCommand.editQueuedFull(owner: owner, device: device, project: project, chat: "c", queuedID: "q-1", baseHash: "h", text: "New\ntext")
    #expect(editFull.kind == "queue" && editFull.text == "queue-edit-v2:q-1\nh\nNew\ntext")
    let promoteAll = RemoteCommand.interruptAllQueued(owner: owner, device: device, project: project, chat: "c", turn: "turn-1")
    #expect(promoteAll.kind == "interrupt" && promoteAll.text == "queue-promote-all" && promoteAll.turn == "turn-1")
    let sendNow = RemoteCommand.sendQueuedNow(owner: owner, device: device, project: project, chat: "c", queuedID: "q-1")
    #expect(sendNow.kind == "queue" && sendNow.text == "queue-send-now:q-1")
    let sendAllNow = RemoteCommand.sendAllQueuedNow(owner: owner, device: device, project: project, chat: "c")
    #expect(sendAllNow.kind == "queue" && sendAllNow.text == "queue-send-all-now")
    for command in [editFull, promoteAll, sendNow, sendAllNow] {
        try command.validate()
        #expect(RemoteCommand.isQueueControlText(command.text))
    }
    // A message that only starts like the command is an ordinary message.
    #expect(!RemoteCommand.isQueueControlText("queue-promote-all fails for me"))
    let removeQueued = RemoteCommand.removeQueued(owner: owner, device: device, project: project, chat: "c", queuedID: "q-1")
    try removeQueued.validate()
    #expect(removeQueued.kind == "queue" && RemoteCommand.isQueueControlText(removeQueued.text))
    let keepActive = RemoteCommand.setKeepActive(owner: owner, device: device, project: project, chat: "c", enabled: true)
    try keepActive.validate()
    #expect(keepActive.kind == "queue" && keepActive.text == "chat-keep-active:1" && RemoteCommand.isQueueControlText(keepActive.text))
    let pinChat = RemoteCommand.setPinned(owner: owner, device: device, project: project, chat: "c", enabled: false)
    try pinChat.validate()
    #expect(pinChat.kind == "queue" && pinChat.text == "chat-pin:0" && RemoteCommand.isQueueControlText(pinChat.text))
    #expect(throws: RemoteFailure.self) { try RemoteChatOptions(model: "m", addOns: ["mail", "mail"]).validate() }
    #expect(throws: RemoteFailure.self) { try RemoteChatOptions(model: "m", role: "").validate() }
    #expect(throws: RemoteFailure.self) { try RemoteChatOptions(model: "m", effort: "").validate() }
    #expect(throws: RemoteFailure.self) { try RemoteChatOptions(model: "m", effort: String(repeating: "x", count: 65)).validate() }
    // Unchanged effort is omitted on both sides; a changed effort keeps both for the stale check.
    let effortSeen = RemoteChatSettings(options: RemoteChatOptions(model: "m", effort: "medium"), projectAccess: .standard, canEdit: true)
    let effortSame = RemoteCommand.configure(owner: owner, device: device, project: project, chat: "c",
                                             options: RemoteChatOptions(model: "n", effort: "medium"), expected: effortSeen)
    #expect(effortSame.settings?.options.effort == nil && effortSame.settings?.expected?.effort == nil)
    let effortChanged = RemoteCommand.configure(owner: owner, device: device, project: project, chat: "c",
                                                options: RemoteChatOptions(model: "m", effort: "high"), expected: effortSeen)
    try effortChanged.validate()
    #expect(effortChanged.settings?.options.effort == "high" && effortChanged.settings?.expected?.effort == "medium")
    // The stale check ignores add-ons and effort only for a phone that never sent them.
    let current = RemoteChatOptions(model: "m", role: "editor", addOns: ["userChrome", "mail"], effort: "medium")
    #expect(RemoteChatOptions(model: "m", role: "editor").matches(current: current))
    #expect(RemoteChatOptions(model: "m", role: "editor", effort: "medium").matches(current: current))
    #expect(!RemoteChatOptions(model: "m", role: "editor", effort: "high").matches(current: current))
    #expect(RemoteChatOptions(model: "m", role: "editor", addOns: ["mail", "userChrome"]).matches(current: current))
    #expect(!RemoteChatOptions(model: "m", role: "editor", addOns: ["mail"]).matches(current: current))
    #expect(!RemoteChatOptions(model: "m", role: "reader").matches(current: current))

    #expect(RemoteQueuedMessage(id: "q", text: String(repeating: "x", count: RemoteQueuedMessage.textLimit + 1)).truncated == true)
    for failure in [RemoteFailure.interactionSetup, .invalidAnswer] { #expect(failure.errorDescription?.isEmpty == false) }
}

@Test @MainActor func snapshotWithoutInteractionSchemaWithdrawsPhoneActionsOnly() throws {
    var chat = RemoteChat(id: "c", project: "p", title: "t", running: true, messages: [], approvals: [])
    chat.canQueue = true; chat.canInterrupt = true
    chat.interactions = [try #require(RemoteInteraction(interaction(.questions([question("q", "Q")]))))]
    chat.queue = [RemoteQueuedMessage(id: "m", text: "waiting")]
    var snapshot = RemoteSnapshot(projects: [], chats: [chat])
    MobileRemoteHost.applyInteractionSchema(true, to: &snapshot)
    #expect(snapshot.chats[0] == chat)
    MobileRemoteHost.applyInteractionSchema(false, to: &snapshot)
    #expect(snapshot.chats[0].canQueue == nil && snapshot.chats[0].canInterrupt == nil)
    #expect(snapshot.chats[0].interactions?.first?.canAnswer == false && snapshot.chats[0].interactions?.first?.macOnlyReason == .setup)
    #expect(snapshot.chats[0].queue == chat.queue)
}

@MainActor func withWorkingChat(_ body: (WorkspaceModel, CodexConnection, AppStore, Project) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let executable = folder.appendingPathComponent("engine.py")
    try Data(#"""
    #!\#(fixturePython)
    import json, sys
    import os, pathlib
    calls = pathlib.Path(os.environ['CODEX_HOME']) / 'calls.jsonl'
    def record(m):
        with calls.open('a') as log: log.write(json.dumps(m) + '\n')
    def recorded():
        return [json.loads(line) for line in calls.read_text().splitlines()] if calls.exists() else []
    turns = 0
    threads = 0
    refusal = pathlib.Path(os.environ['CODEX_HOME']) / 'refuse-interrupt'
    for line in sys.stdin:
        m = json.loads(line)
        if 'method' not in m:
            record(m); continue
        if 'id' not in m: continue
        method = m['method']
        result = {'userAgent': 'codex/0.160.0 fixture'}
        if method == 'test/refuseInterrupt': refusal.touch()
        if method == 'turn/interrupt' and refusal.exists():
            record(m)
            print(json.dumps({'id': m['id'], 'error': {'code': -32603, 'message': 'fixture refuses'}}), flush=True)
            continue
        if method == 'thread/start':
            threads += 1
            result = {'thread': {'id': 'thread-' + str(threads)}}
        if method == 'turn/start':
            turns += 1
            result = {'turn': {'id': 'v' + str(turns)}}
        if method == 'test/emit': print(json.dumps(m['params']), flush=True)
        if method == 'test/requests': result = recorded()
        else: record(m)
        print(json.dumps({'id': m['id'], 'result': result}), flush=True)
    """#.utf8).write(to: executable)
    try installFixtureExecutable(at: executable)
    let connection = CodexConnection()
    let fixtureClient = CodexClient(transport: connection)
    try await fixtureClient.start(executable: executable, home: folder)
    let integration = CodexIntegration(client: fixtureClient)
    let store = AppStore(file: folder.appendingPathComponent("state.sqlite"))
    let model = WorkspaceModel(connection: integration, store: store, summaryExecutable: executable, summaryHome: folder)
    model.state.defaultRoute = .direct
    let project = Project(path: folder.path)
    model.state.projects = [project]; model.projectID = project.id
    model.state.chats = [Chat(id: "t", projectID: project.id, title: "Work", model: "fixture-model")]
    model.connected = true; model.authenticated = true; model.draft = "Desktop draft"
    model.codexModels = [AgentModelInfo(id: "fixture-model", displayName: "Model A", defaultEffort: "medium")]
    await integration.observe(sessions: [.init(connection: .originalCodex, nativeID: "t")])
    let reader = Task { @MainActor in
        for await event in integration.events {
            if case .interaction(let interaction) = event.payload { model.pending.append(PendingAction(interaction: interaction, threadID: "t")) }
        }
    }
    defer { reader.cancel() }
    do { try await body(model, connection, store, project); await model.shutdown() }
    catch { await model.shutdown(); throw error }
}
@MainActor private func turnStarts(_ connection: CodexConnection) async throws -> [String] {
    try await connection.request("test/requests").array.filter { $0["method"].string == "turn/start" }
        .map(codexTurnUserText)
}
@MainActor private func settle(_ model: WorkspaceModel, until done: () async throws -> Bool) async throws {
    for _ in 0..<200 { if try await done() { return }; try await Task.sleep(for: .milliseconds(10)) }
}

@Test @MainActor func phoneQueueJoinsTheDesktopQueueAndRunsOnceAfterTheTurn() async throws {
    try await withWorkingChat { model, connection, _, project in
        let owner = UUID().uuidString, device = UUID().uuidString
        let send = RemoteCommand(owner: owner, device: device, project: project.id.uuidString, chat: "t", kind: "send", text: "First")
        #expect(try await model.executeRemote(send) == "submitted")
        var snapshot = try #require(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first)
        #expect(snapshot.running && snapshot.turn == "v1" && snapshot.canQueue == true && snapshot.canInterrupt == true && snapshot.queue == nil)
        // A plain send still refuses a working chat; the queue accepts it.
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(RemoteCommand(owner: owner, device: device, project: send.project, chat: "t", kind: "send", text: "Busy")) }
        let queued = RemoteCommand.queue(owner: owner, device: device, project: send.project, chat: "t", text: "From the phone")
        #expect(try await model.executeRemote(queued) == "submitted")
        #expect(model.queuedMessages.map(\.text) == ["From the phone"] && model.chatID == nil && model.draft == "Desktop draft")
        snapshot = try #require(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first)
        #expect(snapshot.queue?.map(\.command) == [queued.id] && snapshot.queuePaused == nil)
        #expect(try await turnStarts(connection) == ["First"])
        // The same command is never queued twice, even when it reaches the Mac again.
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(queued) }
        model.finishActiveTurn(threadID: "t", turnID: "v1", status: .completed, hasError: false)
        try await settle(model) { try await turnStarts(connection).count == 2 && !model.isSending(threadID: "t") }
        #expect(try await turnStarts(connection) == ["First", "From the phone"])
        #expect(model.queuedMessages.isEmpty)
        // A stopped turn pauses the queue: a phone message joins it and waits for the Mac, as a desktop one does.
        model.finishActiveTurn(threadID: "t", turnID: "v2", status: .cancelled, hasError: false)
        #expect(try await model.executeRemote(RemoteCommand.queue(owner: owner, device: device, project: send.project, chat: "t", text: "Later")) == "submitted")
        try await settle(model) { try await turnStarts(connection).count == 3 }
        let held = RemoteCommand.queue(owner: owner, device: device, project: send.project, chat: "t", text: "Held")
        model.finishActiveTurn(threadID: "t", turnID: "v3", status: .cancelled, hasError: false)
        model.state.queuedMessages = [QueuedMessage(id: "desk", threadID: "t", projectID: project.id, text: "Desk", model: "fixture-model", effort: "medium")]
        #expect(try await model.executeRemote(held) == "submitted")
        snapshot = try #require(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first)
        #expect(snapshot.queue?.map(\.text) == ["Desk", "Held"] && snapshot.queuePaused == true && snapshot.queue?.first?.command == nil)
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await turnStarts(connection).count == 3)
    }
}

@Test @MainActor func phoneInterruptAndSendStopsOnlyTheObservedTurnAndSendsOnceWithTheNote() async throws {
    try await withWorkingChat { model, connection, _, project in
        let owner = UUID().uuidString, device = UUID().uuidString
        #expect(try await model.executeRemote(RemoteCommand(owner: owner, device: device, project: project.id.uuidString, chat: "t", kind: "send", text: "First")) == "submitted")
        model.state.queuedMessages = [QueuedMessage(id: "desk", threadID: "t", projectID: project.id, text: "Desk later", model: "fixture-model", effort: "medium")]
        let stale = RemoteCommand.interruptAndSend(owner: owner, device: device, project: project.id.uuidString, chat: "t", turn: "v0", text: "Instead")
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(stale) }
        let command = RemoteCommand.interruptAndSend(owner: owner, device: device, project: project.id.uuidString, chat: "t", turn: "v1", text: "Instead")
        #expect(try await model.executeRemote(command) == "submitted")
        let interrupts = try await connection.request("test/requests").array.filter { $0["method"].string == "turn/interrupt" }
        #expect(interrupts.count == 1 && interrupts.first?["params"]["turnId"].string == "v1")
        var snapshot = try #require(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first)
        #expect(snapshot.queue?.map(\.text) == ["Instead", "Desk later"] && snapshot.queue?.first?.claimed == true)
        #expect(snapshot.canInterrupt == false && snapshot.queuePaused == nil)
        // A second interrupt for the same turn is refused while the first waits.
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(RemoteCommand.interruptAndSend(owner: owner, device: device, project: command.project, chat: "t", turn: "v1", text: "Again")) }
        model.finishActiveTurn(threadID: "t", turnID: "v1", status: .cancelled, hasError: false)
        try await settle(model) { try await turnStarts(connection).count == 2 && !model.isSending(threadID: "t") }
        let sent = try await turnStarts(connection)
        #expect(sent.count == 2 && sent[1].hasPrefix("Instead\n\n[Switchboard: ") && InterruptedTurnNote.stripped(sent[1]) == "Instead")
        snapshot = try #require(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first)
        #expect(snapshot.queue?.map(\.text) == ["Desk later"] && snapshot.turn == "v2")
        // An idle chat has no turn to interrupt.
        model.finishActiveTurn(threadID: "t", turnID: "v2", status: .completed, hasError: false)
        try await settle(model) { try await turnStarts(connection).count == 3 && !model.isSending(threadID: "t") }
        model.finishActiveTurn(threadID: "t", turnID: "v3", status: .completed, hasError: false)
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(RemoteCommand.interruptAndSend(owner: owner, device: device, project: command.project, chat: "t", turn: "v3", text: "Late")) }
        #expect(try await turnStarts(connection).count == 3)
    }
}

@Test func queuedMessageDetailCarriesTheFullTextOrRefusesIt() throws {
    func decoded(_ detail: RemoteQueuedMessageDetail) throws -> RemoteQueuedMessageDetail {
        let json = detail.encodedJSON()
        #expect(json.utf8.count <= RemoteQueuedMessageDetail.maxEncodedBytes)
        return try JSONDecoder().decode(RemoteQueuedMessageDetail.self, from: Data(json.utf8))
    }
    #expect(RemoteQueuedMessage.textHash("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    let long = String(repeating: "я/", count: 5_000)
    let full = try decoded(RemoteQueuedMessageDetail(id: "q", text: long))
    #expect(full.id == "q" && full.text == long && full.baseHash == RemoteQueuedMessage.textHash(long) && full.truncated == nil && full.notFound == nil)
    let gone = try decoded(RemoteQueuedMessageDetail(id: "q", text: nil))
    #expect(gone.notFound == true && gone.text == nil && gone.baseHash == nil)
    // Too long as text, and short enough as text but not once its line breaks are escaped.
    for text in [String(repeating: "x", count: 40_001), String(repeating: "\n", count: 30_000)] {
        let refused = try decoded(RemoteQueuedMessageDetail(id: "q", text: text))
        #expect(refused.truncated == true && refused.text == nil && refused.baseHash == nil)
    }
}

@Test @MainActor func remoteEditNeverCutsALongQueuedMessage() async throws {
    try await withWorkingChat { model, _, _, project in
        let owner = UUID().uuidString, device = UUID().uuidString, projectID = project.id.uuidString
        _ = try await model.executeRemote(RemoteCommand(owner: owner, device: device, project: projectID, chat: "t", kind: "send", text: "First"))
        let long = String(repeating: "x", count: RemoteQueuedMessage.textLimit) + " tail"
        func message(_ id: String, _ text: String) -> QueuedMessage {
            QueuedMessage(id: id, threadID: "t", projectID: project.id, text: text, model: "fixture-model", effort: "medium")
        }
        model.state.queuedMessages = [message("long", long), message("short", "Short")]
        func edit(_ id: String, _ text: String) -> RemoteCommand {
            .editQueued(owner: owner, device: device, project: projectID, chat: "t", queuedID: id, text: text)
        }
        func editFull(_ hash: String, _ text: String) -> RemoteCommand {
            .editQueuedFull(owner: owner, device: device, project: projectID, chat: "t", queuedID: "long", baseHash: hash, text: text)
        }
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(edit("long", String(long.prefix(RemoteQueuedMessage.textLimit)))) }
        #expect(try await model.executeRemote(edit("short", "Edited")) == "submitted")
        #expect(model.queuedMessages.map(\.text) == [long, "Edited"])
        let hash = RemoteQueuedMessage.textHash(long)
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(editFull(RemoteQueuedMessage.textHash("other"), "Lost")) }
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(editFull(hash, " ")) }
        #expect(model.queuedMessages.first?.text == long)
        #expect(try await model.executeRemote(editFull(hash, "\n" + long + "\nmore")) == "submitted")
        #expect(model.queuedMessages.map(\.text) == ["\n" + long + "\nmore", "Edited"])
        // The text changed since: the same base is stale.
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(editFull(hash, "Stale")) }
        model.runs["t", default: ChatRunState()].priorityMessageID = "long"
        let current = RemoteQueuedMessage.textHash("\n" + long + "\nmore")
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(editFull(current, "Claimed")) }
        #expect(model.queuedMessages.first?.text == "\n" + long + "\nmore")
    }
}

@Test @MainActor func remoteSendNowActsOnlyOnAnIdleChat() async throws {
    try await withWorkingChat { model, connection, _, project in
        let owner = UUID().uuidString, device = UUID().uuidString, projectID = project.id.uuidString
        _ = try await model.executeRemote(RemoteCommand(owner: owner, device: device, project: projectID, chat: "t", kind: "send", text: "First"))
        model.state.queuedMessages = ["a", "b", "c"].map { QueuedMessage(id: $0, threadID: "t", projectID: project.id, text: $0, model: "fixture-model", effort: "medium") }
        let sendB = RemoteCommand.sendQueuedNow(owner: owner, device: device, project: projectID, chat: "t", queuedID: "b")
        let sendAll = RemoteCommand.sendAllQueuedNow(owner: owner, device: device, project: projectID, chat: "t")
        // Busy: neither may interrupt the turn.
        for command in [sendB, sendAll] { await #expect(throws: RemoteFailure.self) { try await model.executeRemote(command) } }
        model.finishActiveTurn(threadID: "t", turnID: "v1", status: .cancelled, hasError: false)
        #expect(model.isQueuePaused(threadID: "t"))
        await #expect(throws: RemoteFailure.self) {
            try await model.executeRemote(RemoteCommand.sendQueuedNow(owner: owner, device: device, project: projectID, chat: "t", queuedID: "gone"))
        }
        model.authenticated = false
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(sendB) }
        model.authenticated = true
        #expect(try await model.executeRemote(sendB) == "submitted")
        try await settle(model) { try await turnStarts(connection).count == 2 && !model.isSending(threadID: "t") }
        // The chosen message goes first; the drain joins the rest of the released queue to it, as after "Send now" on the Mac.
        #expect(InterruptedTurnNote.stripped(try #require(try await turnStarts(connection).last)) == "b\n\na\n\nc")
        #expect(model.queuedMessages.isEmpty)
        model.finishActiveTurn(threadID: "t", turnID: "v2", status: .cancelled, hasError: false)
        model.state.queuedMessages = ["a", "c"].map { QueuedMessage(id: $0, threadID: "t", projectID: project.id, text: $0, model: "fixture-model", effort: "medium") }
        #expect(try await model.executeRemote(sendAll) == "submitted")
        try await settle(model) { try await turnStarts(connection).count == 3 && !model.isSending(threadID: "t") }
        #expect(InterruptedTurnNote.stripped(try #require(try await turnStarts(connection).last)) == "a\n\nc")
        #expect(model.queuedMessages.isEmpty)
        model.finishActiveTurn(threadID: "t", turnID: "v3", status: .completed, hasError: false)
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(sendAll) }
    }
}

@Test @MainActor func remoteInterruptAndSendAllCombinesTheQueueInOrder() async throws {
    try await withWorkingChat { model, connection, _, project in
        let owner = UUID().uuidString, device = UUID().uuidString, projectID = project.id.uuidString
        _ = try await model.executeRemote(RemoteCommand(owner: owner, device: device, project: projectID, chat: "t", kind: "send", text: "First"))
        func promoteAll(_ turn: String) -> RemoteCommand { .interruptAllQueued(owner: owner, device: device, project: projectID, chat: "t", turn: turn) }
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(promoteAll("v1")) }
        let other = QueuedMessage(id: "other", threadID: "other", projectID: project.id, text: "Other chat", model: "fixture-model", effort: "medium")
        model.state.queuedMessages = [other] + ["one", "two", "three"].map { QueuedMessage(id: $0, threadID: "t", projectID: project.id, text: $0, model: "fixture-model", effort: "medium") }
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(promoteAll("v0")) }
        #expect(model.queue(for: "t").count == 3)
        #expect(try await model.executeRemote(promoteAll("v1")) == "submitted")
        let waiting = model.queue(for: "t")
        #expect(waiting.map(\.text) == ["one\n\ntwo\n\nthree"] && model.priorityMessageID(for: "t") == waiting.first?.id)
        #expect(model.queue(for: "other") == [other])
        let interrupts = try await connection.request("test/requests").array.filter { $0["method"].string == "turn/interrupt" }
        #expect(interrupts.count == 1)
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(promoteAll("v1")) }
        model.finishActiveTurn(threadID: "t", turnID: "v1", status: .cancelled, hasError: false)
        try await settle(model) { try await turnStarts(connection).count == 2 && !model.isSending(threadID: "t") }
        #expect(InterruptedTurnNote.stripped(try #require(try await turnStarts(connection).last)) == "one\n\ntwo\n\nthree")
        #expect(model.queue(for: "t").isEmpty)
    }
}

@Test @MainActor func phoneInterruptWhoseStopFailsLeavesTheMessageWaitingAndUnsent() async throws {
    try await withWorkingChat { model, connection, _, project in
        let owner = UUID().uuidString, device = UUID().uuidString
        #expect(try await model.executeRemote(RemoteCommand(owner: owner, device: device, project: project.id.uuidString, chat: "t", kind: "send", text: "First")) == "submitted")
        _ = try await connection.request("test/refuseInterrupt")
        let command = RemoteCommand.interruptAndSend(owner: owner, device: device, project: project.id.uuidString, chat: "t", turn: "v1", text: "Instead")
        // Not a definite rejection for the host: the stop may have reached the engine, so the command ends uncertain.
        do { _ = try await model.executeRemote(command); Issue.record("Expected the stop to fail") }
        catch RemoteFailure.invalidCommand { Issue.record("A failed stop must not look like a rejected command") }
        catch {}
        #expect(model.queuedMessages.map(\.text) == ["Instead"] && !model.queuedMessageIsClaimed(model.queuedMessages[0].id))
        var snapshot = try #require(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first)
        #expect(snapshot.queuePaused == true && snapshot.canInterrupt == true)
        // The turn ends on its own: the paused queue keeps the message for the user on the Mac.
        model.finishActiveTurn(threadID: "t", turnID: "v1", status: .completed, hasError: false)
        try await Task.sleep(for: .milliseconds(150))
        #expect(try await turnStarts(connection) == ["First"])
        snapshot = try #require(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first)
        #expect(snapshot.queue?.map(\.command) == [command.id] && snapshot.queuePaused == true)
    }
}

@Test @MainActor func phoneAnswersTheExactPendingQuestionOnceAndDeclinesOnlyForms() async throws {
    try await withWorkingChat { model, connection, _, project in
        let owner = UUID().uuidString, device = UUID().uuidString
        _ = try await connection.request("test/emit", params: .object([
            "id": .string("ask-fixture"), "method": .string("item/tool/requestUserInput"),
            "params": .object(["threadId": .string("t"), "turnId": .string("v1"), "questions": .array([
                .object(["id": .string("pick"), "header": .string("Approach"), "question": .string("Which one?"),
                         "options": .array([.object(["label": .string("Fast"), "description": .string("Ship today")]), .object(["label": .string("Safe")])])])
            ])])
        ]))
        try await settle(model) { !model.pending.isEmpty }
        let action = try #require(model.pending.first)
        let published = try #require(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first?.interactions?.first)
        #expect(published.id == action.id && published.canAnswer && published.questions.first?.header == "Approach")
        #expect(published.questions.first?.options.map(\.label) == ["Fast", "Safe"])
        // Questions have no Decline on the desktop, so none from the phone.
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(.decline(owner: owner, device: device, project: project.id.uuidString, chat: "t", interaction: action.id)) }
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(.answer(owner: owner, device: device, project: project.id.uuidString, chat: "t", interaction: UUID().uuidString, answers: ["pick": "Fast"])) }
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(.answer(owner: owner, device: device, project: project.id.uuidString, chat: "t", interaction: action.id, answers: ["other": "Fast"])) }
        let answer = RemoteCommand.answer(owner: owner, device: device, project: project.id.uuidString, chat: "t", interaction: action.id.lowercased(), answers: ["pick": "Safe"])
        #expect(try await model.executeRemote(answer) == "submitted")
        #expect(model.pending.isEmpty)
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(answer) }
        let replies = try await connection.request("test/requests").array.filter { $0["id"].string == "ask-fixture" }
        #expect(replies.count == 1 && replies.first?["result"]["answers"]["pick"]["answers"] == .array([.string("Safe")]))

        _ = try await connection.request("test/emit", params: .object([
            "id": .string("form-fixture"), "method": .string("mcpServer/elicitation/request"),
            "params": .object(["threadId": .string("t"), "turnId": .string("v1"), "mode": .string("form"), "message": .string("Details"),
                               "requestedSchema": .object(["type": .string("object"), "properties": .object(["name": .object(["type": .string("string"), "title": .string("Name")])])])])
        ]))
        try await settle(model) { !model.pending.isEmpty }
        let form = try #require(model.pending.first)
        #expect(try await model.executeRemote(.decline(owner: owner, device: device, project: project.id.uuidString, chat: "t", interaction: form.id)) == "submitted")
        let declined = try await connection.request("test/requests").array.filter { $0["id"].string == "form-fixture" }
        #expect(declined.count == 1 && declined.first?["result"]["action"].string == "decline")
        #expect(model.pending.isEmpty)

        // A secret question is shown, never answered from the phone.
        let secret = PendingAction(interaction: AgentInteraction(id: UUID(), session: .init(connection: .originalCodex, nativeID: "t"), turn: "v1",
            kind: .questions([.init(id: "token", text: "Token", options: [], secret: true, required: true)]), reason: nil, details: ""), threadID: "t")
        model.pending = [secret]
        #expect(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first?.interactions?.first?.macOnlyReason == .secret)
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(.answer(owner: owner, device: device, project: project.id.uuidString, chat: "t", interaction: secret.id, answers: ["token": "x"])) }
        #expect(model.pending.count == 1)
    }
}

@Test @MainActor func phoneAddOnsMirrorDesktopComposerAndFailClosedOnUnknownOrStrictReader() async throws {
    try await withWorkingChat { model, _, store, project in
        let owner = UUID().uuidString, device = UUID().uuidString
        // Even on an Editor project without default add-ons, the web owner can assign Mail and My Chrome,
        // mirroring the Mac composer's "Add to the role" menu.
        var settings = try #require(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first?.settings)
        #expect(settings.addOns?.map(\.id) == [RoleAddOn.mail.rawValue, RoleAddOn.userChrome.rawValue])
        #expect(settings.addOns?.first?.name == RoleAddOn.mail.title)
        #expect(settings.options.addOns == [] && settings.projectAddOns == [])
        #expect(await model.remoteSnapshot(projects: [project.id.uuidString]).projects.first?.settings?.addOns?.map(\.id) == [RoleAddOn.mail.rawValue, RoleAddOn.userChrome.rawValue])
        // SSH is turned on only on the Mac.
        #expect(model.remoteAllowedAddOns(project: project) == [.mail, .userChrome])
        // Unknown add-on IDs still fail closed.
        var change = settings.options; change.addOns = [RoleAddOn.userChrome.rawValue, "future-add-on"]
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(.configure(owner: owner, device: device, project: project.id.uuidString, chat: "t", options: change, expected: settings)) }
        // Stale expected add-ons fail closed.
        change.addOns = [RoleAddOn.mail.rawValue, RoleAddOn.userChrome.rawValue]
        var stale = settings; stale.options.addOns = [RoleAddOn.mail.rawValue]
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(.configure(owner: owner, device: device, project: project.id.uuidString, chat: "t", options: change, expected: stale)) }
        // Turning on Mail and My Chrome persists to the chat.
        #expect(try await model.executeRemote(.configure(owner: owner, device: device, project: project.id.uuidString, chat: "t", options: change, expected: settings)) == "submitted")
        #expect(try await store.load().chats.first?.roleAddOns == [RoleAddOn.mail.rawValue, RoleAddOn.userChrome.rawValue])
        // A phone that knows nothing about add-ons changes the model or role and leaves the add-ons as they are.
        settings = try #require(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first?.settings)
        var older = settings; older.options.addOns = nil
        #expect(try await model.executeRemote(.configure(owner: owner, device: device, project: project.id.uuidString, chat: "t",
                                                         options: RemoteChatOptions(model: "fixture-model", role: AgentRoleID.reader), expected: older)) == "submitted")
        #expect(model.state.chats.first?.roleID == AgentRoleID.reader && model.state.chats.first?.roleAddOns == [RoleAddOn.mail.rawValue, RoleAddOn.userChrome.rawValue])
        // Turning add-ons off persists an empty explicit list.
        settings = try #require(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first?.settings)
        change = settings.options; change.addOns = []
        #expect(try await model.executeRemote(.configure(owner: owner, device: device, project: project.id.uuidString, chat: "t", options: change, expected: settings)) == "submitted")
        #expect(model.state.chats.first?.roleAddOns == [])
        // Changing only role or add-ons still succeeds when the chat's current model is outside the selectable catalog,
        // including when the chat carries an explicit unchanged effort. Changing to another unlisted model still fails closed.
        let originalModel = model.state.chats[0].model
        let originalEffort = model.state.chats[0].effort
        model.state.chats[0].model = "legacy-unlisted-model"
        model.state.chats[0].effort = "high"
        settings = try #require(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first?.settings)
        change = settings.options; change.role = AgentRoleID.fullOperator; change.access = .fullAccess; change.addOns = [RoleAddOn.userChrome.rawValue]
        #expect(try await model.executeRemote(.configure(owner: owner, device: device, project: project.id.uuidString, chat: "t", options: change, expected: settings)) == "submitted")
        #expect(model.state.chats.first?.roleID == AgentRoleID.fullOperator && model.state.chats.first?.roleAddOns == [RoleAddOn.userChrome.rawValue])
        settings = try #require(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first?.settings)
        var badModelChange = settings.options; badModelChange.model = "another-unlisted-model"
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(.configure(owner: owner, device: device, project: project.id.uuidString, chat: "t", options: badModelChange, expected: settings)) }
        model.state.chats[0].model = originalModel
        model.state.chats[0].effort = originalEffort
        model.state.chats[0].roleID = nil
        model.state.chats[0].accessMode = nil
        model.state.chats[0].inheritsProjectAccess = true
        model.state.chats[0].roleAddOns = []
        // A new chat may assign Mail and My Chrome directly, while unknown IDs fail closed.
        let badNewChat = RemoteCommand.newChat(owner: owner, device: device, project: project.id.uuidString, text: "Bad",
                                               options: RemoteChatOptions(model: "fixture-model", addOns: ["future-add-on"]))
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(badNewChat) }
        #expect(model.state.chats.count == 1)
        let goodNewChat = RemoteCommand.newChat(owner: owner, device: device, project: project.id.uuidString, text: "With connectors",
                                                options: RemoteChatOptions(model: "fixture-model", addOns: [RoleAddOn.mail.rawValue, RoleAddOn.userChrome.rawValue]))
        #expect(try await model.executeRemote(goodNewChat) == "submitted")
        #expect(model.state.chats.first(where: { $0.id == goodNewChat.chat })?.roleAddOns == [RoleAddOn.mail.rawValue, RoleAddOn.userChrome.rawValue])
        // Strict Reader chats (coordinator / wakeup audit) still advertise no add-ons and refuse add-on changes.
        model.state.chats[0].coordinator = true
        let strictSettings = try #require(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first(where: { $0.id == "t" })?.settings)
        #expect(strictSettings.addOns == [] && strictSettings.options.addOns == [])
        var strictChange = strictSettings.options; strictChange.addOns = [RoleAddOn.mail.rawValue]
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(.configure(owner: owner, device: device, project: project.id.uuidString, chat: "t", options: strictChange, expected: strictSettings)) }
    }
}

@Test func phoneAddOnChoicesTurnOnOnlyWithinTheProjectDefault() {
    let mail = RemoteAddOnOption(id: "mail", name: "Mail", symbol: "envelope"), chrome = RemoteAddOnOption(id: "userChrome", name: "Chrome", symbol: "globe")
    // Chat settings list the granted add-ons plus the ones on now; the project's own list holds the granted ones.
    let chat = RemoteChatSettings(options: RemoteChatOptions(model: "m", addOns: ["userChrome"]), projectAccess: .standard, canEdit: true,
                                  addOns: [mail, chrome], projectAddOns: [])
    let choices = chat.addOnChoices(selected: ["userChrome"], granted: ["mail"])
    #expect(choices.map(\.id) == ["mail", "userChrome"])
    #expect(choices[0] == RemoteAddOnChoice(option: mail, isOn: false, canTurnOn: true, outsideDefault: false))
    #expect(choices[1] == RemoteAddOnChoice(option: chrome, isOn: true, canTurnOn: true, outsideDefault: true))
    // Switching keeps the published order; an add-on the phone may not turn on is left off.
    #expect(chat.addOns(["userChrome"], setting: "mail", on: true, granted: ["mail"]) == ["mail", "userChrome"])
    #expect(chat.addOns(["userChrome"], setting: "userChrome", on: false, granted: ["mail"]) == [])
    #expect(chat.addOns([], setting: "userChrome", on: true, granted: ["mail"]) == ["userChrome"], "On at the Mac now, so it may come back")
    var turnedOff = chat; turnedOff.options.addOns = []
    #expect(turnedOff.addOns([], setting: "userChrome", on: true, granted: ["mail"]) == [])
    #expect(turnedOff.addOnChoices(selected: [], granted: ["mail"])[1].canTurnOn == false)
    // Project settings (new chats) list only granted add-ons; an unknown selected id can only be turned off.
    let project = RemoteChatSettings(options: RemoteChatOptions(model: "m"), projectAccess: .standard, canEdit: true, addOns: [mail], projectAddOns: ["mail"])
    #expect(project.addOnChoices(selected: ["mail", "future"]).map(\.canTurnOn) == [true, false])
    #expect(project.addOns(["mail", "future"], setting: "future", on: false) == ["mail"])
    #expect(project.addOns([], setting: "future", on: true) == [])
}

@Test @MainActor func phoneSettingsDecisionsApplyOnlyPublishedRequestsAndPersistWithoutAnAgent() async throws {
    try await withWorkingChat { model, _, store, project in
        let inbox = URL(fileURLWithPath: project.path).appendingPathComponent("proposals")
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        model.settingsProposalDirectory = inbox
        var change = SettingsProposal.Change(project: project.path)
        // A command may apply only a request that narrows access.
        model.state.projects[0].accessPresets = ["apple-signing"]
        change.removePresets = ["apple-signing"]
        let proposal = SettingsProposal(chat: "t", reason: "No signing", changes: [change])
        let file = inbox.appendingPathComponent("request.json")
        try JSONEncoder().encode(proposal).write(to: file)
        let card = try #require(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first?.approvals.first)
        #expect(card.projectSettings == true && card.canAllow)
        model.connected = false
        let command = RemoteCommand(owner: UUID().uuidString, device: UUID().uuidString,
                                    project: project.id.uuidString, chat: "t", kind: "allow", text: RemoteCommand.projectSettingsDecision, approval: card.id)
        var legacy = command; legacy.text = ""
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(legacy) }
        var wrongProject = command; wrongProject.project = UUID().uuidString
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(wrongProject) }
        #expect(try await model.executeRemote(command) == "submitted")
        #expect(model.state.projects[0].accessPresets?.contains("apple-signing") == false)
        #expect(try await store.load().projects[0].accessPresets?.contains("apple-signing") == false)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(model.draft == "Desktop draft")
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(command) }

        change.removePresets = nil; change.addPresets = ["node"]
        try JSONEncoder().encode(SettingsProposal(chat: "t", changes: [change])).write(to: file)
        let declined = try #require(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first?.approvals.first)
        let deny = RemoteCommand(owner: command.owner, device: command.device, project: command.project,
                                 chat: "t", kind: "deny", approval: declined.id)
        #expect(try await model.executeRemote(deny) == "submitted")
        #expect(model.state.projects[0].accessPresets?.contains("node") != true)
        #expect(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first?.approvals.isEmpty == true)
    }
}

@Test @MainActor func remoteChatKeepActiveAndPinPersistWithoutAnAgentAndProtectFromAutoArchive() async throws {
    try await withWorkingChat { model, _, store, project in
        let owner = UUID().uuidString, device = UUID().uuidString
        let initial = try #require(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first)
        #expect(initial.keepActive == false && initial.pinned == false)

        // Works even when disconnected, and protects the chat from auto-archiving.
        model.connected = false
        let enableKeep = RemoteCommand.setKeepActive(owner: owner, device: device, project: project.id.uuidString, chat: "t", enabled: true)
        #expect(try await model.executeRemote(enableKeep) == "submitted")
        #expect(model.state.chats[0].isProtectedFromAutoArchive)
        #expect(try await store.load().chats[0].isProtectedFromAutoArchive)
        #expect(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first?.keepActive == true)

        let pin = RemoteCommand.setPinned(owner: owner, device: device, project: project.id.uuidString, chat: "t", enabled: true)
        #expect(try await model.executeRemote(pin) == "submitted")
        #expect(model.state.chats[0].isPinned)
        #expect(try await store.load().chats[0].isPinned)
        #expect(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first?.pinned == true)

        // Rejects invalid payloads and wrong project IDs.
        let invalidValue = RemoteCommand(owner: owner, device: device, project: project.id.uuidString, chat: "t", kind: "queue", text: RemoteCommand.chatKeepActivePrefix + "yes")
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(invalidValue) }
        let wrongProject = RemoteCommand.setKeepActive(owner: owner, device: device, project: UUID().uuidString, chat: "t", enabled: false)
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(wrongProject) }

        // Disabling clears both flags cleanly.
        let disableKeep = RemoteCommand.setKeepActive(owner: owner, device: device, project: project.id.uuidString, chat: "t", enabled: false)
        #expect(try await model.executeRemote(disableKeep) == "submitted")
        #expect(!model.state.chats[0].isProtectedFromAutoArchive)
        let unpin = RemoteCommand.setPinned(owner: owner, device: device, project: project.id.uuidString, chat: "t", enabled: false)
        #expect(try await model.executeRemote(unpin) == "submitted")
        #expect(!model.state.chats[0].isPinned)
    }
}
