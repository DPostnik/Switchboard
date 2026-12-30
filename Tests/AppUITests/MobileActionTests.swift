import CryptoKit
@_spi(NativeProtocol) import CodexAdapter
import AgentContract
import AppCore
import ClaudeAdapter
import Foundation
import Testing
import TestSupport
@testable import AppUI

@Test func remoteCreationEnvelopeKeepsQueueIdentityAndOldSnapshotCompatibility() throws {
    let old = try JSONDecoder().decode(RemoteProject.self, from: Data(#"{"id":"p","name":"Old Mac"}"#.utf8))
    #expect(old.canCreateChat == nil)
    let first = RemoteCommand.newChat(owner: UUID().uuidString, device: UUID().uuidString, project: UUID().uuidString, text: "Привет / Hello")
    try first.validate()
    let decoded = try JSONDecoder().decode(RemoteCommand.self, from: JSONEncoder().encode(first))
    #expect(decoded.createsChat && decoded.chat == first.chat && decoded.id == first.id)
    let later = RemoteCommand(owner: first.owner, device: first.device, project: first.project, chat: first.chat, kind: "send", text: "Next")
    #expect(!later.createsChat)
    let empty = RemoteCommand.newChat(owner: first.owner, device: first.device, project: first.project, text: " \n")
    #expect(throws: RemoteFailure.self) { try empty.validate() }
}

@Test func remoteMessageTextCapFitsLongTranscripts() throws {
    func send(_ text: String) -> RemoteCommand {
        RemoteCommand(owner: UUID().uuidString, device: UUID().uuidString, project: UUID().uuidString, chat: "chat", kind: "send", text: text)
    }
    try send(String(repeating: "я", count: RemoteCommand.textBytes / 2)).validate() // two bytes each: exactly at the cap
    #expect(throws: RemoteFailure.self) { try send(String(repeating: "x", count: RemoteCommand.textBytes + 1)).validate() }
}

@MainActor private func withMobileActionFixture(_ body: (WorkspaceModel, CodexConnection, AppStore, Project) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let executable = folder.appendingPathComponent("engine.py")
    try Data(#"""
    #!\#(fixturePython)
    import json, sys
    import os, pathlib
    calls = pathlib.Path(os.environ['CODEX_HOME']) / 'calls.jsonl'
    for line in sys.stdin:
        request = json.loads(line)
        with calls.open('a') as log: log.write(json.dumps(request) + '\n')
        if 'method' not in request or 'id' not in request: continue
        method = request['method']
        result = {}
        if method == 'initialize': result = {'userAgent':'codex/0.160.0 fixture'}
        if method == 'thread/start': result = {'thread':{'id':'created-native'}}
        if method == 'turn/start': result = {'turn':{'id':'remote-turn'}}
        if method == 'test/emit': print(json.dumps(request['params']), flush=True)
        if method == 'test/received': result = [json.loads(line) for line in calls.read_text().splitlines()][:-1]
        print(json.dumps({'id':request['id'], 'result':result}), flush=True)
    """#.utf8).write(to: executable)
    try installFixtureExecutable(at: executable)
    let wire = CodexConnection()
    let fixtureClient = CodexClient(transport: wire)
    try await fixtureClient.start(executable: executable, home: folder)
    let integration = CodexIntegration(client: fixtureClient)
    let store = AppStore(file: folder.appendingPathComponent("state.sqlite"))
    let model = WorkspaceModel(connection: integration, store: store, summaryExecutable: executable, summaryHome: folder)
    var project = Project(path: folder.path)
    project.accessMode = .fullAccess // Scheduled permission must not leak into interactive chats.
    project.defaultChatAccessMode = .standard
    model.state.projects = [project]; model.connected = true; model.authenticated = true
    model.state.model = "fixture-model"; model.projectID = project.id; model.draft = "Desktop draft"
    model.codexModels = [AgentModelInfo(id: "fixture-model", displayName: "Model A", defaultEffort: "medium"),
                    AgentModelInfo(id: "fixture-alternate", displayName: "Model B", defaultEffort: "low")]
    await integration.observe(sessions: [.init(connection: .originalCodex, nativeID: "existing")])
    let reader = Task { @MainActor in
        for await event in integration.events {
            if case .interaction(let interaction) = event.payload {
                model.pending.append(PendingAction(interaction: interaction, threadID: "existing"))
            }
        }
    }
    defer { reader.cancel() }
    do { try await body(model, wire, store, project); await model.shutdown() }
    catch { await model.shutdown(); throw error }
}

@Test(arguments: RemoteAccessMode.allCases) @MainActor func mobileCreationAppliesExplicitModelAndAccess(access: RemoteAccessMode) async throws {
    try await withMobileActionFixture { model, wire, store, project in
        let options = RemoteChatOptions(model: "fixture-alternate", access: access)
        let command = RemoteCommand.newChat(owner: UUID().uuidString, device: UUID().uuidString, project: project.id.uuidString, text: "Chosen settings", options: options)
        #expect(command.kind == "create")
        let decoded = try JSONDecoder().decode(RemoteCommand.self, from: JSONEncoder().encode(command))
        #expect(decoded.settings?.options == options)
        #expect(try await model.executeRemote(decoded) == "submitted")
        let saved = try #require(await store.load().chats.first)
        #expect(saved.model == options.model && saved.effort == "medium")
        #expect(saved.inheritsProjectAccess == false && saved.accessMode?.rawValue == access.rawValue)
        #expect(model.state.projects.first?.defaultChatAccessMode == .standard)
        let requests = try await wire.request("test/received").array
        for method in ["thread/start", "turn/start"] {
            let params = try #require(requests.first(where: { $0["method"].string == method }))["params"]
            #expect(params["model"].string == options.model)
            #expect(params["approvalPolicy"].string == (access == .fullAccess ? "never" : "on-request"))
        }
    }
}

// User decision 2026-12-01 (PERMISSIONS.md section 4): the phone offers the desktop composer's roles, above the project's role too.
@Test @MainActor func mobileSettingsRaiseAChatAboveTheProjectRole() async throws {
    try await withMobileActionFixture { model, _, store, project in
        model.state.chats = [Chat(id: "existing", projectID: project.id, title: "Existing", model: "fixture-model")]
        let snapshot = await model.remoteSnapshot(projects: [project.id.uuidString])
        #expect(snapshot.projects.first?.settings?.projectRole == AgentRoleID.editor)
        #expect(snapshot.projects.first?.settings?.roles?.map(\.id) == AgentRoleID.order)
        let expected = try #require(snapshot.chats.first?.settings)
        #expect(expected.roles?.map(\.id) == AgentRoleID.order)
        func configure(_ role: String, expected: RemoteChatSettings) -> RemoteCommand {
            .configure(owner: UUID().uuidString, device: UUID().uuidString, project: project.id.uuidString, chat: "existing",
                       options: RemoteChatOptions(model: "fixture-model", role: role), expected: expected)
        }
        // An unknown role fails closed and changes nothing.
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(configure("no-such-role", expected: expected)) }
        #expect(model.state.chats.first?.roleID == nil)
        #expect(try await model.executeRemote(configure(AgentRoleID.fullOperator, expected: expected)) == "submitted")
        let saved = try #require(await store.load().chats.first)
        #expect(saved.roleID == AgentRoleID.fullOperator && saved.accessMode == .fullAccess && saved.inheritsProjectAccess == false)
        #expect(model.state.projects.first?.chatRole(model.roleCatalog).id == AgentRoleID.editor)
        // The raised chat stays editable from the phone: it can come back down.
        let raised = try #require(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first?.settings)
        #expect(raised.canEdit && raised.options.role == AgentRoleID.fullOperator)
        #expect(try await model.executeRemote(configure(AgentRoleID.reader, expected: raised)) == "submitted")
        #expect(model.state.chats.first?.roleID == AgentRoleID.reader)
    }
}

@Test @MainActor func mobileSettingsPersistWithoutDispatchAndRejectStaleBusyOrUnknownChoices() async throws {
    try await withMobileActionFixture { model, wire, store, project in
        model.state.chats = [Chat(id: "existing", projectID: project.id, title: "Existing", model: "fixture-model")]
        let initial = await model.remoteSnapshot(projects: [project.id.uuidString])
        #expect(initial.projects.first?.models?.map(\.id) == ["fixture-model", "fixture-alternate"])
        let expected = try #require(initial.chats.first?.settings)
        let options = RemoteChatOptions(model: "fixture-alternate", role: AgentRoleID.reader)
        var command = RemoteCommand.configure(owner: UUID().uuidString, device: UUID().uuidString, project: project.id.uuidString,
                                              chat: "existing", options: options, expected: expected)
        #expect(try await model.executeRemote(command) == "submitted")
        let saved = try #require(await store.load().chats.first)
        #expect(saved.model == options.model && saved.roleID == AgentRoleID.reader && saved.accessMode == .standard && saved.effort == "low")
        #expect(saved.inheritsProjectAccess == false)
        #expect(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first?.settings?.options.role == AgentRoleID.reader)
        #expect(model.chatID == nil && model.draft == "Desktop draft" && model.state.model == "fixture-model")
        #expect(model.state.projects.first?.defaultChatAccessMode == .standard)
        #expect(try await wire.request("test/received").array.allSatisfy { !["thread/start", "turn/start"].contains($0["method"].string ?? "") })
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(command) }
        var current = try #require(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first?.settings)
        command = .configure(owner: command.owner, device: command.device, project: command.project, chat: command.chat,
                             options: RemoteChatOptions(model: "unavailable-model"), expected: current)
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(command) }
        command = .configure(owner: command.owner, device: command.device, project: command.project, chat: command.chat,
                             options: RemoteChatOptions(model: options.model), expected: current)
        #expect(try await model.executeRemote(command) == "submitted")
        #expect(model.state.chats.first?.inheritsProjectAccess == true && model.state.chats.first?.accessMode == nil)
        current = try #require(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first?.settings)
        let send = RemoteCommand(owner: command.owner, device: command.device, project: command.project, chat: command.chat, kind: "send", text: "Start work")
        #expect(try await model.executeRemote(send) == "submitted")
        command = .configure(owner: command.owner, device: command.device, project: command.project, chat: command.chat, options: options, expected: current)
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(command) }
        #expect(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first?.settings?.canEdit == false)
    }
}

@Test @MainActor func thePhoneChangesOnlyTheModelOfTheCoordinator() async throws {
    try await withMobileActionFixture { model, _, store, project in
        var chat = Chat(id: "existing", projectID: project.id, title: "Coordinator", model: "fixture-model")
        chat.coordinator = true; chat.inheritsProjectAccess = true
        model.state.projects[0].chatRoleID = AgentRoleID.developer
        model.state.chats = [chat]
        let expected = try #require(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first?.settings)
        #expect(expected.roles?.map(\.id) == [AgentRoleID.reader] && expected.options.role == AgentRoleID.reader)
        func configure(_ options: RemoteChatOptions) -> RemoteCommand {
            .configure(owner: UUID().uuidString, device: UUID().uuidString, project: project.id.uuidString, chat: chat.id, options: options, expected: expected)
        }
        await #expect(throws: RemoteFailure.self) {
            try await model.executeRemote(configure(RemoteChatOptions(model: "fixture-alternate", role: AgentRoleID.fullOperator)))
        }
        #expect(model.state.chats.first?.model == "fixture-model" && model.state.coordinatorModel == nil)
        #expect(try await model.executeRemote(configure(RemoteChatOptions(model: "fixture-alternate"))) == "submitted")
        let saved = try await store.load()
        #expect(saved.chats.first?.model == "fixture-alternate" && saved.chats.first?.inheritsProjectRole == false)
        #expect(saved.coordinatorModel?.choice.model == "fixture-alternate")
        // The phone may name the fixed role, never the project's.
        for (role, allowed) in [(AgentRoleID.reader, true), (AgentRoleID.developer, false)] {
            let current = try #require(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first?.settings)
            let command = RemoteCommand.configure(owner: UUID().uuidString, device: UUID().uuidString, project: project.id.uuidString, chat: chat.id,
                                                  options: RemoteChatOptions(model: "fixture-model", role: role), expected: current)
            if allowed { #expect(try await model.executeRemote(command) == "submitted") }
            else { await #expect(throws: RemoteFailure.self) { try await model.executeRemote(command) } }
        }
    }
}

@Test func mobileSettingsCommandsRejectMalformedOrMisroutedOptions() throws {
    let options = RemoteChatOptions(model: "model", access: .standard)
    var command = RemoteCommand.newChat(owner: UUID().uuidString, device: UUID().uuidString, project: UUID().uuidString, text: "Hi", options: options)
    try command.validate()
    command.kind = "send"
    #expect(throws: RemoteFailure.self) { try command.validate() }
    command.kind = "configure"
    #expect(throws: RemoteFailure.self) { try command.validate() }
    command.kind = "create"; command.chat = "existing"
    #expect(throws: RemoteFailure.self) { try command.validate() }
    #expect(throws: (any Error).self) { try JSONDecoder().decode(RemoteChatOptions.self, from: Data(#"{"model":"model","access":"future-mode"}"#.utf8)) }
}

@Test @MainActor func phoneCreatesAndPersistsChatWithoutChangingDesktopOrReplaying() async throws {
    try await withMobileActionFixture { model, wire, store, project in
        let command = RemoteCommand.newChat(owner: UUID().uuidString, device: UUID().uuidString, project: project.id.uuidString, text: "From phone")
        let before = await model.remoteSnapshot(projects: [project.id.uuidString])
        #expect(before.projects.first?.canCreateChat == true && before.chats.isEmpty)
        // Claude is not connected: only Codex models are offered, and a Claude model is refused before anything starts.
        #expect(before.projects.first?.newChatModels?.map(\.id) == ["fixture-model", "fixture-alternate"])
        #expect(before.projects.first?.newChatModels?.allSatisfy { $0.agent == RemoteModelOption.codexAgent } == true)
        let claude = RemoteCommand.newChat(owner: command.owner, device: command.device, project: command.project, text: "Claude",
                                           options: RemoteChatOptions(model: ClaudeModel.defaultID))
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(claude) }
        #expect(model.state.chats.isEmpty)
        #expect(try await model.executeRemote(command) == "submitted")
        let chat = try #require(model.state.chats.first)
        #expect(chat.id == command.chat && chat.nativeSession?.nativeID == "created-native")
        #expect(chat.resolvedAccessMode(in: project) == .standard && chat.inheritsProjectAccess == true)
        #expect(chat.model == "fixture-model" && chat.route == .direct)
        #expect(model.chatID == nil && model.draft == "Desktop draft")
        #expect(try await store.load().chats.first?.id == command.chat)
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(command) }
        let unknown = RemoteCommand(owner: command.owner, device: command.device, project: command.project, chat: "missing", kind: "send", text: "Do not create")
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(unknown) }
        let requests = try await wire.request("test/received").array
        let starts = requests.filter { $0["method"].string == "thread/start" }
        let sends = requests.filter { $0["method"].string == "turn/start" }
        #expect(starts.count == 1 && sends.count == 1)
        #expect(starts.first?["params"]["cwd"].string == project.path)
        #expect(starts.first?["params"]["approvalPolicy"].string == "on-request")
        #expect(sends.first?["params"]["threadId"].string == "created-native")
    }
}

@Test(arguments: ["allow", "deny"]) @MainActor func phoneApprovalUsesDatabaseUUIDAndAnswersExactlyOnce(kind: String) async throws {
    try await withMobileActionFixture { model, wire, _, project in
        model.state.chats = [Chat(id: "existing", projectID: project.id, title: "Existing", model: "")]
        _ = try await wire.request("test/emit", params: .object([
            "id": .string("permission-fixture"), "method": .string("item/commandExecution/requestApproval"),
            "params": .object(["threadId": .string("existing"), "turnId": .string("turn"), "command": .string("echo fixture")])
        ]))
        for _ in 0..<200 { if !model.pending.isEmpty { break }; try await Task.sleep(for: .milliseconds(10)) }
        let action = try #require(model.pending.first)
        let snapshot = await model.remoteSnapshot(projects: [project.id.uuidString])
        let approval = try #require(snapshot.chats.first?.approvals.first)
        #expect(approval.canAllow)
        var command = RemoteCommand(owner: UUID().uuidString, device: UUID().uuidString, project: project.id.uuidString,
                                    chat: "existing", kind: kind, approval: approval.id.lowercased())
        command.approval = UUID().uuidString.lowercased()
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(command) }
        command.approval = action.id.lowercased() // PostgreSQL uuid serializes in lower case.
        #expect(try await model.executeRemote(command) == "submitted")
        #expect(model.pending.isEmpty)
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(command) }
        let replies = try await wire.request("test/received").array.filter { $0["id"].string == "permission-fixture" }
        #expect(replies.count == 1)
        #expect(replies.first?["result"]["decision"].string == (kind == "allow" ? "accept" : "decline"))
    }
}

@Test @MainActor func phoneApprovalCarriesOnlyTheScopeTheMacOffered() async throws {
    try await withMobileActionFixture { model, wire, _, project in
        model.state.chats = [Chat(id: "existing", projectID: project.id, title: "Existing", model: "")]
        _ = try await wire.request("test/emit", params: .object([
            "id": .string("scope-fixture"), "method": .string("item/commandExecution/requestApproval"),
            "params": .object(["threadId": .string("existing"), "turnId": .string("turn"), "command": .string("echo fixture")])
        ]))
        for _ in 0..<200 { if !model.pending.isEmpty { break }; try await Task.sleep(for: .milliseconds(10)) }
        let action = try #require(model.pending.first)
        let approval = try #require(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first?.approvals.first)
        // Codex offers its session scope for a command; it has no turn scope.
        #expect(approval.canAllow && approval.canAllowChat == true && approval.canAllowTurn == nil)
        func allow(_ scope: String) -> RemoteCommand {
            RemoteCommand(owner: UUID().uuidString, device: UUID().uuidString, project: project.id.uuidString,
                          chat: "existing", kind: "allow", text: scope, approval: action.id.lowercased())
        }
        // A scope that was not offered, or an unknown one, is never read as "allow once".
        for scope in [RemoteCommand.allowTurnDecision, "allow-everything"] {
            await #expect(throws: RemoteFailure.self) { try await model.executeRemote(allow(scope)) }
        }
        #expect(model.pending.count == 1)
        #expect(try await model.executeRemote(allow(RemoteCommand.allowChatDecision)) == "submitted")
        let replies = try await wire.request("test/received").array.filter { $0["id"].string == "scope-fixture" }
        #expect(replies.count == 1 && replies.first?["result"]["decision"].string == "acceptForSession")
    }
}

@Test func phoneApprovalOffersWiderScopesOnlyForAWholeRequest() throws {
    let whole = RemoteApproval(id: "a", fullDetails: String(repeating: "x", count: RemoteApproval.detailsLimit), canAllow: true, canAllowTurn: true, canAllowChat: false)
    #expect(whole.canAllow && whole.canAllowTurn == true && whole.canAllowChat == nil)
    let cut = RemoteApproval(id: "a", fullDetails: String(repeating: "x", count: RemoteApproval.detailsLimit + 1), canAllow: true, canAllowTurn: true, canAllowChat: true)
    #expect(!cut.canAllow && cut.canAllowAfterLoad == true && cut.detailsTruncated == true && cut.details.count == RemoteApproval.detailsLimit)
    #expect(cut.canAllowTurn == true && cut.canAllowChat == true && whole.canAllowAfterLoad == nil && whole.detailsTruncated == nil)
    let denyOnly = RemoteApproval(id: "a", fullDetails: "rm", canAllow: false, canAllowTurn: true, canAllowChat: true)
    #expect(!denyOnly.canAllow && denyOnly.canAllowTurn == nil && denyOnly.canAllowChat == nil)
    // Older Macs publish no scopes.
    let old = try JSONDecoder().decode(RemoteApproval.self, from: Data(#"{"id":"a","details":"ls","canAllow":true}"#.utf8))
    #expect(old.canAllow && old.canAllowTurn == nil && old.canAllowChat == nil)
}

@Test @MainActor func phonePrioritizesPendingChatsAndRejectsTruncatedOrUnsupportedApprovals() async throws {
    try await withMobileActionFixture { model, _, _, project in
        model.state.chats = (0..<25).map { Chat(id: "chat-\($0)", projectID: project.id, title: "Chat", model: "") }
        model.state.chats[0].updated = .distantPast
        for (canAllow, details) in [(true, String(repeating: "x", count: RemoteApproval.detailsLimit + 1)), (false, "Unsupported") ] {
            let action = PendingAction(interaction: AgentInteraction(id: UUID(), session: .init(connection: .originalCodex, nativeID: "chat-0"),
                turn: "turn", kind: .approval(canAllow: canAllow), reason: nil, details: details), threadID: "chat-0")
            model.pending = [action]
            let snapshot = await model.remoteSnapshot(projects: [project.id.uuidString])
            #expect(snapshot.chats.first?.id == "chat-0" && snapshot.chats.count == 25)
            #expect(snapshot.chats.first?.approvals.first?.canAllow == false)
            let command = RemoteCommand(owner: UUID().uuidString, device: UUID().uuidString, project: project.id.uuidString,
                                        chat: "chat-0", kind: "allow", approval: action.id.lowercased())
            await #expect(throws: RemoteFailure.self) { try await model.executeRemote(command) }
            #expect(model.pending.count == 1)
        }
    }
}

@Test @MainActor func remoteChatCreationWithStagedAttachmentKeepsSameCodexWorkerWithoutRolloutResume() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let executable = folder.appendingPathComponent("engine.py")
    try Data(#"""
    #!\#(fixturePython)
    import json, os, pathlib, sys
    root = pathlib.Path(os.environ['CODEX_HOME'])
    calls = root / 'calls.jsonl'
    for line in sys.stdin:
        request = json.loads(line)
        if 'method' not in request or 'id' not in request: continue
        method = request['method']
        params = request.get('params', {})
        tid = params.get('threadId', '')
        with calls.open('a') as log:
            log.write(json.dumps({'method': method, 'pid': os.getpid(), 'threadId': tid}) + '\n')
        if method == 'initialize':
            result = {'userAgent': 'codex/0.160.0 fixture'}
        elif method == 'thread/start':
            result = {'thread': {'id': 'fresh-thread'}}
        elif method == 'thread/resume':
            if not (root / ('rollout-' + tid)).exists():
                print(json.dumps({'id': request['id'], 'error': {'code': -32600, 'message': 'no rollout found for thread id ' + tid}}), flush=True)
                continue
            result = {'thread': {'id': tid}}
        elif method == 'thread/unsubscribe':
            result = {'status': 'unsubscribed'}
        elif method == 'thread/loaded/list':
            result = {'data': []}
        elif method == 'turn/start':
            (root / ('rollout-' + tid)).touch()
            result = {'turn': {'id': 'remote-turn'}}
        else:
            result = {}
        print(json.dumps({'id': request['id'], 'result': result}), flush=True)
    """#.utf8).write(to: executable)
    try installFixtureExecutable(at: executable)
    let wire = CodexConnection()
    let fixtureClient = CodexClient(transport: wire)
    try await fixtureClient.start(executable: executable, home: folder)
    let integration = CodexIntegration(client: fixtureClient)
    let store = AppStore(file: folder.appendingPathComponent("state.sqlite"))
    let model = WorkspaceModel(connection: integration, store: store, summaryExecutable: executable, summaryHome: folder)
    var project = Project(path: folder.path)
    project.defaultChatAccessMode = .standard
    model.state.projects = [project]; model.connected = true; model.authenticated = true
    model.state.model = "fixture-model"
    model.codexModels = [AgentModelInfo(id: "fixture-model", displayName: "Model A", defaultEffort: "medium")]
    let command = RemoteCommand.newWebChat(owner: UUID().uuidString, device: UUID().uuidString,
                                           project: project.id.uuidString, text: "Transcribe recording",
                                           options: RemoteChatOptions(model: "fixture-model"))
    let inbox = RemoteAttachmentInbox.folder(project: project.id, chat: command.chat)
    try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: inbox) }
    do {
        #expect(try await model.executeRemote(command) == "submitted")
        let calls = try String(contentsOf: folder.appendingPathComponent("calls.jsonl"), encoding: .utf8)
            .split(separator: "\n")
            .map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
        let starts = calls.filter { $0["method"].string == "thread/start" }
        let resumes = calls.filter { $0["method"].string == "thread/resume" }
        let turns = calls.filter { $0["method"].string == "turn/start" }
        #expect(starts.count == 1 && resumes.isEmpty && turns.count == 1)
        #expect(starts.first?["pid"].int == turns.first?["pid"].int)
        await model.shutdown()
    } catch {
        await model.shutdown()
        throw error
    }
}

@Test func largePastesFromTheWebBecomeInboxFiles() throws {
    let project = UUID()
    func block(name: String = "a.txt", bytes: Int = 12, sha: String? = nil) -> String {
        let digest = sha ?? SHA256.hash(data: Data("Привет".utf8)).map { String(format: "%02x", $0) }.joined()
        return "[switchboard-pasted-text v1 name=\"\(name)\" bytes=\(bytes) sha256=\(digest)]\n0J/RgNC40LLQtdGC\n[/switchboard-pasted-text]"
    }
    func command(_ text: String) -> RemoteCommand {
        RemoteCommand(owner: UUID().uuidString, device: UUID().uuidString, project: project.uuidString, chat: "chat-paste", kind: "send", text: text)
    }
    let inbox = RemoteAttachmentInbox.folder(project: project, chat: "chat-paste")
    defer { try? FileManager.default.removeItem(at: inbox) }

    let sent = command("Look\n\n" + block() + "\n\n" + block(name: "b.txt"))
    let local = try RemoteAttachmentInbox.materializePastedTexts(sent)
    let folder = inbox.appendingPathComponent(sent.id.lowercased())
    let file = folder.appendingPathComponent("a.txt")
    #expect(try String(contentsOf: file, encoding: .utf8) == "Привет")
    #expect(local.text.hasPrefix("Look\n\n") && !local.text.contains("switchboard-pasted-text"))
    #expect(local.text.hasSuffix(file.path + "\n" + folder.appendingPathComponent("b.txt").path))
    #expect(RemoteAttachmentInbox.receiptFolders(local.text, inbox: inbox).map(\.path) == [folder.path])

    // Text that is no complete block stays as typed.
    let plain = command("Why [switchboard-pasted-text v1 name=\"a.txt\"?")
    #expect(try RemoteAttachmentInbox.materializePastedTexts(plain).text == plain.text)

    for bad in [block(name: "../a.txt"), block(name: ".a.txt"), block(name: ""), block(name: "a.sh"), block(bytes: 11),
                block(sha: String(repeating: "0", count: 64)), block() + "\n" + block(name: "A.txt")] {
        let refused = command(bad)
        #expect(throws: RemoteFailure.self) { try RemoteAttachmentInbox.materializePastedTexts(refused) }
        #expect(!FileManager.default.fileExists(atPath: inbox.appendingPathComponent(refused.id.lowercased()).path))
    }
}

@Test @MainActor func remoteMessagesNameTheCoordinatorWithoutChangingTheText() async throws {
    try await withMobileActionFixture { model, _, _, project in
        model.state.chats = [Chat(id: "existing", projectID: project.id, title: "Chat", model: "fixture-model")]
        model.chatID = "existing"
        model.items = [TranscriptItem(id: "u", kind: "user", text: "Fix it")]
        model.state.queuedMessages = [
            QueuedMessage(id: "q1", threadID: "existing", projectID: project.id, text: "Next", model: "", effort: "", origin: .coordinator),
            QueuedMessage(id: "q2", threadID: "existing", projectID: project.id, text: "Mine", model: "", effort: "")]
        func published() async throws -> RemoteChat {
            try #require(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first)
        }
        #expect(try await published().messages.first?.origin == nil)
        // The snapshot cache must notice a change of the author alone.
        model.items = [TranscriptItem(id: "u", kind: "user", text: "Fix it", origin: .coordinator)]
        let chat = try await published()
        #expect(chat.messages.first?.origin == .coordinator && chat.messages.first?.text == "Fix it")
        #expect(chat.queue?.map(\.origin) == [.coordinator, nil] && chat.queue?.first?.text == "Next")
        // The cloud table may lack the author; the snapshot then supplies it.
        #expect(chat.transcript(full: [RemoteWebMessage(id: "u", seq: 0, role: "user", fullText: "Fix it")]).first?.origin == .coordinator)
        #expect(chat.transcript(full: [RemoteWebMessage(id: "o", seq: 0, role: "user", fullText: "Old", origin: .coordinator)]).first?.origin == .coordinator)
    }
    let web = await MobileRemoteHost.prepareWebMessages(stored: [.init(id: "u", role: "user", text: "Fix it", turnID: nil, origin: .coordinator)],
                                                        live: [], limit: 5, previousSeqs: [:])
    #expect(web.messages.map(\.origin) == [.coordinator])
    let old = try JSONDecoder().decode(RemoteMessage.self, from: Data(#"{"id":"u","role":"user","text":"Hi"}"#.utf8))
    #expect(old.origin == nil)
    #expect(try !String(decoding: JSONEncoder().encode(old), as: UTF8.self).contains("origin"))
}
