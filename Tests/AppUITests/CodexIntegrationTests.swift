@_spi(NativeProtocol) @testable import CodexAdapter
import Foundation
import Testing
import TestSupport
import AppCore
import AgentContract
@testable import AppUI

private func contractFixture(version: String = "0.160.0", disconnect: Bool = false, changeDuring: String = "") throws -> (URL, URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let executable = root.appendingPathComponent("engine.py")
    let script = #"""
    #!\#(fixturePython)
    import json,sys,os,pathlib
    calls=[]
    journal=pathlib.Path(os.environ['CODEX_HOME'])/'contract-calls.jsonl'
    for line in sys.stdin:
        m=json.loads(line)
        if 'id' not in m: continue
        method=m['method']; p=m.get('params',{}); result={}
        if method=='initialize': result={'userAgent':'codex/VERSION fixture'}
        if method=='thread/start': result={'thread':{'id':'session'}}
        if method=='turn/start':
            if DISCONNECT: sys.exit(0)
            result={'turn':{'id':'turn'}}
        if method=='account/read': result={'account':{'planType':'fixture'}}
        if method=='model/list': result={'data':[{'model':'fixture','isDefault':True}]}
        if method in ['test/change','account/logout']:
            print(json.dumps({'method':'account/updated','params':{}}),flush=True)
        if method=='CHANGE_DURING' and method not in calls:
            print(json.dumps({'method':'account/updated','params':{}}),flush=True)
        if method=='test/calls': result=[json.loads(line) for line in journal.read_text().splitlines()] if journal.exists() else []
        else:
            calls.append(method)
            with journal.open('a') as f:f.write(json.dumps(method)+'\n')
        print(json.dumps({'id':m['id'],'result':result}),flush=True)
    """#.replacingOccurrences(of: "VERSION", with: version).replacingOccurrences(of: "DISCONNECT", with: disconnect ? "True" : "False").replacingOccurrences(of: "CHANGE_DURING", with: changeDuring)
    try Data(script.utf8).write(to: executable)
    try installFixtureExecutable(at: executable)
    return (root, executable)
}

/// Answers one isolated request with `answer`, or with a command call before it.
private func diagnosisFixture(answer: String, runsCommand: Bool = false) throws -> (URL, URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data(answer.utf8).write(to: root.appendingPathComponent("answer"))
    let executable = root.appendingPathComponent("engine.py")
    try Data(#"""
    #!\#(fixturePython)
    import json,sys,os,pathlib
    home=pathlib.Path(os.environ['CODEX_HOME'])
    def out(value): print(json.dumps(value),flush=True)
    for line in sys.stdin:
        m=json.loads(line)
        if 'id' not in m: continue
        method=m['method']; p=m.get('params',{}); result={}
        with (home/'requests.jsonl').open('a') as f: f.write(json.dumps({'method':method,'params':p})+'\n')
        if method=='initialize': result={'userAgent':'codex/0.160.0 fixture'}
        if method=='account/read': result={'account':{'planType':'fixture'}}
        if method=='config/read': result={'config':{'mcp_servers':{}}}
        if method=='mcpServerStatus/list': result={'data':[],'nextCursor':None}
        if method=='thread/start': result={'thread':{'id':'iso','ephemeral':p.get('ephemeral'),'environments':[]},'sandbox':{'type':'readOnly'},
                                           'modelProvider':p.get('modelProvider'),'model':p.get('model')}
        if method=='turn/start': result={'turn':{'id':'turn'}}
        out({'id':m['id'],'result':result})
        if method=='turn/start':
            if \#(runsCommand ? "True" : "False"): out({'method':'item/started','params':{'threadId':'iso','turnId':'turn','item':{'type':'commandExecution'}}})
            out({'method':'item/completed','params':{'threadId':'iso','turnId':'turn','item':{'type':'agentMessage','text':(home/'answer').read_text()}}})
            out({'method':'turn/completed','params':{'threadId':'iso','turn':{'id':'turn','status':'completed','error':None}}})
    """#.utf8).write(to: executable)
    try installFixtureExecutable(at: executable)
    return (root, executable)
}

@Test func codexDiagnosesAnIncidentWithoutToolsAndRefusesOtherAnswers() async throws {
    let answer = #"{"action":"quarantine","closeTail":true,"rootCause":"C","targetFiles":["a.swift"],"regressionTestPlan":"T","recommendedUserAction":"U"}"#
    func diagnose(_ answer: String, runsCommand: Bool = false) async throws -> (AgentResult<AgentGenerationOutput>, [JSONValue]) {
        let (root, executable) = try diagnosisFixture(answer: answer, runsCommand: runsCommand)
        defer { try? FileManager.default.removeItem(at: root) }
        let adapter: any AgentIntegration = CodexIntegration()
        let descriptor = try await adapter.connect(.init(executable: executable, home: root)).value()
        let request = AgentGenerationRequest(source: nil, recipe: .autonomyIncidentTriageV1, historicalInput: "<incident-evidence-1>",
                                             model: .init(context: descriptor.context, model: "fixture"), route: .direct, language: "en")
        let result = await adapter.generate(request, environment: .init(executable: executable, home: root, workspace: root.appendingPathComponent("work")), willStart: {})
        await adapter.disconnect()
        let lines = try String(contentsOf: root.appendingPathComponent("requests.jsonl"), encoding: .utf8).split(separator: "\n")
        return (result, try lines.map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) })
    }
    let (result, requests) = try await diagnose(answer)
    guard case .autonomyIncidentTriage(let outcome, _) = try result.value() else { Issue.record("No diagnosis"); return }
    #expect(outcome == .init(action: .quarantine, closeTail: true, rootCause: "C", targetFiles: ["a.swift"], regressionTestPlan: "T", recommendedUserAction: "U"))
    let thread = try #require(requests.first { $0["method"].string == "thread/start" })["params"]
    #expect(thread["sandbox"].string == "read-only" && thread["dynamicTools"].array.isEmpty && thread["model"].string == "fixture")
    #expect(thread["developerInstructions"].string == AutonomyIncidentTriage.instructions(language: .english))
    #expect(requests.first { $0["method"].string == "turn/start" }?["params"]["outputSchema"] == AutonomyIncidentTriage.schema)
    guard case .failed(let invalid) = try await diagnose(#"{"action":"fix"}"#).0 else { Issue.record("Accepted an incomplete answer"); return }
    #expect(invalid.delivery == .confirmed)
    guard case .failed = try await diagnose(answer, runsCommand: true).0 else { Issue.record("Accepted a command"); return }
    #expect(CodexIntegration.generationTimeout(for: .autonomyIncidentTriageV1) == .seconds(90))
}

@Test func codexGroomsABacklogItemWithoutToolsAndRefusesOtherAnswers() async throws {
    let answer = #"{"action":"needs_decision","summary":"S","predictedFiles":["a.swift"],"touchedModules":[],"requestedFiles":[],"decisionQuestions":[{"question":"Q","options":["A"],"recommendation":"A"}],"requiresDevEnvFiles":true,"effort":"heavy"}"#
    func groom(_ answer: String, runsCommand: Bool = false) async throws -> (AgentResult<AgentGenerationOutput>, [JSONValue]) {
        let (root, executable) = try diagnosisFixture(answer: answer, runsCommand: runsCommand)
        defer { try? FileManager.default.removeItem(at: root) }
        let adapter: any AgentIntegration = CodexIntegration()
        let descriptor = try await adapter.connect(.init(executable: executable, home: root)).value()
        let request = AgentGenerationRequest(source: nil, recipe: .autonomyBacklogGroomV1, historicalInput: "<backlog-item-1>",
                                             model: .init(context: descriptor.context, model: "fixture"), route: .direct, language: "en")
        let result = await adapter.generate(request, environment: .init(executable: executable, home: root, workspace: root.appendingPathComponent("work")), willStart: {})
        await adapter.disconnect()
        let lines = try String(contentsOf: root.appendingPathComponent("requests.jsonl"), encoding: .utf8).split(separator: "\n")
        return (result, try lines.map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) })
    }
    let (result, requests) = try await groom(answer)
    guard case .autonomyBacklogGroom(let outcome, _) = try result.value() else { Issue.record("No proposal"); return }
    #expect(outcome == .init(action: .needsDecision, summary: "S", predictedFiles: ["a.swift"], decisionQuestions: [.init(question: "Q", options: ["A"], recommendation: "A")],
                             requiresDevEnvFiles: true, effort: "heavy"))
    let thread = try #require(requests.first { $0["method"].string == "thread/start" })["params"]
    #expect(thread["sandbox"].string == "read-only" && thread["dynamicTools"].array.isEmpty && thread["model"].string == "fixture")
    #expect(thread["developerInstructions"].string == AutonomyBacklogGroomer.instructions(language: .english))
    #expect(requests.first { $0["method"].string == "turn/start" }?["params"]["outputSchema"] == AutonomyBacklogGroomer.schema)
    guard case .failed(let invalid) = try await groom(#"{"action":"groomed"}"#).0 else { Issue.record("Accepted an incomplete answer"); return }
    #expect(invalid.delivery == .confirmed)
    guard case .failed = try await groom(answer, runsCommand: true).0 else { Issue.record("Accepted a command"); return }
    #expect(CodexIntegration.generationTimeout(for: .autonomyBacklogGroomV1) == .seconds(90))
}

@Test(arguments: ["999.0", "0.161.0", "0.159.2", "0.158.0-alpha.2.1", "1.160.0", "0.160.00", "999.0 metadata/0.160.0"])
func contractRuntimeRejectsUnverifiedVersionsBeforeSessionDispatch(version: String) async throws {
    let (root, executable) = try contractFixture(version: version)
    defer { try? FileManager.default.removeItem(at: root) }
    let integration: any AgentIntegration = CodexIntegration()
    if case .rejected(.unverifiedEngineVersion(let detected)) = await integration.connect(.init(executable: executable, home: root)) {
        #expect(detected == version.split(separator: " ").first.map(String.init))
        #expect(AgentOperationFailure.versionMessage(detected, language: .english).contains("before checking your account"))
        #expect(AgentOperationFailure.versionMessage(detected, language: .russian).contains("до проверки аккаунта"))
    } else { Issue.record("Unverified version accepted") }
    if case .unavailable = await integration.descriptor() {} else { Issue.record("Rejected connection left usable") }
}

/// Same major.minor as a verified build: connects, and the descriptor marks the engine unverified for the warning.
@Test(arguments: ["0.160.1", "0.160.0-alpha.1", "0.160.9"])
func contractRuntimeConnectsSameBranchVersionsAsUnverified(version: String) async throws {
    let (root, executable) = try contractFixture(version: version)
    defer { try? FileManager.default.removeItem(at: root) }
    let integration: any AgentIntegration = CodexIntegration()
    guard case .success(let descriptor) = await integration.connect(.init(executable: executable, home: root)) else {
        Issue.record("Same-branch version rejected"); return
    }
    #expect(descriptor.engine?.version == version)
    #expect(descriptor.engine?.verified == false)
    #expect(descriptor.engine?.nearestVerified != nil)
    await integration.disconnect()
    let (verifiedRoot, verifiedExecutable) = try contractFixture(version: "0.160.0")
    defer { try? FileManager.default.removeItem(at: verifiedRoot) }
    guard case .success(let verified) = await integration.connect(.init(executable: verifiedExecutable, home: verifiedRoot)) else {
        Issue.record("Verified version rejected"); return
    }
    #expect(verified.engine == AgentEngineVersion(version: "0.160.0", verified: true))
    await integration.disconnect()
}

@Test func contractRuntimeBindsPreparedWorkToAccountAndChecksTransportAtWrite() async throws {
    let (root, executable) = try contractFixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let wire = CodexConnection()
    let integration = CodexIntegration(client: CodexClient(transport: wire))
    let app = AgentClient(integration: integration)
    let descriptor = try await app.start(.init(executable: executable, home: root))
    #expect(descriptor.capabilities.contains(.isolatedGeneration))
    let editor = AgentRoleCatalog.preset(AgentRoleID.editor).profile
    let session = try await app.createSession(projectPath: root.path, permissions: editor, model: "fixture", route: .direct)
    _ = try await wire.request("test/change")
    let changed = try await app.descriptor()
    #expect(changed.context != descriptor.context)
    await #expect(throws: AgentOperationFailure.self) {
        _ = try await app.createSession(projectPath: root.path, permissions: editor, model: "fixture", route: .direct, context: descriptor.context)
    }
    await #expect(throws: AgentOperationFailure.self) {
        try await app.send("Do not send stale work", to: session, projectPath: root.path, permissions: editor, model: "fixture", effort: "")
    }
    await #expect(throws: CodexDispatchRejection.self) {
        try await CodexDispatchContext.$epoch.withValue(descriptor.context.accountRevision) {
            _ = try await wire.request("turn/start")
        }
    }
    #expect(try await wire.request("test/calls").array.compactMap(\.string).filter { $0 == "turn/start" }.isEmpty)
    try await app.resume(session, projectPath: root.path, permissions: editor, route: .direct)
    #expect(try await app.send("Explicit new work", to: session, projectPath: root.path, permissions: editor, model: "fixture", effort: "") == "turn")
    // A confirmed logout legitimately changes the account while its RPC is in flight.
    if case .complete = try await integration.authenticate(.signOut).value() {} else { Issue.record("Confirmed logout was rejected") }
    #expect(try await app.descriptor().context != changed.context)
    await app.stop()
}

@Test func contractRuntimeRejectsRoutesPermissionsAndReplaysBeforeSending() async throws {
    let (root, executable) = try contractFixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let wire = CodexConnection()
    let adapter: any AgentIntegration = CodexIntegration(client: CodexClient(transport: wire))
    let descriptor = try await adapter.connect(.init(executable: executable, home: root)).value()
    func request(route: AgentRoute = .direct, network: Bool = false) -> AgentExecutionRequest {
        .init(conversation: ConversationID(), session: .init(connection: .originalCodex, nativeID: "session"), kind: .scheduled,
            prompt: "fixture", projectPath: root.path, permissions: .workspaceWrite(root: root.path, network: network, approval: .ask),
            model: .init(context: descriptor.context, model: "fixture"), route: route)
    }
    if case .rejected(.routeUnavailable) = await adapter.submit(request(route: .externalConfiguration)) {} else { Issue.record("Unavailable route accepted") }
    let prompting = AgentExecutionRequest(conversation: ConversationID(), session: .init(connection: .originalCodex, nativeID: "session"), kind: .scheduled,
        prompt: "fixture", projectPath: root.path, permissions: .unrestricted(approval: .ask), model: .init(context: descriptor.context, model: "fixture"), route: .direct)
    if case .rejected(.unsupportedPermissions) = await adapter.submit(prompting) {} else { Issue.record("Restrictions weakened") }
    #expect(try await wire.request("test/calls").array.compactMap(\.string) == ["initialize"])
    let work = request()
    _ = try await adapter.prepare(work).value()
    _ = try await adapter.submit(work).value()
    if case .rejected(.unknownRequest) = await adapter.submit(work) {} else { Issue.record("Duplicate submission accepted") }
    #expect(try await wire.request("test/calls").array.compactMap(\.string).filter { $0 == "turn/start" }.count == 1)
    await adapter.disconnect()
}

@Test func contractRuntimeClassifiesLostAcknowledgementAsUncertain() async throws {
    let (root, executable) = try contractFixture(disconnect: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let adapter: any AgentIntegration = CodexIntegration()
    let descriptor = try await adapter.connect(.init(executable: executable, home: root)).value()
    let work = AgentExecutionRequest(conversation: ConversationID(), session: .init(connection: .originalCodex, nativeID: "session"), kind: .interactive,
        prompt: "fixture", projectPath: root.path, permissions: .unrestricted(approval: .never),
        model: .init(context: descriptor.context, model: "fixture"), route: .direct)
    _ = try await adapter.prepare(work).value()
    if case .failed(let failure) = await adapter.submit(work) { #expect(failure.delivery == .uncertain) }
    else { Issue.record("Lost acknowledgement was not classified uncertain") }
    await adapter.disconnect()
}

@Test func contractCancellationBeforeGenerationDoesNotLaunchOrClaimWork() async throws {
    let (root, executable) = try contractFixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let wire = CodexConnection()
    let adapter: any AgentIntegration = CodexIntegration(client: CodexClient(transport: wire))
    let descriptor = try await adapter.connect(.init(executable: executable, home: root)).value()
    let request = AgentGenerationRequest(source: .init(connection: .originalCodex, nativeID: "session"),
        recipe: .chatTitleV1, historicalInput: "Fixture", model: .init(context: descriptor.context, model: "fixture"), route: .direct, language: "en")
    await adapter.cancelGeneration(request.id)
    let result = await adapter.generate(request, environment: .init(executable: executable, home: root, workspace: root.appendingPathComponent("unused"))) {
        Issue.record("Cancelled generation reached its durable dispatch claim")
    }
    if case .failed(let failure) = result { #expect(failure.delivery == .notSent) }
    else { Issue.record("Cancelled generation was not stopped before dispatch") }
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("unused").path))
    #expect(try await wire.request("test/calls").array.compactMap(\.string) == ["initialize"])
    await adapter.disconnect()
}

@Test @MainActor func startupAccountUpdateDiscardsObsoleteMetadataWithoutBannerOrReplay() async throws {
    let (root, executable) = try contractFixture(changeDuring: "account/read")
    defer { try? FileManager.default.removeItem(at: root) }
    let wire = CodexConnection()
    let adapter = CodexIntegration(client: CodexClient(transport: wire))
    _ = try await adapter.connect(.init(executable: executable, home: root)).value()
    let model = WorkspaceModel(connection: adapter, store: AppStore(file: root.appendingPathComponent("state.sqlite")))
    model.error = "Existing unrelated error"
    await model.refreshAccount()
    #expect(model.error == "Existing unrelated error")
    #expect(!model.authenticated)
    #expect(try await wire.request("test/calls").array.compactMap(\.string).filter { $0 == "account/read" }.count == 1)
    model.error = nil
    await model.refreshAccount()
    #expect(model.authenticated)
    #expect(model.models.contains { $0.id == "fixture" })
    #expect(model.error == nil)
    await adapter.disconnect()
}

@Test(arguments: ["model/list", "account/rateLimits/read"])
func obsoleteMetadataIsTypedRejection(method: String) async throws {
    let (root, executable) = try contractFixture(changeDuring: method)
    defer { try? FileManager.default.removeItem(at: root) }
    let wire = CodexConnection()
    let adapter = CodexIntegration(client: CodexClient(transport: wire))
    _ = try await adapter.connect(.init(executable: executable, home: root)).value()
    if method == "model/list" {
        if case .rejected(.staleContext) = await adapter.models() {} else { Issue.record("Obsolete models were not rejected") }
    } else {
        if case .rejected(.staleContext) = await adapter.limits() {} else { Issue.record("Obsolete limits were not rejected") }
    }
    #expect(try await wire.request("test/calls").array.compactMap(\.string).filter { $0 == method }.count == 1)
    await adapter.disconnect()
}

@Test(arguments: ["0.160.0"])
func contractRuntimeAcceptsVerifiedVersions(version: String) async throws {
    let (root, executable) = try contractFixture(version: version)
    defer { try? FileManager.default.removeItem(at: root) }
    let app = AgentClient(integration: CodexIntegration())
    _ = try await app.start(.init(executable: executable, home: root))
    #expect(try await app.account().authenticated)
    #expect(try await app.models().contains { $0.id == "fixture" })
    await app.stop()
}

@Test func codexApprovalMetadataComesFromTheRequestAndTheWorkerBoundary() throws {
    func parse(_ method: String, _ extra: [String: JSONValue], temporary: String? = nil) throws -> AgentInteraction {
        let params: [String: JSONValue] = ["threadId": .string("t"), "turnId": .string("v"), "reason": .string("askList")]
        return try #require(CodexPendingInteraction.parse(.object([
            "id": .number(1), "method": .string(method), "params": .object(params.merging(extra) { _, new in new })]), boundaryTemporaryRoot: temporary)).interaction
    }
    let command: [String: JSONValue] = ["command": .string("rm -rf /work/.build"), "cwd": .string("/work")]
    for temporary in [nil, "/worker/tmp"] {
        // The request's `reason` is text and never becomes the ledger reason.
        #expect(try parse("item/commandExecution/requestApproval", command, temporary: temporary).approvalMetadata == AgentApprovalMetadata(
            toolName: "commandExecution", capability: .shell, askReason: nil, executionMode: temporary == nil ? .noBoundary : .externalBoundary,
            sandboxBypassRequested: temporary == nil, rawCommand: "rm -rf /work/.build", authoritativeWorkingDirectory: "/work",
            sessionTemporaryRoot: temporary, mcpServer: nil))
    }
    let input = try parse("item/commandExecution/requestApproval", command.merging(["kind": .string("writeStdin")]) { _, new in new })
    #expect(input.approvalMetadata?.rawCommand == nil && input.approvalMetadata?.toolName == "commandExecution")
    let file = try parse("item/fileChange/requestApproval", command)
    #expect(file.approvalMetadata == AgentApprovalMetadata(toolName: "fileChange", capability: .writeOutside, askReason: nil, executionMode: .noBoundary,
        sandboxBypassRequested: nil, rawCommand: nil, authoritativeWorkingDirectory: nil, sessionTemporaryRoot: nil, mcpServer: nil))
    let tool = try parse("mcpServer/elicitation/request", [
        "mode": .string("form"), "serverName": .string("github"), "_meta": .object(["codex_approval_kind": .string("mcp_tool_call")]),
        "requestedSchema": .object(["type": .string("object"), "properties": .object([:])])])
    #expect(tool.approvalMetadata?.mcpServer == "github" && tool.approvalMetadata?.toolName == "mcpElicitation")
    // Questions and forms are not approvals.
    #expect(try parse("mcpServer/elicitation/request", ["mode": .string("unknown")]).approvalMetadata == nil)
}
