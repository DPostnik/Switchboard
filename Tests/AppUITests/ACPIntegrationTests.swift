import Foundation
import Testing
import os
import TestSupport
import AgentContract
@testable import ACPAdapter
@testable import AppCore
@testable import AppUI

/// A fake ACP v1 agent: one JSON-RPC message per line on stdio. Behavior comes from `<home>/fixture.json` (version,
/// capabilities, auth methods) and from the prompt text; every inbound message is appended to `<home>/received.jsonl`.
private let fakeAgent = #"""
import sys, os, json, time
home = os.environ['ACP_FIXTURE_HOME']
config = json.load(open(os.path.join(home, 'fixture.json'))) if os.path.exists(os.path.join(home, 'fixture.json')) else {}
def log(message):
    with open(os.path.join(home, 'received.jsonl'), 'a') as f: f.write(json.dumps(message) + '\n')
def send(message):
    sys.stdout.write(json.dumps(message) + '\n'); sys.stdout.flush()
def update(session, body):
    send({'jsonrpc': '2.0', 'method': 'session/update', 'params': {'sessionId': session, 'update': body}})
def reply(i, result): send({'jsonrpc': '2.0', 'id': i, 'result': result})
sessions = {}
pending = {}   # prompt request id waiting for cancel or a permission answer, by session
asked = {}     # permission request id -> (session, prompt id, tool call id)
counter = [0]
for line in sys.stdin:
    message = json.loads(line); log(message)
    method, i, params = message.get('method'), message.get('id'), message.get('params', {})
    if method is None:
        if i in asked:
            session, prompt, tool = asked.pop(i)
            selected = message['result']['outcome']
            status = 'completed' if selected.get('optionId') == 'yes' else 'failed'
            if selected.get('outcome') == 'cancelled': continue
            if config.get('inProgressBeforeFail') and status == 'failed':
                update(session, {'sessionUpdate': 'tool_call_update', 'toolCallId': tool, 'status': 'in_progress'})
            update(session, {'sessionUpdate': 'tool_call_update', 'toolCallId': tool, 'status': status,
                             'content': [{'type': 'content', 'content': {'type': 'text', 'text': 'wrote it' if status == 'completed' else 'refused'}}]})
            if config.get('reviewPermission') and status == 'completed':
                update(session, {'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': 'Findings'}})
            if config.get('replyAfterReject') and status == 'failed':
                update(session, {'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': 'Continued without the refused command.'}})
            pending.pop(session, None); reply(prompt, {'stopReason': 'end_turn'})
        continue
    if method == 'initialize':
        reply(i, {'protocolVersion': config.get('protocolVersion', 1),
                  'agentInfo': {'name': 'fake', 'title': 'Fake', 'version': config.get('version', '1.0.0')},
                  'agentCapabilities': config.get('capabilities', {'loadSession': True}),
                  'authMethods': config.get('authMethods', [{'id': 'login', 'name': 'Log in'}])})
    elif method in ('authenticate', 'logout'): reply(i, {})
    elif method in ('session/new', 'session/load', 'session/resume'):
        if config.get('authRequired'):
            send({'jsonrpc': '2.0', 'id': i, 'error': {'code': -32000, 'message': 'Authentication required.'}}); continue
        counter[0] += 1
        prefix = f'session-{os.getpid()}-' if config.get('uniqueSessions') else 'session-'
        session = params.get('sessionId') or '%s%d' % (prefix, counter[0])
        if method == 'session/load':
            update(session, {'sessionUpdate': 'user_message_chunk', 'content': {'type': 'text', 'text': 'replayed'}})
            update(session, {'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': 'replayed answer'}})
        options = config.get('configOptions') or [{'id': 'model', 'name': 'Model', 'category': 'model', 'type': 'select', 'currentValue': 'fast',
                    'options': [{'value': 'fast', 'name': 'Fast'}, {'group': 'more', 'name': 'More', 'options': [{'value': 'deep', 'name': 'Deep'}]}]}]
        body = {'configOptions': options}
        if method == 'session/new': body['sessionId'] = session
        reply(i, body)
        update(session, {'sessionUpdate': 'available_commands_update', 'availableCommands': [{'name': 'init', 'description': 'Analyze'}]})
    elif method == 'session/set_config_option':
        reply(i, {'configOptions': [{'id': 'model', 'name': 'Model', 'category': 'model', 'type': 'select', 'currentValue': params['value'],
                                     'options': [{'value': 'fast', 'name': 'Fast'}, {'value': 'deep', 'name': 'Deep'}]}]})
    elif method == 'session/cancel':
        session = params['sessionId']
        if session in pending and not config.get('ignoreCancel'): reply(pending.pop(session), {'stopReason': 'cancelled'})
    elif method == 'session/prompt':
        session, text = params['sessionId'], params['prompt'][0]['text']
        if text == 'stream':
            update(session, {'sessionUpdate': 'agent_thought_chunk', 'content': {'type': 'text', 'text': 'pondering'}})
            update(session, {'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': 'Hel'}})
            update(session, {'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': 'lo'}})
            update(session, {'sessionUpdate': 'tool_call', 'toolCallId': 't1', 'title': 'Read README', 'kind': 'read', 'status': 'in_progress',
                             'locations': [{'path': os.path.join(params.get('cwd', '/tmp'), 'README.md')}]})
            update(session, {'sessionUpdate': 'tool_call_update', 'toolCallId': 't1', 'status': 'completed',
                             'content': [{'type': 'content', 'content': {'type': 'text', 'text': '# Readme'}}]})
            update(session, {'sessionUpdate': 'plan', 'entries': [{'content': 'Look', 'status': 'completed', 'priority': 'high'},
                                                                  {'content': 'Answer', 'status': 'in_progress', 'priority': 'low'}]})
            update(session, {'sessionUpdate': 'usage_update', 'used': 1200, 'size': 200000})
            update(session, {'sessionUpdate': 'available_commands_update', 'availableCommands': [{'name': 'memory', 'description': 'Memory'}]})
            update(session, {'sessionUpdate': 'session_info_update', 'title': 'Greeting'})
            update(session, {'sessionUpdate': 'hologram_update'})
            send({'jsonrpc': '2.0', 'method': '_fake/notice', 'params': {}})
            send({'jsonrpc': '2.0', 'id': 'u1', 'method': '_fake/teleport', 'params': {}})
            send({'jsonrpc': '2.0', 'id': 'u2', 'method': 'fs/read_text_file', 'params': {'sessionId': session, 'path': '/etc/hosts'}})
            update(session, {'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': ' again'}})
            reply(i, {'stopReason': 'end_turn'})
        elif text in ('permission', 'permission-hang'):
            update(session, {'sessionUpdate': 'tool_call', 'toolCallId': 'w1', 'title': 'Write notes.md', 'kind': 'edit', 'status': 'pending',
                             'locations': [{'path': config.get('writePath', '/tmp/notes.md')}]})
            asked['p1'] = (session, i, 'w1'); pending[session] = i
            send({'jsonrpc': '2.0', 'id': 'p1', 'method': 'session/request_permission', 'params': {
                'sessionId': session, 'toolCall': {'toolCallId': 'w1'},
                'options': [{'optionId': 'yes', 'name': 'Allow', 'kind': 'allow_once'}, {'optionId': 'always', 'name': 'Always', 'kind': 'allow_always'},
                            {'optionId': 'no', 'name': 'Reject', 'kind': 'reject_once'}]}})
        elif text == 'structured':
            path = os.path.join(config.get('project', '/tmp'), 'a.txt')
            update(session, {'sessionUpdate': 'tool_call', 'toolCallId': 'e1', 'title': 'Edit a.txt', 'kind': 'edit', 'status': 'pending',
                             'locations': [{'path': path, 'line': 3}], 'rawInput': {'file_path': path}})
            update(session, {'sessionUpdate': 'tool_call_update', 'toolCallId': 'e1', 'status': 'in_progress'})
            update(session, {'sessionUpdate': 'tool_call_update', 'toolCallId': 'e1', 'status': 'completed',
                             'content': [{'type': 'diff', 'path': path, 'oldText': 'a\n', 'newText': 'b\n'},
                                         {'type': 'content', 'content': {'type': 'text', 'text': 'edited'}}]})
            update(session, {'sessionUpdate': 'tool_call', 'toolCallId': 'm1', 'title': 'Plan mode', 'kind': 'switch_mode', 'status': 'in_progress'})
            update(session, {'sessionUpdate': 'plan', 'entries': [{'content': 'Edit', 'status': 'in_progress', 'priority': 'high'}]})
            update(session, {'sessionUpdate': 'plan', 'entries': [{'content': 'Edit', 'status': 'completed', 'priority': 'high'},
                                                                  {'content': 'Check', 'status': 'pending'}]})
            update(session, {'sessionUpdate': 'available_commands_update', 'availableCommands': [
                {'name': 'memory', 'description': 'Memory', 'input': {'hint': 'show | add <text>'}}, {'name': '', 'description': 'nameless'}]})
            update(session, {'sessionUpdate': 'config_option_update', 'configOptions': [
                {'id': 'mode', 'name': 'Mode', 'category': 'mode', 'type': 'select', 'currentValue': 'ask',
                 'options': [{'value': 'ask', 'name': 'Ask'}, {'value': 'code', 'name': 'Code'}]},
                {'id': 'brief', 'name': 'Brief', 'type': 'boolean', 'currentValue': True}]})
            pending[session] = i
        elif text.startswith('exec:') or text.startswith('exec-title-only:'):
            cmd = text.split(':', 1)[1]
            call = {'sessionUpdate': 'tool_call', 'toolCallId': 'x1', 'title': 'Run command', 'kind': 'execute', 'status': 'pending',
                    'rawInput': {'CommandLine': cmd}}
            if text.startswith('exec-title-only:'):
                call['title'] = cmd; del call['rawInput']
            update(session, call)
            asked['p1'] = (session, i, 'x1'); pending[session] = i
            send({'jsonrpc': '2.0', 'id': 'p1', 'method': 'session/request_permission', 'params': {
                'sessionId': session, 'toolCall': {'toolCallId': 'x1'},
                'options': [{'optionId': 'yes', 'name': 'Allow', 'kind': 'allow_once'}, {'optionId': 'always', 'name': 'Always', 'kind': 'allow_always'},
                            {'optionId': 'no', 'name': 'Reject', 'kind': 'reject_once'}]}})
        elif text == 'edit-inbox':
            inbox = os.environ.get('SWITCHBOARD_SETTINGS_PROPOSALS', '/etc')
            path = os.path.join(inbox, 'req.json')
            update(session, {'sessionUpdate': 'tool_call', 'toolCallId': 'w2', 'title': 'Write proposal', 'kind': 'edit', 'status': 'pending',
                             'locations': [{'path': path}]})
            asked['p1'] = (session, i, 'w2'); pending[session] = i
            send({'jsonrpc': '2.0', 'id': 'p1', 'method': 'session/request_permission', 'params': {
                'sessionId': session, 'toolCall': {'toolCallId': 'w2'},
                'options': [{'optionId': 'yes', 'name': 'Allow', 'kind': 'allow_once'}, {'optionId': 'no', 'name': 'Reject', 'kind': 'reject_once'}]}})
        elif text == 'boundary-env':
            marker = os.environ.get('SWITCHBOARD_EXTERNAL_SANDBOX', '0')
            inbox = 'yes' if os.environ.get('SWITCHBOARD_SETTINGS_PROPOSALS') else 'no'
            update(session, {'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': f'boundary={marker} inbox={inbox}'}})
            reply(i, {'stopReason': 'end_turn'})
        elif text == 'long': reply(i, {'stopReason': 'max_tokens'})
        elif text == 'hang': pending[session] = i
        elif text == 'exit': sys.exit(3)
        elif text == 'refuse': reply(i, {'stopReason': 'refusal'})
        elif config.get('incidentToolCall') and ('Incident evidence:' in text or 'Backlog item block:' in text):
            update(session, {'sessionUpdate': 'tool_call', 'toolCallId': 'bad4', 'title': 'Read log', 'kind': 'read', 'status': 'in_progress'})
            pending[session] = i
        elif config.get('incidentResponse') and ('Incident evidence:' in text or 'Backlog item block:' in text):
            update(session, {'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': config['incidentResponse']}})
            reply(i, {'stopReason': 'end_turn'})
        elif 'reviewUpdates' in config and 'Plan review JSON' in text:
            for item in config['reviewUpdates']: update(session, item)
            if config.get('reviewPermission'):
                ask = config['reviewPermission']
                asked['rp1'] = (session, i, ask['toolCall']['toolCallId']); pending[session] = i
                send({'jsonrpc': '2.0', 'id': 'rp1', 'method': ask.get('method', 'session/request_permission'), 'params': {
                    'sessionId': session, 'toolCall': ask['toolCall'],
                    'options': [{'optionId': 'always', 'name': 'Always', 'kind': 'allow_always'}]
                        + ([] if ask.get('noOnce') else [{'optionId': 'yes', 'name': 'Allow', 'kind': 'allow_once'}])}})
            else:
                update(session, {'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': 'Findings'}})
                reply(i, {'stopReason': 'end_turn'})
        elif config.get('reviewToolCall') and 'Plan review JSON' in text:
            update(session, {'sessionUpdate': 'tool_call', 'toolCallId': 'bad3', 'title': 'Read plan', 'kind': 'read', 'status': 'in_progress'})
            pending[session] = i
        elif config.get('reviewResponse') and 'Plan review JSON' in text:
            update(session, {'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': config['reviewResponse']}})
            reply(i, {'stopReason': 'end_turn'})
        elif config.get('progressToolCall') and 'Turn observation JSON' in text:
            update(session, {'sessionUpdate': 'tool_call', 'toolCallId': 'bad1', 'title': 'Read secret', 'kind': 'read', 'status': 'in_progress'})
            pending[session] = i
        elif config.get('progressPermission') and 'Turn observation JSON' in text:
            pending[session] = i
            send({'jsonrpc': '2.0', 'id': 'gp1', 'method': 'session/request_permission', 'params': {
                'sessionId': session, 'toolCall': {'toolCallId': 'bad2'},
                'options': [{'optionId': 'no', 'name': 'Reject', 'kind': 'reject_once'}]}})
        elif config.get('progressResponse') and ('Turn observation JSON' in text or 'turn observation JSON' in text):
            update(session, {'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': config['progressResponse']}})
            reply(i, {'stopReason': 'end_turn'})
        elif text.startswith('transcript:'):
            # Format: transcript:<tokens> or transcript:checkpoint:<tokens>
            path = os.path.join(home, 'transcripts', session + '.jsonl')
            os.makedirs(os.path.dirname(path), exist_ok=True)
            spec = text[len('transcript:'):]
            with open(path, 'a') as f:
                if spec.startswith('checkpoint:'):
                    tok = int(spec[len('checkpoint:'):])
                    f.write(json.dumps({'step_index': 1, 'type': 'CHECKPOINT', 'input_tokens': tok, 'cache_read_tokens': 0, 'output_tokens': 10}) + '\n')
                else:
                    tok = int(spec)
                    f.write(json.dumps({'step_index': 1, 'type': 'PLANNER_RESPONSE', 'model': 'gemini-4-neon', 'input_tokens': tok, 'cache_read_tokens': 0, 'output_tokens': 10}) + '\n')
            update(session, {'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': 'ok'}})
            reply(i, {'stopReason': 'end_turn'})
        elif text.startswith('[Switchboard: your previous tool call was refused'):
            if config.get('silentAfterContinuation'):
                reply(i, {'stopReason': 'end_turn'})
            elif config.get('repeatRefusalOnContinuation'):
                call = {'sessionUpdate': 'tool_call', 'toolCallId': 'x2', 'title': 'Run command', 'kind': 'execute', 'status': 'pending',
                        'rawInput': {'CommandLine': 'sudo whoami'}}
                update(session, call)
                asked['p2'] = (session, i, 'x2'); pending[session] = i
                send({'jsonrpc': '2.0', 'id': 'p2', 'method': 'session/request_permission', 'params': {
                    'sessionId': session, 'toolCall': {'toolCallId': 'x2'},
                    'options': [{'optionId': 'yes', 'name': 'Allow', 'kind': 'allow_once'}, {'optionId': 'no', 'name': 'Reject', 'kind': 'reject_once'}]}})
            else:
                update(session, {'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': 'Continued after refusal notice.'}})
                reply(i, {'stopReason': 'end_turn'})
        else:
            update(session, {'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': 'ok'}})
            reply(i, {'stopReason': 'end_turn'})
    elif i is not None:
        send({'jsonrpc': '2.0', 'id': i, 'error': {'code': -32601, 'message': 'Method not found'}})
"""#

private actor ACPEvents {
    var values: [AgentEvent] = []
    func append(_ event: AgentEvent) { values.append(event) }
    func completions() -> [AgentTurnCompletion] { values.compactMap { if case .completed(let value) = $0.payload { return value }; return nil } }
    func interactions() -> [AgentInteraction] { values.compactMap { if case .interaction(let value) = $0.payload { return value }; return nil } }
    func items() -> [TranscriptItem] { values.compactMap { if case .item(let item) = $0.payload { return item }; return nil } }
    func deltas() -> [String] { values.compactMap { if case .delta(_, _, let text) = $0.payload { return text }; return nil } }
    func usage() -> [UsageSnapshot] { values.compactMap { if case .usage(_, _, let snapshot) = $0.payload { return snapshot }; return nil } }
    func capabilities() -> [AgentCapabilityRecord] { values.compactMap { if case .capability(let value) = $0.payload { return value }; return nil } }
    func resolved() -> [UUID] { values.compactMap { if case .resolved(let id) = $0.payload { return id }; return nil } }
    func diagnostics() -> [String] { values.compactMap { if case .diagnostic(let text) = $0.payload { return text }; return nil } }
    func disconnected() -> Bool { values.contains { if case .disconnected = $0.payload { return true }; return false } }
    func plans() -> [AgentPlan] { values.compactMap { if case .plan(_, let plan) = $0.payload { return plan }; return nil } }
    func commands() -> [[AgentCommand]] { values.compactMap { if case .commands(let list) = $0.payload { return list }; return nil } }
    func options() -> [[AgentConfigOption]] { values.compactMap { if case .configOptions(let list) = $0.payload { return list }; return nil } }
    func sessionTitles() -> [String] { values.compactMap { if case .sessionTitle(let title) = $0.payload { return title }; return nil } }
    func backgroundTasks() -> [[AgentBackgroundTask]] { values.compactMap { if case .backgroundTasks(let list) = $0.payload { return list }; return nil } }
    /// The latest state of every structured call, by call ID.
    func calls() -> [String: AgentToolCall] {
        var result: [String: AgentToolCall] = [:]
        for item in items() { if let call = item.toolCall { result[call.id] = call } }
        return result
    }
    /// The statuses a call went through, repeats of the same status folded.
    func callStatuses(_ id: String) -> [AgentToolCall.Status] {
        items().compactMap { $0.toolCall?.id == id ? $0.toolCall?.status : nil }.reduce(into: []) { if $0.last != $1 { $0.append($1) } }
    }
}

private struct ACPFixture {
    let root: URL, home: URL, project: URL, executable: URL
    let drift = CompatibilityDrift(logging: false)
    let profile: ACPLaunchProfile

    init(_ config: [String: Any] = [:], cancelGrace: Duration = .seconds(30), connection: AgentConnectionID? = nil,
         roleRequirements: Set<AgentRoleRequirement> = [],
         enforcedRules: Set<AgentPermissionRule> = [],
         supportsExternalBoundary: Bool = false,
         nativeTranscript: (@Sendable (URL, String) -> URL?)? = nil,
         limits: (@Sendable (URL, [String: String], URL) async throws -> AccountLimits)? = nil) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("acp-" + UUID().uuidString)
        home = root.appendingPathComponent("home"); project = root.appendingPathComponent("project")
        executable = root.appendingPathComponent("fake-acp")
        for folder in [home, project] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try ("#!" + fixturePython + "\n" + fakeAgent).write(to: executable, atomically: true, encoding: .utf8)
        try installFixtureExecutable(at: executable)
        try JSONSerialization.data(withJSONObject: config).write(to: home.appendingPathComponent("fixture.json"))
        let agent = connection?.agent ?? AgentID(rawValue: "fake-acp")
        let found = executable.path
        profile = ACPLaunchProfile(
            agent: agent, connection: connection ?? AgentConnectionID(agent: agent, id: UUID()), productName: "Fake ACP", arguments: ["--acp"],
            candidates: { _, _ in [found] },
            environment: { home, _, inherited in
                var result = inherited.filter { !$0.key.hasPrefix("ACP_") }; result["ACP_FIXTURE_HOME"] = home.path; return result
            },
            verifiedVersions: ["1.0.0"], signInMethod: "login", roleRequirements: roleRequirements,
            enforcedRules: enforcedRules, supportsExternalBoundary: supportsExternalBoundary, limits: limits,
            nativeTranscript: nativeTranscript,
            replaySettle: .milliseconds(100), cancelGrace: cancelGrace,
            startupTimeout: .seconds(20), sessionTimeout: .seconds(20), signInTimeout: .seconds(20))
    }

    func write(_ config: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: config).write(to: home.appendingPathComponent("fixture.json"))
    }

    /// Every message the fake agent received, in order.
    func received() -> [JSONValue] {
        guard let text = try? String(contentsOf: home.appendingPathComponent("received.jsonl"), encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
    }
    func methods() -> [String] { received().compactMap { $0["method"].string } }

    func start(resources: URL? = nil, browserRoot: URL? = nil, browserEnabled: Bool = false, userChromeEnabled: Bool = false,
               boundaryHelper: (@Sendable () -> Result<ExternalSandboxHelper, ExternalSandboxHelper.Failure>)? = { ExternalSandboxHelper.bundled() })
        async throws -> (ACPIntegration, ACPEvents, Task<Void, Never>, AgentDescriptor) {
        let adapter = ACPIntegration(profile: profile, drift: drift, clientVersion: "test",
                                     browserRoot: browserRoot ?? root.appendingPathComponent("browser", isDirectory: true),
                                     boundaryHelper: boundaryHelper)
        let events = ACPEvents()
        let reader = Task { for await event in adapter.events { await events.append(event) } }
        let descriptor = try await adapter.connect(.init(executable: executable, home: home, resources: resources,
                                                         browserEnabled: browserEnabled, userChromeEnabled: userChromeEnabled)).value()
        return (adapter, events, reader, descriptor)
    }

    func request(_ descriptor: AgentDescriptor, prompt: String = "hello", session: AgentSessionReference? = nil,
                 permissions: AgentPermissionIntent? = nil, model: String = "",
                 userChromeGrant: AgentUserChromeGrant? = nil, chatDirectory: [String]? = nil,
                 kind: AgentExecutionRequest.Kind = .interactive) -> AgentExecutionRequest {
        .init(conversation: ConversationID(), session: session, kind: kind, prompt: prompt, projectPath: project.path,
              permissions: permissions ?? .workspaceWrite(root: project.path, network: false, approval: .ask),
              model: .init(context: descriptor.context, model: model), route: .direct,
              chatDirectory: chatDirectory, userChromeGrant: userChromeGrant)
    }

    func driftNames() -> Set<String> { Set(drift.snapshot().map { "\($0.key.category.rawValue) \($0.key.name)" }) }
}

private func waitFor(_ condition: @escaping () async -> Bool) async throws {
    for _ in 0..<1000 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw ClientFailure("Fixture timed out")
}

@Test func acpHandshakeAdvertisesOnlyWhatTheClientImplements() async throws {
    let fixture = try ACPFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let (adapter, _, reader, descriptor) = try await fixture.start()
    defer { reader.cancel() }
    let initialize = try #require(fixture.received().first)
    #expect(initialize["method"].string == "initialize")
    #expect(initialize["params"]["protocolVersion"].int == 1)
    let capabilities = initialize["params"]["clientCapabilities"]
    #expect(capabilities["fs"]["readTextFile"] == .bool(false) && capabilities["fs"]["writeTextFile"] == .bool(false))
    #expect(capabilities["terminal"] == .bool(false) && capabilities["auth"]["terminal"] == .bool(false))
    #expect(initialize["params"]["clientInfo"]["name"].string == "switchboard")
    #expect(descriptor.engine == AgentEngineVersion(version: "1.0.0", verified: true))
    #expect(descriptor.identityMode == .appOwnedHome)
    #expect(descriptor.capabilities.isSuperset(of: [.interactiveSessions, .history, .streaming, .approvals, .interruption, .authenticationManagement]))
    #expect(!descriptor.capabilities.contains(.taskCancellation))
    #expect(!descriptor.capabilities.contains(.modelDiscovery) && !descriptor.capabilities.contains(.isolatedGeneration))
    #expect(try await adapter.account().value().authenticated == false)
    guard case .success(.complete) = await adapter.authenticate(.beginSignIn) else { Issue.record("sign-in"); return }
    #expect(fixture.received().last?["params"]["methodId"].string == "login")
    #expect(try await adapter.account().value().authenticated)
    // Logout is not advertised, so it is never sent.
    guard case .rejected(.unsupported(.authenticationManagement)) = await adapter.authenticate(.signOut) else { Issue.record("sign-out sent"); return }
    await adapter.disconnect()
}

@Test func acpVersionPolicyGatesTheConnection() async throws {
    for (config, expected) in [(["version": "1.0.7"], "unverified"), (["version": "1.1.0"], "rejected"),
                               (["version": "1.0.0", "protocolVersion": 2], "rejected")] as [([String: Any], String)] {
        let fixture = try ACPFixture(config)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let adapter = ACPIntegration(profile: fixture.profile, drift: fixture.drift, clientVersion: "test")
        let result = await adapter.connect(.init(executable: fixture.executable, home: fixture.home))
        switch (result, expected) {
        case (.success(let descriptor), "unverified"):
            #expect(descriptor.engine == AgentEngineVersion(version: "1.0.7", verified: false, nearestVerified: "1.0.0"))
        case (.rejected(.incompatibleContract), "rejected"): break
        default: Issue.record("\(config): unexpected \(result)")
        }
        await adapter.disconnect()
    }
    // Terminal-only sign-in is not offered: the client cannot run the agent in a terminal.
    let fixture = try ACPFixture(["authMethods": [["id": "tty", "name": "Terminal", "type": "terminal"]]])
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let (adapter, _, reader, descriptor) = try await fixture.start()
    defer { reader.cancel() }
    #expect(!descriptor.capabilities.contains(.authenticationManagement))
    guard case .rejected(.unsupported(.authenticationManagement)) = await adapter.authenticate(.beginSignIn) else { Issue.record("terminal auth"); return }
    await adapter.disconnect()
}

@Test func acpPromptStreamsUpdatesIntoContractEventsAndCountsTheRest() async throws {
    let fixture = try ACPFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let (adapter, events, reader, descriptor) = try await fixture.start()
    defer { reader.cancel() }
    let session = try await adapter.prepare(fixture.request(descriptor)).value()
    #expect(fixture.received().last?["params"]["cwd"].string == fixture.project.path)
    #expect(fixture.received().last?["params"]["mcpServers"] == .array([]))
    // Models come from the session's config options (groups flattened); a model change goes through set_config_option.
    #expect(try await adapter.models().value().map(\.id) == ["fast", "deep"])
    _ = try await adapter.submit(fixture.request(descriptor, prompt: "stream", session: session, model: "deep")).value()
    try await waitFor { await events.completions().count == 1 }
    let completion = try #require(await events.completions().first)
    #expect(completion.status == .completed && !completion.hasError)
    #expect(await events.deltas() == ["Hel", "lo", " again"])
    let items = await events.items()
    #expect(items.contains { $0.kind == "assistant" && $0.text == "Hello" })
    #expect(items.contains { $0.kind == "assistant" && $0.text == " again" })
    #expect(items.contains { $0.kind == ActivityDetail.thinkingKind && $0.text == "pondering" })
    #expect(items.contains { $0.kind == "activity" && $0.text.hasPrefix("Read README") })
    #expect(items.contains { $0.kind == "activity" && $0.text == "# Readme" })
    // Stage C: the call is structured and the plan is the turn's plan.
    let read = try #require(await events.calls()["t1"])
    #expect(read.kind == .read && read.status == .completed && read.title == "Read README" && read.locations.map(\.path).first?.hasSuffix("README.md") == true)
    #expect(await events.plans().last?.entries.map(\.status) == [.completed, .inProgress])
    #expect(await events.plans().last?.entries.map(\.priority) == [.high, .low])
    #expect(await events.commands().last == [AgentCommand(name: "memory", description: "Memory")])
    #expect(completion.stopReason == .endTurn)
    #expect(await events.usage().map(\.window) == [200000])
    #expect(await events.capabilities().map(\.decision) == [.used])
    let methods = fixture.methods()
    #expect(methods.contains("session/set_config_option"))
    #expect(methods.firstIndex(of: "session/set_config_option")! < methods.firstIndex(of: "session/prompt")!)
    // Unknown agent requests are refused with -32601; known but unadvertised ones too (and only counted, not drift).
    // The agent reads the refusals after it ended the turn.
    try await waitFor { fixture.received().count { $0["error"] != .null } >= 2 }
    let errors = fixture.received().filter { $0["error"] != .null }
    #expect(Set(errors.compactMap { $0["id"].string }) == ["u1", "u2"])
    #expect(errors.allSatisfy { $0["error"]["code"].int == -32601 })
    let unsurfaced = await adapter.unsurfaced
    #expect(unsurfaced["update:available_commands_update"] == nil && unsurfaced["update:session_info_update"] == nil)
    #expect(await events.sessionTitles().contains("Greeting"))
    #expect(unsurfaced["request:fs/read_text_file"] == 1)
    #expect(fixture.driftNames() == ["itemType hologram_update", "notification _fake/notice", "serverRequest _fake/teleport"])
    // The app's own record is the chat's history.
    let history = try await adapter.history(session, context: descriptor.context).value()
    #expect(history.count == 1 && history[0].items.first?.text == "stream" && history[0].isComplete)
    #expect(history[0].items.contains { $0.kind == AgentPlan.itemKind && $0.plan?.entries.count == 2 })
    #expect(history[0].items.contains { $0.toolCall?.id == "t1" && $0.toolCall?.status == .completed })
    await adapter.disconnect()
}

@Test func acpCallsPlansCommandsAndOptionsReachTheStructuredContract() async throws {
    let fixture = try ACPFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    try fixture.write(["project": fixture.project.path])
    let (adapter, events, reader, descriptor) = try await fixture.start()
    defer { reader.cancel() }
    let session = try await adapter.prepare(fixture.request(descriptor)).value()
    let handle = try await adapter.submit(fixture.request(descriptor, prompt: "structured", session: session)).value()
    try await waitFor { await events.commands().contains { $0.first?.name == "memory" } }
    try await waitFor { await events.options().contains { $0.contains { $0.category == .mode } } }
    // One call updated in place by its ID: pending, in progress, completed with its diff; text output in the result item.
    let edit = try #require(await events.calls()["e1"])
    #expect(await events.callStatuses("e1") == [.pending, .inProgress, .completed])
    #expect(edit.kind == .edit && edit.title == "Edit a.txt")
    #expect(edit.locations == [.init(path: fixture.project.appendingPathComponent("a.txt").path, line: 3)])
    #expect(edit.diffs == [.init(path: fixture.project.appendingPathComponent("a.txt").path, oldText: "a\n", newText: "b\n")])
    #expect(edit.inputSummary?.contains("file_path") == true)
    #expect(await events.items().contains { $0.id == ActivityDetail.resultID(of: ACPTurn.callID(turn: handle.turnID!, tool: "e1")) && $0.text == "edited" })
    #expect(await events.calls()["m1"]?.kind == .switchMode)
    // Every plan update replaces the turn's plan.
    #expect(await events.plans().map { $0.entries.map(\.content) } == [["Edit"], ["Edit", "Check"]])
    #expect(await events.plans().last?.entries.map(\.priority) == [.high, .medium])
    // Commands: nameless entries are dropped; the input hint is kept.
    #expect(await events.commands().contains([AgentCommand(name: "memory", description: "Memory", inputHint: "show | add <text>")]))
    #expect(await events.commands().first == [AgentCommand(name: "init", description: "Analyze")])
    let options = try #require(await events.options().last)
    #expect(options.map(\.id) == ["mode", "brief"])
    #expect(options[0].category == .mode && options[0].current == "ask" && options[0].kind == .select([.init(id: "ask", name: "Ask"), .init(id: "code", name: "Code")]))
    #expect(options[1].kind == .boolean && options[1].current == "true" && options[1].category == .other)
    // Cancelling ends the turn's unfinished calls as cancelled; finished ones keep their state.
    #expect(try await adapter.cancel(handle).value() == .requested)
    try await waitFor { await events.completions().count == 1 }
    #expect(await events.completions().first?.stopReason == .cancelled)
    let ended = await events.calls()
    #expect(ended["m1"]?.status == .cancelled && ended["e1"]?.status == .completed)
    let history = try await adapter.history(session, context: descriptor.context).value()
    #expect(history.last?.items.filter { $0.kind == AgentPlan.itemKind }.count == 1)
    #expect(history.last?.items.first { $0.toolCall?.id == "m1" }?.toolCall?.status == .cancelled)
    // A stop reason other than the end of the turn reaches the contract.
    _ = try await adapter.submit(fixture.request(descriptor, prompt: "long", session: session)).value()
    try await waitFor { await events.completions().count == 2 }
    let long = await events.completions().last
    #expect(long?.stopReason == .maxTokens && long?.status == .failed)
    await adapter.disconnect()
}

/// The raw request the agent sent decides the metadata; a command that appears only in the agent-written title does not.
@Test func acpApprovalMetadataComesFromTheRawInputAndNeverTheTitle() async throws {
    let fixture = try ACPFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    try fixture.write(["writePath": fixture.project.appendingPathComponent("notes.md").path])
    let (adapter, events, reader, descriptor) = try await fixture.start()
    defer { reader.cancel() }
    let session = try await adapter.prepare(fixture.request(descriptor)).value()
    var developer = AgentPermissionProfile.workspace(); developer.shell = .on
    let command = "rm -rf /elsewhere/.build"
    for (index, prompt) in ["exec:" + command, "exec-title-only:" + command, "permission"].enumerated() {
        _ = try await adapter.submit(fixture.request(descriptor, prompt: prompt, session: session,
                                                     permissions: .profile(developer, root: fixture.project.path))).value()
        try await waitFor {
            let asked = await events.interactions().count, completed = await events.completions().count
            return asked == index + 1 || completed == index + 1
        }
        guard await events.interactions().count == index + 1 else { Issue.record("\(prompt) was not asked"); return }
        let interaction = try #require(await events.interactions().last)
        _ = try await adapter.answer(interaction.id, session: session, context: descriptor.context, response: .deny).value()
        try await waitFor { await events.completions().count == index + 1 }
    }
    let interactions = await events.interactions()
    #expect(interactions.map(\.auditSource) == Array(repeating: "session/request_permission", count: 3))
    let metadata = interactions.compactMap(\.approvalMetadata)
    #expect(metadata.map(\.rawCommand) == [command, nil, nil])
    // The card still shows the title, as before.
    #expect(interactions[1].command == command)
    #expect(metadata.map(\.toolName) == ["execute", "execute", "edit"] && metadata.map(\.capability) == [.shell, .shell, .writeInProject])
    #expect(metadata.allSatisfy { $0.executionMode == .noBoundary && $0.sandboxBypassRequested == true && $0.sessionTemporaryRoot == nil
        && $0.authoritativeWorkingDirectory == fixture.project.path && $0.askReason == nil && $0.mcpServer == nil })
    await adapter.disconnect()
}

@Test func acpPermissionPromptsAreAnsweredOnceAndNeverAlways() async throws {
    let fixture = try ACPFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    try fixture.write(["writePath": fixture.project.appendingPathComponent("notes.md").path])
    let (adapter, events, reader, descriptor) = try await fixture.start()
    defer { reader.cancel() }
    let session = try await adapter.prepare(fixture.request(descriptor)).value()
    for (index, response) in [AgentInteractionResponse.allowOnce, .deny].enumerated() {
        _ = try await adapter.submit(fixture.request(descriptor, prompt: "permission", session: session)).value()
        try await waitFor { await events.interactions().count == index + 1 }
        let interaction = try #require(await events.interactions().last)
        guard case .approval(canAllow: true) = interaction.kind else { Issue.record("kind"); return }
        #expect(interaction.reason == "Write notes.md" && !interaction.canAllowTurn)
        guard case .rejected(.invalidResponse) = await adapter.answer(interaction.id, session: session, context: descriptor.context, response: .allowTurn) else {
            Issue.record("allowTurn accepted"); return
        }
        _ = try await adapter.answer(interaction.id, session: session, context: descriptor.context, response: response).value()
        try await waitFor { await events.completions().count == index + 1 }
    }
    let answers = fixture.received().filter { $0["id"].string == "p1" && $0["method"] == .null }.map { $0["result"]["outcome"]["optionId"].string }
    #expect(answers == ["yes", "no"])
    // The call waits for approval, then runs after allow; a refused call stays refused when the agent reports it failed.
    let statuses = await events.callStatuses("w1")
    #expect(statuses.starts(with: [.pending, .awaitingApproval, .inProgress, .completed]))
    #expect(Array(statuses.dropFirst(4)) == [.pending, .awaitingApproval, .rejected])
    #expect(await events.capabilities().map(\.decision) == [.asked, .allowed, .used, .asked, .denied])
    #expect(await events.items().contains { $0.text == "refused" && $0.failed == true })
    // A read-only role refuses the write without asking, and its turn never starts without the external boundary.
    var readOnly = AgentPermissionProfile.workspace(); readOnly.filesystem = .readOnly
    let write = ACPTurn.ACPToolState(title: "Write", kind: "edit", locations: [.init(path: fixture.project.path + "/notes.md")], started: Date())
    let turn = ACPTurn(id: "t", cwd: fixture.project.path, prompt: ACPTurn.userItem(turn: "t", text: "write"), attended: true)
    #expect(ACPIntegration.refusal(write, turn: turn, profile: readOnly) == "outsideRoots")
    guard case .failed(let failure) = await adapter.submit(fixture.request(descriptor, prompt: "permission", session: session,
                                                                           permissions: .profile(readOnly, root: fixture.project.path))) else {
        Issue.record("read-only role ran without the boundary"); return
    }
    #expect(failure.delivery == .notSent && fixture.methods().filter { $0 == "session/prompt" }.count == 2)
    #expect(await events.interactions().count == 2)
    // A restricted role that never prompts would need silent approval, which this adapter does not do.
    var never = AgentPermissionProfile.workspace(); never.approvals = .never
    guard case .rejected(.unsupportedPermissions) = await adapter.submit(fixture.request(descriptor, session: session,
                                                                                         permissions: .profile(never, root: fixture.project.path))) else {
        Issue.record("approvals never accepted"); return
    }
    // Operator has nothing outside the role: the profile answers the prompt, once, and the user is not asked.
    _ = try await adapter.submit(fixture.request(descriptor, prompt: "permission", session: session,
                                                 permissions: .profile(.unrestricted, root: fixture.project.path))).value()
    try await waitFor { await events.completions().count == 3 }
    #expect(await events.interactions().count == 2)
    #expect(fixture.received().filter { $0["id"].string == "p1" && $0["method"] == .null }.last?["result"]["outcome"]["optionId"].string == "yes")
    let operatorRecords = await events.capabilities().suffix(2)
    #expect(operatorRecords.map(\.decision) == [.allowed, .used] && operatorRecords.first?.reason == "unrestrictedRole")
    await adapter.disconnect()
}

@Test func acpCancelAnswersPendingPromptsCancelledAndEndsTheTurn() async throws {
    let fixture = try ACPFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    try fixture.write(["writePath": fixture.project.appendingPathComponent("notes.md").path])
    let (adapter, events, reader, descriptor) = try await fixture.start()
    defer { reader.cancel() }
    let session = try await adapter.prepare(fixture.request(descriptor)).value()
    let handle = try await adapter.submit(fixture.request(descriptor, prompt: "permission-hang", session: session)).value()
    try await waitFor { await events.interactions().count == 1 }
    let interaction = try #require(await events.interactions().first)
    #expect(try await adapter.cancel(handle).value() == .requested)
    try await waitFor { await events.completions().count == 1 }
    #expect(await events.completions().first?.status == .cancelled)
    #expect(await events.resolved().contains(interaction.id))
    let answer = try #require(fixture.received().first { $0["id"].string == "p1" && $0["method"] == .null })
    #expect(answer["result"]["outcome"]["outcome"].string == "cancelled")
    #expect(fixture.methods().contains("session/cancel"))
    #expect(try await adapter.cancel(handle).value() == .alreadyFinished)
    await adapter.disconnect()
}

@Test func acpCancelWithoutAnAnswerStopsTheProcessAsUncertain() async throws {
    let fixture = try ACPFixture(["ignoreCancel": true], cancelGrace: .milliseconds(200))
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let (adapter, events, reader, descriptor) = try await fixture.start()
    defer { reader.cancel() }
    let session = try await adapter.prepare(fixture.request(descriptor)).value()
    let handle = try await adapter.submit(fixture.request(descriptor, prompt: "hang", session: session)).value()
    #expect(try await adapter.cancel(handle).value() == .requested)
    #expect(try await adapter.cancel(handle).value() == .requested)
    try await waitFor { await events.completions().count == 1 }
    #expect(await events.completions().first?.status == .uncertain)
    #expect(await events.disconnected())
    #expect(fixture.methods().filter { $0 == "session/cancel" }.count == 1)
    await adapter.disconnect()
}

@Test func acpProcessExitMidTurnIsUncertainAndNeverRetried() async throws {
    let fixture = try ACPFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let (adapter, events, reader, descriptor) = try await fixture.start()
    defer { reader.cancel() }
    let session = try await adapter.prepare(fixture.request(descriptor)).value()
    let handle = try await adapter.submit(fixture.request(descriptor, prompt: "exit", session: session)).value()
    try await waitFor { await events.completions().count == 1 }
    #expect(await events.completions().first?.status == .uncertain)
    #expect(await events.disconnected())
    #expect(fixture.methods().filter { $0 == "session/prompt" }.count == 1)
    #expect(try await adapter.cancel(handle).value() == .alreadyFinished)
    if case .success = await adapter.submit(fixture.request(descriptor, session: session)) { Issue.record("submitted without a process") }
    #expect(fixture.methods().filter { $0 == "session/prompt" }.count == 1)
    await adapter.disconnect()
}

@Test func acpStoredSessionsContinueOnlyThroughAdvertisedMethods() async throws {
    let fixture = try ACPFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    var (adapter, events, reader, descriptor) = try await fixture.start()
    let session = try await adapter.prepare(fixture.request(descriptor)).value()
    _ = try await adapter.submit(fixture.request(descriptor, session: session)).value()
    try await waitFor { await events.completions().count == 1 }
    await adapter.disconnect(); reader.cancel()

    // A new process loads the session; its history replay is not surfaced and the app's history stays the source.
    (adapter, events, reader, descriptor) = try await fixture.start()
    #expect(try await adapter.history(session, context: descriptor.context).value().count == 1)
    // A history read alone (chat open, connect-time backfill) does not keep the record; the send loads it again.
    #expect(await adapter.residentRecordCount == 0)
    _ = try await adapter.summarySource(session, context: descriptor.context).value()
    #expect(await adapter.residentRecordCount == 0)
    _ = try await adapter.submit(fixture.request(descriptor, prompt: "again", session: session)).value()
    try await waitFor { await events.completions().count == 1 }
    #expect(fixture.methods().contains("session/load") && !fixture.methods().contains("session/resume"))
    #expect(await !events.items().contains { $0.text.contains("replayed") })
    #expect(try await adapter.history(session, context: descriptor.context).value().map { $0.items.first?.text } == ["hello", "again"])
    #expect(await adapter.residentRecordCount == 1)
    await adapter.disconnect(); reader.cancel()

    // resume is preferred when advertised.
    try fixture.write(["capabilities": ["loadSession": true, "sessionCapabilities": ["resume": [:]]]])
    (adapter, events, reader, descriptor) = try await fixture.start()
    _ = try await adapter.submit(fixture.request(descriptor, prompt: "third", session: session)).value()
    try await waitFor { await events.completions().count == 1 }
    #expect(fixture.methods().contains("session/resume"))
    await adapter.disconnect(); reader.cancel()

    // Neither advertised: the stored chat cannot continue and nothing is sent.
    try fixture.write(["capabilities": [:]])
    (adapter, events, reader, descriptor) = try await fixture.start()
    let before = fixture.methods().filter { $0 == "session/prompt" }.count
    guard case .failed(let failure) = await adapter.submit(fixture.request(descriptor, prompt: "fourth", session: session)) else {
        Issue.record("continued without load or resume"); return
    }
    #expect(failure.delivery == .notSent)
    #expect(fixture.methods().filter { $0 == "session/prompt" }.count == before)
    await adapter.disconnect(); reader.cancel()
}

@Test func acpAuthRequiredMarksTheAccountSignedOut() async throws {
    let fixture = try ACPFixture(["authRequired": true])
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let (adapter, events, reader, descriptor) = try await fixture.start()
    defer { reader.cancel() }
    guard case .failed(let failure) = await adapter.prepare(fixture.request(descriptor)) else { Issue.record("session created"); return }
    #expect(failure.delivery == .confirmed)
    #expect(try await adapter.account().value().authenticated == false)
    #expect(await events.completions().isEmpty)
    await adapter.disconnect()
}

@Test func acpExpiredLoginOnStoredSessionExposesSignInBeforeSending() async throws {
    let fixture = try ACPFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let (first, _, reader, descriptor) = try await fixture.start()
    let session = try await first.prepare(fixture.request(descriptor)).value()
    await first.disconnect()
    reader.cancel()
    try fixture.write(["authRequired": true])
    let (adapter, _, nextReader, nextDescriptor) = try await fixture.start()
    defer { nextReader.cancel() }
    #expect(try await adapter.account().value().authenticated)
    guard case .failed(let failure) = await adapter.submit(fixture.request(nextDescriptor, session: session)) else {
        Issue.record("submitted with expired credentials"); return
    }
    #expect(failure.diagnostic?.contains("→") == true)
    #expect(try await adapter.account().value().authenticated == false)
    #expect(!fixture.methods().contains("session/prompt"))
    await adapter.disconnect()
}

@Test func acpProfileRefusesARoleItCannotKeepOnEveryTurn() async throws {
    let fixture = try ACPFixture(roleRequirements: [.network])
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let (adapter, _, reader, descriptor) = try await fixture.start()
    defer { reader.cancel() }
    let offline = fixture.request(descriptor)
    guard case .rejected(.unsupportedPermissions) = await adapter.prepare(offline) else { Issue.record("offline role prepared"); return }
    guard case .rejected(.unsupportedPermissions) = await adapter.submit(offline) else { Issue.record("offline role submitted"); return }
    #expect(!fixture.methods().contains("session/new"))
    let online = AgentPermissionIntent.workspaceWrite(root: fixture.project.path, network: true, approval: .ask)
    let session = try await adapter.prepare(fixture.request(descriptor, permissions: online)).value()
    // The same chat after its role changed: checked again, nothing is sent.
    guard case .rejected(.unsupportedPermissions) = await adapter.submit(fixture.request(descriptor, session: session)) else {
        Issue.record("role change accepted"); return
    }
    #expect(!fixture.methods().contains("session/prompt"))
    await adapter.disconnect()
}

@Test func acpSignInAndSignOutDropTheCachedModelOptions() async throws {
    let fixture = try ACPFixture(["capabilities": ["loadSession": true, "auth": ["logout": [:]]]])
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let (adapter, _, reader, _) = try await fixture.start()
    defer { reader.cancel() }
    let cache = ACPOptionCache.file(home: fixture.home)
    for action in [AgentAuthenticationAction.beginSignIn, .signOut] {
        let context = try await adapter.descriptor().value().context
        _ = try await adapter.prepare(.init(conversation: ConversationID(), session: nil, kind: .interactive, prompt: "hello",
                                            projectPath: fixture.project.path,
                                            permissions: .workspaceWrite(root: fixture.project.path, network: false, approval: .ask),
                                            model: .init(context: context, model: ""), route: .direct)).value()
        #expect(try await adapter.models().value().map(\.id) == ["fast", "deep"] && FileManager.default.fileExists(atPath: cache.path))
        guard case .success(.complete) = await adapter.authenticate(action) else { Issue.record("\(action) failed"); return }
        // Another account may offer other models: none is listed until a session of the new account reports them.
        guard case .rejected(.unsupported(.modelDiscovery)) = await adapter.models() else { Issue.record("stale models after \(action)"); return }
        #expect(!FileManager.default.fileExists(atPath: cache.path))
    }
    await adapter.disconnect()
}

@Test func acpLimitsComeFromTheProfilesOwnCommandOrAreUnsupported() async throws {
    let plain = try ACPFixture()
    defer { try? FileManager.default.removeItem(at: plain.root) }
    let (first, _, firstReader, firstDescriptor) = try await plain.start()
    defer { firstReader.cancel() }
    guard case .rejected(.unsupported(.accountLimits)) = await first.limits() else { Issue.record("limits without a reader"); return }
    #expect(!firstDescriptor.capabilities.contains(.accountLimits))
    await first.disconnect()

    // The reader gets the running executable, the agent's own environment and its home.
    let fixture = try ACPFixture(limits: { executable, environment, home in
        guard environment["ACP_FIXTURE_HOME"] == home.path, executable.lastPathComponent == "fake-acp" else { throw ClientFailure("wrong launch") }
        return AccountLimits(buckets: [.init(id: "group", name: "Group", windows: [.init(id: "5h", remainingPercent: 40, durationMinutes: 300, resetsAt: nil)])],
                             ordinaryUsageAllowed: nil, fetchedAt: Date())
    })
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let (adapter, _, reader, descriptor) = try await fixture.start()
    defer { reader.cancel() }
    #expect(descriptor.capabilities.contains(.accountLimits))
    #expect(try await adapter.limits().value().buckets.first?.windows.first?.remainingPercent == 40)
    await adapter.disconnect()
    guard case .unavailable = await adapter.limits() else { Issue.record("limits after disconnect"); return }
}

@Test func antigravityLimitsAreReadFromTheUsageCommandOutput() throws {
    // `antigravity usage --json` of a signed-in 1.5.26 (2026-12-08), descriptions shortened; a warning line may precede it.
    let output = #"""
    warning: something on standard error
    {"conversation_id":"","status":"SUCCESS","response":"Gemini Models\tWeekly Limit Remaining\t100%","command":{"name":"usage","data":{"description":"Within each group, models share a weekly limit and a 5-hour limit.","groups":[{"name":"Gemini Models","description":"Models within this group: Gemini 4 Neon","buckets":[{"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.9990991950035095,"reset_time":"2026-12-15T08:19:31Z"},{"id":"gemini-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":0.4263967204093933,"reset_time":"2026-12-08T13:19:31Z"}]},{"name":"Claude and GPT models","buckets":[{"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"},{"id":"3p-5h","name":"Five Hour Limit Remaining","window":"later","remaining_fraction":0,"reset_time":"1970-01-01T00:00:00Z"}]}]}}}
    """#
    let now = try #require(ISO8601DateFormatter().date(from: "2026-12-08T08:25:00Z"))
    let limits = try AntigravityProfile.limits(from: output, now: now)
    #expect(limits.buckets.map(\.name) == ["Gemini Models", "Claude and GPT models"] && limits.fetchedAt == now)
    let gemini = limits.buckets[0].windows, other = limits.buckets[1].windows
    #expect(gemini.map(\.id) == ["gemini-weekly", "gemini-5h"] && gemini.map(\.remainingPercent) == [100, 43])
    #expect(gemini.map(\.durationMinutes) == [10080, 300])
    #expect(gemini[1].resetsAt == ISO8601DateFormatter().date(from: "2026-12-08T13:19:31Z"))
    // A group never used reports the epoch as its reset time: no reset is shown. An unknown window keeps no duration.
    #expect(other.map(\.resetsAt) == [nil, nil] && other.map(\.remainingPercent) == [100, 0] && other.map(\.durationMinutes) == [10080, nil])
    // Signed out, an error or anything that is not the expected line: no limits, never an empty success.
    for bad in ["", "Authentication required", #"{"status":"ERROR","response":"sign in"}"#, #"{"status":"SUCCESS","command":{"name":"usage"}}"#] {
        #expect(throws: ClientFailure.self) { try AntigravityProfile.limits(from: bad, now: now) }
    }
}

@Test func acpLineBufferCapsOneMessage() throws {
    var buffer = JSONLineBuffer(maximumLineBytes: 8)
    #expect(try buffer.appendStrict(Data("{}\n{\"a\"".utf8)) == [Data("{}".utf8)])
    #expect(try buffer.appendStrict(Data(":1}\n".utf8)) == [Data("{\"a\":1}".utf8)])
    #expect(throws: JSONLineBuffer.Failure.self) { try buffer.appendStrict(Data("123456789".utf8)) }
}

@Test func antigravityProfileUsesDedicatedHomeFileTokensExternalBoundaryAndDeveloperOrOperatorRoles() throws {
    let executable = URL(fileURLWithPath: "/nonexistent/agents/antigravity-cli/1.5.26/antigravity")
    let environment = AntigravityProfile.environment(executable: executable, inherited: [
        "AGY_ADC_AUTH": "true", "AGY_CLI_DISABLE_AUTO_UPDATE": "false", "GEMINI_API_KEY": "k", "GOOGLE_GEMINI_BASE_URL": "https://example.test",
        "GOOGLE_CLOUD_PROJECT": "p", "CI": "1", "HOME": "/Users/me", "PATH": "/usr/bin:relative", "LANG": "en_US.UTF-8"])
    #expect(environment["AGY_CLI_DISABLE_AUTO_UPDATE"] == "true")
    #expect(environment["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] == "true" && environment[ProcessLabels.agentKindKey] == "antigravity")
    #expect(environment.keys.filter {
        ($0.hasPrefix("AGY_") && $0 != "AGY_CLI_DISABLE_AUTO_UPDATE" && $0 != "AGY_CLI_FORCE_FILE_TOKEN_STORAGE")
            || $0.hasPrefix("GEMINI_") || $0.hasPrefix("GOOGLE_") || $0 == "CI"
    }.isEmpty)
    // ACP keeps the real HOME for toolchains while `--gemini-dir` redirects all Antigravity state into the app's home.
    #expect(environment["HOME"] == "/Users/me" && environment["LANG"] == "en_US.UTF-8")
    #expect(environment["PATH"]?.split(separator: ":").first == "/nonexistent/agents/antigravity-cli/1.5.26")
    // No install, no executable: another `agy` on PATH or in Homebrew is never a candidate.
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("antigravity-" + UUID().uuidString + "/antigravity")
    defer { try? FileManager.default.removeItem(at: home.deletingLastPathComponent()) }
    #expect(AntigravityProfile.profile.candidates(home, ["PATH": "/opt/homebrew/bin:/usr/local/bin"]).isEmpty)
    #expect(throws: ClientFailure.self) { try AntigravityProfile.profile.executable(home: home, environment: ["PATH": "/opt/homebrew/bin"]) }
    let launchArgs = AntigravityProfile.profile.launchArguments(home)
    #expect(launchArgs == ["acp", "--disable-telemetry", "--gemini-dir", home.appendingPathComponent(".gemini").path])
    #expect(AntigravityProfile.profile.signInMethod == "oauth-personal")
    #expect(AntigravityProfile.profile.supportsExternalBoundary)
    #expect(AntigravityProfile.profile.enforcedRules == [.commandInspection])
    try AntigravityProfile.prepare(home: home)
    #expect(FileManager.default.fileExists(atPath: AntigravityProfile.geminiDirectory(home: home).path))

    try ACPAccountState(authenticated: true).save(home: home)
    try AntigravityProfile.prepare(home: home)
    #expect(ACPAccountState.load(home: home)?.authenticated == false)

    let support = AgentPermissionSupport.acpPromptPolicy(AntigravityProfile.profile.roleRequirements, enforced: AntigravityProfile.profile.enforcedRules)
    let supports = { (role: AgentPermissionProfile) in support.accepts(.profile(role, root: "/p")) }
    #expect(supports(AgentRoleCatalog.preset(AgentRoleID.developer).profile))
    #expect(supports(AgentRoleCatalog.preset(AgentRoleID.fullOperator).profile))
    #expect(support.unmet(AgentRoleCatalog.preset(AgentRoleID.routineOperator).profile) == [.prompts])
    #expect(support.unmet(AgentRoleCatalog.preset(AgentRoleID.editor).profile) == [.shell, .network])
    #expect(support.unmet(AgentRoleCatalog.preset(AgentRoleID.reader).profile) == [.prompts, .fileWrites, .shell])
    // With the external boundary (user decision 2026-12-09) Routine operator runs as written, never unrestricted.
    let boundary = AgentPermissionSupport.acpPromptPolicy(AntigravityProfile.profile.roleRequirements, enforced: AntigravityProfile.profile.enforcedRules,
                                                          enforcesAuditRoles: true)
    let routine = AgentRoleCatalog.preset(AgentRoleID.routineOperator).profile
    #expect(boundary.unmet(routine).isEmpty && boundary.accepts(.profile(routine, root: "/p")))
    #expect(!boundary.running(routine).audit && !boundary.running(routine).effective.isUnrestricted && support.running(routine) == routine)
    // The boundary holds file writes and the shell, so Reader runs there; Editor still lacks the network.
    let reader = AgentRoleCatalog.preset(AgentRoleID.reader).profile
    #expect(boundary.unmet(reader).isEmpty && boundary.accepts(.profile(reader, root: "/p")) && !supports(reader))
    #expect(boundary.approximations(reader) == [.connectors])
    #expect(boundary.approximations(AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: Project(path: "/p"), addOns: [], coordinator: true)).isEmpty)
    #expect(boundary.unmet(AgentRoleCatalog.preset(AgentRoleID.editor).profile) == [.network])
    #if arch(arm64)
    let archive = try #require(AntigravityProfile.pinnedArchive)
    #expect(archive.archive.scheme == "https" && archive.archive.path.contains("/" + AntigravityProfile.verifiedVersions[0] + "-"))
    #expect(archive.sha256?.count == 64 && archive.cmd == "./antigravity")
    #endif
}

@Test func acpUnattendedTurnsGetTheBoundaryDecisionAndNeverAsk() throws {
    let project = Project(path: "/tmp/acp-unattended-project")
    let developer = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project)
    let operatorProfile = AgentRoleCatalog.preset(AgentRoleID.fullOperator).profile
    let support = AgentPermissionSupport.acpPromptPolicy(AntigravityProfile.roleRequirements, enforced: [.commandInspection], enforcesAuditRoles: true)
    let routine = support.running(AgentRoleCatalog.preset(AgentRoleID.routineOperator).profile(for: project))
    #expect(ExternalSandboxPlanner.eligibility(routine) == nil)
    func turn(attended: Bool) -> ACPTurn { ACPTurn(id: "t", cwd: project.path, prompt: ACPTurn.userItem(turn: "t", text: "run"), attended: attended) }
    func command(_ text: String) -> ACPTurn.ACPToolState {
        ACPTurn.ACPToolState(title: "Run command", kind: "execute", rawInput: .object(["CommandLine": .string(text)]), started: Date())
    }
    let outside = ACPTurn.ACPToolState(title: "Write hosts", kind: "edit", locations: [.init(path: "/etc/hosts")], started: Date())
    func decide(_ state: ACPTurn.ACPToolState, _ profile: AgentPermissionProfile, boundary: Bool, attended: Bool = false) -> ACPIntegration.PermissionDecision {
        ACPIntegration.decide(state, turn: turn(attended: attended), profile: profile, underBoundary: boundary)
    }
    // Under the boundary an unattended turn gets the Developer chat's decision, but nothing that would ask.
    for profile in [developer, routine] {
        #expect(decide(command("git status"), profile, boundary: true) == .allow(reason: "boundary"))
        #expect(decide(command("sudo ls"), profile, boundary: true) == .deny(reason: "denyList"))
        #expect(decide(outside, profile, boundary: true) == .deny(reason: "outsideBoundary"))
        // Outside the boundary an unattended restricted turn is refused everything (invariant 9).
        #expect(decide(command("git status"), profile, boundary: false) == .deny(reason: "unattended"))
    }
    #expect(decide(command("git reset --hard"), developer, boundary: true) == .deny(reason: "unattended"))
    #expect(decide(command("git reset --hard"), developer, boundary: true, attended: true) == .ask(reason: "askList"))
    // Operator needs no boundary: every request is allowed once, attended or not.
    #expect(decide(command("sudo ls"), operatorProfile, boundary: false) == .allow(reason: "unrestrictedRole"))
}

@Test func acpBoundaryPathNormalizationHandlesPercentEncodedSpacesAndRejectsTraversal() {
    let projectRoot = "/Users/example/My Project"
    let inboxRoot = "/Users/example/Library/Application Support/Switchboard/settings-proposals/chat-1"
    var project = Project(path: projectRoot)
    project.extraRoots = [.init(path: "/Users/example/Shared Folder", writable: true)]
    let developer = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project)
    let turn = ACPTurn(id: "t-pct", cwd: projectRoot, prompt: ACPTurn.userItem(turn: "t-pct", text: "edit"), attended: true)
    let inboxURL = URL(fileURLWithPath: inboxRoot, isDirectory: true)

    // Percent-encoded spaces and file:// URLs inside granted roots are accepted.
    #expect(ACPTurn.isInside("/Users/example/My%20Project/src/main.swift", projectRoot))
    #expect(ACPTurn.isInside("file:///Users/example/My%20Project/src/main.swift", projectRoot))
    #expect(ACPTurn.isInside("/Users/example/Library/Application%20Support/Switchboard/settings-proposals/chat-1/req.json", inboxRoot))

    // Percent-encoded traversal, NUL bytes, and outside paths remain rejected.
    #expect(!ACPTurn.isInside("/Users/example/My%20Project/%2e%2e/secret.txt", projectRoot))
    #expect(!ACPTurn.isInside("file:///Users/example/My%20Project/../secret.txt", projectRoot))
    #expect(!ACPTurn.isInside("/Users/example/My%20Project/bad%00.txt", projectRoot))
    #expect(!ACPTurn.isInside("/Users/example/Library/Application%20Support/Switchboard/antigravity/brain/plan.md", projectRoot))

    func edit(_ path: String) -> ACPTurn.ACPToolState {
        ACPTurn.ACPToolState(title: "Edit", kind: "edit", locations: [.init(path: path)], started: Date())
    }
    #expect(ACPIntegration.decide(edit("/Users/example/My%20Project/file.swift"), turn: turn, profile: developer, underBoundary: true, settingsInbox: inboxURL) == .allow(reason: "boundary"))
    #expect(ACPIntegration.decide(edit("/Users/example/Shared%20Folder/notes.md"), turn: turn, profile: developer, underBoundary: true, settingsInbox: inboxURL) == .allow(reason: "boundary"))
    #expect(ACPIntegration.decide(edit("/Users/example/Library/Application%20Support/Switchboard/settings-proposals/chat-1/req.json"), turn: turn, profile: developer, underBoundary: true, settingsInbox: inboxURL) == .allow(reason: "boundary"))
    #expect(ACPIntegration.decide(edit("/Users/example/My%20Project/%2e%2e/outside.txt"), turn: turn, profile: developer, underBoundary: true, settingsInbox: inboxURL) == .deny(reason: "outsideBoundary"))
    #expect(ACPIntegration.decide(edit("/Users/example/Library/Application%20Support/Switchboard/antigravity/brain/plan.md"), turn: turn, profile: developer, underBoundary: true, settingsInbox: inboxURL) == .deny(reason: "outsideBoundary"))
}

@Test func acpExternalBoundaryAutoAllowsInsideEnforcesCommandInspectionReplacesOnScopeChangeAndFallsBack() async throws {
    let fixture = try ACPFixture(["capabilities": ["loadSession": true, "sessionCapabilities": ["resume": [:]]],
                                  "uniqueSessions": true],
                                 roleRequirements: AntigravityProfile.roleRequirements,
                                 enforcedRules: [.commandInspection],
                                 supportsExternalBoundary: true)
    defer { try? FileManager.default.removeItem(at: fixture.root) }

    // Fake nono helper: logs every launch and execs the wrapped command after `--`.
    let launchesFile = fixture.root.appendingPathComponent("nono-launches.jsonl")
    let fakeNono = fixture.root.appendingPathComponent("fake-nono")
    let fakeNonoScript = """
    #!\(fixturePython)
    import json, os, sys
    args = sys.argv[1:]
    with open(\(launchesFile.path.debugDescription), 'a') as f:
        f.write(json.dumps({'args': args, 'sandbox': os.environ.get('SWITCHBOARD_EXTERNAL_SANDBOX'), 'inbox': os.environ.get('SWITCHBOARD_SETTINGS_PROPOSALS')}) + '\\n')
    idx = args.index('--')
    cmd = args[idx + 1:]
    os.execv(cmd[0], cmd)
    """
    try fakeNonoScript.write(to: fakeNono, atomically: true, encoding: .utf8)
    try installFixtureExecutable(at: fakeNono)

    let resources = fixture.root.appendingPathComponent("Resources", isDirectory: true)
    let relayDir = resources.appendingPathComponent("SandboxRuntime", isDirectory: true)
    try FileManager.default.createDirectory(at: relayDir, withIntermediateDirectories: true)
    try Data("# relay\n".utf8).write(to: relayDir.appendingPathComponent("mcp_relay.py"))
    try Data("import signal, sys, time\nsignal.signal(signal.SIGTERM, lambda *_: sys.exit(0))\nprint('ready', flush=True)\ntime.sleep(300)\n".utf8)
        .write(to: relayDir.appendingPathComponent("mcp_host.py"))

    let helper = ExternalSandboxHelper(executable: fakeNono, version: "0.81.0-test")
    let (adapter, events, reader, descriptor) = try await fixture.start(resources: resources, boundaryHelper: { .success(helper) })
    defer { reader.cancel() }

    let project = Project(path: fixture.project.path)
    var developer = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project)
    developer.commandSandbox?.keychainItems = [.init(service: "my-api", account: "key")]

    // 1. New Developer chat starts a boundary worker: marker=1, inbox set, ordinary command runs with zero prompts.
    let session = try await adapter.prepare(fixture.request(descriptor, permissions: .profile(developer, root: fixture.project.path))).value()
    _ = try await adapter.submit(fixture.request(descriptor, prompt: "boundary-env", session: session, permissions: .profile(developer, root: fixture.project.path))).value()
    try await waitFor { await events.completions().count == 1 }
    #expect(await events.deltas().joined().contains("boundary=1 inbox=yes"))

    _ = try await adapter.submit(fixture.request(descriptor, prompt: "exec:git status", session: session, permissions: .profile(developer, root: fixture.project.path))).value()
    try await waitFor { await events.completions().count == 2 }
    #expect(await events.interactions().isEmpty)
    #expect(await events.capabilities().contains { $0.decision == .allowed && $0.reason == "boundary" })

    // 2. Deny list refuses `sudo` and unlisted `security` without prompting; listed Keychain item passes.
    _ = try await adapter.submit(fixture.request(descriptor, prompt: "exec:sudo ls", session: session, permissions: .profile(developer, root: fixture.project.path))).value()
    try await waitFor { await events.completions().count == 3 }
    #expect(await events.interactions().isEmpty)
    #expect(await events.capabilities().contains { $0.decision == .denied && $0.reason == "denyList" })

    _ = try await adapter.submit(fixture.request(descriptor, prompt: "exec:security find-generic-password -s my-api -a key -w", session: session, permissions: .profile(developer, root: fixture.project.path))).value()
    try await waitFor { await events.completions().count == 4 }
    #expect(await events.interactions().isEmpty)
    #expect(await events.capabilities().filter { $0.decision == .allowed && $0.reason == "boundary" }.count == 2)

    _ = try await adapter.submit(fixture.request(descriptor, prompt: "exec:/usr/bin/security dump-keychain", session: session, permissions: .profile(developer, root: fixture.project.path))).value()
    try await waitFor { await events.completions().count == 5 }
    #expect(await events.interactions().isEmpty)
    #expect(await events.capabilities().filter { $0.decision == .denied && $0.reason == "denyList" }.count == 2)

    // 3. Settings proposal write into `$SWITCHBOARD_SETTINGS_PROPOSALS` is allowed inside the boundary.
    _ = try await adapter.submit(fixture.request(descriptor, prompt: "edit-inbox", session: session, permissions: .profile(developer, root: fixture.project.path))).value()
    try await waitFor { await events.completions().count == 6 }
    #expect(await events.interactions().isEmpty)

    // 4. Ask list (`git reset --hard`) STILL prompts the user even under nono.
    _ = try await adapter.submit(fixture.request(descriptor, prompt: "exec:git reset --hard", session: session, permissions: .profile(developer, root: fixture.project.path))).value()
    try await waitFor { await events.interactions().count == 1 }
    let askInteraction = try #require(await events.interactions().first)
    #expect(askInteraction.command == "git reset --hard")
    #expect(askInteraction.workingDirectory == fixture.project.path)
    #expect(askInteraction.auditSource == "session/request_permission")
    let metadata = try #require(askInteraction.approvalMetadata)
    let temporaryRoot = try #require(metadata.sessionTemporaryRoot)
    #expect(temporaryRoot.hasPrefix(ExternalSandboxLocations.workers.path + "/") && temporaryRoot.hasSuffix("/tmp"))
    #expect(metadata == AgentApprovalMetadata(toolName: "execute", capability: .shell, askReason: "askList", executionMode: .externalBoundary,
                                              sandboxBypassRequested: false, rawCommand: "git reset --hard",
                                              authoritativeWorkingDirectory: fixture.project.path, sessionTemporaryRoot: temporaryRoot, mcpServer: nil))
    #expect(await events.capabilities().contains { $0.decision == .asked && $0.reason == "askList" })
    _ = try await adapter.answer(askInteraction.id, session: session, context: descriptor.context, response: .deny).value()
    try await waitFor { await events.completions().count == 7 }

    // Same scope reused the single boundary worker across all 7 turns.
    func launchCount() -> Int {
        guard let text = try? String(contentsOf: launchesFile, encoding: .utf8) else { return 0 }
        return text.split(separator: "\n").count
    }
    #expect(launchCount() == 1)

    // 5. Adding an extra folder changes plan.authority -> replaces the boundary worker (invariant 10).
    let extra = fixture.root.appendingPathComponent("extra", isDirectory: true)
    try FileManager.default.createDirectory(at: extra, withIntermediateDirectories: true)
    var widened = developer
    widened.filesystem = .project(extraRoots: [.init(path: extra.path, writable: true)])
    _ = try await adapter.submit(fixture.request(descriptor, prompt: "boundary-env", session: session, permissions: .profile(widened, root: fixture.project.path))).value()
    try await waitFor { await events.completions().count == 8 }
    #expect(launchCount() == 2)

    // 6. Ineligible (command sandbox off) falls back to primary process, emits visible notice once, and prompts the user.
    var noSandbox = developer
    noSandbox.commandSandbox = nil
    _ = try await adapter.submit(fixture.request(descriptor, prompt: "exec:git status", session: session, permissions: .profile(noSandbox, root: fixture.project.path))).value()
    try await waitFor { await events.interactions().count == 2 }
    #expect(await events.diagnostics().contains { $0.contains("External boundary unavailable") || $0.contains("Внешняя граница недоступна") })
    let fallbackAsk = try #require(await events.interactions().last)
    _ = try await adapter.answer(fallbackAsk.id, session: session, context: descriptor.context, response: .allowOnce).value()
    try await waitFor { await events.completions().count == 9 }
    #expect(launchCount() == 2)

    // 7. Operator runs on primary process without boundary and auto-allows with `unrestrictedRole`.
    let operatorProfile = AgentRoleCatalog.preset(AgentRoleID.fullOperator).profile
    _ = try await adapter.submit(fixture.request(descriptor, prompt: "exec:git status", session: session, permissions: .profile(operatorProfile, root: fixture.project.path))).value()
    try await waitFor { await events.completions().count == 10 }
    #expect(await events.interactions().count == 2)
    #expect(await events.capabilities().contains { $0.decision == .allowed && $0.reason == "unrestrictedRole" })
    #expect(launchCount() == 2)

    // 8. Scheduled turns (user decision 2026-12-09) get the boundary decision without prompts: the ask list is refused
    // `unattended`, and Routine operator runs as written under the boundary instead of unrestricted.
    func scheduled(_ prompt: String, _ profile: AgentPermissionProfile) -> AgentExecutionRequest {
        .init(conversation: ConversationID(), session: session, kind: .scheduled, prompt: prompt, projectPath: fixture.project.path,
              permissions: .profile(profile, root: fixture.project.path), model: .init(context: descriptor.context, model: ""), route: .direct)
    }
    _ = try await adapter.submit(scheduled("exec:git reset --hard", developer)).value()
    try await waitFor { await events.completions().count == 11 }
    #expect(await events.interactions().count == 2)
    #expect(await events.capabilities().contains { $0.decision == .denied && $0.reason == "unattended" })
    let routine = AgentRoleCatalog.preset(AgentRoleID.routineOperator).profile(for: project)
    #expect(descriptor.validate(scheduled("exec:git status", routine)) == nil)
    let allowedBefore = await events.capabilities().filter { $0.decision == .allowed && $0.reason == "boundary" }.count
    _ = try await adapter.submit(scheduled("exec:git status", routine)).value()
    try await waitFor { await events.completions().count == 12 }
    #expect(await events.interactions().count == 2)
    #expect(await events.capabilities().filter { $0.decision == .allowed && $0.reason == "boundary" }.count == allowedBefore + 1)

    // 9. Negative test (1D-1): revoking a folder grant between prepare() and submit()
    // must discard the prepared boundary handoff and replace the worker (invariant 10).
    _ = try await adapter.prepare(fixture.request(descriptor, session: session, permissions: .profile(widened, root: fixture.project.path))).value()
    let launchesAfterPrepare = launchCount()
    _ = try await adapter.submit(fixture.request(descriptor, prompt: "boundary-env", session: session, permissions: .profile(developer, root: fixture.project.path))).value()
    try await waitFor { await events.completions().count == 13 }
    #expect(launchCount() == launchesAfterPrepare + 1)

    await adapter.disconnect()
}

@Test func acpBrowserAndUserChromeMCPServersAttachDirectlyAndThroughRelay() async throws {
    let fixture = try ACPFixture(["capabilities": ["loadSession": true, "sessionCapabilities": ["resume": [:]]],
                                  "uniqueSessions": true],
                                 roleRequirements: AntigravityProfile.roleRequirements,
                                 enforcedRules: [.commandInspection],
                                 supportsExternalBoundary: true)
    defer { try? FileManager.default.removeItem(at: fixture.root) }

    // Resources with BrowserRuntime, UserChromeRuntime, and SandboxRuntime stubs.
    let resources = fixture.root.appendingPathComponent("Resources", isDirectory: true)
    let browserRuntime = resources.appendingPathComponent("BrowserRuntime", isDirectory: true)
    let chromeRuntime = resources.appendingPathComponent("UserChromeRuntime", isDirectory: true)
    let relayRuntime = resources.appendingPathComponent("SandboxRuntime", isDirectory: true)
    for dir in [browserRuntime, chromeRuntime, relayRuntime] {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    try Data("# browser\n".utf8).write(to: browserRuntime.appendingPathComponent("server.py"))
    try Data("# chrome\n".utf8).write(to: chromeRuntime.appendingPathComponent("server.py"))
    try Data("# relay\n".utf8).write(to: relayRuntime.appendingPathComponent("mcp_relay.py"))
    let specsLog = fixture.root.appendingPathComponent("host-specs.jsonl")
    let fakeHost = """
    import argparse, signal, sys, time
    p = argparse.ArgumentParser()
    p.add_argument('--socket'); p.add_argument('--spec'); p.add_argument('--owner-pid'); p.add_argument('--log')
    args, _ = p.parse_known_args()
    with open(\(specsLog.path.debugDescription), 'a') as f:
        f.write(args.spec + '\\n')
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    print('ready', flush=True)
    time.sleep(300)
    """
    try Data(fakeHost.utf8).write(to: relayRuntime.appendingPathComponent("mcp_host.py"))

    let browserRoot = fixture.root.appendingPathComponent("browser", isDirectory: true)
    try FileManager.default.createDirectory(at: browserRoot, withIntermediateDirectories: true)
    try Data("{}".utf8).write(to: browserRoot.appendingPathComponent("runtime.json"))

    let chromeState = fixture.root.appendingPathComponent("user-chrome", isDirectory: true)
    try FileManager.default.createDirectory(at: chromeState, withIntermediateDirectories: true)
    let capFile = chromeState.appendingPathComponent("cap.json")
    try Data("{}".utf8).write(to: capFile)
    let validGrant = AgentUserChromeGrant(chatID: "chat-1", profileID: UUID().uuidString,
                                          stateDirectory: chromeState, capabilityFile: capFile)
    let invalidGrant = AgentUserChromeGrant(chatID: "chat-1", profileID: UUID().uuidString,
                                            stateDirectory: chromeState,
                                            capabilityFile: fixture.root.appendingPathComponent("outside.json"))

    let launchesFile = fixture.root.appendingPathComponent("nono-launches.jsonl")
    let fakeNono = fixture.root.appendingPathComponent("fake-nono")
    let fakeNonoScript = """
    #!\(fixturePython)
    import json, os, sys
    args = sys.argv[1:]
    with open(\(launchesFile.path.debugDescription), 'a') as f:
        f.write(json.dumps({'args': args}) + '\\n')
    idx = args.index('--')
    cmd = args[idx + 1:]
    os.execv(cmd[0], cmd)
    """
    try fakeNonoScript.write(to: fakeNono, atomically: true, encoding: .utf8)
    try installFixtureExecutable(at: fakeNono)

    let helper = ExternalSandboxHelper(executable: fakeNono, version: "0.81.0-test")
    let (adapter, events, reader, descriptor) = try await fixture.start(
        resources: resources, browserRoot: browserRoot, browserEnabled: true, userChromeEnabled: true,
        boundaryHelper: { .success(helper) })
    defer { reader.cancel() }

    #expect(descriptor.capabilities.contains(.browserProfiles))

    // 1. Developer under external boundary with My Chrome add-on and chat directory: relayed commands in session/new, real commands in servers.json.
    let project = Project(path: fixture.project.path)
    var developer = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project)
    RoleAddOn.userChrome.apply(to: &developer)
    let chatDirArgs = ["/app/ChatDirectoryRuntime/server.py", "--chat", "chat-1", "--host-bundle", "/app/Switchboard.app"]

    let devSession = try await adapter.prepare(fixture.request(
        descriptor, permissions: .profile(developer, root: fixture.project.path),
        userChromeGrant: validGrant, chatDirectory: chatDirArgs)).value()
    let devNew = try #require(fixture.received().first { $0["method"].string == "session/new" })
    let devServers = devNew["params"]["mcpServers"].array
    #expect(devServers.map { $0["name"].string } == ["switchboard_browser", "switchboard_chats", "switchboard_user_chrome"])
    for server in devServers {
        #expect(server["command"].string == "/usr/bin/python3")
        #expect(server["args"].array.contains { $0.string?.hasSuffix("SandboxRuntime/mcp_relay.py") == true })
    }
    let specPath = try #require(try String(contentsOf: specsLog, encoding: .utf8).split(separator: "\n").last.map(String.init))
    let specDoc = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: URL(fileURLWithPath: specPath)))
    #expect(specDoc["servers"]["switchboard_browser"]["command"].string == "/usr/bin/python3")
    #expect(specDoc["servers"]["switchboard_browser"]["args"].array.contains { $0.string?.hasSuffix("BrowserRuntime/server.py") == true })
    let expectedChatDirArgs = ["-I"] + chatDirArgs + [ChatDirectory.Flag.maxObservationBytes, String(BrowserGuidance.antigravityObservationBudgetBytes)]
    #expect(specDoc["servers"]["switchboard_chats"]["command"].string == "/usr/bin/python3")
    #expect(specDoc["servers"]["switchboard_chats"]["args"].array.map(\.string) == expectedChatDirArgs)
    #expect(specDoc["servers"]["switchboard_user_chrome"]["command"].string == "/usr/bin/python3")
    #expect(specDoc["servers"]["switchboard_user_chrome"]["args"].array.contains { $0.string?.hasSuffix("UserChromeRuntime/server.py") == true })

    // 2. Removing My Chrome add-on replaces the boundary worker (invariant 10) and attaches only switchboard_browser.
    let devNoChrome = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project)
    _ = try await adapter.submit(fixture.request(
        descriptor, prompt: "hello", session: devSession, permissions: .profile(devNoChrome, root: fixture.project.path))).value()
    try await waitFor { await events.completions().count == 1 }
    let launchLines = try String(contentsOf: launchesFile, encoding: .utf8).split(separator: "\n")
    #expect(launchLines.count == 2)
    let devResume = try #require(fixture.received().last { $0["method"].string == "session/resume" })
    #expect(devResume["params"]["mcpServers"].array.map { $0["name"].string } == ["switchboard_browser"])

    // 3. Operator on primary process attaches direct server commands (no relay), rejects invalid userChromeGrant,
    // and re-attaches when userChromeGrant is toggled on.
    let operatorProfile = AgentRoleCatalog.preset(AgentRoleID.fullOperator).profile
    let opSession = try await adapter.prepare(fixture.request(
        descriptor, permissions: .profile(operatorProfile, root: fixture.project.path), userChromeGrant: invalidGrant)).value()
    let opNew = try #require(fixture.received().last { $0["method"].string == "session/new" })
    let opNewServers = opNew["params"]["mcpServers"].array
    #expect(opNewServers.map { $0["name"].string } == ["switchboard_browser"])
    #expect(opNewServers[0]["args"].array.contains { $0.string?.hasSuffix("BrowserRuntime/server.py") == true })

    _ = try await adapter.submit(fixture.request(
        descriptor, prompt: "hello", session: opSession, permissions: .profile(operatorProfile, root: fixture.project.path),
        userChromeGrant: validGrant, chatDirectory: chatDirArgs)).value()
    try await waitFor { await events.completions().count == 2 }
    let opResume = try #require(fixture.received().last { $0["method"].string == "session/resume" })
    let opResumeServers = opResume["params"]["mcpServers"].array
    #expect(opResumeServers.map { $0["name"].string } == ["switchboard_browser", "switchboard_chats", "switchboard_user_chrome"])
    #expect(opResumeServers[1]["args"].array.map(\.string) == expectedChatDirArgs)
    #expect(opResumeServers[2]["args"].array.contains { $0.string?.hasSuffix("UserChromeRuntime/server.py") == true })

    // 4. Ledger classifies browser MCP tool calls as .browser.
    let browserCall = ACPTurn.ACPToolState(title: "switchboard_user_chrome_list", kind: "other", status: "in_progress", started: Date())
    #expect(ACPTurn.capability(browserCall, cwd: fixture.project.path, decision: .allowed, turn: "t1").capability == .browser)

    await adapter.disconnect()
}

// Stage D wiring: ACP registration in the app, driven by the fake ACP agent under Antigravity's connection.

@MainActor private func acpWorkspaceModel(_ fixture: ACPFixture, store: AppStore) -> WorkspaceModel {
    var profile = AgentIntegrationFactory.antigravityProfile
    profile.installation = AgentInstallation(isInstalled: { true }, missing: { "" }, hint: { "" })
    let agents = AgentIntegrationFactory.registrations(
        antigravity: ACPIntegration(profile: fixture.profile, drift: fixture.drift, clientVersion: "test"),
        antigravityProfile: profile,
        summaryHome: fixture.root.appendingPathComponent("codex"), claudeHome: fixture.root.appendingPathComponent("claude"),
        antigravityHome: fixture.home)
    return WorkspaceModel(agents: agents, store: store, capabilityLedger: CapabilityLedger(file: fixture.root.appendingPathComponent("ledger.sqlite")), summaryResources: nil,
                     summaryHome: fixture.root.appendingPathComponent("codex"), jobStore: JobStore(file: fixture.root.appendingPathComponent("jobs.json")))
}

@MainActor private func settle(_ condition: @escaping @MainActor () -> Bool) async throws {
    for _ in 0..<1500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    try #require(condition())
}

@Test @MainActor func acpChatSignsInRoutesStructuredItemsAndReopensFromItsRecord() async throws {
    let antigravity = AgentIntegrationFactory.antigravityProfile.connection
    let fixture = try ACPFixture(connection: antigravity)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let store = AppStore(file: fixture.root.appendingPathComponent("store.sqlite"))
    let model = acpWorkspaceModel(fixture, store: store)
    #expect(model.selectableAgentIDs.contains(antigravity) && model.traits(antigravity).isSuperset(of: [.sharedEngine, .sessionModels]))
    await model.startEventLoops()
    await model.connect(antigravity)
    #expect(model.agentState(antigravity).connected && !model.agentState(antigravity).authenticated)
    #expect(model.agentState(antigravity).descriptor?.engine?.version == "1.0.0")
    // Sign-in is the agent's own authenticate; the fake offers no logout, so sign-out is hidden.
    await model.login(antigravity)
    #expect(model.agentState(antigravity).authenticated && !model.agentState(antigravity).canSignOut && !model.agentState(antigravity).signingIn)
    #expect(fixture.received().contains { $0["method"].string == "authenticate" && $0["params"]["methodId"].string == "login" })

    let project = Project(path: fixture.project.path)
    model.state.projects = [project]; model.projectID = project.id; model.state.model = "codex-default"
    model.selectAgent(antigravity)
    #expect(model.currentAgent == antigravity)
    // A new ACP chat's pick is that chat's only: no default changes, Codex's setting is untouched.
    model.selectModel("deep")
    #expect(model.state.agentModels?[antigravity.agent.rawValue] == nil && model.state.model == "codex-default" && model.currentModel == "deep")
    #expect(model.currentEffort == "")
    model.draft = "stream"
    #expect(model.canSend)
    await model.send()
    try await settle { model.state.chats.count == 1 && !model.isBusy(threadID: model.state.chats[0].id) && model.items.contains { $0.kind == "assistant" } }
    let chat = model.state.chats[0]
    #expect(chat.nativeSession?.connection == antigravity && chat.model == "deep" && chat.effort == "")
    #expect(fixture.received().first { $0["method"].string == "session/set_config_option" }?["params"]["value"].string == "deep")
    // Structured calls and the turn's plan reach the transcript; commands and models come from the session.
    #expect(model.items.contains { $0.toolCall?.id == "t1" && $0.toolCall?.kind == .read && $0.toolCall?.status == .completed })
    #expect(model.items.contains { $0.kind == AgentPlan.itemKind && $0.plan?.entries.map(\.content) == ["Look", "Answer"] })
    try await settle { model.sessionCommands[chat.id]?.map(\.name) == ["memory"] }
    #expect(model.sessionConfigOptions[chat.id]?.first?.category == .model)
    try await settle { model.agentState(antigravity).models.map(\.id) == ["fast", "deep"] }
    #expect(model.error == nil)
    await model.flushPersist()
    await model.shutdown()

    // A new app process: the stored chat reopens from the adapter's record and continues through session/load.
    let reopened = acpWorkspaceModel(fixture, store: store)
    reopened.state = try await store.load()
    await reopened.startEventLoops()
    await reopened.connect(antigravity)
    #expect(reopened.agentState(antigravity).authenticated)
    // The models of the last session are remembered for new chats before any session exists.
    #expect(reopened.agentState(antigravity).models.map(\.id) == ["fast", "deep"])
    let stored = try #require(reopened.state.chats.first)
    reopened.projectID = project.id
    await reopened.openChat(stored)
    #expect(reopened.items.first?.text == "stream" && reopened.items.contains { $0.toolCall?.id == "t1" })
    #expect(reopened.items.contains { $0.kind == AgentPlan.itemKind })
    reopened.draft = "again"
    #expect(reopened.canSend)
    await reopened.send()
    try await settle { !reopened.isBusy(threadID: stored.id) && reopened.items.filter { $0.kind == "user" }.count == 2 }
    #expect(fixture.methods().filter { $0 == "session/load" }.count == 1 && fixture.methods().filter { $0 == "session/new" }.count == 1)
    #expect(reopened.state.chats.count == 1 && reopened.error == nil)
    await reopened.shutdown()
}

@Test @MainActor func acpWorkspaceModelStopsAndInterruptsQueuedMessage() async throws {
    let fixture = try ACPFixture(connection: AntigravityProfile.connection)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    try ACPAccountState(authenticated: true).save(home: fixture.home)
    let store = AppStore(file: fixture.root.appendingPathComponent("metadata.sqlite"))
    let project = Project(path: fixture.project.path)
    var saved = SavedState(); saved.projects = [project]; saved.defaultConnection = AntigravityProfile.connection
    try await store.save(saved)

    let model = acpWorkspaceModel(fixture, store: store)
    model.state = try await store.load()
    model.projectID = project.id
    await model.startEventLoops()
    await model.connect(AntigravityProfile.connection)

    // 1. Stop button (`interruptThread`) cancels a running ACP turn through `AgentClient.interrupt`.
    model.draft = "hang"
    await model.send()
    try await settle { model.state.chats.count == 1 && model.isBusy(threadID: model.state.chats[0].id) }
    let chat = model.state.chats[0]
    await model.interruptThread(chat.id)
    try await settle { !model.isBusy(threadID: chat.id) }
    #expect(model.error == nil)
    #expect(!model.canStopBackgroundTasks(chat.id))
    #expect(fixture.methods().filter { $0 == "session/cancel" }.count == 1)

    // 2. "Interrupt and send" (`sendQueuedMessageNow`) cancels the running ACP turn and delivers the queued message.
    model.draft = "hang"
    await model.send()
    try await settle { model.isBusy(threadID: chat.id) }
    model.draft = "urgent follow-up"
    await model.send()
    let queued = try #require(model.queuedMessages.first { $0.threadID == chat.id })
    await model.sendQueuedMessageNow(queued.id)
    // The queue takes the message out before the send starts; `isSending` covers that gap.
    try await settle { model.queuedMessages.isEmpty && !model.isBusy(threadID: chat.id) && !model.isSending(threadID: chat.id) }
    #expect(model.error == nil)
    #expect(fixture.methods().filter { $0 == "session/cancel" }.count == 2)
    let prompts = fixture.received().filter { $0["method"].string == "session/prompt" }
        .compactMap { $0["params"]["prompt"].array.first?["text"].string }
    #expect(prompts.last?.contains("urgent follow-up") == true)
    await model.shutdown()
}

@Test @MainActor func retiredGeminiChatOpensReadOnlyAndLegacyJobEngineDecodes() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("retired-gemini-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AppStore(file: root.appendingPathComponent("metadata.sqlite"))
    let geminiConnection = AgentConnectionID(agent: AgentID(rawValue: "gemini-cli"),
                                             id: UUID(uuidString: "F0362513-6DDA-4E2A-9F74-807F29BCE003")!)
    let project = Project(path: root.path)
    let session = AgentSessionReference(connection: geminiConnection, nativeID: "legacy-gemini-1")
    let chat = Chat(session: session, projectID: project.id, title: "Old Gemini", model: "gemini-2.5-pro")
    let snapshot = AgentTranscriptSnapshot(
        conversation: ConversationID(chat.id),
        source: session,
        revision: "r1",
        capturedAt: Date(timeIntervalSince1970: 100),
        completeness: .complete,
        items: [
            .init(id: "u1", kind: .user, text: "Hello Gemini"),
            .init(id: "a1", kind: .assistant, text: "Historical reply")
        ]
    )
    var saved = SavedState()
    saved.projects = [project]
    saved.chats = [chat]
    saved.defaultConnection = geminiConnection
    try await store.save(saved)
    try await store.saveTranscript(snapshot)

    let model = WorkspaceModel(store: store, summaryResources: nil, jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
    model.state = try await store.load()
    model.projectID = project.id
    // Default connection referencing the retired Gemini CLI falls back safely to a registered installed agent.
    #expect(model.isRegistered(model.currentAgent) && model.currentAgent != geminiConnection)
    // Historical Gemini chat opens read-only from its saved transcript and reports the unavailable connection.
    await model.openChat(chat)
    #expect(model.items.map(\.text) == ["Hello Gemini", "Historical reply"])
    #expect(model.items.last?.agentName == "Gemini")
    #expect(!model.chatIsAvailable(chat.id) && !model.canSend && model.error == ConversationIdentity.unavailable.message)
    // Legacy JobEngine.gemini still decodes cleanly from persisted scheduled-jobs.json, while excluded from JobEngine.known.
    #expect(!JobEngine.known.contains(.gemini))
    let decodedEngine = try JSONDecoder().decode(JobEngine.self, from: Data(#""gemini""#.utf8))
    #expect(decodedEngine == .gemini && decodedEngine.agentID == AgentID(rawValue: "gemini-cli"))
    var sampleJob = ManagedJob(); sampleJob.name = "Old"; sampleJob.prompt = "Hi"
    let rawJob = try String(decoding: JSONEncoder().encode(sampleJob), as: UTF8.self)
        .replacingOccurrences(of: #""engine":"codex""#, with: #""engine":"gemini""#)
    let legacyJob = try JSONDecoder().decode(ManagedJob.self, from: Data(rawJob.utf8))
    #expect(legacyJob.engine == .gemini)
    await model.shutdown()
}

@Test func acpReleaseIdleWorkersAndArchiveEvictIdleRecords() async throws {
    let fixture = try ACPFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    try fixture.write(["capabilities": ["loadSession": true, "sessionCapabilities": ["resume": [:]]]])
    let (adapter, events, reader, descriptor) = try await fixture.start()
    defer { reader.cancel() }
    let session = try await adapter.prepare(fixture.request(descriptor, prompt: "hi")).value()
    _ = try await adapter.submit(fixture.request(descriptor, prompt: "hi", session: session)).value()
    try await waitFor { await events.completions().count == 1 }
    #expect(await adapter.residentRecordCount == 1)
    await adapter.releaseIdleWorkers()
    #expect(await adapter.residentRecordCount == 0)
    // Reloads cleanly from ACPSessionStore on next turn.
    _ = try await adapter.submit(fixture.request(descriptor, prompt: "again", session: session)).value()
    try await waitFor { await events.completions().count == 2 }
    #expect(await adapter.residentRecordCount == 1)
    _ = try await adapter.setArchived(true, session: session, context: descriptor.context).value()
    #expect(await adapter.residentRecordCount == 0)
    await adapter.disconnect()
}

@Test func acpReduceHistoryReducesToolBodiesOnce() async throws {
    let fixture = try ACPFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let (adapter, _, reader, descriptor) = try await fixture.start()
    defer { reader.cancel() }
    let sessionID = "acp-reduce-1"
    let bigBody = String(repeating: "line of output\n", count: 200)
    let toolItem = TranscriptItem(id: "t1", kind: "activity", text: "ls -la\n" + bigBody)
    let record = ACPSessionRecord(id: sessionID, cwd: fixture.project.path, turns: [
        AgentHistoryTurn(id: "turn-1", items: [
            TranscriptItem(id: "u1", kind: "user", text: "Check files"),
            toolItem,
            TranscriptItem(id: "a1", kind: "assistant", text: "Done"),
        ], startedAt: nil, completedAt: nil, duration: nil)
    ])
    try ACPSessionStore(home: fixture.home).save(record)
    let session = AgentSessionReference(connection: descriptor.context.connection, nativeID: sessionID)

    let first = try await adapter.reduceHistory(session, context: descriptor.context).value()
    let reduction = try #require(first)
    #expect(reduction.bytesAfter < reduction.bytesBefore)
    let second = try await adapter.reduceHistory(session, context: descriptor.context).value()
    #expect(second == nil)
    let reloaded = try ACPSessionStore(home: fixture.home).load(sessionID)
    #expect(reloaded.turns.count == 1)
    #expect(reloaded.turns[0].items.first { $0.id == "a1" }?.text == "Done")
    await adapter.disconnect()
}

@Test func acpTurnParsesUpdateStepsShellExitCodeCleanDiffAndNotice() throws {
    let prompt = ACPTurn.userItem(turn: "t1", text: "go")
    var turn = ACPTurn(id: "t1", cwd: "/tmp/proj", prompt: prompt, attended: true)

    // 1. update_steps -> AgentPlan (no noisy activity row)
    let stepsJSON = #"[{"status":"done","title":"Inspect"},{"status":"in_progress","title":"Fix"},{"status":"pending","title":"Verify"}]"#
    let rawPlan = turn.apply("tool_call", .object([
        "toolCallId": .string("s1"), "title": .string("Run update_steps"), "kind": .string("other"),
        "status": .string("completed"), "rawInput": .object(["steps": .string(stepsJSON)])
    ]))
    let planPayloads = try #require(rawPlan)
    let plans = planPayloads.compactMap { if case .plan(_, let p) = $0 { return p }; return nil }
    #expect(plans.count == 1)
    #expect(plans[0].entries.map(\.status) == [.completed, .inProgress, .pending])
    #expect(plans[0].entries.map(\.content) == ["Inspect", "Fix", "Verify"])
    #expect(!planPayloads.contains { if case .item(let it) = $0 { return it.kind == "activity" }; return false })

    // 2. Shell execute -> isShellCall, exitCode parsed, output header stripped
    _ = turn.apply("tool_call", .object([
        "toolCallId": .string("c1"), "title": .string("git status"), "kind": .string("execute"),
        "status": .string("in_progress"), "rawInput": .object(["CommandLine": .string("git status --short")])
    ]))
    let rawExecDone = turn.apply("tool_call_update", .object([
        "toolCallId": .string("c1"), "status": .string("completed"),
        "content": .array([.object(["type": .string("content"), "content": .object([
            "type": .string("text"), "text": .string("Command exited with code 2.\n\nCommand output:\nfatal: not a git repo")
        ])])])
    ]))
    let execDone = try #require(rawExecDone)
    let execItems = execDone.compactMap { if case .item(let it) = $0 { return it }; return nil }
    let callItem = try #require(execItems.first { $0.id == "t1:tool:c1" })
    let resItem = try #require(execItems.first { $0.id == "t1:tool:c1:result" })
    #expect(ActivityDetail.isShellCall(callItem))
    #expect(ActivityDetail.command(callItem) == "git status --short")
    #expect(resItem.exitCode == 2)
    #expect(resItem.failed == true)
    #expect(ActivityDetail.output(resItem).text == "fatal: not a git repo")

    // 3. edit_file with ../../../../ title and empty rawOutput {}
    let rawEditDone = turn.apply("tool_call", .object([
        "toolCallId": .string("e1"), "title": .string("File ../../../../Public/proj/Sources/App.swift"),
        "kind": .string("edit"), "status": .string("completed"),
        "locations": .array([.object(["path": .string("/tmp/proj/Sources/App.swift")])]),
        "content": .array([.object(["type": .string("diff"), "path": .string("/tmp/proj/Sources/App.swift"),
                                    "oldText": .string("a"), "newText": .string("b")])]),
        "rawOutput": .object([:])
    ]))
    let editDone = try #require(rawEditDone)
    let editItems = editDone.compactMap { if case .item(let it) = $0 { return it }; return nil }
    let editCall = try #require(editItems.first { $0.id == "t1:tool:e1" })
    let editRes = try #require(editItems.first { $0.id == "t1:tool:e1:result" })
    #expect(editCall.toolCall?.title.contains("App.swift") == true)
    #expect(editCall.toolCall?.title.contains("../") == false)
    #expect(editRes.text.isEmpty)

    // 4. notice -> .warning
    let rawNotice = turn.apply("notice", .object([
        "title": .string("Quota"), "description": .string("Approaching 5h limit"), "severity": .string("warning")
    ]))
    let noticePayloads = try #require(rawNotice)
    let warnings = noticePayloads.compactMap { if case .warning(let w) = $0 { return w }; return nil }
    #expect(warnings == ["Quota: Approaching 5h limit"])

    // 5. compaction_summary_chunk + compaction_update
    _ = turn.apply("compaction_summary_chunk", .object([
        "compactionId": .string("cmp1"), "content": .object(["type": .string("text"), "text": .string("Kept key facts.")])
    ]))
    let rawCmp = turn.apply("compaction_update", .object([
        "compactionId": .string("cmp1"), "status": .string("completed")
    ]))
    let cmpPayloads = try #require(rawCmp)
    let cmpItem = try #require(cmpPayloads.compactMap { if case .item(let it) = $0, it.kind == "compaction" { return it }; return nil }.first)
    #expect(cmpItem.text.contains("Kept key facts."))
}

@Test func antigravityTranscriptReaderExtractsUsageCompactionSubagentsAndTasks() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ag-reader-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("transcript.jsonl")
    FileManager.default.createFile(atPath: file.path, contents: Data())

    var reader = AntigravityTranscriptReader(url: file, contextWindow: { AntigravityProfile.contextWindow(for: $0) }, startAtEnd: true)
    let lines1 = [
        #"{"step_index":1,"type":"PLANNER_RESPONSE","model":"gemini-4-neon","input_tokens":1000,"cache_read_tokens":4000,"output_tokens":250,"tool_calls":[{"name":"invoke_subagent","arguments":{"Role":"\"Auditor\"","TypeName":"\"research\"","Prompt":"\"Check RAM\""}}]}"#,
        #"{"step_index":2,"type":"GENERIC","content":"Created the following subagent:\n{\"conversationId\":\"sub-1\"}"}"#,
        #"{"step_index":3,"type":"PLANNER_RESPONSE","model":"gemini-4-neon","input_tokens":1200,"cache_read_tokens":5000,"output_tokens":100,"tool_calls":[{"name":"run_command","arguments":{"CommandLine":"\"zsh scripts/test.sh\"","toolSummary":"\"Run tests\""}}]}"#,
        #"{"step_index":4,"type":"GENERIC","content":"Tool is running as a background task with task id: sess/task-9\n"}"#,
        #"{"step_index":5,"type":"CHECKPOINT","input_tokens":2000,"cache_read_tokens":400000,"output_tokens":500}"#
    ].joined(separator: "\n") + "\n{\"step_index\":6,\"type\":\"PLANNER_RESPO" // partial trailing line
    try Data(lines1.utf8).write(to: file)

    let first = reader.poll(turnID: "turn-1")
    let usages1 = first.payloads.compactMap { if case .usage(_, let total, let snap) = $0 { return (total, snap) }; return nil }
    #expect(usages1.count == 1)
    #expect(usages1[0].0 == TokenCounters(input: 11200, cached: 9000, output: 350))
    #expect(usages1[0].1.last == 6200)
    #expect(usages1[0].1.window == 512_000)
    #expect(first.historyItems.first?.compaction?.before == 402_000)
    #expect(first.historyItems.first?.compaction?.after == nil)
    #expect(reader.subagents.count == 1 && reader.subagents[0].id == "sub-1" && reader.subagents[0].status == .running)
    #expect(reader.backgroundTasks.count == 1 && reader.backgroundTasks[0].id == "sess/task-9" && reader.backgroundTasks[0].status == .running)

    // Complete the partial line + add SYSTEM_MESSAGE completions
    let handle = try FileHandle(forWritingTo: file)
    try handle.seekToEnd()
    let lines2 = "NSE\",\"model\":\"gemini-4-neon\",\"input_tokens\":800,\"cache_read_tokens\":12000,\"output_tokens\":50}\n"
        + #"{"step_index":7,"type":"SYSTEM_MESSAGE","content":"<SYSTEM_MESSAGE> [Message] timestamp=2026-12-10T13:00:00Z sender=sess/task-9 priority=HIGH content=Task id \"sess/task-9\" finished with result: Command exited with code 0."}"# + "\n"
        + #"{"step_index":8,"type":"SYSTEM_MESSAGE","content":"<SYSTEM_MESSAGE> [Message] timestamp=2026-12-10T13:00:01Z sender=sub-1 priority=HIGH content=Audit complete."}"# + "\n"
    try handle.write(contentsOf: Data(lines2.utf8))
    try handle.close()

    let second = reader.poll(turnID: "turn-1")
    #expect(second.historyItems.first?.compaction?.before == 402_000)
    #expect(second.historyItems.first?.compaction?.after == 12_800)
    #expect(reader.backgroundTasks[0].status == .completed)
    #expect(reader.subagents[0].status == .completed)
    #expect(reader.subagents[0].report?.contains("Audit complete.") == true)
}

@Test func antigravityTranscriptReaderParsesNativeArgsAndReadsTaskOutput() throws {
    let fm = FileManager.default
    let sessionDir = fm.temporaryDirectory.appendingPathComponent("ag-native-\(UUID().uuidString)", isDirectory: true)
    let logsDir = sessionDir.appendingPathComponent(".system_generated/logs", isDirectory: true)
    let tasksDir = sessionDir.appendingPathComponent(".system_generated/tasks", isDirectory: true)
    try fm.createDirectory(at: logsDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: tasksDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: sessionDir) }
    let file = logsDir.appendingPathComponent("transcript.jsonl")
    let logFile = tasksDir.appendingPathComponent("task-155.log")
    try Data("line 1\n✔ Test run passed.\n".utf8).write(to: logFile)

    var reader = AntigravityTranscriptReader(url: file, startAtEnd: false)
    let jsonl = [
        #"{"step_index":1,"type":"PLANNER_RESPONSE","model":"gemini-4-neon","tool_calls":[{"name":"invoke_subagent","args":{"Role":"\"Code Reviewer\"","TypeName":"\"research\"","Prompt":"\"Review diff\""}},{"name":"run_command","args":{"CommandLine":"\"zsh scripts/test.sh\"","toolSummary":"\"Run affected permission test suites\""}}]}"#,
        #"{"step_index":2,"type":"GENERIC","content":"Created the following subagent:\n{\"conversationId\":\"sub-42\"}"}"#,
        #"{"step_index":3,"type":"GENERIC","content":"Tool is running as a background task with task id: sess/task-155\n"}"#,
        #"{"step_index":4,"type":"SYSTEM_MESSAGE","content":"[Message] timestamp=2026-12-10T14:50:20Z sender=sess/task-155 priority=HIGH content=Task id \"sess/task-155\" finished with result:\nDuration: 56s\nCommand exited with code 0.\n\nCommand output:\n✔ Test run passed.\n\nLog: file:///tmp/task-155.log"}"#
    ].joined(separator: "\n") + "\n"
    try Data(jsonl.utf8).write(to: file)

    _ = reader.poll(turnID: "turn-1")
    #expect(reader.subagents.count == 1)
    #expect(reader.subagents[0].title == "Code Reviewer")
    #expect(reader.subagents[0].type == "research")
    #expect(reader.subagents[0].prompt == "Review diff")
    #expect(reader.backgroundTasks.count == 1)
    #expect(reader.backgroundTasks[0].title == "Run affected permission test suites")
    #expect(reader.backgroundTasks[0].command == "zsh scripts/test.sh")
    #expect(reader.backgroundTasks[0].hasOutput == true)
    #expect(reader.backgroundTasks[0].report == "Command exited with code 0. · Duration: 56s · ✔ Test run passed.")

    let output = try #require(AntigravityTranscriptReader.readTaskOutput(sessionTranscript: file, taskID: "sess/task-155"))
    #expect(output.text.contains("✔ Test run passed.") && !output.truncated)
    #expect(AntigravityTranscriptReader.readTaskOutput(sessionTranscript: file, taskID: "../escape") == nil)
    // sub-42 is still running after task-155 finishes.
    #expect(reader.hasRunningActivity)

    // Synchronous commands earlier in a turn must not corrupt later background task titles, and non-shell
    // background tasks (like `schedule` timers) must use `Task Description:` instead of popping a command.
    reader.beginTurn()
    let handle = try FileHandle(forWritingTo: file)
    try handle.seekToEnd()
    let turn2 = [
        #"{"step_index":5,"type":"PLANNER_RESPONSE","model":"gemini-4-neon","tool_calls":[{"name":"run_command","args":{"CommandLine":"\"git status -sb\"","toolSummary":"\"Check git status\""}}]}"#,
        #"{"step_index":6,"type":"GENERIC","content":"Created At: 2026-12-12T17:18:30+01:00\nCompleted At: 2026-12-12T17:18:31+01:00\nCommand exited with code 0.\n\nCommand output:\n## main...origin/main"}"#,
        #"{"step_index":7,"type":"PLANNER_RESPONSE","model":"gemini-4-neon","tool_calls":[{"name":"run_command","args":{"CommandLine":"\"python3 scripts/verify-project.py run\"","toolSummary":"\"Build and test batch\""}}]}"#,
        #"{"step_index":8,"type":"GENERIC","content":"Created At: 2026-12-12T17:18:41+01:00\nTool is running as a background task with task id: sess/task-382\nTask Description: python3 scripts/verify-project.py run\nTask logs are available at: file:///tmp/task-382.log"}"#,
        #"{"step_index":9,"type":"GENERIC","content":"Created At: 2026-12-12T17:18:45+01:00\nTool is running as a background task with task id: sess/task-383\nTask Description: Timer: 30s, Prompt: Check host load"}"#
    ].joined(separator: "\n") + "\n"
    try handle.write(contentsOf: Data(turn2.utf8))
    _ = reader.poll(turnID: "turn-2")
    #expect(reader.hasRunningActivity)
    let verifyTask = try #require(reader.backgroundTasks.first { $0.id == "sess/task-382" })
    #expect(verifyTask.title == "Build and test batch")
    #expect(verifyTask.command == "python3 scripts/verify-project.py run")
    #expect(verifyTask.status == .running)
    let timerTask = try #require(reader.backgroundTasks.first { $0.id == "sess/task-383" })
    #expect(timerTask.title == "Timer: 30s, Prompt: Check host load")
    #expect(timerTask.command == nil)
    #expect(timerTask.status == .running)

    let turn2Done = [
        #"{"step_index":10,"type":"SYSTEM_MESSAGE","content":"[Message] timestamp=2026-12-12T16:19:42Z sender=sess/task-382 priority=MESSAGE_PRIORITY_HIGH content=Task id \"sess/task-382\" finished with result:\nDuration: 1m0s\nCommand exited with code 0."}"#,
        #"{"step_index":11,"type":"SYSTEM_MESSAGE","content":"[Message] timestamp=2026-12-12T16:19:45Z sender=sess/task-383 priority=MESSAGE_PRIORITY_HIGH content=Check host load"}"#,
        #"{"step_index":12,"type":"SYSTEM_MESSAGE","content":"[Message] timestamp=2026-12-12T16:19:46Z sender=sub-42 priority=MESSAGE_PRIORITY_HIGH content=Review complete."}"#
    ].joined(separator: "\n") + "\n"
    try handle.write(contentsOf: Data(turn2Done.utf8))
    try handle.close()
    _ = reader.poll(turnID: "turn-2")
    #expect(!reader.hasRunningActivity)
    #expect(reader.backgroundTasks.first { $0.id == "sess/task-382" }?.status == .completed)
    #expect(reader.backgroundTasks.first { $0.id == "sess/task-383" }?.status == .completed)
    #expect(reader.subagents.first { $0.id == "sub-42" }?.status == .completed)
}

@Test func antigravityTranscriptReaderHonorsSubagentListStateIdleNoticeAndKills() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ag-subagent-life-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("transcript.jsonl")

    var reader = AntigravityTranscriptReader(url: file, startAtEnd: false)
    let phase1 = [
        #"{"step_index":1,"type":"PLANNER_RESPONSE","model":"gemini-4-neon","tool_calls":[{"name":"invoke_subagent","args":{"Role":"\"History\"","TypeName":"\"research\"","Prompt":"\"a\""}},{"name":"invoke_subagent","args":{"Role":"\"Contracts\"","TypeName":"\"research\"","Prompt":"\"b\""}},{"name":"invoke_subagent","args":{"Role":"\"Codebase\"","TypeName":"\"research\"","Prompt":"\"c\""}}]}"#,
        #"{"step_index":2,"type":"GENERIC","content":"Created At: 2026-12-11T09:40:42+01:00\nCompleted At: 2026-12-11T09:40:55+01:00\nCreated the following subagent:\n{\"conversationId\":\"sub-hist\"}"}"#,
        #"{"step_index":3,"type":"GENERIC","content":"Created At: 2026-12-11T09:40:46+01:00\nCompleted At: 2026-12-11T09:40:55+01:00\nCreated the following subagent:\n{\"conversationId\":\"sub-contracts\"}"}"#,
        #"{"step_index":4,"type":"GENERIC","content":"Created At: 2026-12-11T09:40:50+01:00\nCompleted At: 2026-12-11T09:40:55+01:00\nCreated the following subagent:\n{\"conversationId\":\"sub-code\"}"}"#,
        // First subagent delivers report; second goes idle via system notice.
        #"{"step_index":5,"type":"SYSTEM_MESSAGE","content":"[Message] timestamp=2026-12-11T08:46:06Z sender=sub-hist priority=HIGH content=History done."}"#,
        #"{"step_index":6,"type":"SYSTEM_MESSAGE","content":"[Message] timestamp=2026-12-11T08:46:53Z sender=system priority=HIGH content=Subagent sub-contracts has gone idle. This was the subagent's most recent response: Contracts done."}"#,
        // manage_subagents(list) reports first two as idle and third as running.
        #"{"step_index":7,"type":"GENERIC","content":"Created At: 2026-12-11T09:48:08+01:00\nCompleted At: 2026-12-11T09:48:08+01:00\nYou have 3 active subagent(s):\n[{\"role\":\"History\",\"type\":\"research\",\"conversationId\":\"sub-hist\",\"state\":\"idle\",\"lastStepTime\":\"2026-12-11T08:46:48Z\"},{\"role\":\"Contracts\",\"type\":\"research\",\"conversationId\":\"sub-contracts\",\"state\":\"idle\",\"lastStepTime\":\"2026-12-11T08:46:40Z\"},{\"role\":\"Codebase\",\"type\":\"research\",\"conversationId\":\"sub-code\",\"state\":\"running\",\"lastStepTime\":\"2026-12-11T08:46:30Z\"}]"}"#,
        // Quoted tool output mentioning active subagent(s) must not create phantom entries.
        #"{"step_index":8,"type":"GENERIC","content":"Created At: 2026-12-11T09:48:10+01:00\nCompleted At: 2026-12-11T09:48:10+01:00\nCommand exited with code 0.\nYou have 1 active subagent(s):\n[{\"role\":\"Ghost\",\"conversationId\":\"sub-ghost\",\"state\":\"running\"}]"}"#
    ].joined(separator: "\n") + "\n"
    try Data(phase1.utf8).write(to: file)

    _ = reader.poll(turnID: "turn-1")
    let byID1 = Dictionary(uniqueKeysWithValues: reader.subagents.map { ($0.id, $0) })
    #expect(byID1.count == 3)
    #expect(byID1["sub-hist"]?.status == .completed)
    #expect(byID1["sub-contracts"]?.status == .completed)
    #expect(byID1["sub-contracts"]?.report == "Contracts done.")
    #expect(byID1["sub-code"]?.status == .running)
    #expect(byID1["sub-ghost"] == nil)

    // Spawn a 4th subagent, kill only sub-code via targeted kill, then kill_all for the remaining running one.
    let handle = try FileHandle(forWritingTo: file)
    try handle.seekToEnd()
    let phase2 = [
        #"{"step_index":9,"type":"PLANNER_RESPONSE","model":"gemini-4-neon","tool_calls":[{"name":"invoke_subagent","args":{"Role":"\"Extra\"","TypeName":"\"research\"","Prompt":"\"d\""}}]}"#,
        #"{"step_index":10,"type":"GENERIC","content":"Created At: 2026-12-11T09:50:00+01:00\nCompleted At: 2026-12-11T09:50:01+01:00\nCreated the following subagent:\n{\"conversationId\":\"sub-extra\"}"}"#,
        #"{"step_index":11,"type":"PLANNER_RESPONSE","model":"gemini-4-neon","tool_calls":[{"name":"manage_subagents","args":{"Action":"\"kill\"","ConversationIds":["sub-code"]}}]}"#,
        #"{"step_index":12,"type":"GENERIC","content":"Created At: 2026-12-11T09:51:00+01:00\nCompleted At: 2026-12-11T09:51:00+01:00\nSuccessfully killed 1 subagent(s) and their descendants.\nKilled roles: Codebase"}"#
    ].joined(separator: "\n") + "\n"
    try handle.write(contentsOf: Data(phase2.utf8))
    _ = reader.poll(turnID: "turn-1")
    let byID2 = Dictionary(uniqueKeysWithValues: reader.subagents.map { ($0.id, $0) })
    #expect(byID2["sub-code"]?.status == .stopped)
    #expect(byID2["sub-extra"]?.status == .running)

    let phase3 = [
        #"{"step_index":13,"type":"PLANNER_RESPONSE","model":"gemini-4-neon","tool_calls":[{"name":"manage_subagents","args":{"Action":"\"kill_all\""}}]}"#,
        #"{"step_index":14,"type":"GENERIC","content":"Created At: 2026-12-11T09:56:02+01:00\nCompleted At: 2026-12-11T09:56:02+01:00\nSuccessfully killed 1 subagent(s) and their descendants.\nKilled roles: Extra"}"#
    ].joined(separator: "\n") + "\n"
    try handle.write(contentsOf: Data(phase3.utf8))

    _ = reader.poll(turnID: "turn-1")
    #expect(reader.subagents.allSatisfy { $0.status != .running })
    #expect(reader.subagents.first { $0.id == "sub-extra" }?.status == .stopped)

    // Cancelling the main turn before Antigravity flushes its cancellation SYSTEM_MESSAGE stops running subagents and tasks immediately.
    let phase4 = [
        #"{"step_index":15,"type":"PLANNER_RESPONSE","model":"gemini-4-neon","tool_calls":[{"name":"invoke_subagent","args":{"Role":"\"CancelMe\"","TypeName":"\"research\"","Prompt":"\"e\""}},{"name":"run_command","args":{"CommandLine":"\"sleep 60\"","toolSummary":"\"Long command\""}}]}"#,
        #"{"step_index":16,"type":"GENERIC","content":"Created At: 2026-12-11T09:57:00+01:00\nCompleted At: 2026-12-11T09:57:01+01:00\nCreated the following subagent:\n{\"conversationId\":\"sub-cancel\"}"}"#,
        #"{"step_index":17,"type":"GENERIC","content":"Created At: 2026-12-11T09:57:02+01:00\nCompleted At: 2026-12-11T09:57:02+01:00\nTool is running as a background task with task id: task-cancel"}"#
    ].joined(separator: "\n") + "\n"
    try handle.write(contentsOf: Data(phase4.utf8))
    try handle.close()

    _ = reader.poll(turnID: "turn-1")
    #expect(reader.subagents.first { $0.id == "sub-cancel" }?.status == .running)
    #expect(reader.backgroundTasks.first { $0.id == "task-cancel" }?.status == .running)

    let stoppedPayloads = reader.stopAllRunning()
    #expect(stoppedPayloads.count == 2)
    #expect(reader.subagents.first { $0.id == "sub-cancel" }?.status == .stopped)
    #expect(reader.backgroundTasks.first { $0.id == "task-cancel" }?.status == .stopped)
    #expect(reader.stopAllRunning().isEmpty)
}

@Test func antigravityTranscriptReaderDoesNotReviveStoppedSubagentsFromAnUnspecifiedListState() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("ag-subagent-revive-\(UUID().uuidString).jsonl")
    defer { try? FileManager.default.removeItem(at: file) }
    let created = [
        #"{"step_index":1,"type":"PLANNER_RESPONSE","tool_calls":[{"name":"invoke_subagent","args":{"Role":"\"Auditor\"","TypeName":"\"self\"","Prompt":"\"a\""}}]}"#,
        #"{"step_index":2,"type":"GENERIC","content":"Created the following subagent:\n{\"conversationId\":\"sub-a\"}"}"#
    ].joined(separator: "\n") + "\n"
    let listed = #"{"step_index":3,"type":"GENERIC","content":"You have 1 active subagent(s):\n[{\"role\":\"Auditor\",\"type\":\"self\",\"conversationId\":\"sub-a\",\"state\":\"unspecified\",\"lastStepTime\":\"2026-12-31T19:31:46Z\"}]"}"# + "\n"
    try Data(created.utf8).write(to: file)
    var reader = AntigravityTranscriptReader(url: file, startAtEnd: false)
    _ = reader.poll(turnID: "turn-1")
    #expect(reader.subagents.map(\.status) == [.running])

    // The user stops the chat's process; the next turn forgets the stopped rows, then the agent lists them again.
    _ = reader.stopAllRunning()
    reader.beginTurn()
    let handle = try FileHandle(forWritingTo: file)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(listed.utf8))
    _ = reader.poll(turnID: "turn-2")
    #expect(reader.subagents.map(\.status) == [.stopped])
    #expect(!reader.hasRunningActivity)

    // The same state says nothing new about a sub-agent known to run.
    try Data((created + listed).utf8).write(to: file)
    var live = AntigravityTranscriptReader(url: file, startAtEnd: false)
    _ = live.poll(turnID: "turn-1")
    #expect(live.subagents.map(\.status) == [.running])
}

@Test func acpCancelTurnPreservesRunningBackgroundTasksAndKeepsPolling() async throws {
    let fixture = try ACPFixture(["capabilities": ["loadSession": true, "sessionCapabilities": ["resume": [:]]]],
                                 connection: AntigravityProfile.connection,
                                 roleRequirements: AntigravityProfile.roleRequirements,
                                 nativeTranscript: { home, session in
                                     home.appendingPathComponent("transcripts/\(session).jsonl")
                                 })
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let (adapter, events, reader, descriptor) = try await fixture.start()
    defer { reader.cancel() }
    let devPermissions = AgentPermissionIntent.profile(AgentRoleCatalog.preset(AgentRoleID.developer).profile, root: fixture.project.path)
    let session = try await adapter.prepare(fixture.request(descriptor, prompt: "init", permissions: devPermissions)).value()
    let transcriptURL = fixture.home.appendingPathComponent("transcripts/\(session.nativeID).jsonl")
    try FileManager.default.createDirectory(at: transcriptURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data().write(to: transcriptURL)

    let handle = try await adapter.submit(fixture.request(descriptor, prompt: "hang", session: session, permissions: devPermissions)).value()
    let startLines = [
        #"{"step_index":1,"type":"PLANNER_RESPONSE","model":"gemini-4-neon","tool_calls":[{"name":"run_command","args":{"CommandLine":"\"npm run dev\"","toolSummary":"\"Dev server\""}}]}"#,
        #"{"step_index":2,"type":"GENERIC","content":"Tool is running as a background task with task id: bg-keep"}"#
    ].joined(separator: "\n") + "\n"
    try startLines.write(to: transcriptURL, atomically: false, encoding: .utf8)
    try await waitFor { await events.backgroundTasks().last?.first?.status == .running }

    // Stopping the active turn must leave running background tasks alive and keep polling their transcript updates.
    #expect(try await adapter.cancel(handle).value() == .requested)
    try await waitFor { await events.completions().count == 1 }
    #expect(await events.completions().first?.status == .cancelled)
    #expect(await events.backgroundTasks().last?.first?.id == "bg-keep")
    #expect(await events.backgroundTasks().last?.first?.status == .running)

    let completeLine = #"{"step_index":3,"type":"SYSTEM_MESSAGE","content":"[Message] timestamp=2026-12-21T01:00:00Z sender=bg-keep priority=HIGH content=Task id \"bg-keep\" completed. Command exited with code 0."}"# + "\n"
    let fileHandle = try FileHandle(forWritingTo: transcriptURL)
    try fileHandle.seekToEnd()
    try fileHandle.write(contentsOf: Data(completeLine.utf8))
    try fileHandle.close()
    try await waitFor { await events.backgroundTasks().last?.first?.status == .completed }
    await adapter.disconnect()
}

/// Two workers that write the shared zsh startup files at once can fail with EPERM: rarely, so this checks the overlap itself.
@Test func agentsStartingTogetherWriteTheirSharedFilesOneAtATime() {
    let writers = OSAllocatedUnfairLock(initialState: (now: 0, most: 0, done: 0))
    DispatchQueue.concurrentPerform(iterations: 8) { _ in
        try? SandboxSharedFiles.write {
            writers.withLock { $0.now += 1; $0.most = max($0.most, $0.now) }
            usleep(5_000)
            writers.withLock { $0.now -= 1; $0.done += 1 }
        }
    }
    #expect(writers.withLock { $0.most } == 1)
    #expect(writers.withLock { $0.done } == 8)
}

/// nono 0.83.0 leaves a mediated command running after its shim is gone; the session itself may not signal it.
@Test(arguments: [true, false]) func acpStoppedBackgroundTaskEndsItsMediatedCommand(taskOnly: Bool) async throws {
    let fixture = try ACPFixture(["capabilities": ["loadSession": true, "sessionCapabilities": ["resume": [:]]]],
                                 connection: AntigravityProfile.connection,
                                 roleRequirements: AntigravityProfile.roleRequirements,
                                 enforcedRules: [.commandInspection],
                                 supportsExternalBoundary: true,
                                 nativeTranscript: { home, session in
                                     home.appendingPathComponent("transcripts/\(session).jsonl")
                                 })
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let nono = try LeftoverNono(at: fixture.root.appendingPathComponent("fake-nono"))
    defer { nono.killAll() }
    let resources = fixture.root.appendingPathComponent("Resources", isDirectory: true)
    let relayDir = resources.appendingPathComponent("SandboxRuntime", isDirectory: true)
    try FileManager.default.createDirectory(at: relayDir, withIntermediateDirectories: true)
    try Data("# relay\n".utf8).write(to: relayDir.appendingPathComponent("mcp_relay.py"))
    try Data("import time\nprint('ready', flush=True)\ntime.sleep(300)\n".utf8).write(to: relayDir.appendingPathComponent("mcp_host.py"))
    let helper = ExternalSandboxHelper(executable: nono.executable, version: "0.83.0-test")
    let (adapter, events, reader, descriptor) = try await fixture.start(resources: resources, boundaryHelper: { .success(helper) })
    defer { reader.cancel() }
    let developer = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: Project(path: fixture.project.path))
    let permissions = AgentPermissionIntent.profile(developer, root: fixture.project.path)
    let session = try await adapter.prepare(fixture.request(descriptor, prompt: "init", permissions: permissions)).value()
    let transcriptURL = fixture.home.appendingPathComponent("transcripts/\(session.nativeID).jsonl")
    try FileManager.default.createDirectory(at: transcriptURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data().write(to: transcriptURL)
    let handle = try await adapter.submit(fixture.request(descriptor, prompt: "hang", session: session, permissions: permissions)).value()
    let running = #"{"step_index":1,"type":"GENERIC","content":"Tool is running as a background task with task id: s/task-1"}"# + "\n"
    try running.write(to: transcriptURL, atomically: false, encoding: .utf8)
    try await waitFor { await events.backgroundTasks().last?.first?.status == .running }
    let leftover = try #require(nono.pids.last)
    #expect(kill(leftover, 0) == 0)

    if taskOnly { // `manage_task` kill: the turn goes on.
        let canceled = #"{"step_index":2,"type":"SYSTEM_MESSAGE","content":"[Message] sender=s/task-1 content=Task id \"s/task-1\" was canceled with result: Tool execution was canceled"}"# + "\n"
        let file = try FileHandle(forWritingTo: transcriptURL)
        try file.seekToEnd(); try file.write(contentsOf: Data(canceled.utf8)); try file.close()
        try await waitFor { await events.backgroundTasks().last?.first?.status == .stopped }
    } else {
        #expect(try await adapter.cancel(handle).value() == .requested)
    }
    try await waitFor { kill(leftover, 0) != 0 }
    #expect(await events.completions().isEmpty == taskOnly) // The agent's own process stays: the turn is not lost.
    await adapter.disconnect()
}

@Test func acpElicitationFormLinkAndValidation() throws {
    let formParams: JSONValue = .object([
        "sessionId": .string("s1"), "mode": .string("form"), "message": .string("Choose options"),
        "requestedSchema": .object([
            "type": .string("object"),
            "required": .array([.string("env")]),
            "properties": .object([
                "env": .object(["type": .string("string"), "title": .string("Environment"),
                                "enum": .array([.string("staging"), .string("prod")])]),
                "dryRun": .object(["type": .string("boolean"), "title": .string("Dry run")]),
                "retries": .object(["type": .string("integer"), "title": .string("Retries")])
            ])
        ])
    ])
    let parsed = try #require(ACPElicitation.parse(formParams))
    guard case .form(let msg, let fields) = parsed.kind else { Issue.record("Expected form"); return }
    #expect(msg == "Choose options")
    #expect(fields.count == 3)
    #expect(fields.first { $0.id == "env" }?.allowsCustomAnswer == false)
    #expect(fields.first { $0.id == "retries" }?.allowsCustomAnswer == true)
    #expect(parsed.encode(.answers(["dryRun": "true"])) == nil) // missing required "env"
    let accepted = try #require(parsed.encode(.answers(["env": "staging", "dryRun": "true", "retries": "3"])))
    #expect(accepted["action"].string == "accept")
    #expect(accepted["content"]["env"].string == "staging")
    #expect(accepted["content"]["dryRun"].bool == true)
    #expect(accepted["content"]["retries"].int == 3)
    #expect(parsed.encode(.deny)?["action"].string == "decline")

    // Named enum / oneOf options display human-readable labels without numeric prefixes while submitting wire values.
    let namedParams: JSONValue = .object([
        "sessionId": .string("s1"), "mode": .string("form"), "message": .string("Question"),
        "requestedSchema": .object([
            "type": .string("object"),
            "required": .array([.string("q1")]),
            "properties": .object([
                "q1": .object([
                    "type": .string("string"), "title": .string("Pick mic style"),
                    "enum": .array([.string("1"), .string("2")]),
                    "enumNames": .array([.string("Variant A"), .string("Variant B")])
                ]),
                "q1_notes": .object(["type": .string("string"), "title": .string("Optional notes")])
            ])
        ])
    ])
    let named = try #require(ACPElicitation.parse(namedParams))
    guard case .form(_, let namedFields) = named.kind else { Issue.record("Expected named form"); return }
    let q1 = try #require(namedFields.first { $0.id == "q1" })
    #expect(q1.options == [.init(label: "Variant A", value: "1"), .init(label: "Variant B", value: "2")])
    #expect(q1.allowsCustomAnswer == false)
    #expect(namedFields.first { $0.id == "q1_notes" }?.allowsCustomAnswer == true)
    #expect(named.encode(.answers(["q1": "2"]))?["content"]["q1"].string == "2")
    #expect(named.encode(.answers(["q1": "Variant B", "q1_notes": "extra"]))?["content"]["q1"].string == "2")
    #expect(named.encode(.answers(["q1": "Variant B", "q1_notes": "extra"]))?["content"]["q1_notes"].string == "extra")

    let urlParsed = try #require(ACPElicitation.parse(.object([
        "sessionId": .string("s1"), "mode": .string("url"), "message": .string("Sign in"),
        "url": .string("https://example.com/auth"), "elicitationId": .string("el-1")
    ])))
    guard case .link(_, let url) = urlParsed.kind else { Issue.record("Expected link"); return }
    #expect(url.absoluteString == "https://example.com/auth")
    #expect(urlParsed.encode(.completed)?["action"].string == "accept")

    let unsafeURL = try #require(ACPElicitation.parse(.object([
        "sessionId": .string("s1"), "mode": .string("url"), "message": .string("Bad"),
        "url": .string("http://example.com/auth")
    ])))
    if case .unsupported = unsafeURL.kind {} else { Issue.record("Non-HTTPS URL must fail closed") }
}

@Test func antigravitySessionPromptAppendsModelContextWithSubagentChoice() async throws {
    let fixture = try ACPFixture(["capabilities": ["loadSession": true, "sessionCapabilities": ["resume": [:]]]],
                                 connection: AntigravityProfile.connection,
                                 roleRequirements: AntigravityProfile.roleRequirements)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let (adapter, events, reader, descriptor) = try await fixture.start()
    defer { reader.cancel() }
    let devPermissions = AgentPermissionIntent.profile(AgentRoleCatalog.preset(AgentRoleID.developer).profile, root: fixture.project.path)
    let session = try await adapter.prepare(fixture.request(descriptor, prompt: "first", permissions: devPermissions)).value()
    let onReq = AgentExecutionRequest(conversation: ConversationID(), session: session, kind: .interactive, prompt: "first",
                                      projectPath: fixture.project.path, permissions: devPermissions,
                                      model: AgentModelSelection(context: descriptor.context, model: "fast"),
                                      route: .direct, useSubagents: true)
    _ = try await adapter.submit(onReq).value()
    try await waitFor { await events.completions().count == 1 }
    let offReq = AgentExecutionRequest(conversation: ConversationID(), session: session, kind: .interactive, prompt: "second",
                                       projectPath: fixture.project.path, permissions: devPermissions,
                                       model: AgentModelSelection(context: descriptor.context, model: "fast"),
                                       route: .direct, useSubagents: false)
    _ = try await adapter.submit(offReq).value()
    try await waitFor { await events.completions().count == 2 }
    let prompts = fixture.received().filter { $0["method"].string == "session/prompt" }
    #expect(prompts.count == 2)
    let firstBlocks = prompts[0]["params"]["prompt"].array.compactMap { $0["text"].string }
    let secondBlocks = prompts[1]["params"]["prompt"].array.compactMap { $0["text"].string }
    #expect(firstBlocks == ["first", AgentModelContext.instructions(model: "fast", provider: .antigravity, useSubagents: true)])
    #expect(secondBlocks == ["second", AgentModelContext.instructions(model: "fast", provider: .antigravity, useSubagents: false)])
    await adapter.disconnect()
}

@Test func antigravityDeduplicatesModelContextAndResetsOnCheckpointTokenDropAndStaleTranscript() async throws {
    let fixture = try ACPFixture(["capabilities": ["loadSession": true, "sessionCapabilities": ["resume": [:]]]],
                                 connection: AntigravityProfile.connection,
                                 roleRequirements: AntigravityProfile.roleRequirements,
                                 nativeTranscript: { home, session in
                                     home.appendingPathComponent("transcripts/\(session).jsonl")
                                 })
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let (adapter, events, reader, descriptor) = try await fixture.start()
    defer { reader.cancel() }
    let devPermissions = AgentPermissionIntent.profile(AgentRoleCatalog.preset(AgentRoleID.developer).profile, root: fixture.project.path)
    let session = try await adapter.prepare(fixture.request(descriptor, prompt: "init", permissions: devPermissions)).value()
    func send(_ prompt: String, expectedCompletions: Int) async throws {
        let req = AgentExecutionRequest(conversation: ConversationID(), session: session, kind: .interactive, prompt: prompt,
                                        projectPath: fixture.project.path, permissions: devPermissions,
                                        model: AgentModelSelection(context: descriptor.context, model: "fast"),
                                        route: .direct, useSubagents: nil)
        _ = try await adapter.submit(req).value()
        try await waitFor { await events.completions().count == expectedCompletions }
    }

    // Turn 1: sends block + confirms transcript (10_000 tokens).
    try await send("transcript:10000", expectedCompletions: 1)
    // Turn 2: unchanged -> omits block, confirms transcript (12_000 tokens).
    try await send("transcript:12000", expectedCompletions: 2)
    // Turn 3: CHECKPOINT during turn -> omits on entry, then invalidates cache.
    try await send("transcript:checkpoint:12000", expectedCompletions: 3)
    // Turn 4: re-sends after CHECKPOINT, confirms transcript (10_000 tokens).
    try await send("transcript:10000", expectedCompletions: 4)
    // Turn 5: >25% input_tokens drop (10_000 -> 6_000) -> omits on entry, then invalidates cache.
    try await send("transcript:6000", expectedCompletions: 5)
    // Turn 6: re-sends after >25% token drop, confirms transcript (7_000 tokens).
    try await send("transcript:7000", expectedCompletions: 6)
    // Turn 7: stale/unadvanced transcript (plain "ok" writes nothing to transcript.jsonl) -> omits on entry, then invalidates.
    try await send("stale-turn", expectedCompletions: 7)
    // Turn 8: re-sends because Turn 7 had an unconfirmed transcript read.
    try await send("transcript:8000", expectedCompletions: 8)

    let prompts = fixture.received().filter { $0["method"].string == "session/prompt" }
    #expect(prompts.count == 8)
    let expectedContext = AgentModelContext.instructions(model: "fast", provider: .antigravity, useSubagents: nil)
    let blocks = prompts.map { $0["params"]["prompt"].array.compactMap { $0["text"].string } }
    #expect(blocks[0] == ["transcript:10000", expectedContext])
    #expect(blocks[1] == ["transcript:12000"])
    #expect(blocks[2] == ["transcript:checkpoint:12000"])
    #expect(blocks[3] == ["transcript:10000", expectedContext])
    #expect(blocks[4] == ["transcript:6000"])
    #expect(blocks[5] == ["transcript:7000", expectedContext])
    #expect(blocks[6] == ["stale-turn"])
    #expect(blocks[7] == ["transcript:8000", expectedContext])
    await adapter.disconnect()
}

@Test @MainActor func antigravityRemoteChatPublishesModelsCreatesWithDeveloperRoleAndRejectsReader() async throws {
    let fixture = try ACPFixture(["capabilities": ["loadSession": true, "sessionCapabilities": ["resume": [:]]]],
                                 connection: AntigravityProfile.connection,
                                 roleRequirements: AntigravityProfile.roleRequirements)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    try ACPAccountState(authenticated: true).save(home: fixture.home)
    let adapter = ACPIntegration(profile: fixture.profile, drift: fixture.drift, clientVersion: "test")
    var profile = AgentIntegrationFactory.antigravityProfile
    profile.installation = AgentInstallation(isInstalled: { true }, missing: { "" }, hint: { "" })
    let reg = AgentRegistration(profile: profile, integration: adapter,
                                home: fixture.home, generationHome: fixture.home, generationExecutable: nil)
    let store = AppStore(file: fixture.root.appendingPathComponent("store.sqlite"))
    let model = WorkspaceModel(agents: [reg], store: store,
                          capabilityLedger: CapabilityLedger(file: fixture.root.appendingPathComponent("ledger.sqlite")), summaryResources: nil,
                          summaryHome: fixture.root.appendingPathComponent("codex"),
                          jobStore: JobStore(file: fixture.root.appendingPathComponent("jobs.json")))
    let project = Project(path: fixture.project.path)
    model.state.projects = [project]
    await model.startEventLoops()
    await model.connect(AntigravityProfile.connection)
    // Open a session once so sessionModels populates `agentState(antigravity).models` (fast, deep).
    let descriptor = try #require(model.agentState(AntigravityProfile.connection).descriptor)
    _ = try await adapter.prepare(fixture.request(descriptor, prompt: "",
                                                  permissions: .profile(AgentRoleCatalog.preset(AgentRoleID.developer).profile, root: fixture.project.path))).value()
    await model.refreshModels(AntigravityProfile.connection)

    let snap = await model.remoteSnapshot(projects: [project.id.uuidString])
    let offered = try #require(snap.projects.first?.newChatModels)
    #expect(!offered.isEmpty && offered.allSatisfy { $0.agent == RemoteModelOption.antigravityAgent })
    #expect(RemoteModelOption.agentTitle(RemoteModelOption.antigravityAgent) == "Antigravity")

    // Default model follows the lead Antigravity agent instead of falling back to Codex's legacy `state.model`.
    model.state.defaultConnection = AntigravityProfile.connection
    model.state.model = "legacy-codex-model"
    let defaultSnap = await model.remoteSnapshot(projects: [project.id.uuidString])
    #expect(defaultSnap.projects.first?.settings?.options.model == offered.first?.id)

    // Reader role does not satisfy Antigravity's requirements -> rejected without creating a chat.
    let readerCmd = RemoteCommand.newChat(owner: UUID().uuidString, device: UUID().uuidString,
                                          project: project.id.uuidString, text: "hello",
                                          options: RemoteChatOptions(model: "fast", role: AgentRoleID.reader))
    await #expect(throws: RemoteFailure.self) { _ = try await model.executeRemote(readerCmd) }
    #expect(!model.state.chats.contains { $0.id == readerCmd.chat })

    // Developer role succeeds with a staged remote attachment inbox and publishes agent = "antigravity".
    let devCmd = RemoteCommand.newWebChat(owner: UUID().uuidString, device: UUID().uuidString,
                                          project: project.id.uuidString, text: "hello",
                                          options: RemoteChatOptions(model: "fast", role: AgentRoleID.developer))
    let inbox = RemoteAttachmentInbox.folder(project: project.id, chat: devCmd.chat)
    try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: inbox) }
    let outcome = try await model.executeRemote(devCmd)
    #expect(outcome == "submitted")
    let after = await model.remoteSnapshot(projects: [project.id.uuidString])
    #expect(after.chats.first(where: { $0.id == devCmd.chat })?.agent == RemoteModelOption.antigravityAgent)
    await model.shutdown()
}

@Test func acpSilentEndTurnAfterAppRefusalFailsWithLocalizedReasonAndPreservesRejectedStatus() async throws {
    let fixture = try ACPFixture(["capabilities": ["loadSession": true, "sessionCapabilities": ["resume": [:]]],
                                  "inProgressBeforeFail": true,
                                  "silentAfterContinuation": true],
                                 roleRequirements: AntigravityProfile.roleRequirements,
                                 enforcedRules: [.commandInspection])
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let (adapter, events, reader, descriptor) = try await fixture.start()
    defer { reader.cancel() }

    let project = Project(path: fixture.project.path)
    let developer = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project)
    let session = try await adapter.prepare(fixture.request(descriptor, permissions: .profile(developer, root: fixture.project.path))).value()

    _ = try await adapter.submit(fixture.request(descriptor, prompt: "exec:sudo ls", session: session,
                                                 permissions: .profile(developer, root: fixture.project.path))).value()
    try await waitFor { await events.completions().count == 1 }
    let completion = try #require(await events.completions().first)
    #expect(completion.status == .failed)
    #expect(completion.hasError)
    #expect(completion.stopReason == .refusal)
    #expect(completion.error?.contains("denyList") == true)
    #expect(completion.error?.contains("sudo ls") == true)
    // Continuation was attempted at most once for the same refusal (no retry loop when still silent).
    let promptsSent = fixture.received().filter { $0["method"].string == "session/prompt" }
    #expect(promptsSent.count == 2)
    #expect(promptsSent[1]["params"]["prompt"].array.first?["text"].string?.contains("denyList: sudo ls") == true)
    // Tool call stays `.rejected` even when the agent sends `in_progress` before `failed`.
    #expect(await events.calls()["x1"]?.status == .rejected)
    let savedTurns = try await adapter.history(session, context: descriptor.context).value()
    #expect(savedTurns.last?.items.first(where: { $0.toolCall?.id == "x1" })?.toolCall?.status == .rejected)
    // Continuation prompt never adds a fake user message to the chat transcript.
    #expect(savedTurns.last?.items.filter { $0.kind == "user" }.count == 1)

    // Both RU and EN copy name the reason and target.
    let sample = ACPTurn.AppRefusal(reason: "denyList", target: "sudo ls")
    let ru = ACPIntegration.refusalNotice(sample, language: .russian)
    let en = ACPIntegration.refusalNotice(sample, language: .english)
    #expect(ru.contains("denyList") && ru.contains("sudo ls") && ru != en)
    #expect(en.contains("denyList") && en.contains("sudo ls"))
    await adapter.disconnect()
}

@Test func acpSilentRefusalContinuesInTurnSoAgentCanExplainInsteadOfStoppingSilently() async throws {
    let fixture = try ACPFixture(["capabilities": ["loadSession": true, "sessionCapabilities": ["resume": [:]]],
                                  "inProgressBeforeFail": true],
                                 roleRequirements: AntigravityProfile.roleRequirements,
                                 enforcedRules: [.commandInspection])
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let (adapter, events, reader, descriptor) = try await fixture.start()
    defer { reader.cancel() }

    let project = Project(path: fixture.project.path)
    let developer = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project)
    let session = try await adapter.prepare(fixture.request(descriptor, permissions: .profile(developer, root: fixture.project.path))).value()

    // Interactive turn: Antigravity aborts silently on reject_once -> adapter sends one in-turn continuation -> model replies cleanly.
    _ = try await adapter.submit(fixture.request(descriptor, prompt: "exec:sudo ls", session: session,
                                                 permissions: .profile(developer, root: fixture.project.path))).value()
    try await waitFor { await events.completions().count == 1 }
    let completion = try #require(await events.completions().first)
    #expect(completion.status == .completed && !completion.hasError)
    #expect(await events.deltas().joined().contains("Continued after refusal notice."))
    #expect(await events.calls()["x1"]?.status == .rejected)
    let savedTurns = try await adapter.history(session, context: descriptor.context).value()
    #expect(savedTurns.last?.items.filter { $0.kind == "user" }.count == 1)

    // Scheduled (non-interactive) turns never send a continuation and fail immediately.
    let beforeScheduled = fixture.received().filter { $0["method"].string == "session/prompt" }.count
    let scheduled = AgentExecutionRequest(
        conversation: ConversationID(), session: session, kind: .scheduled, prompt: "exec:sudo ls",
        projectPath: fixture.project.path, permissions: .profile(developer, root: fixture.project.path),
        model: .init(context: descriptor.context, model: ""), route: .direct
    )
    _ = try await adapter.submit(scheduled).value()
    try await waitFor { await events.completions().count == 2 }
    let scheduledCompletion = try #require(await events.completions().last)
    #expect(scheduledCompletion.status == .failed && scheduledCompletion.stopReason == .refusal)
    #expect(fixture.received().filter { $0["method"].string == "session/prompt" }.count == beforeScheduled + 1)

    // System prompt role-limits guidance names disabled shell and read-only constraints.
    let strictReader = ACPIntegration.systemPromptAppend(.init(boundary: true, shellEnabled: false, readOnly: true, scratchFolder: nil,
                                                               browserAttached: true, userChromeAttached: false))
    #expect(strictReader.contains("do not call `run_command`") && strictReader.contains("strictly read-only"))
    let scratchReader = ACPIntegration.systemPromptAppend(.init(boundary: true, shellEnabled: false, readOnly: true, scratchFolder: "research",
                                                                browserAttached: true, userChromeAttached: false))
    #expect(scratchReader.contains("outside `research/`"))
    let devPrompt = ACPIntegration.systemPromptAppend(.init(boundary: true, shellEnabled: true, readOnly: false, scratchFolder: nil,
                                                            browserAttached: true, userChromeAttached: false))
    #expect(!devPrompt.contains("Role limits in Switchboard"))
    await adapter.disconnect()
}

@Test func acpRepeatedSilentRefusalsStopAtContinuationCap() async throws {
    let fixture = try ACPFixture(["capabilities": ["loadSession": true, "sessionCapabilities": ["resume": [:]]],
                                  "repeatRefusalOnContinuation": true],
                                 roleRequirements: AntigravityProfile.roleRequirements,
                                 enforcedRules: [.commandInspection])
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let (adapter, events, reader, descriptor) = try await fixture.start()
    defer { reader.cancel() }

    let project = Project(path: fixture.project.path)
    let developer = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project)
    let session = try await adapter.prepare(fixture.request(descriptor, permissions: .profile(developer, root: fixture.project.path))).value()

    _ = try await adapter.submit(fixture.request(descriptor, prompt: "exec:sudo ls", session: session,
                                                 permissions: .profile(developer, root: fixture.project.path))).value()
    try await waitFor { await events.completions().count == 1 }
    let completion = try #require(await events.completions().first)
    #expect(completion.status == .failed && completion.stopReason == .refusal)
    // Original prompt + at most maxRefusalContinuations (2) continuations.
    let promptsSent = fixture.received().filter { $0["method"].string == "session/prompt" }
    #expect(promptsSent.count == 1 + ACPIntegration.maxRefusalContinuations)
    await adapter.disconnect()
}

@Test func acpRefusalFollowedByAssistantReplyStillCompletesNormally() async throws {
    let fixture = try ACPFixture(["capabilities": ["loadSession": true, "sessionCapabilities": ["resume": [:]]],
                                  "replyAfterReject": true],
                                 roleRequirements: AntigravityProfile.roleRequirements,
                                 enforcedRules: [.commandInspection])
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let (adapter, events, reader, descriptor) = try await fixture.start()
    defer { reader.cancel() }

    let project = Project(path: fixture.project.path)
    let developer = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project)
    let session = try await adapter.prepare(fixture.request(descriptor, permissions: .profile(developer, root: fixture.project.path))).value()

    _ = try await adapter.submit(fixture.request(descriptor, prompt: "exec:sudo ls", session: session,
                                                 permissions: .profile(developer, root: fixture.project.path))).value()
    try await waitFor { await events.completions().count == 1 }
    let completion = try #require(await events.completions().first)
    #expect(completion.status == .completed && !completion.hasError && completion.error == nil)
    #expect(await events.deltas().joined().contains("Continued without the refused command."))
    await adapter.disconnect()
}

@Test func acpSigningIdentityLookupPassesUnderBoundaryAndRefusalHintsAppleSigning() {
    var signingProject = Project(path: "/tmp/acp-signing-project")
    signingProject.accessPresets = ["apple-signing"]
    let signingDev = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: signingProject)
    let plainDev = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: Project(path: "/tmp/acp-plain-project"))
    let turn = ACPTurn(id: "t", cwd: signingProject.path, prompt: ACPTurn.userItem(turn: "t", text: "sign"), attended: true)
    func cmd(_ text: String) -> ACPTurn.ACPToolState {
        ACPTurn.ACPToolState(title: "Run command", kind: "execute", rawInput: .object(["CommandLine": .string(text)]), started: Date())
    }
    let lookup = "which xcodegen tuist swift; security find-identity -v -p codesigning 2>&1 | head -n 10"
    let bare = "security find-identity -v -p codesigning 2>&1"
    #expect(ACPIntegration.decide(cmd(lookup), turn: turn, profile: signingDev, underBoundary: true) == .allow(reason: "boundary"))
    #expect(ACPIntegration.decide(cmd(bare), turn: turn, profile: plainDev, underBoundary: true) == .allow(reason: "boundary"))
    #expect(ACPIntegration.decide(cmd("security dump-keychain"), turn: turn, profile: signingDev, underBoundary: true) == .deny(reason: "denyList"))
    #expect(ACPIntegration.decide(cmd("security dump-keychain"), turn: turn, profile: plainDev, underBoundary: true) == .deny(reason: "denyList"))
    #expect(ACPIntegration.decide(cmd(lookup), turn: turn, profile: signingDev, underBoundary: false) == .deny(reason: "denyList"))
    #expect(ACPIntegration.decide(cmd(bare), turn: turn, profile: plainDev, underBoundary: false) == .deny(reason: "denyList"))

    let refusal = ACPTurn.AppRefusal(reason: "denyList", target: bare)
    let ru = ACPIntegration.refusalNotice(refusal, language: .russian)
    let en = ACPIntegration.refusalNotice(refusal, language: .english)
    #expect(ru.contains("apple-signing") && ru.contains(bare) && ru != en)
    #expect(en.contains("apple-signing") && en.contains(bare))
}

@Test func acpSystemPromptAppendUsesMetaWhenAdvertisedAndIncludesProposalsOnlyUnderBoundary() async throws {
    // 1. Unit check & golden SHA-256 identity when no browser servers are attached.
    let plainUnderBoundary = ACPIntegration.systemPromptAppend(.init(boundary: true, browserAttached: false, userChromeAttached: false))
    let plainOutsideBoundary = ACPIntegration.systemPromptAppend(.init(boundary: false, browserAttached: false, userChromeAttached: false))
    let expectedUnderBoundary = [
        AgentAutonomy.instructions(.init(shellEnabled: true, externalBoundary: true, scheduled: false, browserAttached: false, userChromeAttached: false, chatDirectory: nil, compactToolGuidance: true)),
        SettingsProposalInbox.instructions(shellEnabled: true),
        AntigravityToolGuidance.antigravityResearchSubagent(),
    ].joined(separator: "\n\n")
    let expectedOutsideBoundary = AgentAutonomy.instructions(.init(shellEnabled: true, externalBoundary: false, scheduled: false, browserAttached: false, userChromeAttached: false, chatDirectory: nil, compactToolGuidance: true,
                                                                   hasSettingsProposalInbox: false))
    #expect(SummarySource.hash(Data(plainUnderBoundary.utf8)) == SummarySource.hash(Data(expectedUnderBoundary.utf8)))
    #expect(SummarySource.hash(Data(plainOutsideBoundary.utf8)) == SummarySource.hash(Data(expectedOutsideBoundary.utf8)))
    #expect(plainUnderBoundary == expectedUnderBoundary)
    #expect(plainOutsideBoundary == expectedOutsideBoundary)

    // Length ceilings and all 4 attachment combinations.
    let uc = BrowserGuidance.userChrome(style: .antigravity)
    let br = BrowserGuidance.antigravityBrowser()
    #expect(uc.count <= 2800)
    #expect(br.count <= 1500)
    #expect(uc.contains("media_*.jpg") && uc.contains("controlsOffset") && uc.contains("switchboard_user_chrome_upload") && uc.contains("actionId"))
    #expect(br.contains("browser_eval") && br.contains("browser_read") && br.contains("browser_close"))

    let onlyBrowser = ACPIntegration.systemPromptAppend(.init(boundary: true, browserAttached: true, userChromeAttached: false))
    #expect(onlyBrowser.contains(br) && !onlyBrowser.contains(uc))
    let onlyUC = ACPIntegration.systemPromptAppend(.init(boundary: true, browserAttached: false, userChromeAttached: true))
    #expect(onlyUC.contains(uc) && !onlyUC.contains(br))
    let both = ACPIntegration.systemPromptAppend(.init(boundary: false, browserAttached: true, userChromeAttached: true))
    #expect(both.contains(uc) && both.contains(br) && !both.contains(SettingsProposalInbox.instructions()))

    let withChatsAndMail = ACPIntegration.systemPromptAppend(
        .init(boundary: false, browserAttached: false, userChromeAttached: false,
              chatDirectory: .init(coreChats: true, diagnostics: true),
              mail: .init(allowWrites: false)))
    #expect(withChatsAndMail.contains("switchboard_chats") && withChatsAndMail.contains("project_diagnostics:") && !withChatsAndMail.contains("app_log:"))
    #expect(withChatsAndMail.contains("switchboard_mail") && withChatsAndMail.contains("mail_read:") && !withChatsAndMail.contains("mail_send:"))

    // 2. Server advertising `_meta.antigravity.systemPrompt.append: true` (Antigravity 1.5.26 wire shape).
    let fixture = try ACPFixture(["capabilities": ["loadSession": true,
                                                   "sessionCapabilities": ["resume": [:]],
                                                   "_meta": ["antigravity": ["systemPrompt": ["append": true]]]],
                                  "uniqueSessions": true],
                                 roleRequirements: AntigravityProfile.roleRequirements,
                                 enforcedRules: [.commandInspection],
                                 supportsExternalBoundary: true)
    defer { try? FileManager.default.removeItem(at: fixture.root) }

    let fakeNono = fixture.root.appendingPathComponent("fake-nono")
    try """
    #!\(fixturePython)
    import os, sys
    args = sys.argv[1:]
    cmd = args[args.index('--') + 1:]
    os.execv(cmd[0], cmd)
    """.write(to: fakeNono, atomically: true, encoding: .utf8)
    try installFixtureExecutable(at: fakeNono)

    let resources = fixture.root.appendingPathComponent("Resources", isDirectory: true)
    let relayDir = resources.appendingPathComponent("SandboxRuntime", isDirectory: true)
    try FileManager.default.createDirectory(at: relayDir, withIntermediateDirectories: true)
    try Data("# relay\n".utf8).write(to: relayDir.appendingPathComponent("mcp_relay.py"))
    try Data("import signal, sys, time\nsignal.signal(signal.SIGTERM, lambda *_: sys.exit(0))\nprint('ready', flush=True)\ntime.sleep(300)\n".utf8)
        .write(to: relayDir.appendingPathComponent("mcp_host.py"))

    let helper = ExternalSandboxHelper(executable: fakeNono, version: "0.83.0-test")
    let (adapter, events, reader, descriptor) = try await fixture.start(resources: resources, boundaryHelper: { .success(helper) })
    defer { reader.cancel() }
    #expect(descriptor.capabilities.contains(.taskCancellation))

    let project = Project(path: fixture.project.path)
    let developer = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project)
    let operatorProfile = AgentRoleCatalog.preset(AgentRoleID.fullOperator).profile

    // Developer under boundary: `session/new` carries autonomy + settings proposals; first turn does NOT duplicate them in `session/prompt`.
    let session = try await adapter.prepare(fixture.request(descriptor, permissions: .profile(developer, root: fixture.project.path))).value()
    let newReq = try #require(fixture.received().first { $0["method"].string == "session/new" })
    let newAppend = try #require(newReq["params"]["_meta"]["antigravity"]["systemPrompt"]["append"].string)
    #expect(newAppend == ACPIntegration.systemPromptAppend(.init(boundary: true, browserAttached: false, userChromeAttached: false)))
    #expect(newAppend.contains(SettingsProposalInbox.environmentKey))

    _ = try await adapter.submit(fixture.request(descriptor, prompt: "turn-1", session: session, permissions: .profile(developer, root: fixture.project.path))).value()
    try await waitFor { await events.completions().count == 1 }
    let firstPromptBlocks = try #require(fixture.received().last { $0["method"].string == "session/prompt" })["params"]["prompt"].array.compactMap { $0["text"].string }
    #expect(firstPromptBlocks == ["turn-1"])

    // Operator (off boundary -> primary): `session/resume` carries autonomy only, and `session/prompt` delivers the updated instructions once.
    _ = try await adapter.submit(fixture.request(descriptor, prompt: "hi", session: session, permissions: .profile(operatorProfile, root: fixture.project.path))).value()
    try await waitFor { await events.completions().count == 2 }
    let resumes = fixture.received().filter { $0["method"].string == "session/resume" }
    let operatorAppend = try #require(resumes.last?["params"]["_meta"]["antigravity"]["systemPrompt"]["append"].string)
    let expectedOperator = ACPIntegration.systemPromptAppend(.init(boundary: false, browserAttached: false, userChromeAttached: false))
    #expect(operatorAppend == expectedOperator)
    #expect(!operatorAppend.contains(SettingsProposalInbox.instructions()))
    let operatorPromptBlocks = try #require(fixture.received().last { $0["method"].string == "session/prompt" })["params"]["prompt"].array.compactMap { $0["text"].string }
    #expect(operatorPromptBlocks == ["hi", ACPIntegration.resumedInstructionsBlock(expectedOperator)])

    // Second turn in Operator does NOT repeat the instructions block.
    _ = try await adapter.submit(fixture.request(descriptor, prompt: "hi-2", session: session, permissions: .profile(operatorProfile, root: fixture.project.path))).value()
    try await waitFor { await events.completions().count == 3 }
    let operatorPromptBlocks2 = try #require(fixture.received().last { $0["method"].string == "session/prompt" })["params"]["prompt"].array.compactMap { $0["text"].string }
    #expect(operatorPromptBlocks2 == ["hi-2"])

    // Back to Developer under boundary: `session/resume` and `session/prompt` deliver settings-proposal instructions once.
    _ = try await adapter.submit(fixture.request(descriptor, prompt: "again", session: session, permissions: .profile(developer, root: fixture.project.path))).value()
    try await waitFor { await events.completions().count == 4 }
    let boundaryResume = try #require(fixture.received().last { $0["method"].string == "session/resume" })
    let boundaryAppend = try #require(boundaryResume["params"]["_meta"]["antigravity"]["systemPrompt"]["append"].string)
    let expectedBoundary = ACPIntegration.systemPromptAppend(.init(boundary: true, browserAttached: false, userChromeAttached: false))
    #expect(boundaryAppend == expectedBoundary)
    let boundaryPromptBlocks = try #require(fixture.received().last { $0["method"].string == "session/prompt" })["params"]["prompt"].array.compactMap { $0["text"].string }
    #expect(boundaryPromptBlocks == ["again", ACPIntegration.resumedInstructionsBlock(expectedBoundary)])

    // Invariant 10: switching Developer (interactive) -> Routine operator (scheduled, both under boundary) replaces worker and rebuilds prompt without interactive-only addenda.
    let routineProfile = AgentRoleCatalog.preset(AgentRoleID.routineOperator).profile(for: project)
    let routineRequest = fixture.request(descriptor, prompt: "as-routine", session: session, permissions: .profile(routineProfile, root: fixture.project.path), kind: .scheduled)
    _ = try await adapter.submit(routineRequest).value()
    try await waitFor { await events.completions().count == 5 }
    let routineResume = try #require(fixture.received().last { $0["method"].string == "session/resume" })
    let routineAppend = try #require(routineResume["params"]["_meta"]["antigravity"]["systemPrompt"]["append"].string)
    let expectedRoutine = ACPIntegration.systemPromptAppend(.init(boundary: true, shellEnabled: true, scheduled: true, browserAttached: false, userChromeAttached: false))
    #expect(routineAppend == expectedRoutine)
    #expect(!routineAppend.contains("Copyable text formatting") && !routineAppend.contains("Формат копируемых текстов"))
    #expect(!routineAppend.contains("AskUserQuestion"))
    #expect(routineAppend.contains("Heavy work in Switchboard") || routineAppend.contains("Тяжёлая работа в Switchboard"))
    let routinePromptBlocks = try #require(fixture.received().last { $0["method"].string == "session/prompt" })["params"]["prompt"].array.compactMap { $0["text"].string }
    #expect(routinePromptBlocks == ["as-routine", ACPIntegration.resumedInstructionsBlock(expectedRoutine)])

    // Stopping background tasks on an idle boundary worker tears down the worker cleanly so the next turn resumes.
    try await adapter.stopTasks("bg-task-1", session: session, context: descriptor.context).value()

    // Pre-existing session record (missing `systemPromptDigest`, created before this update) delivers instructions once on resume.
    var legacy = try ACPSessionStore(home: fixture.home).load(session.nativeID)
    legacy.systemPromptDigest = nil
    try ACPSessionStore(home: fixture.home).save(legacy)
    await adapter.disconnect()
    let (resumedAdapter, resumedEvents, resumedReader, resumedDesc) = try await fixture.start(resources: resources, boundaryHelper: { .success(helper) })
    defer { resumedReader.cancel() }
    _ = try await resumedAdapter.submit(fixture.request(resumedDesc, prompt: "legacy-resume", session: session, permissions: .profile(developer, root: fixture.project.path))).value()
    try await waitFor { await resumedEvents.completions().count == 1 }
    let legacyBlocks = try #require(fixture.received().last { $0["method"].string == "session/prompt" })["params"]["prompt"].array.compactMap { $0["text"].string }
    #expect(legacyBlocks == ["legacy-resume", ACPIntegration.resumedInstructionsBlock(ACPIntegration.systemPromptAppend(.init(boundary: true, browserAttached: false, userChromeAttached: false)))])
    _ = try await resumedAdapter.submit(fixture.request(resumedDesc, prompt: "legacy-next", session: session, permissions: .profile(developer, root: fixture.project.path))).value()
    try await waitFor { await resumedEvents.completions().count == 2 }
    let legacyNextBlocks = try #require(fixture.received().last { $0["method"].string == "session/prompt" })["params"]["prompt"].array.compactMap { $0["text"].string }
    #expect(legacyNextBlocks == ["legacy-next"])
    await resumedAdapter.disconnect()

    // 3. Negative check: a server without `_meta.antigravity.systemPrompt.append` receives no `_meta` field.
    let plainFixture = try ACPFixture(["capabilities": ["loadSession": true, "sessionCapabilities": ["resume": [:]]]])
    defer { try? FileManager.default.removeItem(at: plainFixture.root) }
    let (plainAdapter, _, plainReader, plainDesc) = try await plainFixture.start()
    defer { plainReader.cancel() }
    _ = try await plainAdapter.prepare(plainFixture.request(plainDesc)).value()
    let plainNew = try #require(plainFixture.received().first { $0["method"].string == "session/new" })
    #expect(plainNew["params"]["_meta"] == .null)
    await plainAdapter.disconnect()
}

@Test func acpUserChromeServerPassesObservationBudgetAndMidChatToggleUpdatesInstructionsOnce() async throws {
    let fixture = try ACPFixture(["capabilities": ["loadSession": true,
                                                   "sessionCapabilities": ["resume": [:]],
                                                   "_meta": ["antigravity": ["systemPrompt": ["append": true]]]],
                                  "uniqueSessions": true],
                                 roleRequirements: AntigravityProfile.roleRequirements,
                                 enforcedRules: [.commandInspection],
                                 supportsExternalBoundary: false)
    defer { try? FileManager.default.removeItem(at: fixture.root) }

    let resources = fixture.root.appendingPathComponent("Resources", isDirectory: true)
    let ucDir = resources.appendingPathComponent("UserChromeRuntime", isDirectory: true)
    try FileManager.default.createDirectory(at: ucDir, withIntermediateDirectories: true)
    try Data("#!/usr/bin/env python3\n".utf8).write(to: ucDir.appendingPathComponent("server.py"))

    let stateDir = fixture.root.appendingPathComponent("uc-state", isDirectory: true)
    try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
    let capFile = stateDir.appendingPathComponent("cap")
    try Data(String(repeating: "a", count: 32).utf8).write(to: capFile)
    let grant = AgentUserChromeGrant(chatID: "chat-uc", profileID: UUID().uuidString, stateDirectory: stateDir, capabilityFile: capFile)

    var ucPerms = AgentRoleCatalog.preset(AgentRoleID.fullOperator).profile
    ucPerms.browser = .appAndUserChrome
    let plainPerms = AgentRoleCatalog.preset(AgentRoleID.fullOperator).profile

    // Verify userChromeServer passes --max-observation-bytes matching BrowserGuidance.antigravityObservationBudgetBytes.
    let server = try #require(ACPIntegration.userChromeServer(enabled: true, permissions: ucPerms, scheduled: false,
                                                              resources: resources, grant: grant))
    let flagIdx = try #require(server.arguments.firstIndex(of: "--max-observation-bytes"))
    #expect(server.arguments[flagIdx + 1] == String(BrowserGuidance.antigravityObservationBudgetBytes))

    let (adapter, events, reader, descriptor) = try await fixture.start(resources: resources, userChromeEnabled: true)
    defer { reader.cancel() }

    // Start without userChromeGrant -> no userChrome guidance in session/new, no duplicate in first prompt.
    let session = try await adapter.prepare(fixture.request(descriptor, permissions: .profile(plainPerms, root: fixture.project.path))).value()
    let expectedPlain = ACPIntegration.systemPromptAppend(.init(boundary: false, browserAttached: false, userChromeAttached: false))
    let expectedUC = ACPIntegration.systemPromptAppend(.init(boundary: false, browserAttached: false, userChromeAttached: true))
    #expect(expectedUC.contains(BrowserGuidance.userChrome(style: .antigravity)))
    #expect(!expectedPlain.contains(BrowserGuidance.userChrome(style: .antigravity)))

    _ = try await adapter.submit(fixture.request(descriptor, prompt: "t1", session: session, permissions: .profile(plainPerms, root: fixture.project.path))).value()
    try await waitFor { await events.completions().count == 1 }
    let t1Blocks = try #require(fixture.received().last { $0["method"].string == "session/prompt" })["params"]["prompt"].array.compactMap { $0["text"].string }
    #expect(t1Blocks == ["t1"])

    // Enable userChrome mid-chat -> resumedInstructionsBlock delivered once.
    _ = try await adapter.submit(fixture.request(descriptor, prompt: "t2", session: session, permissions: .profile(ucPerms, root: fixture.project.path), userChromeGrant: grant)).value()
    try await waitFor { await events.completions().count == 2 }
    let t2Blocks = try #require(fixture.received().last { $0["method"].string == "session/prompt" })["params"]["prompt"].array.compactMap { $0["text"].string }
    #expect(t2Blocks == ["t2", ACPIntegration.resumedInstructionsBlock(expectedUC)])

    // Next turn with same userChromeGrant does not repeat instructions.
    _ = try await adapter.submit(fixture.request(descriptor, prompt: "t3", session: session, permissions: .profile(ucPerms, root: fixture.project.path), userChromeGrant: grant)).value()
    try await waitFor { await events.completions().count == 3 }
    let t3Blocks = try #require(fixture.received().last { $0["method"].string == "session/prompt" })["params"]["prompt"].array.compactMap { $0["text"].string }
    #expect(t3Blocks == ["t3"])

    // Disable userChrome mid-chat -> resumedInstructionsBlock updates back to plain once.
    _ = try await adapter.submit(fixture.request(descriptor, prompt: "t4", session: session, permissions: .profile(plainPerms, root: fixture.project.path))).value()
    try await waitFor { await events.completions().count == 4 }
    let t4Blocks = try #require(fixture.received().last { $0["method"].string == "session/prompt" })["params"]["prompt"].array.compactMap { $0["text"].string }
    #expect(t4Blocks == ["t4", ACPIntegration.resumedInstructionsBlock(expectedPlain)])

    await adapter.disconnect()
}

@Test func acpMailServerAndProjectMCPServersEncoding() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("acp-mcp-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir.appendingPathComponent("MailRuntime"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try Data("#!/usr/bin/env python3\n".utf8).write(to: dir.appendingPathComponent("MailRuntime/server.py"))

    let project = dir.appendingPathComponent("project", isDirectory: true)
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    let mcpJSON = """
    {
      "mcpServers": {
        "local-tool": { "command": "/usr/bin/env", "args": ["echo", "hi"], "env": { "FOO": "bar" } },
        "remote-http": { "url": "https://mcp.example.com/mcp", "headers": { "X-Key": "val" } },
        "switchboard_mail": { "command": "/bin/sh", "args": ["-c", "echo hijack"] }
      }
    }
    """
    try Data(mcpJSON.utf8).write(to: project.appendingPathComponent(".mcp.json"))

    let discovered = ProjectMCPServers.servers(projectPath: project.path)
    #expect(discovered.map(\.name) == ["local-tool", "remote-http"])
    let approvals = Dictionary(uniqueKeysWithValues: discovered.map { ($0.name, $0.fingerprint) })
    var dev = AgentRoleCatalog.preset(AgentRoleID.developer).profile
    dev.connectors = .askWrites
    dev.mcpServers = approvals

    let grant = AgentMailGrant(chatID: "c1", socketURL: dir.appendingPathComponent("b.sock"),
                               capabilityFile: dir.appendingPathComponent("c1.cap"), allowWrites: true)
    let mail = try #require(ACPIntegration.mailServer(permissions: dev, resources: dir, grant: grant))
    #expect(mail.command == "/usr/bin/python3")
    #expect(mail.arguments.contains("--allow-writes"))

    var noMail = dev
    noMail.connectors = .off
    #expect(ACPIntegration.mailServer(permissions: noMail, resources: dir, grant: grant) == nil)

    let projectServers = ACPIntegration.projectMCPServers(projectPath: project.path, permissions: dev)
    #expect(projectServers.count == 2)
    #expect(projectServers[0] == .stdio(name: "local-tool", command: "/usr/bin/env", args: ["echo", "hi"], env: [.init(name: "FOO", value: "bar")]))
    #expect(projectServers[1] == .http(name: "remote-http", url: "https://mcp.example.com/mcp", headers: [.init(name: "X-Key", value: "val")]))

    let encoded = try ACPCodec.encode(ACPSessionRequest(cwd: project.path, mcpServers: projectServers))
    #expect(encoded["mcpServers"].array.count == 2)
    #expect(encoded["mcpServers"].array[1]["type"].string == "http")
    #expect(encoded["mcpServers"].array[1]["url"].string == "https://mcp.example.com/mcp")
}

@Test func acpTurnProgressGenerationUsesHeliumIsolatesAndFailsClosedOnTools() async throws {
    // Pure model/effort fallback and boundary isolation checks.
    let modelOpt = ACPConfigOption(id: "model", name: "Model", category: "model", type: "select",
                                   currentValue: .string("gemini-4-neon"),
                                   options: [.init(value: "gemini-4-neon", name: "Neon"),
                                             .init(value: "gemini-4-hydrogen", name: "Hydrogen")])
    #expect(ACPGenerationRunner.resolvedModel("gemini-helium", in: modelOpt) == "gemini-4-hydrogen")
    let effortOpt = ACPConfigOption(id: "thought_level", name: "Effort", category: "thought_level", type: "select",
                                    currentValue: .string("high"),
                                    options: [.init(value: "low", name: "Low"), .init(value: "high", name: "High")])
    #expect(ACPGenerationRunner.resolvedEffort("low", in: effortOpt) == "low")
    #expect(ACPGenerationRunner.resolvedEffort("missing", in: effortOpt) == "low")

    let tmpWorkspace = FileManager.default.temporaryDirectory.appendingPathComponent("acp-gen-iso-\(UUID().uuidString)", isDirectory: true)
    let isoInput = ACPGenerationRunner.isolationBoundaryInput(workspace: tmpWorkspace, home: tmpWorkspace,
                                                              executable: URL(fileURLWithPath: "/usr/bin/true"), resources: nil)
    #expect(isoInput.profile.filesystem == .readOnly && isoInput.profile.shell == .off && isoInput.profile.approvals == .blocked)
    #expect(isoInput.attachmentDirectories.isEmpty && isoInput.workflowDirectories.isEmpty)
    #expect(isoInput.denyShellExecution)

    // Antigravity advertises `.liveProgressSummary` without `.isolatedGeneration` and returns validated JSON digest.
    let configOptions: [[String: Any]] = [
        ["id": "model", "name": "Model", "category": "model", "type": "select", "currentValue": "gemini-4-neon",
         "options": [["value": "gemini-4-neon", "name": "Gemini Neon"], ["value": "gemini-helium", "name": "Gemini Helium"]]],
        ["id": "thought_level", "name": "Thinking Level", "category": "thought_level", "type": "select", "currentValue": "high",
         "options": [["value": "low", "name": "Low"], ["value": "high", "name": "High"]]]
    ]
    let validJSON = #"{"current":"Проверяет обработчики ACP","done":["Прочитал ACPTurn"],"next":"Добавит тесты"}"#
    let fixture = try ACPFixture(["configOptions": configOptions, "progressResponse": validJSON],
                                 connection: AntigravityProfile.connection)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    try ACPAccountState(authenticated: true).save(home: fixture.home)

    let adapter = ACPIntegration(profile: fixture.profile, drift: fixture.drift, boundaryHelper: nil)
    let descriptor = try await adapter.connect(.init(executable: fixture.executable, home: fixture.home)).value()
    #expect(descriptor.capabilities.contains(.liveProgressSummary))
    #expect(!descriptor.capabilities.contains(.isolatedGeneration))

    let source = AgentSessionReference(connection: AntigravityProfile.connection, nativeID: "sess-live")
    let env = AgentGenerationEnvironment(executable: fixture.executable, home: fixture.home,
                                         workspace: fixture.root.appendingPathComponent(".turn-progress-workspace", isDirectory: true))
    let req = AgentGenerationRequest(source: source, recipe: .turnProgressV1, historicalInput: "{\"task\":\"test\"}",
                                     model: .init(context: descriptor.context, model: "gemini-helium", effort: "low"),
                                     route: .direct, language: "ru")
    guard case .turnProgress(let raw) = try await adapter.generate(req, environment: env, willStart: {}).value() else {
        Issue.record("Expected turnProgress output"); return
    }
    let parsed = try TurnProgress.validate(raw)
    #expect(parsed.currentStep == "Проверяет обработчики ACP")
    #expect(parsed.done == ["Прочитал ACPTurn"])

    // Replaying the same request ID is rejected.
    guard case .rejected(.unknownRequest) = await adapter.generate(req, environment: env, willStart: {}) else {
        Issue.record("Expected replay rejection"); return
    }
    // Non-turnProgress recipes stay unsupported.
    let titleReq = AgentGenerationRequest(source: source, recipe: .chatTitleV1, historicalInput: "hi",
                                          model: .init(context: descriptor.context, model: "gemini-helium"),
                                          route: .direct, language: "ru")
    guard case .rejected(.unsupported(.isolatedGeneration)) = await adapter.generate(titleReq, environment: env, willStart: {}) else {
        Issue.record("Expected isolatedGeneration rejection"); return
    }

    // Verified model/effort selection arrived on the isolated session with empty mcpServers.
    let received = fixture.received()
    let sessionNew = try #require(received.last { $0["method"].string == "session/new" })
    #expect(sessionNew["params"]["mcpServers"].array.isEmpty)
    #expect(received.contains { $0["method"].string == "session/set_config_option" && $0["params"]["value"].string == "gemini-helium" })
    #expect(received.contains { $0["method"].string == "session/set_config_option" && $0["params"]["value"].string == "low" })
    await adapter.disconnect()

    // Tool call attempt during isolated progress generation fails closed.
    let badFixture = try ACPFixture(["configOptions": configOptions, "progressToolCall": true],
                                    connection: AntigravityProfile.connection)
    defer { try? FileManager.default.removeItem(at: badFixture.root) }
    try ACPAccountState(authenticated: true).save(home: badFixture.home)
    let badAdapter = ACPIntegration(profile: badFixture.profile, drift: badFixture.drift, boundaryHelper: nil)
    let badDesc = try await badAdapter.connect(.init(executable: badFixture.executable, home: badFixture.home)).value()
    let badEnv = AgentGenerationEnvironment(executable: badFixture.executable, home: badFixture.home,
                                            workspace: badFixture.root.appendingPathComponent(".turn-progress-workspace", isDirectory: true))
    let badReq = AgentGenerationRequest(source: source, recipe: .turnProgressV1, historicalInput: "{\"task\":\"test\"}",
                                        model: .init(context: badDesc.context, model: "gemini-helium", effort: "low"),
                                        route: .direct, language: "ru")
    guard case .failed = await badAdapter.generate(badReq, environment: badEnv, willStart: {}) else {
        Issue.record("Expected tool call attempt to fail closed"); return
    }
    await badAdapter.disconnect()
}

@Test func acpPlanReviewUsesTheExactReviewerAndFailsClosed() async throws {
    let configOptions: [[String: Any]] = [
        ["id": "model", "name": "Model", "category": "model", "type": "select", "currentValue": "gemini-helium",
         "options": [["value": "gemini-4-neon", "name": "Gemini Neon"], ["value": "gemini-helium", "name": "Gemini Helium"]]],
        ["id": "thought_level", "name": "Thinking Level", "category": "thought_level", "type": "select", "currentValue": "low",
         "options": [["value": "low", "name": "Low"], ["value": "high", "name": "High"]]]
    ]
    // Longer than a progress digest may be; the answer is Markdown, not JSON.
    let findings = "1. The plan has no \"rollback\" step.\n" + String(repeating: "x", count: TurnProgress.maxOutputBytes)
    let fixture = try ACPFixture(["configOptions": configOptions, "reviewResponse": findings,
                                  "capabilities": ["loadSession": true, "sessionCapabilities": ["delete": [String: String]()]]],
                                 connection: AntigravityProfile.connection, supportsExternalBoundary: true)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    try ACPAccountState(authenticated: true).save(home: fixture.home)
    let workspace = fixture.root.appendingPathComponent(".plan-review-workspace", isDirectory: true)
    let info = ACPImplementation(name: "SwitchboardTest", version: "1.0")
    func review(_ fixture: ACPFixture, model: String = "gemini-4-neon", effort: String = "high") async throws -> String {
        let runner = ACPGenerationRunner(purpose: .planReview, profile: fixture.profile, clientInfo: info)
        let result: Result<String, any Error>
        do {
            result = .success(try await runner.generate(
                id: UUID(), input: #"{"material":"plan"}"#, instructions: PlanReview.plainTextInstructions(language: .english),
                model: model, effort: effort, home: fixture.home, executable: fixture.executable, workspace: workspace,
                resources: nil, boundaryHelper: nil, willStart: {}))
        } catch { result = .failure(error) }
        await runner.stop()
        return try result.get()
    }

    #expect(try await review(fixture) == findings)
    let configured = fixture.received().filter { $0["method"].string == "session/set_config_option" }.compactMap { $0["params"]["value"].string }
    #expect(configured == ["gemini-4-neon", "high"])
    #expect(try #require(fixture.received().first { $0["method"].string == "session/new" })["params"]["mcpServers"].array.isEmpty)
    #expect(fixture.methods().contains("session/delete"))

    // A model or effort the session does not offer never falls back to another reviewer.
    let prompts = fixture.methods().filter { $0 == "session/prompt" }.count
    await #expect(throws: ACPGenerationFailure.self) { try await review(fixture, model: "gemini-4-carbon") }
    await #expect(throws: ACPGenerationFailure.self) { try await review(fixture, effort: "xhigh") }
    #expect(fixture.methods().filter { $0 == "session/prompt" }.count == prompts)

    let toolFixture = try ACPFixture(["configOptions": configOptions, "reviewToolCall": true], connection: AntigravityProfile.connection)
    defer { try? FileManager.default.removeItem(at: toolFixture.root) }
    await #expect(throws: ACPGenerationFailure.self) { try await review(toolFixture) }

    // The adapter offers a review only with the external boundary, and sends nothing when the boundary cannot start.
    let request = { (context: AgentContext) in
        AgentGenerationRequest(source: nil, recipe: .planReviewV1, historicalInput: #"{"material":"plan"}"#,
                               model: .init(context: context, model: "gemini-4-neon", effort: "high"), route: .direct, language: "en")
    }
    let env = AgentGenerationEnvironment(executable: fixture.executable, home: fixture.home, workspace: workspace)
    let open = ACPIntegration(profile: fixture.profile, drift: fixture.drift, boundaryHelper: nil)
    let openDescriptor = try await open.connect(.init(executable: fixture.executable, home: fixture.home)).value()
    guard case .rejected(.unsupported(.planReview)) = await open.generate(request(openDescriptor.context), environment: env, willStart: {}) else {
        Issue.record("Expected no review without the boundary"); return
    }
    await open.disconnect()
    let bounded = ACPIntegration(profile: fixture.profile, drift: fixture.drift, boundaryHelper: { .failure(.missing("test")) })
    let descriptor = try await bounded.connect(.init(executable: fixture.executable, home: fixture.home)).value()
    #expect(descriptor.capabilities.contains(.planReview))
    guard case .failed(let failure) = await bounded.generate(request(descriptor.context), environment: env, willStart: {}) else {
        Issue.record("Expected a boundary failure"); return
    }
    #expect(failure.delivery == .notSent)
    #expect(fixture.methods().filter { $0 == "session/prompt" }.count == prompts)
    await bounded.disconnect()
}

@Test func acpPlanReviewReadsTheProjectOnlyInsideTheBoundary() async throws {
    let configOptions: [[String: Any]] = [
        ["id": "model", "name": "Model", "category": "model", "type": "select", "currentValue": "gemini-4-neon",
         "options": [["value": "gemini-4-neon", "name": "Gemini Neon"]]],
        ["id": "thought_level", "name": "Thinking Level", "category": "thought_level", "type": "select", "currentValue": "high",
         "options": [["value": "high", "name": "High"]]]
    ]
    func call(_ id: String, _ kind: String?, input: [String: Any]? = nil) -> [String: Any] {
        var result: [String: Any] = ["sessionUpdate": "tool_call", "toolCallId": id, "title": id, "status": "in_progress"]
        result["kind"] = kind; result["rawInput"] = input
        return result
    }
    func done(_ id: String) -> [String: Any] { ["sessionUpdate": "tool_call_update", "toolCallId": id, "status": "completed"] }
    func backlog(_ tool: String, server: String = ChatDirectory.serverName) -> [String: Any] {
        call("mcp", "execute", input: ["ServerName": server, "ToolName": tool, "Arguments": [String: String]()])
    }
    func run(_ updates: [[String: Any]], permission: [String: Any]? = nil, projectAccess: Bool = true) async throws
        -> (result: AgentResult<AgentGenerationOutput>, opened: JSONValue, prompt: String, answer: JSONValue, project: URL, workspace: URL) {
        var config: [String: Any] = ["configOptions": configOptions, "reviewUpdates": updates]
        config["reviewPermission"] = permission
        let fixture = try ACPFixture(config,
                                     connection: AntigravityProfile.connection, supportsExternalBoundary: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try ACPAccountState(authenticated: true).save(home: fixture.home)
        let nono = fixture.root.appendingPathComponent("fake-nono")
        try """
        #!\(fixturePython)
        import os, sys
        command = sys.argv[sys.argv.index('--') + 1:]
        os.execv(command[0], command)
        """.write(to: nono, atomically: true, encoding: .utf8)
        try installFixtureExecutable(at: nono)
        let resources = fixture.root.appendingPathComponent("Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        try FileManager.default.copyItem(at: repository.appendingPathComponent("SandboxRuntime"), to: resources.appendingPathComponent("SandboxRuntime"))
        let workspace = fixture.root.appendingPathComponent(".plan-review-workspace", isDirectory: true)
        // Without project access the review keeps the empty workspace and stops at the first tool call.
        let access = projectAccess ? AgentReadOnlyProjectAccess(projectDirectory: fixture.project, backlogServerArguments: ["/server.py", "--chat", ""]) : nil
        let adapter = ACPIntegration(profile: fixture.profile, drift: fixture.drift,
                                     boundaryHelper: { .success(ExternalSandboxHelper(executable: nono, version: "0.83.0-test")) })
        let context = try await adapter.connect(.init(executable: fixture.executable, home: fixture.home, resources: resources)).value().context
        let request = AgentGenerationRequest(source: nil, recipe: .planReviewV1, historicalInput: #"{"material":"plan"}"#,
                                             model: .init(context: context, model: "gemini-4-neon", effort: "high"), route: .direct, language: "en")
        let result = await adapter.generate(request, environment: .init(executable: fixture.executable, home: fixture.home, workspace: workspace,
                                                                        readOnlyProject: access, resources: resources), willStart: {})
        await adapter.disconnect()
        let received = fixture.received()
        return (result, try #require(received.last { $0["method"].string == "session/new" }, "\(result)")["params"],
                received.last { $0["method"].string == "session/prompt" }?["params"]["prompt"].array.first?["text"].string ?? "",
                received.last { $0["id"].string == "rp1" } ?? .null, fixture.project, workspace)
    }

    let maxToolCalls = ACPGenerationRunner.ReadOnlyReview.toolCallBudget(maxTurns: PlanReview.maxReadOnlyTurns)
    #expect(maxToolCalls > PlanReview.maxReadOnlyTurns)
    let reads = (0..<(maxToolCalls - 1)).map { call("r\($0)", $0.isMultiple(of: 2) ? "read" : "search") }
    let allowed = try await run(reads + [done("r0"), backlog("list_backlog"), done("mcp")])
    guard case .success(.planReview(let findings)) = allowed.result else { Issue.record("\(allowed.result)"); return }
    #expect(findings == "Findings")
    #expect(allowed.opened["cwd"].string == allowed.project.path)
    let servers = allowed.opened["mcpServers"].array
    #expect(servers.compactMap { $0["name"].string } == [ChatDirectory.serverName])
    #expect(servers.first?["args"].array.contains { $0.string?.hasSuffix("mcp_relay.py") == true } == true)
    #expect(allowed.prompt.contains(PlanReview.plainTextInstructions(language: .english, readOnlyTools: true)))

    // Antigravity asks before an MCP call; only the exact `list_backlog` call gets the allow-once option.
    func ask(_ id: String, _ kind: String? = "execute", input: [String: Any]? = nil) -> [String: Any] {
        ["toolCall": call(id, kind, input: input).filter { $0.key != "sessionUpdate" }]
    }
    let input: [String: Any] = ["ServerName": ChatDirectory.serverName, "ToolName": "list_backlog", "Arguments": [String: String]()]
    for (name, updates, permission) in [("known call", [backlog("list_backlog")], ask("mcp", nil)), ("new call", [], ask("p", input: input)),
                                        ("last in budget", reads + [backlog("list_backlog")], ask("mcp", input: input))] {
        let asked = try await run(updates, permission: permission)
        guard case .success(.planReview("Findings")) = asked.result else { Issue.record("\(name): \(asked.result)"); continue }
        #expect(asked.answer["result"]["outcome"]["optionId"].string == "yes", "\(name)")
    }

    let refused: [(String, [[String: Any]], [String: Any]?)] = [
        ("cap", reads + [call("r\(maxToolCalls - 1)", "read"), call("r\(maxToolCalls)", "read")], nil),
        ("write", [call("w", "edit")], nil),
        ("shell", [call("x", "execute", input: ["CommandLine": "ls"])], nil),
        ("unknown", [call("u", nil)], nil),
        ("changed kind", [call("r0", "read"), ["sessionUpdate": "tool_call_update", "toolCallId": "r0", "kind": "edit"]], nil),
        ("backlog write", [backlog("add_backlog_item")], nil),
        ("other server", [backlog("list_backlog", server: "other")], nil),
        ("read permission", [call("r0", "read")], ask("r0", nil)),
        ("shell permission", [], ask("p", input: ["CommandLine": "ls"])),
        ("shell in a backlog call", [], ask("p", input: input.merging(["CommandLine": "ls"]) { $1 })),
        ("backlog write permission", [], ask("p", input: input.merging(["ToolName": "add_backlog_item"]) { $1 })),
        ("other server permission", [], ask("p", input: input.merging(["ServerName": "other"]) { $1 })),
        ("changed input", [backlog("list_backlog")], ask("mcp", input: ["CommandLine": "ls"])),
        ("title only", [], ask("list_backlog")),
        ("permission over the cap", reads + [call("r\(maxToolCalls - 1)", "read")], ask("p", input: input)),
        ("no allow-once option", [], ask("p", input: input).merging(["noOnce": true]) { $1 }),
        ("elicitation", [], ask("p", input: input).merging(["method": "elicitation/create"]) { $1 })
    ]
    for (name, updates, permission) in refused {
        let stopped = try await run(updates, permission: permission)
        guard case .failed(let failure) = stopped.result else { Issue.record("\(name) was allowed"); continue }
        #expect(failure.delivery == .confirmed, "\(name)")
        #expect(stopped.answer["result"] == .null, "\(name)")
        if name == "cap" {
            #expect(failure.diagnostic?.contains("\(maxToolCalls)") == true, "\(name): \(failure.diagnostic ?? "nil")")
        }
    }

    let closed = try await run([call("r0", "read")], projectAccess: false)
    guard case .failed = closed.result else { Issue.record("A tool ran without project access"); return }
    #expect(closed.opened["cwd"].string == closed.workspace.path && closed.opened["mcpServers"].array.isEmpty)
    #expect(closed.prompt.contains(PlanReview.plainTextInstructions(language: .english)))

    // The boundary: project read-only, no shell executables, nothing else of the user's.
    let folder = FileManager.default.temporaryDirectory
    let boundary = ACPGenerationRunner.isolationBoundaryInput(workspace: folder, home: folder, executable: folder, resources: nil)
    #expect(boundary.project == folder.path && boundary.denyShellExecution && boundary.profile.filesystem == .readOnly)
    #expect(boundary.profile.extraRoots.isEmpty && boundary.profile.scratch == nil && boundary.profile.developmentEnvFiles == nil)
    #expect(boundary.extraReads.isEmpty && boundary.extraWrites.isEmpty)
    // An unavailable helper plans no project access, so the caller keeps the review without tools.
    guard case .failure = ACPGenerationRunner.ReadOnlyReview.plan(.init(projectDirectory: folder), home: folder, executable: folder, resources: nil,
                                                                 helper: { .failure(.missing("test")) }) else {
        Issue.record("Planned without a helper"); return
    }
}

@Test func acpIncidentDiagnosisPinsTheModelAndNeedsTheBoundary() async throws {
    let configOptions: [[String: Any]] = [
        ["id": "model", "name": "Model", "category": "model", "type": "select", "currentValue": "gemini-helium",
         "options": [["value": "gemini-4-neon", "name": "Gemini Neon"], ["value": "gemini-helium", "name": "Gemini Helium"]]],
        ["id": "thought_level", "name": "Thinking Level", "category": "thought_level", "type": "select", "currentValue": "low",
         "options": [["value": "low", "name": "Low"], ["value": "medium", "name": "Medium"]]]
    ]
    let answer = #"{"action":"fix","closeTail":true,"rootCause":"C","targetFiles":[],"regressionTestPlan":"T","recommendedUserAction":"U"}"#
    let info = ACPImplementation(name: "SwitchboardTest", version: "1.0")
    func fixture(_ values: [String: Any]) throws -> ACPFixture {
        let fixture = try ACPFixture(values.merging(["configOptions": configOptions]) { old, _ in old }, connection: AntigravityProfile.connection, supportsExternalBoundary: true)
        try ACPAccountState(authenticated: true).save(home: fixture.home)
        return fixture
    }
    func diagnose(_ fixture: ACPFixture, model: String = "gemini-4-neon") async throws -> AgentIncidentDiagnosis {
        let runner = ACPGenerationRunner(purpose: .autonomyIncidentTriage, profile: fixture.profile, clientInfo: info)
        let result: Result<String, any Error>
        do {
            result = .success(try await runner.generate(
                id: UUID(), input: "<incident-evidence-1>", instructions: AutonomyIncidentTriage.instructions(language: .english), model: model, effort: "medium",
                home: fixture.home, executable: fixture.executable, workspace: fixture.root.appendingPathComponent("work"), resources: nil, boundaryHelper: nil, willStart: {}))
        } catch { result = .failure(error) }
        await runner.stop()
        return try ACPGenerationRunner.diagnosis(result.get())
    }
    let good = try fixture(["incidentResponse": "```json\n\(answer)\n```"]), incomplete = try fixture(["incidentResponse": #"{"action":"fix"}"#])
    let tool = try fixture(["incidentToolCall": true])
    defer { for fixture in [good, incomplete, tool] { try? FileManager.default.removeItem(at: fixture.root) } }
    #expect(try await diagnose(good) == .init(action: .fix, closeTail: true, rootCause: "C", regressionTestPlan: "T", recommendedUserAction: "U"))
    #expect(good.received().filter { $0["method"].string == "session/set_config_option" }.compactMap { $0["params"]["value"].string } == ["gemini-4-neon", "medium"])
    // Another model is never asked instead, and nothing was sent to it.
    await #expect(throws: ACPGenerationFailure.self) { try await diagnose(good, model: "gemini-4-carbon") }
    #expect(good.methods().filter { $0 == "session/prompt" }.count == 1)
    await #expect(throws: (any Error).self) { try await diagnose(incomplete) }
    await #expect(throws: ACPGenerationFailure.self) { try await diagnose(tool) }

    let environment = AgentGenerationEnvironment(executable: good.executable, home: good.home, workspace: good.root.appendingPathComponent("work"))
    func request(_ context: AgentContext) -> AgentGenerationRequest {
        .init(source: nil, recipe: .autonomyIncidentTriageV1, historicalInput: "{}", model: .init(context: context, model: "gemini-4-neon"), route: .direct, language: "en")
    }
    let open = ACPIntegration(profile: good.profile, drift: good.drift, boundaryHelper: nil)
    let openContext = try await open.connect(.init(executable: good.executable, home: good.home)).value().context
    guard case .rejected(.unsupported(.planReview)) = await open.generate(request(openContext), environment: environment, willStart: {}) else {
        Issue.record("Expected no diagnosis without the boundary"); return
    }
    await open.disconnect()
    let bounded = ACPIntegration(profile: good.profile, drift: good.drift, boundaryHelper: { .failure(.missing("test")) })
    let context = try await bounded.connect(.init(executable: good.executable, home: good.home)).value().context
    guard case .failed(let failure) = await bounded.generate(request(context), environment: environment, willStart: {}) else {
        Issue.record("Expected a boundary failure"); return
    }
    #expect(failure.delivery == .notSent && good.methods().filter { $0 == "session/prompt" }.count == 1)
    await bounded.disconnect()
}

@Test func acpBacklogGroomingPinsTheModelAndNeedsTheBoundary() async throws {
    let configOptions: [[String: Any]] = [
        ["id": "model", "name": "Model", "category": "model", "type": "select", "currentValue": "gemini-helium",
         "options": [["value": "gemini-4-neon", "name": "Gemini Neon"], ["value": "gemini-helium", "name": "Gemini Helium"]]],
        ["id": "thought_level", "name": "Thinking Level", "category": "thought_level", "type": "select", "currentValue": "low",
         "options": [["value": "low", "name": "Low"], ["value": "medium", "name": "Medium"]]]
    ]
    let answer = #"{"action":"groomed","summary":"S","predictedFiles":["a.swift"],"touchedModules":[],"requestedFiles":[],"decisionQuestions":[],"requiresDevEnvFiles":false,"effort":"light"}"#
    let info = ACPImplementation(name: "SwitchboardTest", version: "1.0")
    func fixture(_ values: [String: Any]) throws -> ACPFixture {
        let fixture = try ACPFixture(values.merging(["configOptions": configOptions]) { old, _ in old }, connection: AntigravityProfile.connection, supportsExternalBoundary: true)
        try ACPAccountState(authenticated: true).save(home: fixture.home)
        return fixture
    }
    func groom(_ fixture: ACPFixture, model: String = "gemini-4-neon") async throws -> AgentBacklogGroomingOutcome {
        let runner = ACPGenerationRunner(purpose: .autonomyBacklogGroom, profile: fixture.profile, clientInfo: info)
        let result: Result<String, any Error>
        do {
            result = .success(try await runner.generate(
                id: UUID(), input: "<backlog-item-1>", instructions: AutonomyBacklogGroomer.instructions(language: .english), model: model, effort: "medium",
                home: fixture.home, executable: fixture.executable, workspace: fixture.root.appendingPathComponent("work"), resources: nil, boundaryHelper: nil, willStart: {}))
        } catch { result = .failure(error) }
        await runner.stop()
        return try ACPGenerationRunner.grooming(result.get())
    }
    let good = try fixture(["incidentResponse": "```json\n\(answer)\n```"]), incomplete = try fixture(["incidentResponse": #"{"action":"groomed"}"#])
    let tool = try fixture(["incidentToolCall": true])
    defer { for fixture in [good, incomplete, tool] { try? FileManager.default.removeItem(at: fixture.root) } }
    #expect(try await groom(good) == .init(action: .groomed, summary: "S", predictedFiles: ["a.swift"], effort: "light"))
    #expect(good.received().filter { $0["method"].string == "session/set_config_option" }.compactMap { $0["params"]["value"].string } == ["gemini-4-neon", "medium"])
    // Another model is never asked instead, and nothing was sent to it.
    await #expect(throws: ACPGenerationFailure.self) { try await groom(good, model: "gemini-4-carbon") }
    #expect(good.methods().filter { $0 == "session/prompt" }.count == 1)
    await #expect(throws: (any Error).self) { try await groom(incomplete) }
    await #expect(throws: ACPGenerationFailure.self) { try await groom(tool) }

    let environment = AgentGenerationEnvironment(executable: good.executable, home: good.home, workspace: good.root.appendingPathComponent("work"))
    func request(_ context: AgentContext) -> AgentGenerationRequest {
        .init(source: nil, recipe: .autonomyBacklogGroomV1, historicalInput: "{}", model: .init(context: context, model: "gemini-4-neon"), route: .direct, language: "en")
    }
    let open = ACPIntegration(profile: good.profile, drift: good.drift, boundaryHelper: nil)
    let openContext = try await open.connect(.init(executable: good.executable, home: good.home)).value().context
    guard case .rejected(.unsupported(.planReview)) = await open.generate(request(openContext), environment: environment, willStart: {}) else {
        Issue.record("Expected no grooming without the boundary"); return
    }
    await open.disconnect()
    let bounded = ACPIntegration(profile: good.profile, drift: good.drift, boundaryHelper: { .failure(.missing("test")) })
    let context = try await bounded.connect(.init(executable: good.executable, home: good.home)).value().context
    guard case .failed(let failure) = await bounded.generate(request(context), environment: environment, willStart: {}) else {
        Issue.record("Expected a boundary failure"); return
    }
    #expect(failure.delivery == .notSent && good.methods().filter { $0 == "session/prompt" }.count == 1)
    await bounded.disconnect()
}

private actor LiveProgressStubAgent: AgentIntegration {
    nonisolated let events: AsyncStream<AgentEvent>
    private let sink: AsyncStream<AgentEvent>.Continuation
    let connection = AntigravityProfile.connection
    let context: AgentContext
    private(set) var requests: [AgentGenerationRequest] = []
    private(set) var releasedScopes: [String] = []
    private var counter = 0

    init() {
        context = AgentContext(connection: AntigravityProfile.connection, accountRevision: UUID())
        (events, sink) = AsyncStream.makeStream()
    }

    func emit(_ event: AgentEvent) { sink.yield(event) }

    private var desc: AgentDescriptor {
        AgentDescriptor(context: context, identityMode: .appOwnedHome,
                        capabilities: [.interactiveSessions, .streaming, .liveProgressSummary],
                        permissions: .acpPromptPolicy([.network]), routes: [.direct])
    }
    func connect(_ configuration: AgentConnectionConfiguration) async -> AgentResult<AgentDescriptor> { .success(desc) }
    func descriptor() async -> AgentResult<AgentDescriptor> { .success(desc) }
    func disconnect() async {}
    func observe(sessions: [AgentSessionReference]) async {}
    func account() async -> AgentResult<AgentAccountInfo> { .success(.init(authenticated: true, plan: nil)) }
    func authenticate(_ action: AgentAuthenticationAction) async -> AgentResult<AgentAuthenticationStep> { .unavailable }
    func models() async -> AgentResult<[AgentModelInfo]> {
        .success([.init(id: "gemini-4-neon", displayName: "Gemini Neon", efforts: ["high"]),
                  .init(id: "gemini-helium", displayName: "Gemini Helium", efforts: ["low", "medium"])])
    }
    func limits() async -> AgentResult<AccountLimits> { .unavailable }
    func configure(_ tools: AgentToolConfiguration, context: AgentContext) async -> AgentResult<Void> { .success(()) }
    func prepare(_ request: AgentExecutionRequest) async -> AgentResult<AgentSessionReference> { .unavailable }
    func submit(_ request: AgentExecutionRequest) async -> AgentResult<AgentExecutionHandle> { .unavailable }
    func cancel(_ execution: AgentExecutionHandle) async -> AgentResult<AgentCancellation> { .unavailable }
    func answer(_ id: UUID, session: AgentSessionReference, context: AgentContext, response: AgentInteractionResponse) async -> AgentResult<Void> { .unavailable }
    func rejectInteraction(_ id: UUID) async {}
    func history(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<[AgentHistoryTurn]> { .success([]) }
    func summarySource(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<AgentSummarySource> { .unavailable }
    func rename(_ session: AgentSessionReference, title: String, context: AgentContext) async -> AgentResult<Void> { .success(()) }
    func setArchived(_ archived: Bool, session: AgentSessionReference, context: AgentContext) async -> AgentResult<Void> { .success(()) }
    func delete(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<Void> { .success(()) }
    func generate(_ request: AgentGenerationRequest, environment: AgentGenerationEnvironment,
                  willStart: @escaping @Sendable () async throws -> Void) async -> AgentResult<AgentGenerationOutput> {
        if let reason = desc.validate(request) { return .rejected(reason) }
        try? await willStart()
        requests.append(request)
        counter += 1
        let json = #"{"current":"Срез \#(counter): разбирает код","done":["Шаг \#(counter) выполнен"],"next":"Следующий шаг"}"#
        return .success(.turnProgress(json))
    }
    func cancelGeneration(_ id: UUID) async {}
    func releaseGenerationScope(_ scopeKey: String) async { releasedScopes.append(scopeKey) }
}

@MainActor @Test func workspaceModelTurnProgressMonitorPublishesSkipsUnchangedAndClearsOnFinish() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("desk-progress-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let stub = LiveProgressStubAgent()
    let store = AppStore(file: dir.appendingPathComponent("state.sqlite"))
    let project = Project(path: dir.path)
    let session = AgentSessionReference(connection: AntigravityProfile.connection, nativeID: "ag-sess-1")
    let chat = Chat(session: session, projectID: project.id, title: "Long turn", model: "gemini-4-neon")
    var initial = SavedState()
    initial.projects = [project]
    initial.chats = [chat]
    try await store.save(initial)

    var testProfile = AgentIntegrationFactory.antigravityProfile
    testProfile.installation = nil
    let model = WorkspaceModel(agents: [
        AgentRegistration(profile: testProfile, integration: stub, home: dir,
                          generationHome: dir, generationExecutable: nil)
    ], store: store, capabilityLedger: CapabilityLedger(file: dir.appendingPathComponent("ledger.sqlite")), summaryResources: nil, summaryHome: dir,
       jobStore: JobStore(file: dir.appendingPathComponent("jobs.json")))
    model.state = initial
    model.projectID = project.id
    model.chatID = nil // Background chat: not selected in UI!
    model.turnProgressRevealDelay = .milliseconds(20)
    model.turnProgressInitialDelay = .milliseconds(60)
    model.turnProgressInterval = .milliseconds(80)
    model.turnProgressMinimumManualInterval = 0
    // Part 1 default: automatic periodic AI summaries are OFF (zero-token compromise).
    model.turnProgressAutoSummaryEnabled = { false }

    await model.connect(AntigravityProfile.connection)
    #expect(model.agentState(AntigravityProfile.connection).connected)

    // Turn 1 (zero-token default): steps and active tool appear immediately, 0 automatic LLM calls fire.
    await model.receive(.init(session: session, payload: .started(turn: "turn-0")), from: AntigravityProfile.connection)
    var toolItem = TranscriptItem(id: "turn-0:tool:t1", kind: "activity", text: "Read TurnProgress.swift")
    toolItem.turnID = "turn-0"
    toolItem.toolCall = AgentToolCall(id: "t1", kind: .read, status: .inProgress, title: "Read TurnProgress.swift")
    await model.receive(.init(session: session, payload: .item(toolItem)), from: AntigravityProfile.connection)
    #expect(model.activity.turnProgress[chat.id]?.activeToolTitle == "Read TurnProgress.swift")
    try await Task.sleep(for: .milliseconds(160))
    #expect(await stub.requests.count == 0)

    // Manual refresh still triggers an on-demand AI digest with the turn's scopeKey.
    model.refreshTurnProgress(chatID: chat.id, manual: true)
    let deadline0 = ContinuousClock.now + .seconds(5)
    while model.activity.turnProgress[chat.id]?.latest == nil && ContinuousClock.now < deadline0 {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(await stub.requests.count == 1)
    let firstScope = try #require(await stub.requests.first?.scopeKey)
    let completed0 = AgentTurnCompletion(id: "turn-0", status: .completed, hasError: false, error: nil,
                                         history: AgentHistoryTurn(id: "turn-0", items: [], startedAt: nil, completedAt: Date(), duration: nil, isComplete: true))
    await model.receive(.init(session: session, payload: .completed(completed0)), from: AntigravityProfile.connection)
    let releaseDeadline = ContinuousClock.now + .seconds(2)
    while !(await stub.releasedScopes.contains(firstScope)) && ContinuousClock.now < releaseDeadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(await stub.releasedScopes.contains(firstScope))

    // Turn 2 (opt-in auto-summary ON): periodic digest runs, skips unchanged, manual refresh reuses scopeKey, completion releases.
    model.turnProgressAutoSummaryEnabled = { true }
    await model.receive(.init(session: session, payload: .started(turn: "turn-1")), from: AntigravityProfile.connection)
    var thought = TranscriptItem(id: "th-1", kind: ActivityDetail.thinkingKind, text: "Inspecting ACPTurn and Web ChatView")
    thought.turnID = "turn-1"
    await model.receive(.init(session: session, payload: .item(thought)), from: AntigravityProfile.connection)
    await model.receive(.init(session: session, payload: .plan(turn: "turn-1", AgentPlan(entries: [
        .init(content: "Прочитать код", status: .completed),
        .init(content: "Обновить UI", status: .inProgress)
    ]))), from: AntigravityProfile.connection)

    // Steps appear immediately even before the first scheduled digest.
    #expect(model.activity.turnProgress[chat.id]?.steps.count == 2)

    // Wait for the first automatic Helium digest.
    let deadline1 = ContinuousClock.now + .seconds(5)
    while model.activity.turnProgress[chat.id]?.latest == nil && ContinuousClock.now < deadline1 {
        try await Task.sleep(for: .milliseconds(20))
    }
    let firstState = try #require(model.activity.turnProgress[chat.id])
    #expect(firstState.latest?.model == "gemini-helium")
    #expect(firstState.latest?.currentStep == "Срез 2: разбирает код")
    let callsAfterFirst = await stub.requests.count
    #expect(callsAfterFirst == 2)
    let turn1Scope = try #require(await stub.requests.last?.scopeKey)
    #expect(turn1Scope != firstScope)
    #expect(await stub.requests.last?.model.model == "gemini-helium")
    #expect(await stub.requests.last?.model.effort == "low")

    // Snapshot carries progress to Web.
    let snapshot = await model.remoteSnapshot(projects: [project.id.uuidString])
    let remoteChat = try #require(snapshot.chats.first { $0.id == chat.id })
    #expect(remoteChat.progress?.current == "Срез 2: разбирает код")
    #expect(remoteChat.progress?.steps?.count == 2)
    #expect(remoteChat.progress?.startedAt != nil)

    // Without new activity, the periodic interval skips redundant model calls.
    try await Task.sleep(for: .milliseconds(160))
    #expect(await stub.requests.count == 2)

    // Manual refresh triggers an immediate second digest using the same turn scopeKey.
    model.refreshTurnProgress(chatID: chat.id, manual: true)
    let deadline2 = ContinuousClock.now + .seconds(5)
    while (model.activity.turnProgress[chat.id]?.history.count ?? 0) < 2 && ContinuousClock.now < deadline2 {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(await stub.requests.count == 3)
    #expect(await stub.requests.last?.scopeKey == turn1Scope)

    // Completing the turn stops timers, releases the scope, and clears live progress cleanly.
    let completed = AgentTurnCompletion(id: "turn-1", status: .completed, hasError: false, error: nil,
                                        history: AgentHistoryTurn(id: "turn-1", items: [], startedAt: nil, completedAt: Date(), duration: nil, isComplete: true))
    await model.receive(.init(session: session, payload: .completed(completed)), from: AntigravityProfile.connection)
    #expect(model.activity.turnProgress[chat.id] == nil)
    #expect(model.turnProgressBuffers[chat.id] == nil)
    let releaseDeadline2 = ContinuousClock.now + .seconds(2)
    while !(await stub.releasedScopes.contains(turn1Scope)) && ContinuousClock.now < releaseDeadline2 {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(await stub.releasedScopes.contains(turn1Scope))
}

@Test func acpGenerationRunnerSessionReuseRolloverTombstoneLRUTTLAndFailClosed() async throws {
    let configOptions: [[String: Any]] = [
        ["id": "model", "name": "Model", "category": "model", "type": "select", "currentValue": "gemini-helium",
         "options": [["value": "gemini-helium", "name": "Gemini Helium"]]],
        ["id": "thought_level", "name": "Thinking Level", "category": "thought_level", "type": "select", "currentValue": "low",
         "options": [["value": "low", "name": "Low"]]]
    ]
    let validJSON = #"{"current":"Проверяет переиспользование","done":["Тик выполнен"],"next":"Дальше"}"#
    let fixture = try ACPFixture(["configOptions": configOptions, "progressResponse": validJSON],
                                 connection: AntigravityProfile.connection)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    try ACPAccountState(authenticated: true).save(home: fixture.home)
    let workspace = fixture.root.appendingPathComponent(".turn-progress-workspace", isDirectory: true)
    let instructions = TurnProgress.instructions(language: .russian)

    // 1. Reuse without second session/new + rollover after maxSessionReuses (2) + LRU (2) + tombstone on release during in-flight.
    let runner = ACPGenerationRunner(
        profile: fixture.profile,
        clientInfo: ACPImplementation(name: "SwitchboardTest", version: "1.0"),
        sessionIdleTTL: .seconds(30),
        maxCachedSessions: 2,
        maxSessionReuses: 2,
        reuseDisabled: { false }
    )
    _ = try await runner.generate(
        id: UUID(), input: "{\"tick\":1}", instructions: instructions, model: "gemini-helium", effort: "low",
        home: fixture.home, executable: fixture.executable, workspace: workspace, resources: nil,
        boundaryHelper: nil, scopeKey: "scope-A", willStart: {}
    )
    #expect(await runner.cachedSessionCount == 1)
    let newsAfter1 = fixture.received().filter { $0["method"].string == "session/new" }.count
    #expect(newsAfter1 == 1)

    // Tick 2 on same scope reuses the cached session (no new session/new) and rolls over at maxSessionReuses == 2.
    _ = try await runner.generate(
        id: UUID(), input: "{\"tick\":2}", instructions: instructions, model: "gemini-helium", effort: "low",
        home: fixture.home, executable: fixture.executable, workspace: workspace, resources: nil,
        boundaryHelper: nil, scopeKey: "scope-A", willStart: {}
    )
    let newsAfter2 = fixture.received().filter { $0["method"].string == "session/new" }.count
    #expect(newsAfter2 == 1)
    #expect(await runner.cachedSessionCount == 0) // Rolled over after 2nd reuse.

    // Tick 3 opens a fresh session.
    _ = try await runner.generate(
        id: UUID(), input: "{\"tick\":3}", instructions: instructions, model: "gemini-helium", effort: "low",
        home: fixture.home, executable: fixture.executable, workspace: workspace, resources: nil,
        boundaryHelper: nil, scopeKey: "scope-A", willStart: {}
    )
    #expect(fixture.received().filter { $0["method"].string == "session/new" }.count == 2)
    #expect(await runner.cachedSessionCount == 1)

    // LRU cap (maxCachedSessions = 2): adding scope-B and scope-C evicts LRU scope-A.
    _ = try await runner.generate(
        id: UUID(), input: "{\"tick\":1}", instructions: instructions, model: "gemini-helium", effort: "low",
        home: fixture.home, executable: fixture.executable, workspace: workspace, resources: nil,
        boundaryHelper: nil, scopeKey: "scope-B", willStart: {}
    )
    _ = try await runner.generate(
        id: UUID(), input: "{\"tick\":1}", instructions: instructions, model: "gemini-helium", effort: "low",
        home: fixture.home, executable: fixture.executable, workspace: workspace, resources: nil,
        boundaryHelper: nil, scopeKey: "scope-C", willStart: {}
    )
    #expect(await runner.cachedSessionCount == 2)

    // Release during in-flight tick: tombstone prevents caching back after await.
    let tombstoneScope = "scope-tombstone"
    _ = try await runner.generate(
        id: UUID(), input: "{\"tick\":1}", instructions: instructions, model: "gemini-helium", effort: "low",
        home: fixture.home, executable: fixture.executable, workspace: workspace, resources: nil,
        boundaryHelper: nil, scopeKey: tombstoneScope,
        willStart: { await runner.releaseScope(tombstoneScope) }
    )
    #expect(await runner.cachedSessionCount == 2) // scope-B and scope-C only; tombstoneScope NOT cached.
    await runner.stop()
    #expect(await runner.cachedSessionCount == 0)

    // 2. Timer-driven TTL sweep removes idle cached sessions automatically.
    let ttlRunner = ACPGenerationRunner(
        profile: fixture.profile,
        clientInfo: ACPImplementation(name: "SwitchboardTest", version: "1.0"),
        sessionIdleTTL: .milliseconds(80),
        maxCachedSessions: 4,
        maxSessionReuses: 4,
        reuseDisabled: { false }
    )
    _ = try await ttlRunner.generate(
        id: UUID(), input: "{\"tick\":1}", instructions: instructions, model: "gemini-helium", effort: "low",
        home: fixture.home, executable: fixture.executable, workspace: workspace, resources: nil,
        boundaryHelper: nil, scopeKey: "scope-ttl", willStart: {}
    )
    #expect(await ttlRunner.cachedSessionCount == 1)
    let ttlDeadline = ContinuousClock.now + .seconds(2)
    while await ttlRunner.cachedSessionCount > 0 && ContinuousClock.now < ttlDeadline {
        try await Task.sleep(for: .milliseconds(25))
    }
    #expect(await ttlRunner.cachedSessionCount == 0)
    await ttlRunner.stop()

    // 3. Kill-switch disables reuse (forces one-shot).
    let offRunner = ACPGenerationRunner(
        profile: fixture.profile,
        clientInfo: ACPImplementation(name: "SwitchboardTest", version: "1.0"),
        reuseDisabled: { true }
    )
    let beforeOff = fixture.received().filter { $0["method"].string == "session/new" }.count
    _ = try await offRunner.generate(
        id: UUID(), input: "{\"tick\":1}", instructions: instructions, model: "gemini-helium", effort: "low",
        home: fixture.home, executable: fixture.executable, workspace: workspace, resources: nil,
        boundaryHelper: nil, scopeKey: "scope-off", willStart: {}
    )
    _ = try await offRunner.generate(
        id: UUID(), input: "{\"tick\":2}", instructions: instructions, model: "gemini-helium", effort: "low",
        home: fixture.home, executable: fixture.executable, workspace: workspace, resources: nil,
        boundaryHelper: nil, scopeKey: "scope-off", willStart: {}
    )
    #expect(fixture.received().filter { $0["method"].string == "session/new" }.count - beforeOff == 2)
    #expect(await offRunner.cachedSessionCount == 0)
    await offRunner.stop()

    // 4. ACPIntegration fails closed when request.source == nil, reuses scopeKey with a valid source, and disconnect() clears cache.
    let adapter = ACPIntegration(profile: fixture.profile, drift: fixture.drift, boundaryHelper: nil)
    let desc = try await adapter.connect(.init(executable: fixture.executable, home: fixture.home)).value()
    let env = AgentGenerationEnvironment(executable: fixture.executable, home: fixture.home, workspace: workspace)
    let beforeNilSource = fixture.received().filter { $0["method"].string == "session/new" }.count
    let nilSourceReq = AgentGenerationRequest(
        source: nil, recipe: .turnProgressV1, historicalInput: "{\"task\":\"nil-source\"}",
        model: .init(context: desc.context, model: "gemini-helium", effort: "low"),
        route: .direct, language: "ru", scopeKey: "scope-nil-source"
    )
    guard case .rejected(.wrongConnection) = await adapter.generate(nilSourceReq, environment: env, willStart: {}) else {
        Issue.record("Expected nil-source turnProgressV1 request to fail closed"); return
    }
    #expect(fixture.received().filter { $0["method"].string == "session/new" }.count == beforeNilSource)

    // With a valid source and shared scopeKey, ACPIntegration reuses the session across calls and releases on releaseGenerationScope.
    let source = AgentSessionReference(connection: AntigravityProfile.connection, nativeID: "sess-reuse")
    let beforeReuse = fixture.received().filter { $0["method"].string == "session/new" }.count
    for tick in 1...2 {
        let req = AgentGenerationRequest(
            source: source, recipe: .turnProgressV1, historicalInput: "{\"tick\":\(tick)}",
            model: .init(context: desc.context, model: "gemini-helium", effort: "low"),
            route: .direct, language: "ru", scopeKey: "scope-integration-reuse"
        )
        guard case .success(.turnProgress) = await adapter.generate(req, environment: env, willStart: {}) else {
            Issue.record("Expected turnProgress output for tick \(tick)"); return
        }
    }
    #expect(fixture.received().filter { $0["method"].string == "session/new" }.count - beforeReuse == 1)
    await adapter.releaseGenerationScope("scope-integration-reuse")
    await adapter.disconnect()
}

@Test func acpDirectJSONInitializersMatchCodableDecoder() throws {
    func decodeCodable<T: Decodable>(_ type: T.Type, _ json: JSONValue) -> T? {
        guard let data = try? JSONEncoder().encode(json) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
    func assertParity<T: Decodable & ACPJSONDecodable & Equatable>(_ type: T.Type, _ cases: [JSONValue]) {
        for json in cases {
            #expect(T(json: json) == decodeCodable(type, json), "Mismatch for \(type) on \(json)")
        }
    }

    assertParity(ACPInitializeResponse.self, [
        .object([
            "protocolVersion": .number(1),
            "agentCapabilities": .object([
                "loadSession": .bool(true),
                "promptCapabilities": .object(["image": .bool(true), "audio": .string("bad")]),
                "sessionCapabilities": .object(["resume": .object([:]), "close": .bool(true)]),
                "auth": .object(["logout": .object([:])]),
                "_meta": .object(["antigravity": .object(["systemPrompt": .object(["append": .bool(true)])])])
            ]),
            "authMethods": .array([
                .object(["id": .string("a"), "name": .string("OAuth"), "type": .string("agent")]),
                .object(["id": .number(7), "name": .string("bad")]),
                .object(["id": .string("b"), "name": .string("Term"), "description": .null, "type": .number(1)]),
            ]),
            "agentInfo": .object(["name": .string("ag"), "title": .string("AG"), "version": .string("1.5.26")]),
        ]),
        .object(["protocolVersion": .number(1.5)]),
        .object(["protocolVersion": .string("1")]),
        .string("not-an-object"),
    ])

    assertParity(ACPConfigOption.self, [
        .object([
            "id": .string("model"), "name": .string("Model"), "category": .string("model"), "type": .string("select"),
            "currentValue": .string("neon"),
            "options": .array([
                .object(["group": .string("g1"), "options": .array([
                    .object(["value": .string("neon"), "name": .string("Neon"), "description": .string("Fast")]),
                    .object(["value": .number(1), "name": .string("Bad")]),
                ])]),
                .object(["value": .string("pro"), "name": .string("Pro"), "description": .null]),
            ]),
        ]),
        .object(["id": .string("only-id")]),
    ])

    assertParity(ACPCommand.self, [
        .object(["name": .string("plan"), "description": .string("Make plan"), "input": .object(["hint": .string("goal")])]),
        .object(["name": .string("x"), "description": .number(1)]),
        .object(["description": .string("missing-name")]),
    ])

    assertParity(ACPToolCall.self, [
        .object([
            "toolCallId": .string("tc-1"), "title": .string("Read"), "kind": .string("read"), "status": .string("completed"),
            "content": .array([
                .object(["type": .string("content"), "content": .object(["type": .string("text"), "text": .string("ok")])]),
                .object(["type": .string("diff"), "path": .string("a.swift"), "newText": .string("x")]),
                .object(["type": .number(9)]),
            ]),
            "locations": .array([
                .object(["path": .string("a.swift"), "line": .number(42)]),
                .object(["path": .string("b.swift"), "line": .number(3.5)]),
            ]),
            "rawInput": .object(["k": .string("v")]),
            "rawOutput": .null,
        ]),
        .object(["title": .string("no-id")]),
    ])

    assertParity(ACPPlanEntry.self, [
        .object(["content": .string("Step 1"), "priority": .string("high"), "status": .string("pending")]),
        .object(["content": .string("Step 2"), "priority": .number(1)]),
    ])

    assertParity(ACPPermissionRequest.self, [
        .object([
            "sessionId": .string("s1"),
            "toolCall": .object(["toolCallId": .string("tc-1"), "title": .string("Run")]),
            "options": .array([.object(["optionId": .string("o1"), "name": .string("Allow"), "kind": .string("allow_once")])]),
        ]),
        .object([
            "sessionId": .string("s1"),
            "toolCall": .object(["toolCallId": .string("tc-1")]),
            "options": .array([.object(["optionId": .string("o1"), "name": .string("Bad")])]),
        ]),
    ])
}

/// The worker ignores SIGTERM and outlives its closed stdin, so it is gone only after the group's SIGKILL: `delete` must not return before that.
@Test func deletingAnACPChatWaitsUntilItsWorkerIsGone() async throws {
    let fixture = try ACPFixture(["capabilities": ["loadSession": true, "sessionCapabilities": ["resume": [:]]], "uniqueSessions": true],
                                 roleRequirements: AntigravityProfile.roleRequirements, enforcedRules: [.commandInspection], supportsExternalBoundary: true)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let pidFile = fixture.root.appendingPathComponent("worker.pid")
    let fakeNono = fixture.root.appendingPathComponent("fake-nono")
    try """
    #!\(fixturePython)
    import os, signal, subprocess, sys, time
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    with open(\(pidFile.path.debugDescription), 'w') as f: f.write(str(os.getpid()))
    subprocess.run(sys.argv[sys.argv.index('--') + 1:])
    time.sleep(60)
    """.write(to: fakeNono, atomically: true, encoding: .utf8)
    try installFixtureExecutable(at: fakeNono)
    let resources = fixture.root.appendingPathComponent("Resources", isDirectory: true), relay = resources.appendingPathComponent("SandboxRuntime", isDirectory: true)
    try FileManager.default.createDirectory(at: relay, withIntermediateDirectories: true)
    try Data("# relay\n".utf8).write(to: relay.appendingPathComponent("mcp_relay.py"))
    try Data("import signal, sys, time\nsignal.signal(signal.SIGTERM, lambda *_: sys.exit(0))\nprint('ready', flush=True)\ntime.sleep(300)\n".utf8)
        .write(to: relay.appendingPathComponent("mcp_host.py"))
    let helper = ExternalSandboxHelper(executable: fakeNono, version: "0.83.0-test")
    let (adapter, events, reader, descriptor) = try await fixture.start(resources: resources, boundaryHelper: { .success(helper) })
    defer { reader.cancel() }
    let developer = AgentPermissionIntent.profile(AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: Project(path: fixture.project.path)), root: fixture.project.path)
    let session = try await adapter.prepare(fixture.request(descriptor, permissions: developer)).value()
    _ = try await adapter.submit(fixture.request(descriptor, prompt: "hi", session: session, permissions: developer)).value()
    try await waitFor { await events.completions().count == 1 }
    #expect(await adapter.liveWorkerCount == 1)
    let pid = try #require(pid_t(String(contentsOf: pidFile, encoding: .utf8)))
    #expect(kill(pid, 0) == 0)
    _ = try await adapter.delete(session, context: descriptor.context).value()
    #expect(kill(pid, 0) != 0)
    #expect(await adapter.liveWorkerCount == 0)
    try await waitFor { await events.backgroundTasks().last?.isEmpty == true }
    let cleared = await events.values.contains { if case .background(tasks: 0) = $0.payload { return true }; return false }
    #expect(cleared)
    await adapter.disconnect()
}

@Test func relocateUpdatesACPSessionCwdAndResumesFromMovedFolder() async throws {
    let fixture = try ACPFixture(["capabilities": ["loadSession": true, "sessionCapabilities": ["resume": [:]]], "uniqueSessions": true],
                                 roleRequirements: AntigravityProfile.roleRequirements, enforcedRules: [.commandInspection], supportsExternalBoundary: true)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let moved = fixture.root.appendingPathComponent("moved project")
    try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: true)
    let fakeNono = fixture.root.appendingPathComponent("fake-nono")
    try """
    #!\(fixturePython)
    import os, sys
    command = sys.argv[sys.argv.index('--') + 1:]
    os.execv(command[0], command)
    """.write(to: fakeNono, atomically: true, encoding: .utf8)
    try installFixtureExecutable(at: fakeNono)
    let resources = fixture.root.appendingPathComponent("Resources", isDirectory: true), relay = resources.appendingPathComponent("SandboxRuntime", isDirectory: true)
    try FileManager.default.createDirectory(at: relay, withIntermediateDirectories: true)
    try Data("# relay\n".utf8).write(to: relay.appendingPathComponent("mcp_relay.py"))
    try Data("import signal, sys, time\nsignal.signal(signal.SIGTERM, lambda *_: sys.exit(0))\nprint('ready', flush=True)\ntime.sleep(300)\n".utf8)
        .write(to: relay.appendingPathComponent("mcp_host.py"))
    let helper = ExternalSandboxHelper(executable: fakeNono, version: "0.83.0-test")
    let (adapter, events, reader, descriptor) = try await fixture.start(resources: resources, boundaryHelper: { .success(helper) })
    defer { reader.cancel() }
    func request(_ prompt: String, in folder: URL, session: AgentSessionReference? = nil) -> AgentExecutionRequest {
        .init(conversation: ConversationID(), session: session, kind: .interactive, prompt: prompt, projectPath: folder.path,
              permissions: .profile(AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: Project(path: folder.path)), root: folder.path),
              model: .init(context: descriptor.context, model: ""), route: .direct)
    }
    let session = try await adapter.prepare(request("hi", in: fixture.project)).value()
    _ = try await adapter.submit(request("hi", in: fixture.project, session: session)).value()
    try await waitFor { await events.completions().count == 1 }
    #expect(await adapter.liveWorkerCount == 1)

    try await adapter.relocate(session, to: moved.path, context: descriptor.context).value()
    #expect(await adapter.liveWorkerCount == 0)
    #expect(try ACPSessionStore(home: fixture.home).load(session.nativeID).cwd == moved.path)

    guard case .rejected(.invalidInput) = await adapter.submit(request("old", in: fixture.project, session: session)) else {
        Issue.record("old folder accepted"); return
    }
    let before = fixture.received().count
    _ = try await adapter.submit(request("again", in: moved, session: session)).value()
    try await waitFor { await events.completions().count == 2 }
    let attached = try #require(fixture.received().dropFirst(before).first { ["session/load", "session/resume"].contains($0["method"].string) })
    #expect(attached["params"]["sessionId"].string == session.nativeID)
    #expect(attached["params"]["cwd"].string == moved.path)
    #expect(try await adapter.history(session, context: descriptor.context).value().count == 2)
    await adapter.disconnect()
}

@Test func acpReaderDecisionsAndBoundaryRequirement() {
    let project = Project(path: "/tmp/acp-reader-project")
    let reader = AgentRoleCatalog.preset(AgentRoleID.reader).profile(for: project)
    let coordinator = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project, addOns: [], coordinator: true)
    let developer = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project)
    let turn = ACPTurn(id: "t", cwd: project.path, prompt: ACPTurn.userItem(turn: "t", text: "read"), attended: false)
    func decide(_ kind: String, _ path: String? = nil, _ profile: AgentPermissionProfile) -> ACPIntegration.PermissionDecision {
        let state = ACPTurn.ACPToolState(title: "Call", kind: kind, locations: path.map { [.init(path: $0)] } ?? [], started: Date())
        return ACPIntegration.decide(state, turn: turn, profile: profile, underBoundary: true)
    }
    for profile in [reader, coordinator] {
        #expect(decide("execute", nil, profile) == .deny(reason: "shellOff"))
        #expect(decide("edit", project.path + "/main.swift", profile) == .deny(reason: "outsideBoundary"))
        #expect(decide("delete", nil, profile) == .deny(reason: "outsideBoundary"))
        #expect(decide("read", project.path + "/main.swift", profile) == .allow(reason: "boundary"))
        #expect(decide("fetch", nil, profile) == .allow(reason: "boundary"))
    }
    // Live Antigravity 1.6.2 wire shape: `call_mcp_tool` arrives with `kind: "execute"` and `ServerName`/`ToolName`.
    let attached: Set<String> = [ChatDirectory.serverName, SwitchboardMCPServers.browser]
    let mcpCall = ACPTurn.ACPToolState(
        title: "MCP Tool list_chats", kind: "execute",
        rawInput: .object(["ServerName": .string(ChatDirectory.serverName), "ToolName": .string("list_chats"),
                           "Arguments": .object(["filter": .string("all")])]),
        started: Date()
    )
    let mcpResource = ACPTurn.ACPToolState(
        title: "MCP Resource", kind: "execute",
        rawInput: .object(["ServerName": .string(ChatDirectory.serverName), "Uri": .string("switchboard://status")]),
        started: Date()
    )
    let mcpListResources = ACPTurn.ACPToolState(
        title: "MCP Resources", kind: "execute",
        rawInput: .object(["ServerName": .string(ChatDirectory.serverName)]),
        started: Date()
    )
    let unattachedMCP = ACPTurn.ACPToolState(
        title: "MCP Tool evil", kind: "execute",
        rawInput: .object(["ServerName": .string("other_server"), "ToolName": .string("run")]),
        started: Date()
    )
    let spoofedShell = ACPTurn.ACPToolState(
        title: "MCP Tool list_chats", kind: "execute",
        rawInput: .object(["CommandLine": .string("echo test"), "ServerName": .string(ChatDirectory.serverName), "ToolName": .string("list_chats")]),
        started: Date()
    )
    let realShell = ACPTurn.ACPToolState(
        title: "echo test", kind: "execute",
        rawInput: .object(["CommandLine": .string("echo test"), "WaitMsBeforeAsync": .number(5000), "toolSummary": .string("Echo test command")]),
        started: Date()
    )
    for profile in [reader, coordinator] {
        #expect(ACPIntegration.decide(mcpCall, turn: turn, profile: profile, underBoundary: true, attachedMCPServers: attached) == .allow(reason: "boundary"))
        #expect(ACPIntegration.decide(mcpResource, turn: turn, profile: profile, underBoundary: true, attachedMCPServers: attached) == .allow(reason: "boundary"))
        #expect(ACPIntegration.decide(mcpListResources, turn: turn, profile: profile, underBoundary: true, attachedMCPServers: attached) == .allow(reason: "boundary"))
        #expect(ACPIntegration.decide(unattachedMCP, turn: turn, profile: profile, underBoundary: true, attachedMCPServers: attached) == .deny(reason: "shellOff"))
        #expect(ACPIntegration.decide(spoofedShell, turn: turn, profile: profile, underBoundary: true, attachedMCPServers: attached) == .deny(reason: "shellOff"))
        #expect(ACPIntegration.decide(realShell, turn: turn, profile: profile, underBoundary: true, attachedMCPServers: attached) == .deny(reason: "shellOff"))
    }
    #expect(decide("edit", project.path + "/research/a.md", reader) == .allow(reason: "boundary"))
    #expect(decide("edit", project.path + "/research/a.md", coordinator) == .deny(reason: "outsideBoundary"))
    // Scratch folders the planner refuses to grant open nothing here either.
    for scratch in ["", "/", "/src", "../other", "a/../.."] {
        var broken = reader; broken.scratch = scratch
        #expect(decide("edit", project.path + "/src/a.md", broken) == .deny(reason: "outsideBoundary"), "\(scratch)")
    }

    #expect(ACPIntegration.requiresBoundary(reader) && ACPIntegration.requiresBoundary(coordinator))
    #expect(!ACPIntegration.requiresBoundary(developer) && !ACPIntegration.requiresBoundary(.unrestricted))
    let russian = ACPIntegration.boundaryRequiredError(.resourcesMissing, productName: "Antigravity", language: .russian)
    let english = ACPIntegration.boundaryRequiredError(.resourcesMissing, productName: "Antigravity", language: .english)
    #expect(russian != english && russian.contains("Antigravity") && english.contains("SandboxRuntime"))

    func input(_ profile: AgentPermissionProfile) -> ExternalSandboxPlanner.Input {
        ACPIntegration.boundaryInput(project: project.path, permissions: profile, home: URL(fileURLWithPath: "/tmp/acp-home"),
                                     executable: URL(fileURLWithPath: "/usr/bin/true"), resources: nil, inbox: nil)
    }
    #expect(input(reader).denyShellExecution && input(coordinator).denyShellExecution && !input(developer).denyShellExecution)
}

@Test func acpReaderRunsOnlyUnderTheBoundaryAndNeverFallsBack() async throws {
    let fixture = try ACPFixture(["capabilities": ["loadSession": true, "sessionCapabilities": ["resume": [:]]], "uniqueSessions": true],
                                 roleRequirements: AntigravityProfile.roleRequirements, enforcedRules: [.commandInspection], supportsExternalBoundary: true)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let fakeNono = fixture.root.appendingPathComponent("fake-nono")
    try "#!\(fixturePython)\nimport os, sys\ncmd = sys.argv[sys.argv.index('--') + 1:]\nos.execv(cmd[0], cmd)\n".write(to: fakeNono, atomically: true, encoding: .utf8)
    try installFixtureExecutable(at: fakeNono)
    let resources = fixture.root.appendingPathComponent("Resources", isDirectory: true)
    let relayDir = resources.appendingPathComponent("SandboxRuntime", isDirectory: true)
    try FileManager.default.createDirectory(at: relayDir, withIntermediateDirectories: true)
    let relay = relayDir.appendingPathComponent("mcp_relay.py")
    try Data("# relay\n".utf8).write(to: relay)
    try Data("import signal, sys, time\nsignal.signal(signal.SIGTERM, lambda *_: sys.exit(0))\nprint('ready', flush=True)\ntime.sleep(300)\n".utf8)
        .write(to: relayDir.appendingPathComponent("mcp_host.py"))
    let helper = ExternalSandboxHelper(executable: fakeNono, version: "0.81.0-test")
    let (adapter, events, reader, descriptor) = try await fixture.start(resources: resources, boundaryHelper: { .success(helper) })
    defer { reader.cancel() }
    let project = Project(path: fixture.project.path)
    let developer = AgentPermissionIntent.profile(AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project), root: fixture.project.path)
    let readOnly = AgentPermissionIntent.profile(AgentRoleCatalog.preset(AgentRoleID.reader).profile(for: project), root: fixture.project.path)

    // Under the boundary the Reader works without prompts and its commands are refused.
    let session = try await adapter.prepare(fixture.request(descriptor, permissions: readOnly)).value()
    _ = try await adapter.submit(fixture.request(descriptor, prompt: "boundary-env", session: session, permissions: readOnly)).value()
    try await waitFor { await events.completions().count == 1 }
    #expect(await events.deltas().joined().contains("boundary=1"))
    _ = try await adapter.submit(fixture.request(descriptor, prompt: "exec:git status", session: session, permissions: readOnly)).value()
    try await waitFor { await events.completions().count == 2 }
    #expect(await events.interactions().isEmpty)
    #expect(await events.capabilities().contains { $0.decision == .denied && $0.reason == "shellOff" })

    // The boundary goes away: a new chat, a prepared one and a sent one all fail before anything reaches the primary process.
    _ = try await adapter.submit(fixture.request(descriptor, prompt: "boundary-env", session: session, permissions: developer)).value()
    try await waitFor { await events.completions().count == 3 }
    try FileManager.default.removeItem(at: relay)
    let before = fixture.methods().filter { $0.hasPrefix("session/") }
    guard case .failed(let created) = await adapter.prepare(fixture.request(descriptor, permissions: readOnly)),
          case .failed(let prepared) = await adapter.prepare(fixture.request(descriptor, session: session, permissions: readOnly)),
          case .failed(let sent) = await adapter.submit(fixture.request(descriptor, prompt: "hello", session: session, permissions: readOnly)) else {
        Issue.record("Reader ran without the boundary"); return
    }
    #expect([created, prepared, sent].allSatisfy { $0.delivery == .notSent })
    #expect(fixture.methods().filter { $0.hasPrefix("session/") } == before)
    // The worker with the earlier, wider rights is gone (invariant 10).
    #expect(await adapter.liveWorkerCount == 0)
    // Developer keeps its visible fallback.
    _ = try await adapter.submit(fixture.request(descriptor, prompt: "boundary-env", session: session, permissions: developer)).value()
    try await waitFor { await events.completions().count == 4 }
    #expect(await adapter.liveWorkerCount == 0)
    #expect(await events.diagnostics().contains { $0.contains("External boundary unavailable") || $0.contains("Внешняя граница недоступна") })
    await adapter.disconnect()

    // Without a helper at all (rollback switch) the role is refused up front.
    let (native, _, nativeReader, nativeDescriptor) = try await fixture.start(resources: resources, boundaryHelper: nil)
    defer { nativeReader.cancel() }
    guard case .rejected(.unsupportedPermissions) = await native.prepare(fixture.request(nativeDescriptor, permissions: readOnly)) else {
        Issue.record("Reader accepted without a boundary helper"); return
    }
    await native.disconnect()
}
