import Foundation
import Testing
import TestSupport
import AgentContract
@testable import ACPAdapter
@testable import AppCore
@testable import AppUI
@testable import ClaudeAdapter
@testable import CodexAdapter

/// A project, an app profile and stand-ins for nono and the MCP relay. `nono-args` exists only after a launch inside the boundary.
private struct InvestigationFixture {
    let root: URL, home: URL, project: URL, resources: URL, workspace: URL, nono: URL, provider: URL

    init(provider source: String, config: [String: Any] = [:], sandboxRuntime: Bool = true) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        home = root.appendingPathComponent("home"); project = root.appendingPathComponent("project")
        resources = root.appendingPathComponent("resources"); workspace = root.appendingPathComponent(".workspace")
        nono = root.appendingPathComponent("nono"); provider = root.appendingPathComponent("provider")
        let runtime = resources.appendingPathComponent("SandboxRuntime", isDirectory: true)
        for folder in [home, project, sandboxRuntime ? runtime : resources] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        if sandboxRuntime {
            try Data("# relay\n".utf8).write(to: runtime.appendingPathComponent("mcp_relay.py"))
            // Stub the MCP host so the tests stay independent of AF_UNIX bind() under --block-net sandboxes.
            try Data("import time\nprint('ready', flush=True)\ntime.sleep(300)\n".utf8).write(to: runtime.appendingPathComponent("mcp_host.py"))
        }
        try JSONSerialization.data(withJSONObject: config).write(to: home.appendingPathComponent("fixture.json"))
        try Data(#"""
        #!\#(fixturePython)
        import os,sys,json
        a=sys.argv; i=a.index('--')
        open(os.path.join(os.path.dirname(os.path.abspath(__file__)),'nono-args'),'w').write(json.dumps(a[1:i]))
        os.environ['FIXTURE_NONO']='1'
        os.execv(a[i+1], a[i+1:])
        """#.utf8).write(to: nono)
        try Data(("#!" + fixturePython + "\n" + source).utf8).write(to: provider)
        for file in [nono, provider] { try installFixtureExecutable(at: file) }
    }

    func access(_ mode: InvestigationCase) -> AgentAssistantInvestigationAccess? {
        guard mode != .noAccess else { return nil }
        let schema: String? = switch mode {
        case .brokenSchema: "{"
        case .arraySchema: "[]"
        default: nil
        }
        return .init(projectID: UUID(), projectDirectory: project, investigatorServerArguments: mode == .noServer ? [] : ["/server.py", "--chat", ""],
                     outputSchemaJSON: schema)
    }

    func helper(_ mode: InvestigationCase) -> Result<ExternalSandboxHelper, ExternalSandboxHelper.Failure> {
        mode == .noHelper ? .failure(.missing("test")) : .success(ExternalSandboxHelper(executable: nono, version: "0.83.0"))
    }

    func investigate(_ adapter: any AgentIntegration, _ mode: InvestigationCase, model: String) async throws -> (text: String, usage: AgentUsage?) {
        _ = try await adapter.connect(.init(executable: provider, home: home, resources: resources)).value()
        let environment = AgentGenerationEnvironment(executable: provider, home: home, workspace: workspace,
                                                     assistantInvestigation: access(mode), resources: resources)
        let result: Result<(text: String, usage: AgentUsage?), any Error>
        do {
            result = .success(try await AgentGenerationRunner(integration: adapter)
                .assistantInvestigate(input: #"{"question":"why"}"#, model: model, environment: environment, language: .english))
        } catch { result = .failure(error) }
        await adapter.disconnect()
        return try result.get()
    }

    var ranInsideBoundary: Bool { FileManager.default.fileExists(atPath: root.appendingPathComponent("nono-args").path) }

    /// Inbound protocol messages, or the one Claude print call, that the provider wrote down.
    func calls() -> [JSONValue] {
        guard let text = try? String(contentsOf: home.appendingPathComponent("calls.jsonl"), encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
    }

    func expectReadOnlyProjectGrant() throws {
        let grants = try JSONDecoder().decode([String].self, from: Data(contentsOf: root.appendingPathComponent("nono-args")))
        #expect(grants[try #require(grants.firstIndex(of: project.path)) - 1] == ExternalSandboxPlan.Mode.read.rawValue)
        #expect(grants.filter { $0 == project.path }.count == 1)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

/// What must hold before anything is sent: each refusal is the same for the three adapters.
private enum InvestigationCase: CaseIterable {
    case bounded, noAccess, noServer, brokenSchema, arraySchema, noHelper, resourcesMissing
    static let refusals = allCases.filter { $0 != .bounded }

    func check(_ error: (any Error)?) {
        guard let failure = error as? AgentOperationFailure else { Issue.record("\(self) was not refused: \(String(describing: error))"); return }
        switch self {
        case .noHelper, .resourcesMissing: #expect(failure.failure?.delivery == .notSent, "\(self)")
        default: #expect(failure.rejection == .invalidInput, "\(self)")
        }
    }
}

private let answer = #"{"summary":"Found"}"#
private func answer(bytes: Int) -> String { #"{"summary":""# + String(repeating: "x", count: bytes - #"{"summary":""}"#.utf8.count) + #""}"# }
private func failure(_ body: () async throws -> Void) async -> (any Error)? {
    do { try await body(); return nil } catch { return error }
}

@Suite struct AssistantInvestigationAccessTests {
    // MARK: Contract

    @Test func defaultsNameEveryReadOnlyToolAndKeepTheLimits() throws {
        let access = AgentAssistantInvestigationAccess(projectID: UUID(), projectDirectory: URL(fileURLWithPath: "/p"), investigatorServerArguments: ["s"])
        #expect(access.maxTurns == 12 && access.timeoutSeconds == 180 && access.maxOutputBytes == 32_768)
        let writes: Set<String> = ["add_backlog_item", "request_app_restart", "send_chat_message", "park_branch", "run_coding_worker"]
        #expect(writes.isDisjoint(with: AgentAssistantInvestigationAccess.allowedMCPTools))
        #expect(!AgentAssistantInvestigationAccess.allowedMCPTools.contains { $0.contains("*") })
        #expect(access.validatedOutputSchema()?["required"] == .array([.string("summary")]))
        #expect(AgentAssistantInvestigationAccess.answer(from: "```json\n\(answer)\n```", maxOutputBytes: 100) == answer)
        #expect(AgentAssistantInvestigationAccess.answer(from: answer(bytes: 101), maxOutputBytes: 100) == nil)
        #expect(AgentAssistantInvestigationAccess.answer(from: "no object", maxOutputBytes: 100) == nil)
        #expect(ClaudeIntegration.generationTimeout(for: .assistantInvestigatorV1) == 180)
        #expect(CodexIntegration.generationTimeout(for: .assistantInvestigatorV1) == .seconds(180))
        #expect(ACPGenerationRunner.Purpose.assistantInvestigator.isOneShot && ACPGenerationRunner.Purpose.assistantInvestigator.timeout == .seconds(180))
        #expect(ACPGenerationRunner.Purpose.assistantInvestigator.maxOutputBytes == 32_768)
        #expect(AgentAssistantInvestigationAccess.boundaryRequiredMessage("x", language: .russian) != AgentAssistantInvestigationAccess.boundaryRequiredMessage("x", language: .english))
    }

    @Test(arguments: [AgentConnectionID.appClaude, .originalCodex, AgentIntegrationFactory.antigravityProfile.connection])
    func onlyADirectRequestWithoutASourceIsAccepted(_ connection: AgentConnectionID) {
        let context = AgentContext(connection: connection, accountRevision: UUID())
        let capability: AgentCapability = connection.agent == .antigravity ? .planReview : .isolatedGeneration
        func validate(_ capabilities: Set<AgentCapability>, source: AgentSessionReference? = nil) -> AgentRejection? {
            AgentDescriptor(context: context, identityMode: .appOwnedHome, capabilities: capabilities, permissions: .codexProjectPolicy, routes: [.direct])
                .validate(AgentGenerationRequest(source: source, recipe: .assistantInvestigatorV1, historicalInput: "{}",
                                                 model: .init(context: context, model: "m"), route: .direct, language: "en"))
        }
        #expect(validate([capability]) == nil)
        #expect(validate([]) == .unsupported(capability))
        #expect(validate([capability], source: .init(connection: connection, nativeID: "chat")) == .wrongConnection)
    }

    @Test func everyAdapterPlansAReadOnlyBoundaryWithTheModelDomainsOnly() {
        let folder = FileManager.default.temporaryDirectory
        let access = AgentAssistantInvestigationAccess(projectID: UUID(), projectDirectory: folder, investigatorServerArguments: ["s"])
        let claude = ClaudeReadOnlyReview.boundaryInput(access, home: folder, executable: folder, resources: nil, userHome: folder)
        let codex = CodexReadOnlyReview.boundaryInput(access, home: folder, executable: folder, resources: nil)
        let acp = ACPGenerationRunner.investigationBoundaryInput(project: folder, home: folder, executable: folder, resources: nil)
        for input in [claude, codex, acp] {
            #expect(input.project == folder.path)
            #expect(input.profile == AgentPermissionProfile(filesystem: .readOnly, network: false, webSearch: false, shell: .off,
                                                            browser: .off, connectors: .off, approvals: .blocked))
            #expect(input.extraReads.isEmpty && input.extraWrites.isEmpty && input.attachmentDirectories.isEmpty && input.workflowDirectories.isEmpty)
            #expect(!input.includeSharedSkills)
        }
        #expect(claude.modelDomains == ClaudeIntegration.modelDomains && codex.modelDomains == CodexIntegration.modelDomains)
        #expect(acp.modelDomains == ["*.googleapis.com"])
        // Claude's token launcher is a zsh script; its CLI gets no shell tool instead.
        #expect(!claude.denyShellExecution && codex.denyShellExecution && acp.denyShellExecution)
    }

    @MainActor @Test func workspaceAccessCoversOneKnownProject() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let script = root.appendingPathComponent("server.py"), scope = root.appendingPathComponent("scope")
        try Data().write(to: script)
        let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("store.sqlite")))
        let project = Project(path: root.path), other = Project(path: root.appendingPathComponent("other").path)
        model.state.projects = [project, other]
        func isRefused(_ id: UUID) -> Bool {
            model.assistantInvestigatorAccess(for: id, investigatorDir: scope, script: script) == nil
                && model.assistantInvestigatorDirectoryArguments(for: id, investigatorDir: scope, script: script) == nil
        }
        #expect(isRefused(project.id) && isRefused(other.id))
        model.state.assistantEnabledProjects = [project.id]
        #expect(isRefused(other.id))
        let access = try #require(model.assistantInvestigatorAccess(for: project.id, investigatorDir: scope, instructions: "i", outputSchemaJSON: "{}", script: script))
        #expect(access.projectID == project.id && access.projectDirectory.path == root.path && access.maxTurns == 12)
        #expect(access.instructions == "i" && access.outputSchemaJSON == "{}")
        #expect(access.investigatorServerArguments == model.assistantInvestigatorDirectoryArguments(for: project.id, investigatorDir: scope, script: script))
        #expect(ChatDirectory.Capabilities.from(serverArguments: access.investigatorServerArguments).assistantInvestigator)
        #expect(model.assistantInvestigatorAccess(for: UUID(), investigatorDir: scope, script: script) == nil)
        #expect(model.assistantInvestigatorAccess(for: project.id, investigatorDir: scope, script: root.appendingPathComponent("missing.py")) == nil)
        #expect(model.generationEnvironment(connection: .appClaude, workspace: "w", assistantInvestigation: access).assistantInvestigation == access)
        #expect(model.generationEnvironment(connection: .appClaude, workspace: "w").assistantInvestigation == nil)

        // Each enabled project gets a server of its own, which knows neither the other one nor the running app.
        model.state.assistantEnabledProjects = [project.id, other.id]
        let second = try #require(model.assistantInvestigatorAccess(for: other.id, investigatorDir: scope, script: script))
        #expect(second.projectID == other.id && second.projectDirectory.path == other.path)
        #expect(second.investigatorServerArguments.contains(other.path) && !second.investigatorServerArguments.contains(project.path))
        #expect(!access.investigatorServerArguments.contains(other.path))
        for arguments in [access, second].map(\.investigatorServerArguments) { #expect(!ChatDirectory.Capabilities.from(serverArguments: arguments).hostLog) }
        model.state.projects[1].removed = true
        #expect(isRefused(other.id))
    }

    // MARK: Claude

    private static let claudeCLI = #"""
    import os,sys,json
    a=sys.argv; home=os.environ['CLAUDE_CONFIG_DIR']
    if '--version' in a: print('2.1.292 (Claude Code)'); sys.exit(0)
    if a[1:3]==['auth','status']:
        print(json.dumps({'loggedIn':True,'apiProvider':'firstParty','authMethod':'oauth','email':'fixture'})); sys.exit(0)
    with open(home+'/calls.jsonl','a') as f: f.write(json.dumps({'args':a,'cwd':os.getcwd(),'input':sys.stdin.read()})+'\n')
    print(json.dumps({'type':'result','subtype':'success','is_error':False,'permission_denials':[],
        'usage':{'input_tokens':3,'output_tokens':4}, **json.load(open(home+'/fixture.json'))}))
    """#

    private func claude(_ fixture: InvestigationFixture, _ mode: InvestigationCase = .bounded, boundary: Bool = true, token: Bool = true) async throws -> String {
        let runtime = ClaudeBoundaryRuntime(
            helper: { fixture.helper(mode) },
            tokens: ClaudeBoundaryToken.source({ _ in token ? .valid(value: "fixture-token") : .missing }, refresher: { _, _ in .failure(.httpStatus(400)) }),
            home: fixture.root, binary: { $0 })
        return try await fixture.investigate(ClaudeIntegration(boundary: boundary ? runtime : nil), mode, model: "claude-test").text
    }

    @Test func claudeInvestigatesWithNamedToolsInsideTheBoundary() async throws {
        let fixture = try InvestigationFixture(provider: Self.claudeCLI, config: ["structured_output": ["summary": "Found"]])
        defer { fixture.remove() }
        #expect(try await claude(fixture) == answer)
        let call = try #require(fixture.calls().first), arguments = call["args"].array.compactMap(\.string)
        func value(_ flag: String) -> String? { arguments.firstIndex(of: flag).map { arguments[$0 + 1] } }
        #expect(call["input"].string == #"{"question":"why"}"#)
        #expect(call["cwd"].string.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } == fixture.project.path)
        #expect(value("--tools") == "Read,Glob,Grep" && value("--max-turns") == "12" && value("--effort") == "medium")
        #expect(value("--allowedTools") == (["Read,Glob,Grep"] + AgentAssistantInvestigationAccess.allowedMCPTools.map { "mcp__switchboard_chats__" + $0 }).joined(separator: ","))
        #expect(value("--setting-sources") == "" && value("--permission-mode") == "dontAsk")
        #expect(arguments.contains("--strict-mcp-config") && arguments.contains("--disable-slash-commands") && arguments.contains("--no-chrome"))
        #expect(!arguments.contains("--safe-mode"))
        #expect(value("--system-prompt")?.hasSuffix(AgentAssistantInvestigationAccess.defaultInstructions + "\nWrite in English.") == true)
        let servers = try JSONDecoder().decode(JSONValue.self, from: Data(#require(value("--mcp-config")).utf8))["mcpServers"]
        let relay = servers["switchboard_chats"]["args"].array.compactMap(\.string)
        #expect(servers.object.count == 1 && relay.contains { $0.hasSuffix("mcp_relay.py") } && !relay.contains("/server.py"))
        try fixture.expectReadOnlyProjectGrant()
    }

    @Test(arguments: InvestigationCase.refusals)
    private func claudeSendsNothingWithoutTheBoundary(_ mode: InvestigationCase) async throws {
        let fixture = try InvestigationFixture(provider: Self.claudeCLI, config: ["structured_output": ["summary": "Found"]], sandboxRuntime: mode != .resourcesMissing)
        defer { fixture.remove() }
        mode.check(await failure { _ = try await claude(fixture, mode) })
        #expect(fixture.calls().isEmpty && !fixture.ranInsideBoundary)
    }

    @Test(arguments: [(false, true), (true, false)])
    func claudeSendsNothingWithTheBoundaryOffOrWithoutAToken(_ boundary: Bool, _ token: Bool) async throws {
        let fixture = try InvestigationFixture(provider: Self.claudeCLI, config: ["structured_output": ["summary": "Found"]])
        defer { fixture.remove() }
        InvestigationCase.noHelper.check(await failure { _ = try await claude(fixture, boundary: boundary, token: token) })
        #expect(fixture.calls().isEmpty && !fixture.ranInsideBoundary)
    }

    @Test func claudeStopsAtTheOutputLimitTheTurnLimitAndARefusedTool() async throws {
        func run(_ config: [String: Any]) async throws -> String {
            let fixture = try InvestigationFixture(provider: Self.claudeCLI, config: config)
            defer { fixture.remove() }
            return try await claude(fixture)
        }
        func summary(_ bytes: Int) -> [String: Any] { ["summary": String(repeating: "x", count: bytes - #"{"summary":""}"#.utf8.count)] }
        #expect(try await run(["structured_output": summary(32_768)]).utf8.count == 32_768)
        for config: [String: Any] in [["structured_output": summary(32_769)],
                                      ["subtype": "error_max_turns", "is_error": true, "num_turns": 12],
                                      ["structured_output": ["summary": "x"], "permission_denials": [["tool_name": "Bash"]]]] {
            let error = await failure { _ = try await run(config) } as? AgentOperationFailure
            #expect(error?.failure?.delivery == .confirmed)
        }
    }

    @Test func claudeEffortDefaultsToMediumAndRejectsUnknownValues() {
        let context = AgentContext(connection: .appClaude, accountRevision: UUID())
        func effort(_ value: String?) -> ClaudeEffort? {
            ClaudeIntegration.generationEffort(for: .init(source: nil, recipe: .assistantInvestigatorV1, historicalInput: "{}",
                                                          model: .init(context: context, model: "m", effort: value), route: .direct, language: "en"))
        }
        #expect(effort(nil) == .medium && effort("") == .medium && effort("high") == .high && effort("turbo") == nil)
    }

    // MARK: Codex

    private static let codexServer = #"""
    import json,sys,os,pathlib
    home=pathlib.Path(os.environ['CODEX_HOME']); config=json.loads((home/'fixture.json').read_text()); servers=[]
    def out(value): print(json.dumps(value),flush=True)
    for line in sys.stdin:
        m=json.loads(line)
        if 'id' not in m or 'method' not in m: continue
        method=m['method']; p=m.get('params',{}); result={}
        with (home/'calls.jsonl').open('a') as f: f.write(json.dumps({'method':method,'params':p,'bounded':os.environ.get('FIXTURE_NONO')})+'\n')
        if method=='initialize': result={'userAgent':'codex/0.160.0 fixture'}
        if method=='account/read': result={'account':{'planType':'fixture'}}
        if method=='config/read': result={'config':{'mcp_servers':{'configured':{}}}}
        if method=='thread/start':
            servers=[k[len('mcp_servers.'):] for k,v in p['config'].items() if isinstance(v,dict) and v.get('enabled')]
            result={'thread':{'id':'iso','ephemeral':p['ephemeral'],'environments':p['environments']},'sandbox':{'type':'readOnly'},
                    'modelProvider':p['modelProvider'],'model':p['model']}
        if method=='mcpServerStatus/list': result={'data':[{'name':n} for n in servers+config.get('extra',[])],'nextCursor':None}
        if method=='turn/start': result={'turn':{'id':'turn'}}
        out({'id':m['id'],'result':result})
        if method!='turn/start': continue
        for item in config.get('items',[])+[{'id':'a','type':'agentMessage','text':t} for t in config['texts']]:
            for step in ['item/started','item/completed']: out({'method':step,'params':{'threadId':'iso','turnId':'turn','item':item}})
        out({'method':'turn/completed','params':{'threadId':'iso','turn':{'id':'turn','status':'completed','error':None}}})
    """#

    private func codexItem(_ id: Int, _ tool: String, server: String = "switchboard_chats") -> [String: Any] {
        ["id": "c\(id)", "type": "mcpToolCall", "server": server, "tool": tool]
    }

    private func codex(_ config: [String: Any], _ mode: InvestigationCase = .bounded) async throws
        -> (text: String?, error: AgentOperationFailure?, calls: [JSONValue], bounded: Bool, project: String) {
        let fixture = try InvestigationFixture(provider: Self.codexServer, config: config, sandboxRuntime: mode != .resourcesMissing)
        defer { fixture.remove() }
        var text: String?
        let error = await failure { text = try await fixture.investigate(CodexIntegration(boundaryHelper: { fixture.helper(mode) }), mode, model: "fixture").text }
        if fixture.ranInsideBoundary { try fixture.expectReadOnlyProjectGrant() }
        return (text, error as? AgentOperationFailure, fixture.calls(), fixture.ranInsideBoundary, fixture.project.path)
    }

    @Test func codexInvestigatesWithTheNamedToolsInsideTheBoundary() async throws {
        let items = AgentAssistantInvestigationAccess.allowedMCPTools.prefix(12).enumerated().map { codexItem($0.offset, $0.element) }
        let run = try await codex(["items": items, "texts": ["Looking.", answer]])
        #expect(run.text == answer && run.bounded, "\(String(describing: run.error))")
        let start = try #require(run.calls.last { $0["method"].string == "thread/start" }), thread = start["params"]
        #expect(start["bounded"].string == "1" && thread["cwd"].string == run.project && thread["sandbox"].string == "read-only")
        #expect(thread["developerInstructions"].string == AgentAssistantInvestigationAccess.defaultInstructions + "\nWrite in English.")
        let relay = thread["config"].object["mcp_servers.switchboard_chats"]?["args"].array.compactMap(\.string) ?? []
        #expect(relay.contains { $0.hasSuffix("mcp_relay.py") } && !relay.contains("/server.py"))
        #expect(thread["config"].object["mcp_servers.\"configured\".enabled"] == .bool(false))
        let turn = try #require(run.calls.last { $0["method"].string == "turn/start" })["params"]
        #expect(turn["effort"].string == "medium" && turn["outputSchema"]["required"] == .array([.string("summary")]))
    }

    @Test(arguments: InvestigationCase.refusals)
    private func codexSendsNothingWithoutTheBoundary(_ mode: InvestigationCase) async throws {
        let run = try await codex(["texts": [answer]], mode)
        mode.check(run.error)
        #expect(!run.bounded && !run.calls.contains { ["thread/start", "turn/start"].contains($0["method"].string) })
    }

    @Test func codexStopsAtTheLimitsAndOnAnyOtherAction() async throws {
        #expect(try await codex(["texts": [answer(bytes: 32_768)]]).text?.utf8.count == 32_768)
        let refused: [(String, [String: Any], AgentFailure.Delivery)] = [
            ("output limit", ["texts": [answer(bytes: 32_769)]], .confirmed),
            ("output limit over several messages", ["texts": [answer(bytes: 20_000), answer(bytes: 20_000)]], .confirmed),
            ("no JSON object", ["texts": ["Found"]], .confirmed),
            ("13 calls", ["items": (0..<13).map { codexItem($0, "read_chat") }, "texts": [answer]], .uncertain),
            ("write tool", ["items": [codexItem(0, "add_backlog_item")], "texts": [answer]], .uncertain),
            ("other server", ["items": [codexItem(0, "read_chat", server: "configured")], "texts": [answer]], .uncertain),
            ("shell", ["items": [["id": "s", "type": "commandExecution", "command": "ls"]], "texts": [answer]], .uncertain),
            // Found before the request is sent.
            ("extra server", ["extra": ["configured"], "texts": [answer]], .notSent)
        ]
        for (name, config, delivery) in refused {
            let run = try await codex(config)
            #expect(run.text == nil && run.error?.failure?.delivery == delivery, "\(name): \(String(describing: run.error))")
        }
    }

    // MARK: ACP

    private static let acpAgent = #"""
    import sys,os,json
    home=os.environ['ACP_FIXTURE_HOME']; config=json.load(open(home+'/fixture.json')); prompt=None
    def send(m): print(json.dumps({'jsonrpc':'2.0',**m}),flush=True)
    def select(c,v): return {'id':c,'name':c,'category':c,'type':'select','currentValue':v,'options':[{'value':v,'name':v}]}
    def update(body): send({'method':'session/update','params':{'sessionId':'s','update':body}})
    def finish():
        update({'sessionUpdate':'agent_message_chunk','content':{'type':'text','text':config['text']}}); send({'id':prompt,'result':{'stopReason':'end_turn'}})
    for line in sys.stdin:
        m=json.loads(line); method=m.get('method')
        with open(home+'/calls.jsonl','a') as f: f.write(json.dumps({**m,'bounded':os.environ.get('FIXTURE_NONO')})+'\n')
        if method is None:
            if m.get('id')=='ask' and 'result' in m: finish()
        elif method=='initialize': send({'id':m['id'],'result':{'protocolVersion':1,'agentInfo':{'name':'fake','title':'Fake','version':'1.0.0'},
            'agentCapabilities':{'loadSession':True},'authMethods':[{'id':'login','name':'Log in'}]}})
        elif method=='session/new': send({'id':m['id'],'result':{'sessionId':'s','configOptions':[select('model','gemini-4-neon'),select('thought_level','medium')]}})
        elif method=='session/prompt':
            prompt=m['id']
            for item in config.get('updates',[]): update(item)
            if 'ask' in config: send({'id':'ask','method':'session/request_permission','params':{'sessionId':'s','toolCall':config['ask'],
                'options':[{'optionId':'always','name':'Always','kind':'allow_always'},{'optionId':'yes','name':'Allow','kind':'allow_once'}]}})
            else: finish()
        elif 'id' in m: send({'id':m['id'],'result':{}})
    """#

    private func acp(_ config: [String: Any], _ mode: InvestigationCase = .bounded, boundary: Bool = true) async throws
        -> (text: String?, error: AgentOperationFailure?, calls: [JSONValue], bounded: Bool, project: String) {
        let fixture = try InvestigationFixture(provider: Self.acpAgent, config: config, sandboxRuntime: mode != .resourcesMissing)
        defer { fixture.remove() }
        try ACPAccountState(authenticated: true).save(home: fixture.home)
        let found = fixture.provider.path
        let profile = ACPLaunchProfile(
            agent: .antigravity, connection: AntigravityProfile.connection, productName: "Fake ACP", arguments: ["--acp"], candidates: { _, _ in [found] },
            environment: { home, _, inherited in inherited.merging(["ACP_FIXTURE_HOME": home.path]) { $1 } },
            verifiedVersions: ["1.0.0"], signInMethod: "login", supportsExternalBoundary: true,
            startupTimeout: .seconds(20), sessionTimeout: .seconds(20), signInTimeout: .seconds(20))
        let helper: @Sendable () -> Result<ExternalSandboxHelper, ExternalSandboxHelper.Failure> = { fixture.helper(mode) }
        let adapter = ACPIntegration(profile: profile, drift: CompatibilityDrift(logging: false), boundaryHelper: boundary ? helper : nil)
        var text: String?
        let error = await failure { text = try await fixture.investigate(adapter, mode, model: "gemini-4-neon").text }
        if fixture.ranInsideBoundary { try fixture.expectReadOnlyProjectGrant() }
        return (text, error as? AgentOperationFailure, fixture.calls(), fixture.ranInsideBoundary, fixture.project.path)
    }

    private func toolCall(_ id: String, _ kind: String, input: [String: Any]? = nil) -> [String: Any] {
        var call: [String: Any] = ["sessionUpdate": "tool_call", "toolCallId": id, "title": id, "kind": kind, "status": "in_progress"]
        call["rawInput"] = input
        return call
    }
    private func mcpCall(_ id: String, _ tool: String, server: String = ChatDirectory.serverName) -> [String: Any] {
        toolCall(id, "execute", input: ["ServerName": server, "ToolName": tool, "Arguments": [String: String]()])
    }

    @Test func acpInvestigatesWithTheNamedToolsInsideTheBoundary() async throws {
        let calls = (0..<10).map { toolCall("r\($0)", $0.isMultiple(of: 2) ? "read" : "search") } + [mcpCall("m", "git_readonly_log")]
        let run = try await acp(["updates": calls, "ask": mcpCall("p", "read_chat"), "text": "```json\n\(answer)\n```"])
        #expect(run.text == answer && run.bounded, "\(String(describing: run.error))")
        #expect(run.calls.last { $0["id"].string == "ask" }?["result"]["outcome"]["optionId"].string == "yes")
        let opened = try #require(run.calls.last { $0["method"].string == "session/new" })
        #expect(opened["bounded"].string == "1" && opened["params"]["cwd"].string == run.project)
        let servers = opened["params"]["mcpServers"].array
        #expect(servers.compactMap { $0["name"].string } == [ChatDirectory.serverName])
        #expect(servers.first?["args"].array.contains { $0.string?.hasSuffix("mcp_relay.py") == true } == true)
        let prompt = run.calls.last { $0["method"].string == "session/prompt" }?["params"]["prompt"].array.first?["text"].string ?? ""
        #expect(prompt.contains(AgentAssistantInvestigationAccess.defaultInstructions) && prompt.contains("additionalProperties"))
        #expect(prompt.hasSuffix(#"{"question":"why"}"#))
    }

    @Test(arguments: InvestigationCase.refusals)
    private func acpSendsNothingWithoutTheBoundary(_ mode: InvestigationCase) async throws {
        let run = try await acp(["text": answer], mode)
        mode.check(run.error)
        #expect(!run.bounded && !run.calls.contains { ["session/new", "session/prompt"].contains($0["method"].string) })
    }

    @Test func acpRejectsTheRecipeWithTheBoundaryOff() async throws {
        let run = try await acp(["text": answer], boundary: false)
        #expect(run.error?.rejection == .unsupported(.planReview))
        #expect(!run.bounded && !run.calls.contains { ["session/new", "session/prompt"].contains($0["method"].string) })
        // The runner itself has no tool-less mode for this purpose either.
        let folder = FileManager.default.temporaryDirectory
        let runner = ACPGenerationRunner(purpose: .assistantInvestigator, profile: AntigravityProfile.profile, clientInfo: .init(name: "t", title: "t", version: "1"))
        let error = await failure {
            _ = try await runner.generate(id: UUID(), input: "{}", instructions: "i", model: "m", effort: nil, home: folder, executable: folder,
                                          workspace: folder, resources: nil, boundaryHelper: nil, willStart: {})
        }
        #expect((error as? ACPGenerationFailure)?.delivery == .notSent)
    }

    @Test func acpStopsAtTheLimitsAndOnAnyOtherAction() async throws {
        #expect(try await acp(["text": answer(bytes: 32_768)]).text?.utf8.count == 32_768)
        let refused: [(String, [String: Any])] = [
            ("output limit", ["text": answer(bytes: 32_769)]),
            ("no JSON object", ["text": "Found"]),
            ("13 calls", ["updates": (0..<13).map { toolCall("r\($0)", "read") }, "text": answer]),
            ("write tool", ["updates": [mcpCall("m", "add_backlog_item")], "text": answer]),
            ("other server", ["updates": [mcpCall("m", "read_chat", server: "other")], "text": answer]),
            ("shell", ["updates": [toolCall("x", "execute", input: ["CommandLine": "ls"])], "text": answer]),
            ("edit", ["updates": [toolCall("w", "edit")], "text": answer]),
            ("write permission", ["ask": mcpCall("p", "add_backlog_item"), "text": answer]),
            ("shell permission", ["ask": toolCall("p", "execute", input: ["CommandLine": "ls"]), "text": answer])
        ]
        for (name, config) in refused {
            let run = try await acp(config)
            #expect(run.text == nil && run.error?.failure?.delivery == .confirmed, "\(name): \(String(describing: run.error))")
        }
    }
}
