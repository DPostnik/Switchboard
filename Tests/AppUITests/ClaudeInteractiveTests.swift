import Foundation
import Testing
import TestSupport
@testable import ClaudeAdapter
@testable import AppCore
@testable import AppUI

private actor ClaudeEvents {
    var values: [AgentEvent] = []
    func append(_ event: AgentEvent) { values.append(event) }
    func completion() -> AgentExecutionOutcome? {
        for event in values { if case .completed(let result) = event.payload { return result.status } }
        return nil
    }
    func completions() -> [AgentExecutionOutcome] {
        values.compactMap { if case .completed(let result) = $0.payload { return result.status }; return nil }
    }
    func completionCount() -> Int {
        values.filter { if case .completed = $0.payload { return true }; return false }.count
    }
    func usage() -> [(turn: String?, total: TokenCounters?, snapshot: UsageSnapshot)] {
        values.compactMap { if case .usage(let turn, let total, let snapshot) = $0.payload { return (turn, total, snapshot) }; return nil }
    }
    func statuses() -> [String?] {
        values.compactMap { if case .status(_, let text) = $0.payload { return .some(text) }; return nil }
    }
    func subagents() -> [[AgentSubagent]] {
        values.compactMap { if case .subagents(let list) = $0.payload { return list }; return nil }
    }
    func tasks() -> [[AgentBackgroundTask]] {
        values.compactMap { if case .backgroundTasks(let list) = $0.payload { return list }; return nil }
    }
    func background() -> [Int] {
        values.compactMap { if case .background(let tasks) = $0.payload { return tasks }; return nil }
    }
    func diagnostics() -> [String] {
        values.compactMap { if case .diagnostic(let text) = $0.payload { return text }; return nil }
    }
    func startedCount() -> Int {
        values.filter { if case .started = $0.payload { return true }; return false }.count
    }
    func interaction() -> AgentInteraction? {
        for event in values { if case .interaction(let request) = event.payload { return request } }
        return nil
    }
    func interactions() -> [AgentInteraction] {
        values.compactMap { if case .interaction(let request) = $0.payload { return request }; return nil }
    }
    func capabilities(includeLifecycle: Bool = false) -> [AgentCapabilityRecord] {
        values.compactMap {
            if case .capability(let record) = $0.payload,
               includeLifecycle || record.stage == nil || record.stage == .requested { return record }
            return nil
        }
    }
    func items() -> [TranscriptItem] {
        values.compactMap { if case .item(let item) = $0.payload { return item }; return nil }
    }
    func plans() -> [(turn: String?, plan: AgentPlan)] {
        values.compactMap { if case .plan(let turn, let plan) = $0.payload { return (turn, plan) }; return nil }
    }
    func commands() -> [[AgentCommand]] {
        values.compactMap { if case .commands(let list) = $0.payload { return list }; return nil }
    }
    func configOptions() -> [[AgentConfigOption]] {
        values.compactMap { if case .configOptions(let list) = $0.payload { return list }; return nil }
    }
    func stopReason() -> AgentStopReason? {
        for event in values { if case .completed(let result) = event.payload { return result.stopReason } }
        return nil
    }
}
private func interactiveFixture(_ root: URL) throws -> URL {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let executable = root.appendingPathComponent("claude.py")
    let script = #"""
    #!\#(fixturePython)
    import sys,os,json,pathlib,time,threading
    home=pathlib.Path(os.environ['CLAUDE_CONFIG_DIR'])
    \#(fixtureWriteHelpers)
    if '--version' in sys.argv:
        print('2.1.292 (Claude Code)'); sys.exit(0)
    if sys.argv[1:3] == ['auth','status']:
        if (home/'auth-delay').exists(): time.sleep(float((home/'auth-delay').read_text()))
        if (home/'invalid-auth').exists(): print('{}'); sys.exit(1)
        print(json.dumps({'loggedIn':True,'apiProvider':'firstParty','authMethod':'oauth','email':(home/'account').read_text() if (home/'account').exists() else 'fixture'})); sys.exit(0)
    if sys.argv[1:3] == ['auth','logout']: sys.exit(0)
    if '--json-schema' in sys.argv:
        a=sys.argv
        assert a[a.index('--tools')+1]=='' and '--no-session-persistence' in a and '--safe-mode' in a and '--disable-slash-commands' in a
        assert a[a.index('--setting-sources')+1]=='' and '--strict-mcp-config' in a and a[a.index('--mcp-config')+1]=='{"mcpServers":{}}'
        assert not any(k in a for k in ['--resume','--session-id','--append-system-prompt','--input-format'])
        assert not any(k in os.environ for k in ['ANTHROPIC_API_KEY','CLAUDE_CODE_OAUTH_TOKEN','ANTHROPIC_BASE_URL','BASH_ENV','NODE_OPTIONS'])
        text=sys.stdin.read()
        append('generated',json.dumps({'args':a,'cwd':os.getcwd(),'input':text})+'\n')
        mode=(home/'generation-mode').read_text() if (home/'generation-mode').exists() else 'success'
        if mode=='hang': time.sleep(30); sys.exit(1)
        props=json.loads(a[a.index('--json-schema')+1])['properties']
        if 'overview' in props:
            refs=[f['reference'] for f in json.loads(text.split('\n',1)[1])]
            value={'overview':'Fixture overview','activities':[{'goal':'Say hello','actions':['Greeted'],'outcome':'Done','unfinished':[],
                'reusableSteps':[],'variableInputs':[],'evidence':['missing/ref' if mode=='invalid' else refs[0]]}]}
        else: value={k:(v['enum'][0] if 'enum' in v else {'boolean':False,'array':[]}.get(v['type'],'Fixture '+k)) for k,v in props.items()}
        usage={'input_tokens':10,'cache_creation_input_tokens':20,'cache_read_input_tokens':70,'output_tokens':5}
        if mode=='error':
            print(json.dumps({'type':'result','subtype':'error_during_execution','is_error':True,'result':'boom','usage':usage,'permission_denials':[]})); sys.exit(1)
        print(json.dumps({'type':'result','subtype':'success','is_error':False,'result':json.dumps(value),'structured_output':value,'usage':usage,'permission_denials':[]})); sys.exit(0)
    browser='--mcp-config' in sys.argv and any(s in sys.argv[sys.argv.index('--mcp-config')+1] for s in ['switchboard_browser','switchboard_memory'])
    full=sys.argv[sys.argv.index('--permission-mode')+1]=='bypassPermissions'
    twice=False
    sandboxed=False
    late=False
    editor='--restricted' in sys.argv and sys.argv[sys.argv.index('--tools')+1]=='Read,Glob,Grep,Write,Edit,Skill'
    connectors='--strict-mcp-config' not in sys.argv
    assert ('--safe-mode' in sys.argv) == (not browser and not connectors) and '--setting-sources' in sys.argv
    # The editor and operator roles keep the old standard/full flags; scheduled operator turns run without connector approval rules.
    assert (not (full or editor)) or connectors == full
    launch_settings=json.loads(sys.argv[sys.argv.index('--settings')+1])
    assert launch_settings.get('crossSessionInbound') == 'refuse'
    assert not editor or {k:v for k,v in launch_settings.items() if k!='advisorModel'} == {'crossSessionInbound': 'refuse', 'cleanupPeriodDays': 90}
    assert '--append-system-prompt' in sys.argv
    assert len(sys.argv[sys.argv.index('--append-system-prompt')+1]) > 100
    assert sys.argv[sys.argv.index('--setting-sources')+1] == ''
    assert not any(k in os.environ for k in ['ANTHROPIC_API_KEY','CLAUDE_CODE_OAUTH_TOKEN','ANTHROPIC_BASE_URL','BASH_ENV','NODE_OPTIONS'])
    sid=sys.argv[sys.argv.index('--resume' if '--resume' in sys.argv else '--session-id')+1]
    def out(value): pause(); print(json.dumps(value),flush=True)
    def result(**extra): out({'type':'result','session_id':sid,'is_error':False,
        'usage':{'input_tokens':10,'cache_creation_input_tokens':20,'cache_read_input_tokens':70,'output_tokens':5},
        'modelUsage':{'claude-helper':{'contextWindow':5000,'inputTokens':1},'claude-test':{'contextWindow':1000,'inputTokens':10}},**extra})
    # Claude Code 2.1.292: a turn the CLI starts on a task notification names that origin in its result.
    notified={'origin':{'kind':'task-notification'}}
    # Recorded before the first frame: a test that saw any frame of this process sees its launch.
    append('launches',sid+'\n')
    out({'type':'system','subtype':'init','session_id':sid,'model':'claude-test'})
    def tasks(*ids): out({'type':'system','subtype':'background_tasks_changed','session_id':sid,'tasks':[{'task_id':i,'task_type':'local_agent'} for i in ids]})
    def woke():
        out({'type':'assistant','session_id':sid,'parent_tool_use_id':'call1','message':{'id':'sub-done','content':[{'type':'text','text':'sub-report'}]}})
        out({'type':'system','subtype':'task_notification','session_id':sid,'task_id':'b1','tool_use_id':'call1','status':'completed','summary':'sub-report','usage':{'total_tokens':120,'tool_uses':1}})
        tasks()
        out({'type':'system','subtype':'init','session_id':sid,'model':'claude-test'})
        out({'type':'assistant','session_id':sid,'message':{'id':'woke-'+sid,'content':[{'type':'text','text':'woke'}]}})
        result(**notified)
    def woke_idle():
        # The task ended before the turn did; the idle CLI then answers its notifications one turn at a time.
        for n in ['1','2']:
            time.sleep(0.3)
            out({'type':'system','subtype':'init','session_id':sid,'model':'claude-test'})
            out({'type':'assistant','session_id':sid,'message':{'id':'woke-'+n+'-'+sid,'content':[{'type':'text','text':'woke '+n}]}})
            if n=='1':
                # A request in that turn goes to the user; an unseen turn would refuse it as unattended.
                out({'type':'control_request','request_id':'woke-write','request':{'subtype':'can_use_tool','tool_name':'Write','input':{'file_path':'/outside-project/file','content':'x'}}})
                while not (home/'answer').exists(): time.sleep(0.05)
            result(**notified)
    for line in sys.stdin:
        value=json.loads(line)
        if value['type']=='control_request':
            append('controls',json.dumps({'request':value['request'],'pid':os.getpid()})+'\n')
            if value['request']['subtype']=='stop_task' and (home/'refuse-stop').exists():
                out({'type':'control_response','response':{'subtype':'error','request_id':value['request_id'],'error':'Task is busy'}}); continue
            if value['request']['subtype']=='get_task_output':
                out({'type':'control_response','response':{'subtype':'success','request_id':value['request_id'],
                     'response':{'output':'\x1b[32mready\x1b[0m on :3000\nbuilding 10%\rbuilding 100%\n','total_bytes':20000,'truncated':True}}}); continue
            if value['request']['subtype']=='apply_flag_settings' and (home/'refuse-flags').exists():
                out({'type':'control_response','response':{'subtype':'error','request_id':value['request_id'],'error':'Model switch blocked'}}); continue
            if value['request']['subtype']=='initialize' and (home/'own-turn').exists():
                # A resumed CLI runs a turn of its own (a notification about the previous process's tasks) before it answers.
                (home/'own-turn').unlink()
                out({'type':'system','subtype':'task_notification','session_id':sid,'task_id':'old','status':'stopped','summary':'old task'})
                out({'type':'system','subtype':'init','session_id':sid,'model':'claude-test'})
                out({'type':'assistant','session_id':sid,'message':{'id':'own-'+sid,'content':[{'type':'text','text':'No response requested.'}]}})
                result()
                time.sleep(0.5) # The real answer waits for MCP servers to start.
            out({'type':'control_response','response':{'subtype':'success','request_id':value['request_id'],'response':{}}})
            if value['request']['subtype']=='interrupt': result()
            # An idle real CLI may confirm a stop without any task event after it.
            if value['request']['subtype']=='stop_task' and not (home/'silent-stop').exists():
                out({'type':'system','subtype':'task_notification','session_id':sid,'task_id':value['request']['task_id'],'status':'stopped','summary':'stopped'})
                tasks()
        elif value['type']=='user':
            record=json.loads((home/'contextdesk-sessions'/(sid+'.json')).read_text())
            assert record['active'] and record['sent']
            content=value['message']['content']
            prompt=content[0]['text'] if isinstance(content,list) else content
            model_context=content[1]['text'] if isinstance(content,list) and len(content)>1 else ''
            append('submitted',json.dumps({'prompt':prompt,'model_context':model_context,'args':sys.argv,'pid':os.getpid(),'env':{k:os.environ[k] for k in ['MCP_TIMEOUT','MCP_TOOL_TIMEOUT','CLAUDE_CODE_DISABLE_CLAUDE_MDS','CLAUDE_CODE_EMIT_TOOL_USE_SUMMARIES','MCP_CONNECTION_NONBLOCKING'] if k in os.environ}})+'\n')
            if prompt=='broken': print('invalid-json',flush=True); continue
            if prompt=='notified':
                # A resumed CLI first answers a notification about the previous process's task, with the message still queued.
                def life(state): out({'type':'command_lifecycle','session_id':sid,'command_uuid':value['uuid'],'state':state,'uuid':'x-'+state})
                out({'type':'system','subtype':'task_notification','session_id':sid,'task_id':'old','status':'stopped','summary':'old task'})
                out({'type':'system','subtype':'init','session_id':sid,'model':'claude-test'})
                life('queued')
                out({'type':'assistant','session_id':sid,'message':{'id':'own-'+sid,'content':[{'type':'text','text':'No response requested.'}]}})
                result()
                life('started')
                out({'type':'system','subtype':'init','session_id':sid,'model':'claude-test'})
                out({'type':'assistant','session_id':sid,'message':{'id':'handled-'+sid,'content':[{'type':'text','text':'handled'}]}})
                life('completed')
                result()
                continue
            if prompt=='notified-unread':
                # Claude Code 2.1.292: the CLI's own turn ends before it reads the message; its result names its origin.
                def life(state): out({'type':'command_lifecycle','session_id':sid,'command_uuid':value['uuid'],'state':state,'uuid':'x-'+state})
                out({'type':'system','subtype':'task_notification','session_id':sid,'task_id':'old','status':'stopped','summary':'old task'})
                out({'type':'system','subtype':'init','session_id':sid,'model':'claude-test'})
                out({'type':'result','subtype':'success','session_id':sid,'is_error':False,'num_turns':0,'origin':{'kind':'task-notification'},
                     'usage':{'input_tokens':0,'cache_creation_input_tokens':0,'cache_read_input_tokens':0,'output_tokens':0}})
                life('queued'); life('started')
                out({'type':'system','subtype':'init','session_id':sid,'model':'claude-test'})
                out({'type':'assistant','session_id':sid,'message':{'id':'handled-'+sid,'content':[{'type':'text','text':'handled'}]}})
                result()
                life('completed')
                continue
            if prompt=='background-early':
                # A background command fails at once: it starts and ends inside the turn, so the result sees no tasks.
                tasks('s1')
                out({'type':'system','subtype':'task_started','session_id':sid,'task_id':'s1','tool_use_id':'bash-bg','description':'Build','task_type':'local_bash','is_backgrounded':True})
                out({'type':'system','subtype':'task_notification','session_id':sid,'task_id':'s1','tool_use_id':'bash-bg','status':'failed','summary':'Build failed'})
                tasks()
                out({'type':'assistant','session_id':sid,'message':{'id':'early-'+sid,'content':[{'type':'text','text':'building'}]}})
                result()
                threading.Thread(target=woke_idle).start()
                continue
            if prompt=='unknown': out({'type':'control_request','request_id':'unknown','request':{'subtype':'unexpected_action'}}); continue
            if prompt=='wait': continue
            if prompt=='background-shell':
                # Claude Code 2.1.292: a dev server left running in the background; the turn ends while it runs.
                out({'type':'assistant','session_id':sid,'message':{'id':'shell-'+sid,'content':[{'type':'tool_use','id':'bash-dev','name':'Bash',
                     'input':{'command':'npm run dev','description':'Start the dev server','run_in_background':True}}]}})
                out({'type':'system','subtype':'background_tasks_changed','session_id':sid,'tasks':[{'task_id':'s1','task_type':'local_bash','description':'Start the dev server'}]})
                out({'type':'system','subtype':'task_started','session_id':sid,'task_id':'s1','tool_use_id':'bash-dev','description':'Start the dev server','task_type':'local_bash','is_backgrounded':True})
                out({'type':'assistant','session_id':sid,'message':{'id':'shell-done-'+sid,'content':[{'type':'text','text':'started'}]}})
                result(); continue
            if prompt in ('background-shell-wait', 'background-shell-wait-no-level'):
                out({'type':'assistant','session_id':sid,'message':{'id':'shell-'+sid,'content':[{'type':'tool_use','id':'bash-dev','name':'Bash',
                     'input':{'command':'npm run dev','description':'Start the dev server','run_in_background':True}}]}})
                if prompt=='background-shell-wait':
                    out({'type':'system','subtype':'background_tasks_changed','session_id':sid,'tasks':[{'task_id':'s1','task_type':'local_bash','description':'Start the dev server'}]})
                out({'type':'system','subtype':'task_started','session_id':sid,'task_id':'s1','tool_use_id':'bash-dev','description':'Start the dev server','task_type':'local_bash','is_backgrounded':True})
                continue
            if prompt in ('background-subagent-wait', 'background-subagent-wait-no-level'):
                out({'type':'assistant','session_id':sid,'message':{'id':'agent-'+sid,'content':[{'type':'tool_use','id':'agent-bg','name':'Agent',
                     'input':{'description':'Build packages','subagent_type':'general-purpose','run_in_background':True,'prompt':'Build'}}]}})
                if prompt=='background-subagent-wait':
                    tasks('a1')
                out({'type':'system','subtype':'task_started','session_id':sid,'task_id':'a1','tool_use_id':'agent-bg','description':'Build packages','subagent_type':'general-purpose','task_type':'local_agent','is_backgrounded':True,'prompt':'Build'})
                continue
            if prompt=='limit':
                # Claude Code 2.1.292 on an exhausted plan: a rejected rate_limit_event, an API-error assistant message, an error result.
                out({'type':'rate_limit_event','session_id':sid,'uuid':'rl','rate_limit_info':{'status':'rejected','resetsAt':1791630000,'rateLimitType':'five_hour','overageStatus':'rejected','overageDisabledReason':'out_of_credits','isUsingOverage':False}})
                out({'type':'assistant','session_id':sid,'parent_tool_use_id':None,'error':'rate_limit','message':{'id':'limit-'+sid,'content':[{'type':'text','text':"You've hit your limit · resets 3pm"}]}})
                out({'type':'result','subtype':'success','session_id':sid,'is_error':True,'result':"You've hit your limit · resets 3pm",
                     'usage':{'input_tokens':0,'cache_creation_input_tokens':0,'cache_read_input_tokens':0,'output_tokens':0}})
                continue
            if prompt.startswith('hook:'):
                out({'type':'control_request','request_id':'hook-'+prompt[5:],'request':{'subtype':'hook_callback','callback_id':'switchboard-bash','tool_use_id':'t-hook',
                     'input':{'hook_event_name':'PreToolUse','tool_name':'Bash','tool_input':{'command':prompt[5:]},'session_id':sid,'cwd':os.getcwd()}}})
                continue
            if prompt.startswith('send:'):
                # The chat's own sub-agent a1b2 was started earlier in this session; SendMessage goes through the send hook.
                out({'type':'system','subtype':'task_started','session_id':sid,'task_id':'a1b2','tool_use_id':'call-send','description':'Worker','subagent_type':'general-purpose','task_type':'local_agent'})
                out({'type':'control_request','request_id':'send-'+prompt[5:],'request':{'subtype':'hook_callback','callback_id':'switchboard-send','tool_use_id':'t-send',
                     'input':{'hook_event_name':'PreToolUse','tool_name':'SendMessage','tool_input':{'to':prompt[5:],'message':'news'},'session_id':sid,'cwd':os.getcwd()}}})
                continue
            if prompt=='background-wait':
                tasks('b1')
                out({'type':'system','subtype':'task_started','session_id':sid,'task_id':'b1','tool_use_id':'call1','description':'Check sources','subagent_type':'general-purpose','is_backgrounded':True,'task_type':'local_agent','prompt':'Look'})
                out({'type':'assistant','session_id':sid,'message':{'id':'launched-'+sid,'content':[{'type':'text','text':'launched'}]}})
                continue
            if prompt.startswith('background'):
                tasks('b1')
                out({'type':'system','subtype':'task_started','session_id':sid,'task_id':'b1','tool_use_id':'call1','description':'Check sources','subagent_type':'general-purpose','is_backgrounded':True,'task_type':'local_agent','prompt':'Look'})
                out({'type':'assistant','session_id':sid,'parent_tool_use_id':'call1','message':{'id':'sub-1','content':[{'type':'text','text':'sub-step'},{'type':'tool_use','id':'r1','name':'Read','input':{'file_path':'a.txt'}}]}})
                out({'type':'user','session_id':sid,'parent_tool_use_id':'call1','message':{'content':[{'type':'tool_result','tool_use_id':'r1','content':'contents'}]}})
                out({'type':'system','subtype':'task_progress','session_id':sid,'task_id':'b1','description':'Reading a.txt','usage':{'total_tokens':50,'tool_uses':1}})
                out({'type':'assistant','session_id':sid,'message':{'id':'launched-'+sid,'content':[{'type':'text','text':'launched'}]}})
                result()
                if prompt=='background': threading.Timer(0.3, woke).start()
                if prompt=='background-idle': threading.Timer(0.3, tasks).start()
                continue
            if prompt=='thinking':
                # Claude Code 2.1.x with thinking display: streamed thinking, then one assistant event per content block.
                out({'type':'stream_event','session_id':sid,'event':{'type':'message_start','message':{'id':'think-'+sid,'usage':{'input_tokens':1,'output_tokens':1}}}})
                out({'type':'stream_event','session_id':sid,'event':{'type':'content_block_start','index':0,'content_block':{'type':'thinking','thinking':''}}})
                out({'type':'stream_event','session_id':sid,'event':{'type':'content_block_delta','index':0,'delta':{'type':'thinking_delta','thinking':'Check the '}}})
                out({'type':'stream_event','session_id':sid,'event':{'type':'content_block_delta','index':0,'delta':{'type':'thinking_delta','thinking':'status first.'}}})
                out({'type':'stream_event','session_id':sid,'event':{'type':'content_block_delta','index':0,'delta':{'type':'signature_delta','signature':'EqQBCkYIBxgC'}}})
                out({'type':'stream_event','session_id':sid,'event':{'type':'content_block_stop','index':0}})
                out({'type':'assistant','session_id':sid,'parent_tool_use_id':None,'message':{'id':'think-'+sid,'content':[{'type':'thinking','thinking':'Check the status first.','signature':'EqQBCkYIBxgC'}]}})
                out({'type':'assistant','session_id':sid,'parent_tool_use_id':None,'message':{'id':'think-'+sid,'content':[{'type':'tool_use','id':'bash-1','name':'Bash','input':{'command':'git status','description':'Show status'}}]}})
                out({'type':'user','session_id':sid,'parent_tool_use_id':None,'message':{'role':'user','content':[{'type':'tool_result','tool_use_id':'bash-1','content':'Exit code 128\nfatal: not a git repository','is_error':True}]}})
                # Thinking display omitted: an empty block with a signature only.
                out({'type':'stream_event','session_id':sid,'event':{'type':'message_start','message':{'id':'quiet-'+sid,'usage':{'input_tokens':1,'output_tokens':1}}}})
                out({'type':'stream_event','session_id':sid,'event':{'type':'content_block_start','index':0,'content_block':{'type':'thinking','thinking':''}}})
                out({'type':'stream_event','session_id':sid,'event':{'type':'content_block_stop','index':0}})
                out({'type':'assistant','session_id':sid,'parent_tool_use_id':None,'message':{'id':'quiet-'+sid,'content':[{'type':'thinking','thinking':'','signature':'EqQBCkYIBxgC'}]}})
                out({'type':'assistant','session_id':sid,'parent_tool_use_id':None,'message':{'id':'quiet-'+sid,'content':[{'type':'tool_use','id':'bash-2','name':'Bash','input':{'command':'ls'}}]}})
                out({'type':'user','session_id':sid,'parent_tool_use_id':None,'message':{'role':'user','content':[{'type':'tool_result','tool_use_id':'bash-2','content':'README.md','is_error':False}]}})
                out({'type':'assistant','session_id':sid,'parent_tool_use_id':None,'message':{'id':'final-'+sid,'content':[{'type':'text','text':'done'}]}})
                result()
                continue
            if prompt=='refusal':
                # The classifier stops the first message; the CLI notes it to the model and the retry answers.
                out({'type':'stream_event','session_id':sid,'event':{'type':'message_start','message':{'id':'refused','usage':{'input_tokens':1,'output_tokens':1}}}})
                out({'type':'stream_event','session_id':sid,'event':{'type':'content_block_delta','delta':{'type':'text_delta','text':'partial'}}})
                out({'type':'stream_event','session_id':sid,'event':{'type':'message_delta','delta':{'stop_reason':'refusal','stop_details':{'type':'refusal','category':'cyber'}},'usage':{'output_tokens':3}}})
                out({'type':'assistant','session_id':sid,'message':{'id':'refused','stop_reason':'refusal','stop_details':{'category':'cyber'},'content':[{'type':'thinking','thinking':''}]}})
                out({'type':'user','session_id':sid,'parent_tool_use_id':None,'refused_message_id':'refused','message':{'role':'user','content':'Your response above was stopped'}})
                out({'type':'assistant','session_id':sid,'message':{'id':'retry','stop_reason':'end_turn','content':[{'type':'text','text':'safe answer'}]}})
                result()
                continue
            if prompt in ['compact','compact-unsized']:
                # Claude Code 2.1.292 auto-compacts mid-turn: the boundary carries the sizes (post_tokens is optional in its schema).
                out({'type':'stream_event','session_id':sid,'event':{'type':'message_start','message':{'id':'full','usage':{'input_tokens':5,'cache_read_input_tokens':966000,'output_tokens':20}}}})
                metadata={'trigger':'auto','pre_tokens':966625,'duration_ms':89161}
                if prompt=='compact': metadata['post_tokens']=19463
                out({'type':'system','subtype':'compact_boundary','session_id':sid,'uuid':'boundary-1','compact_metadata':metadata})
                out({'type':'stream_event','session_id':sid,'event':{'type':'message_start','message':{'id':'compacted','usage':{'input_tokens':5,'cache_creation_input_tokens':20000,'output_tokens':1}}}})
                out({'type':'assistant','session_id':sid,'message':{'id':'compacted','content':[{'type':'text','text':'continued'}]}})
                result()
                continue
            if prompt=='structured':
                # Claude Code 2.1.292: commands with details, then init with names only; Edit, TodoWrite and a failing Grep; a max_tokens stop.
                out({'type':'system','subtype':'commands_changed','session_id':sid,'uuid':'cc','commands':[{'name':'review','description':'Review changes','argumentHint':'<branch>'},{'name':'compact','description':'Compact','argumentHint':''}]})
                out({'type':'system','subtype':'init','session_id':sid,'model':'claude-test','slash_commands':['review','compact','context']})
                def call(cid,name,args,text,error=False):
                    out({'type':'assistant','session_id':sid,'parent_tool_use_id':None,'message':{'id':'s-'+sid,'content':[{'type':'tool_use','id':cid,'name':name,'input':args}]}})
                    out({'type':'user','session_id':sid,'parent_tool_use_id':None,'message':{'role':'user','content':[{'type':'tool_result','tool_use_id':cid,'content':text,'is_error':error}]}})
                call('e1','Edit',{'file_path':str(pathlib.Path.cwd()/'a.swift'),'old_string':'let a = 1','new_string':'let a = 2'},'The file has been updated.')
                call('todo1','TodoWrite',{'todos':[{'content':'Edit a','status':'completed','activeForm':'Editing a'},{'content':'Run tests','status':'in_progress','activeForm':'Running tests'},{'content':'Ship','status':'pending','activeForm':'Shipping'}]},'Todos have been modified')
                call('g1','Grep',{'pattern':'TODO','path':'Sources'},'No such directory',True)
                out({'type':'result','subtype':'success','session_id':sid,'is_error':False,'stop_reason':'max_tokens',
                     'usage':{'input_tokens':1,'cache_creation_input_tokens':0,'cache_read_input_tokens':0,'output_tokens':1}})
                continue
            if prompt in ['approval-call','outside-call'] or prompt.startswith('write-call:'):
                path=str(pathlib.Path.cwd()/'fixture.txt') if prompt=='approval-call' else prompt[len('write-call:'):] if prompt.startswith('write-call:') else '/outside-project/file'
                out({'type':'assistant','session_id':sid,'parent_tool_use_id':None,'message':{'id':'w-'+sid,'content':[{'type':'tool_use','id':'w1','name':'Write','input':{'file_path':path,'content':'x'}}]}})
                out({'type':'control_request','request_id':'permission','request':{'subtype':'can_use_tool','tool_name':'Write','input':{'file_path':path,'content':'x'},'tool_use_id':'w1'}})
                continue
            if prompt=='after-turn':
                # A background sub-agent keeps working after the turn ended: a screenshot read, then a write outside the project.
                result()
                late=True
                shot=str(pathlib.Path(os.environ.get('TMPDIR','/tmp'))/'late-shot.png')
                out({'type':'control_request','request_id':'late-read','request':{'subtype':'can_use_tool','tool_name':'Read','input':{'file_path':shot}}})
                out({'type':'control_request','request_id':'late-write','request':{'subtype':'can_use_tool','tool_name':'Write','input':{'file_path':'/outside-project/file','content':'x'}}})
                continue
            if prompt.startswith('bash:') or prompt.startswith('bash!:'):
                # One Bash question under the command sandbox; the command follows the prefix, `!` sets the CLI's flag.
                command=prompt.split(':',1)[1]
                bash_input={'command':command,'dangerouslyDisableSandbox':True} if prompt.startswith('bash!:') else {'command':command}
                out({'type':'control_request','request_id':'bash-1','request':{'subtype':'can_use_tool','tool_name':'Bash','input':bash_input}})
                continue
            if prompt=='sandbox':
                # Bash requests under the command sandbox: inside it (asked for an env prefix), a trusted command
                # outside it, then a command that asks to leave it.
                sandboxed=True
                out({'type':'control_request','request_id':'sb-1','request':{'subtype':'can_use_tool','tool_name':'Bash','input':{'command':'FOO=1 ls'}}})
                continue
            if prompt in ['approval','question','outside','connector','approval-twice']:
                name='AskUserQuestion' if prompt=='question' else 'mcp__claude_ai_Gmail__send_message' if prompt=='connector' else 'Write'
                args={'questions':[{'question':'Choose','options':[{'label':'Yes','description':'Go ahead','preview':'print(1)'},{'label':'No','description':' '}]}]} if prompt=='question' else {'file_path':'/outside-project/file' if prompt=='outside' else str(pathlib.Path.cwd()/'fixture.txt'),'content':'content'}
                twice=prompt=='approval-twice'
                out({'type':'control_request','request_id':'permission','request':{'subtype':'can_use_tool','tool_name':name,'input':args}})
                continue
            usage={'input_tokens':10,'cache_creation_input_tokens':20,'cache_read_input_tokens':70,'output_tokens':1}
            out({'type':'stream_event','session_id':sid,'event':{'type':'message_start','message':{'id':'answer-'+sid,'usage':usage}}})
            out({'type':'stream_event','session_id':sid,'event':{'type':'content_block_start','index':0,'content_block':{'type':'thinking','thinking':''}}})
            out({'type':'stream_event','session_id':sid,'event':{'type':'content_block_start','index':1,'content_block':{'type':'tool_use','id':'t1','name':'Grep','input':{}}}})
            out({'type':'stream_event','session_id':sid,'parent_tool_use_id':'task','event':{'type':'message_start','message':{'id':'sub-'+sid,'usage':{'input_tokens':9000,'output_tokens':1}}}})
            out({'type':'stream_event','session_id':sid,'parent_tool_use_id':'task','event':{'type':'content_block_start','index':0,'content_block':{'type':'tool_use','id':'t2','name':'Read','input':{}}}})
            out({'type':'tool_use_summary','session_id':sid,'summary':'Searched\n  the project ','preceding_tool_use_ids':['t1']})
            out({'type':'stream_event','session_id':sid,'event':{'type':'content_block_start','index':2,'content_block':{'type':'thinking','thinking':''}}})
            out({'type':'stream_event','session_id':sid,'event':{'type':'content_block_start','index':3,'content_block':{'type':'text','text':''}}})
            out({'type':'stream_event','session_id':sid,'event':{'type':'content_block_delta','delta':{'type':'text_delta','text':'hello'}}})
            out({'type':'assistant','session_id':sid,'message':{'id':'answer-'+sid,'usage':usage,'content':[{'type':'text','text':'hello'}]}})
            out({'type':'stream_event','session_id':sid,'event':{'type':'message_delta','usage':{'output_tokens':5}}})
            result()
        elif value['type']=='control_response':
            replace('answer',json.dumps(value))
            append('answers',json.dumps(value)+'\n')
            if twice and value['response']['request_id']=='permission':
                # Same tool again in the same turn: a Write to another file, then a Bash command that still asks.
                out({'type':'control_request','request_id':'permission-2','request':{'subtype':'can_use_tool','tool_name':'Write','input':{'file_path':str(pathlib.Path.cwd()/'second.txt'),'content':'more'}}})
                continue
            if twice and value['response']['request_id']=='permission-2':
                out({'type':'control_request','request_id':'permission-3','request':{'subtype':'can_use_tool','tool_name':'Bash','input':{'command':'echo hi'}}})
                continue
            if sandboxed and value['response']['request_id']=='sb-1':
                out({'type':'control_request','request_id':'sb-2','request':{'subtype':'can_use_tool','tool_name':'Bash','input':{'command':'cd sub && gh pr list'}}})
                continue
            if sandboxed and value['response']['request_id']=='sb-2':
                out({'type':'control_request','request_id':'sb-3','request':{'subtype':'can_use_tool','tool_name':'Bash','input':{'command':'cat ~/secret','dangerouslyDisableSandbox':True}}})
                continue
            if sandboxed and value['response']['request_id']=='sb-3':
                # The file tools reach temporary folders as sandboxed commands do.
                out({'type':'control_request','request_id':'sb-4','request':{'subtype':'can_use_tool','tool_name':'Write','input':{'file_path':'/tmp/sb-notes.txt','content':'x'}}})
                continue
            if late: continue
            result()
    """#
    try Data(script.utf8).write(to: executable)
    try installFixtureExecutable(at: executable)
    return executable
}
private func waitFor(_ condition: @escaping () async -> Bool) async throws {
    for _ in 0..<1500 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw ClientFailure("Fixture timed out")
}
/// The JSON document a fixture keeps in `file`, read once the whole document is there. The fixture replaces such files
/// atomically; the wait is for the state itself, not for the file's existence.
private func waitForJSON(_ file: URL) async throws -> JSONValue {
    var value: JSONValue?
    try await waitFor {
        value = try? JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: file))
        return value != nil
    }
    guard let value else { throw ClientFailure("Fixture file \(file.lastPathComponent) is not JSON") }
    return value
}
private func interactiveRequest(context: AgentContext, root: URL, session: AgentSessionReference? = nil, prompt: String = "hello", id: UUID = UUID(),
                                fullAccess: Bool = false, kind: AgentExecutionRequest.Kind = .interactive, model: String = "",
                                effort: String? = nil, role: AgentPermissionProfile? = nil, userChromeGrant: AgentUserChromeGrant? = nil,
                                memoryGrant: AgentMemoryGrant? = nil, useSubagents: Bool? = nil) -> AgentExecutionRequest {
    .init(id: id, conversation: ConversationID(), session: session, kind: kind, prompt: prompt, projectPath: root.path,
          permissions: role.map { .profile($0, root: root.path) } ?? (fullAccess ? .unrestricted(approval: .never) : .workspaceWrite(root: root.path, network: false, approval: .ask)),
          model: .init(context: context, model: model, effort: effort), route: .direct,
          userChromeGrant: userChromeGrant, memoryGrant: memoryGrant, useSubagents: useSubagents)
}

@Test func claudeEditorWritesInsideTheProjectWithoutAsking() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: "approval")).value()
    try await waitFor { await events.completion() != nil }
    #expect(await events.interaction() == nil)
    let reply = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: home.appendingPathComponent("answer")))["response"]["response"]
    #expect(reply["behavior"].string == "allow")
    #expect(await events.capabilities().map(\.decision) == [.allowed])
    let lifecycle = await events.capabilities(includeLifecycle: true)
    #expect(lifecycle.map(\.stage) == [.requested, .responded])
    #expect(lifecycle.allSatisfy { $0.outcome == nil && $0.source == "can_use_tool" })
    #expect(lifecycle.first?.requestID != nil && lifecycle.first?.requestID == lifecycle.last?.requestID)
    let launch = try String(contentsOf: home.appendingPathComponent("submitted"), encoding: .utf8)
    #expect(launch.contains("acceptEdits") && launch.contains("--restricted"))
    await adapter.disconnect()
}

@Test func claudeDeveloperWritesIntoASharedFolderWithoutAsking() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let shared = root.appendingPathComponent("shared")
    try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    // The folder for every project reaches `permission()` through the Developer profile, like a project folder.
    let developer = AgentRoleCatalog.preset(AgentRoleID.developer)
        .profile(for: Project(path: root.path), sharedRoots: [.init(path: shared.path, writable: true)])
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root, role: developer)).value()
    let target = shared.appendingPathComponent("notes.md").path
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: "write-call:" + target, role: developer)).value()
    // The turn waits after the answer, so there is no completion to wait for; this answer is the only one in the test.
    let reply = try await waitForJSON(home.appendingPathComponent("answer"))["response"]["response"]
    #expect(reply["behavior"].string == "allow")
    try await waitFor { await events.capabilities().contains { $0.source == "can_use_tool" } }
    #expect(await events.interaction() == nil)
    let answers = await events.capabilities().filter { $0.source == "can_use_tool" }
    #expect(answers.map(\.decision) == [.allowed] && answers.first?.target == target)
    await adapter.disconnect()
}

@Test func claudeRequestsAfterTheTurnGetTheRoleAnswerWithoutAPrompt() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let developer = AgentRoleCatalog.preset(AgentRoleID.developer).profile
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root, role: developer)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: "after-turn", role: developer)).value()
    try await waitFor { await events.capabilities().count == 2 }
    // The screenshot read is inside every role; the outside write would need the user, and no turn is there to ask.
    #expect(await events.capabilities().map(\.decision) == [.allowed, .denied])
    #expect(await events.interaction() == nil)
    await adapter.disconnect()
}

@Test func claudeAttachmentsAreScreenshotsInTemporaryFoldersAndTheAppsOwnFiles() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let attachments = root.appendingPathComponent("dropped-files")
    try FileManager.default.createDirectory(at: attachments, withIntermediateDirectories: true)
    #expect(ClaudeLaunchPolicy.isAttachment(attachments.appendingPathComponent("A/notes.txt").path, attachments: [attachments.path]))
    #expect(ClaudeLaunchPolicy.isAttachment("/tmp/check.PNG", attachments: []))
    #expect(ClaudeLaunchPolicy.isAttachment(root.appendingPathComponent("doc.pdf").path, attachments: []))
    #expect(!ClaudeLaunchPolicy.isAttachment("/tmp/notes.txt", attachments: []))
    #expect(!ClaudeLaunchPolicy.isAttachment("shot.png", attachments: []))
    #expect(!ClaudeLaunchPolicy.isAttachment(NSHomeDirectory() + "/Desktop/shot.png", attachments: []))
    // A temporary link to a file elsewhere is judged by its target.
    let link = root.appendingPathComponent("escape.png")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: NSHomeDirectory() + "/secret.png"))
    #expect(!ClaudeLaunchPolicy.isAttachment(link.path, attachments: []))
}

@Test func claudeTurnStoppedOnThePlanLimitCarriesItsResetTime() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root)).value()
    func stops() async -> [AgentTurnCompletion] {
        await events.values.compactMap { if case .completed(let value) = $0.payload { return value }; return nil }
    }
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: "limit")).value()
    try await waitFor { await stops().count == 1 }
    let stopped = try #require(await stops().first)
    #expect(stopped.status == .failed && stopped.usageLimit == AgentUsageLimitStop(resetsAt: Date(timeIntervalSince1970: 1_791_630_000)))
    // The next turn starts clean.
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: "hello")).value()
    try await waitFor { await stops().count == 2 }
    let next = try #require(await stops().last)
    #expect(next.status == .completed && next.usageLimit == nil)
    await adapter.disconnect()
}

@Test func claudeDeveloperRoleRegistersTheCommandHookAndAnswersByRole() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let developer = AgentRoleCatalog.preset(AgentRoleID.developer).profile
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root, role: developer)).value()
    var expected: [(String, String?)] = [("sudo ls", "deny"), ("rm -rf ../build", "ask"), ("rm -rf build", nil), ("swift build", nil)]
    for (command, decision) in expected {
        let before = await events.completionCount()
        _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: "hook:" + command, role: developer)).value()
        try await waitFor { await events.completionCount() == before + 1 }
        let reply = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: home.appendingPathComponent("answer")))["response"]
        #expect(reply["request_id"].string == "hook-" + command)
        #expect(reply["response"]["hookSpecificOutput"]["permissionDecision"].string == decision)
        if decision == nil { #expect(reply["response"] == .object([:])) }
    }
    expected.removeAll()
    // SendMessage reaches the chat's own sub-agent only; another session's name or socket is refused.
    for (target, decision) in [("a1b2", "allow"), ("my-terminal", "deny"), ("uds:/tmp/cc-socks/1.sock", "deny"), ("", "deny")] {
        let before = await events.completionCount()
        _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: "send:" + target, role: developer)).value()
        try await waitFor { await events.completionCount() == before + 1 }
        let reply = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: home.appendingPathComponent("answer")))["response"]
        #expect(reply["request_id"].string == "send-" + target)
        #expect(reply["response"]["hookSpecificOutput"]["permissionDecision"].string == decision, "\(target)")
    }
    let refusals = await events.capabilities().filter { $0.tool == "SendMessage" }
    #expect(refusals.map(\.decision) == [.hookDenied, .hookDenied, .hookDenied] && refusals.first?.target == "my-terminal")
    #expect(refusals.allSatisfy { $0.reason == "notOwnSubagent" })
    let launch = try String(contentsOf: home.appendingPathComponent("submitted"), encoding: .utf8)
    #expect(launch.contains("acceptEdits") && launch.contains("Grep,Write,Edit,Bash,WebFetch") && !launch.contains("--restricted"))
    #expect(launch.contains("Agent,SendMessage,Skill") && !launch.contains("Skill,AskUserQuestion"))
    let controls = try String(contentsOf: home.appendingPathComponent("controls"), encoding: .utf8).split(separator: "\n")
        .map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
    let initialize = try #require(controls.first { $0["request"]["subtype"].string == "initialize" })
    #expect(initialize["request"]["hooks"]["PreToolUse"].array.first?["matcher"].string == "Bash")
    #expect(initialize["request"]["hooks"]["PreToolUse"].array.first?["hookCallbackIds"].array == [.string("switchboard-bash")])
    #expect(initialize["request"]["hooks"]["PreToolUse"].array.last?["matcher"].string == "SendMessage")
    let recorded = await events.capabilities().filter { $0.capability == .shell }
    #expect(recorded.map(\.decision) == [.hookDenied, .hookAsked] && recorded.first?.target == "sudo ls")
    #expect(recorded.map(\.reason) == ["denyList", "askList"])
    // The editor role registers no hook at all.
    let editor = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: editor)).value()
    try await waitFor { await events.completionCount() == 9 }
    // Exact, read after the editor turn completed: the fixture records `initialize` before answering it and each launch
    // before its first frame, so every process that served a turn is in both files. A third `initialize` is a replaced process.
    let later = try String(contentsOf: home.appendingPathComponent("controls"), encoding: .utf8).split(separator: "\n")
        .map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }.filter { $0["request"]["subtype"].string == "initialize" }
    let launched = try String(contentsOf: home.appendingPathComponent("launches"), encoding: .utf8).split(separator: "\n")
    #expect(later.count == 2 && later.last?["request"]["hooks"] == .null,
            "initialize from pids \(later.map { $0["pid"].int ?? 0 }), launches \(launched), language \(L10n.language)")
    await adapter.disconnect()
}

@Test func claudeInteractiveKeepsProcessWarmAcrossTurnsUntilSettingsChange() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root)).value()
    func turn(_ model: String, expected: Int) async throws {
        _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, model: model)).value()
        try await waitFor { await events.completionCount() == expected }
    }
    try await turn("", expected: 1)
    try await turn("", expected: 2)
    try await turn("claude-other", expected: 3)
    let sent = try String(contentsOf: home.appendingPathComponent("submitted"), encoding: .utf8).split(separator: "\n")
        .map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
    try #require(sent.count == 3)
    // The second turn is written to the first process; a model change starts a resumed one.
    #expect(sent[0]["pid"] == sent[1]["pid"])
    #expect(sent[2]["pid"] != sent[1]["pid"])
    #expect(sent[2]["args"].array.contains(.string("--resume")))
    #expect(sent[2]["args"].array.contains(.string("claude-other")))
    // A warm process is idle, so the chat can still be summarized.
    _ = try await adapter.summarySource(session, context: descriptor.context).value()
    let history = try await adapter.history(session, context: descriptor.context).value()
    #expect(history.count == 3 && history.allSatisfy { $0.items.map(\.kind) == ["user", "assistant"] })
    await adapter.disconnect()
}

@Test func claudeWarmProcessIsClosedAfterIdleTimeout() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(warmTimeout: .milliseconds(200)), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session)).value()
    try await waitFor { await events.completionCount() == 1 }
    try await Task.sleep(for: .milliseconds(600))
    // The expired process took the session record with it; the next send reads the saved record.
    try await waitFor { await adapter.residentSessionCount == 0 }
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session)).value()
    try await waitFor { await events.completionCount() == 2 }
    #expect(try await adapter.history(session, context: descriptor.context).value().count == 2)
    let sent = try String(contentsOf: home.appendingPathComponent("submitted"), encoding: .utf8).split(separator: "\n")
        .map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
    try #require(sent.count == 2)
    // The idle process was closed, so the next turn resumes native history in a new one.
    #expect(sent[0]["pid"] != sent[1]["pid"])
    #expect(sent[1]["args"].array.contains(.string("--resume")))
    #expect(await events.diagnostics().isEmpty)
    await adapter.disconnect()
}

@Test func claudeChatsLaunchTheirOwnBrowserProfileAndRestartAfterReassignment() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let resources = root.appendingPathComponent("Resources"), browserRoot = root.appendingPathComponent("browser")
    try FileManager.default.createDirectory(at: resources.appendingPathComponent("BrowserRuntime"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: browserRoot, withIntermediateDirectories: true)
    try Data("# fixture".utf8).write(to: resources.appendingPathComponent("BrowserRuntime/server.py"))
    let adapter = ClaudeIntegration(browserRoot: browserRoot), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    // The runtime is not installed yet: fail loudly instead of a silently browser-less chat.
    guard case .failed = await adapter.connect(.init(executable: binary, home: home, resources: resources, browserEnabled: true)) else {
        Issue.record("Missing browser runtime accepted"); return
    }
    try Data("{}".utf8).write(to: browserRoot.appendingPathComponent("runtime.json"))
    let descriptor = try await adapter.connect(.init(executable: binary, home: home, resources: resources, browserEnabled: true)).value()
    #expect(descriptor.capabilities.contains(.browserProfiles))
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root)).value()
    let store = BrowserProfileStore(root: browserRoot)
    let first = try store.ownedGrant(session: session)
    #expect(try store.current(session: session)?.connection == .appClaude)

    func turn(_ index: Int) async throws -> [String: Any] {
        _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session)).value()
        try await waitFor { await events.completionCount() == index }
        let lines = try String(contentsOf: home.appendingPathComponent("submitted"), encoding: .utf8).split(separator: "\n")
        return try #require(JSONSerialization.jsonObject(with: Data(lines[index - 1].utf8)) as? [String: Any])
    }
    func lease(_ record: [String: Any]) throws -> String {
        let args = try #require(record["args"] as? [String])
        let config = args[try #require(args.firstIndex(of: "--mcp-config")) + 1]
        let server = try #require(JSONSerialization.jsonObject(with: Data(config.utf8)) as? [String: Any])
        let browser = try #require((server["mcpServers"] as? [String: Any])?["switchboard_browser"] as? [String: Any])
        let argv = try #require(browser["args"] as? [String])
        #expect(argv.first == resources.appendingPathComponent("BrowserRuntime/server.py").path)
        return argv[try #require(argv.firstIndex(of: "--profile-lease")) + 1]
    }
    let one = try await turn(1)
    let args = try #require(one["args"] as? [String])
    #expect(!args.contains("--safe-mode") && args.contains("--disable-slash-commands"))
    #expect(args[args.firstIndex(of: "--allowedTools")! + 1] == "mcp__switchboard_browser")
    #expect(one["env"] as? [String: String] == ["MCP_TIMEOUT": "30000", "MCP_TOOL_TIMEOUT": "90000", "CLAUDE_CODE_DISABLE_CLAUDE_MDS": "1",
                                                   "CLAUDE_CODE_EMIT_TOOL_USE_SUMMARIES": "1"])
    #expect(try lease(one) == first.generation.uuidString.lowercased())

    // Reopening keeps the chat's profile.
    _ = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root, session: session)).value()
    #expect(try store.ownedGrant(session: session) == first)
    #expect(try lease(await turn(2)) == first.generation.uuidString.lowercased())

    // A reassigned profile only reaches the agent through a new launch.
    try store.select(nil, session: session, project: root.path) { _ in }
    _ = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root, session: session)).value()
    let second = try store.ownedGrant(session: session)
    #expect(second.environment != first.environment)
    #expect(try lease(await turn(3)) == second.generation.uuidString.lowercased())
}

@Test func claudeSendDuringAnotherAccountCheckIsDelivered() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root)).value()
    // A background title/summary re-check is still probing the login when the user sends.
    try Data("1.5".utf8).write(to: home.appendingPathComponent("auth-delay"))
    let check = Task { await adapter.account() }
    try await Task.sleep(for: .milliseconds(300))
    _ = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root, session: session)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session)).value()
    try await waitFor { await events.completion() != nil }
    #expect(await events.completion() == .completed)
    guard case .success(let account) = await check.value else { Issue.record("Account re-check failed"); return }
    #expect(account.authenticated)
}

@Test func claudeToolResultShowsTextInsteadOfBlockJSON() throws {
    let blocks = try JSONDecoder().decode(JSONValue.self, from: Data(#"[{"type":"text","text":"Clicked on element ref_644"},{"type":"image","source":{"data":"AAAA"}},{"type":"text","text":"\n\nTab Context:\n- Executed on tabId: 1"}]"#.utf8))
    let text = ClaudeIntegration.toolResultText(blocks)
    #expect(text.hasPrefix("Clicked on element ref_644\n"))
    #expect(text.hasSuffix("Tab Context:\n- Executed on tabId: 1"))
    #expect(!text.contains("\"type\"") && !text.contains("AAAA"))
    #expect(ClaudeIntegration.toolResultText(.string("done")) == "done")
}

@Test func claudeProgressSummaryIsOneBoundedLine() {
    #expect(ClaudeIntegration.progressSummary(" \n ") == nil)
    #expect(ClaudeIntegration.progressSummary(nil) == nil)
    #expect(ClaudeIntegration.progressSummary("Inspecting pipeline lock\n and open questions") == "Inspecting pipeline lock and open questions")
    let long = ClaudeIntegration.progressSummary(String(repeating: "a", count: 300))
    #expect(long?.count == 120 && long?.hasSuffix("…") == true)
}

@Test func claudeInteractivePersistsStreamsResumesAndRejectsReplay() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    #expect(descriptor.context.connection == .appClaude)
    #expect(descriptor.capabilities.contains(.usage))
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root)).value()
    let request = interactiveRequest(context: descriptor.context, root: root, session: session)
    _ = try await adapter.submit(request).value()
    try await waitFor { await events.completion() != nil }
    #expect(await events.completion() == .completed)
    let history = try await adapter.history(session, context: descriptor.context).value()
    #expect(history.count == 1)
    #expect(history[0].items.map(\.kind) == ["user", "assistant"])
    #expect(history[0].items.last?.agentName == "Claude")
    #expect(!history[0].isComplete)
    #expect(await events.values.contains { if case .delta(_, _, "hello") = $0.payload { return true }; return false })
    // Thinking and tool starts are announced before any text; the CLI's progress summary then
    // replaces generic labels for the rest of the turn, and streamed text clears the line.
    #expect(await events.statuses() == [ClaudeIntegration.thinkingLabel, ClaudeIntegration.thinkingLabel,
        ClaudeIntegration.toolLabel("Grep", main: true), ClaudeIntegration.thinkingLabel,
        ClaudeIntegration.toolLabel("Read", main: false), "Searched the project", "Searched the project", nil])
    let first = await events.usage()
    #expect(first.first?.turn == nil && first.first?.total == .zero)
    // Subagent calls stay out of the main context; the window comes from the session model.
    #expect(first.allSatisfy { ($0.snapshot.last ?? 0) < 9000 })
    #expect(first.last?.snapshot == UsageSnapshot(last: 105, window: 1000, input: 100, cached: 70, output: 5, measuredAt: first.last!.snapshot.measuredAt,
                                                  lastRequestAt: first.last!.snapshot.lastRequestAt, cacheTTL: first.last!.snapshot.cacheTTL))
    #expect(first.last?.snapshot.lastRequestAt != nil)
    #expect(first.last?.snapshot.contextFraction == 0.105)
    guard case .rejected(.unknownRequest) = await adapter.submit(request) else { Issue.record("Replay accepted"); return }
    await adapter.disconnect()
    let next = try await adapter.connect(.init(executable: binary, home: home)).value()
    #expect(try await adapter.history(session, context: next.context).value().count == 1)
    _ = try await adapter.prepare(interactiveRequest(context: next.context, root: root, session: session)).value()
    _ = try await adapter.submit(interactiveRequest(context: next.context, root: root, session: session)).value()
    try await waitFor { await events.completionCount() == 2 }
    // Totals persist with the adapter session record and stay cumulative after reconnecting.
    let resumed = await events.usage().dropFirst(first.count)
    #expect(resumed.first?.turn == nil && resumed.first?.total == TokenCounters(input: 100, cached: 70, output: 5))
    #expect(resumed.first?.snapshot.window == 1000)
    #expect(resumed.last?.total == TokenCounters(input: 200, cached: 140, output: 10))
    #expect(resumed.last?.snapshot.last == 105)
    let sent = try String(contentsOf: home.appendingPathComponent("submitted"), encoding: .utf8).split(separator: "\n")
    try #require(sent.count == 2)
    #expect(sent[1].contains("--resume"))
    await adapter.disconnect()
}

@Test func claudeHistoryOfAnIdleSessionIsNotKeptResident() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let first = try await adapter.connect(.init(executable: binary, home: home)).value()
    let session = try await adapter.prepare(interactiveRequest(context: first.context, root: root)).value()
    _ = try await adapter.submit(interactiveRequest(context: first.context, root: root, session: session)).value()
    try await waitFor { await events.completionCount() == 1 }
    // After a reconnect nothing is in memory; the chat's history and summary source are read from its saved record
    // without keeping it, like the chat open and the connect-time backfill do for every chat.
    await adapter.disconnect()
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    #expect(await adapter.residentSessionCount == 0)
    let history = try await adapter.history(session, context: descriptor.context).value()
    #expect(history.count == 1 && history[0].items.map(\.kind) == ["user", "assistant"])
    #expect(await adapter.residentSessionCount == 0)
    _ = try await adapter.summarySource(session, context: descriptor.context).value()
    #expect(await adapter.residentSessionCount == 0)
    // The chat still continues: the next turn reads the record again and resumes native history.
    _ = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root, session: session)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session)).value()
    try await waitFor { await events.completionCount() == 2 }
    #expect(try await adapter.history(session, context: descriptor.context).value().count == 2)
    #expect(await adapter.residentSessionCount == 1)
    let sent = try String(contentsOf: home.appendingPathComponent("submitted"), encoding: .utf8).split(separator: "\n")
    #expect(sent.count == 2 && sent[1].contains("--resume"))
    await adapter.disconnect()
}

@Test func claudeSessionWithALiveProcessStaysResidentAcrossHistoryReads() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session)).value()
    try await waitFor { await events.completionCount() == 1 }
    // The process is warm after a clean turn: history and summary reads leave the session in memory.
    #expect(await adapter.residentSessionCount == 1)
    #expect(try await adapter.history(session, context: descriptor.context).value().count == 1)
    _ = try await adapter.summarySource(session, context: descriptor.context).value()
    #expect(await adapter.residentSessionCount == 1)
    // During an active turn the read returns the open turn and the session stays.
    let handle = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: "wait")).value()
    try await waitFor { await events.startedCount() == 2 }
    let open = try await adapter.history(session, context: descriptor.context).value()
    #expect(open.count == 2 && open.last?.id == handle.turnID)
    #expect(await adapter.residentSessionCount == 1)
    _ = try await adapter.cancel(handle).value()
    try await waitFor { await events.completionCount() == 2 }
    // A stopped turn closes its process; the saved record is then released and read back from the file.
    try await waitFor { await adapter.residentSessionCount == 0 }
    #expect(try await adapter.history(session, context: descriptor.context).value().count == 2)
    #expect(await adapter.residentSessionCount == 0)
    let sent = try String(contentsOf: home.appendingPathComponent("submitted"), encoding: .utf8).split(separator: "\n")
        .map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
    // Both turns were written to the same warm process: the reads did not disturb it.
    try #require(sent.count == 2)
    #expect(sent[0]["pid"] == sent[1]["pid"])
    await adapter.disconnect()
    #expect(await adapter.residentSessionCount == 0)
}

@Test func claudeHistoryReadsTheSavedRecordOnEveryCall() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let first = try await adapter.connect(.init(executable: binary, home: home)).value()
    let session = try await adapter.prepare(interactiveRequest(context: first.context, root: root)).value()
    _ = try await adapter.submit(interactiveRequest(context: first.context, root: root, session: session)).value()
    try await waitFor { await events.completionCount() == 1 }
    await adapter.disconnect()
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    #expect(try await adapter.history(session, context: descriptor.context).value().count == 1)
    // The saved file is the source of truth: a record edited between two reads is observed by the second one.
    let file = home.appendingPathComponent("contextdesk-sessions").appendingPathComponent(session.nativeID + ".json")
    var record = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    var turns = try #require(record["turns"] as? [[String: Any]])
    var copy = turns[0]; copy["id"] = "edited"; turns.append(copy); record["turns"] = turns
    try JSONSerialization.data(withJSONObject: record).write(to: file, options: .atomic)
    let edited = try await adapter.history(session, context: descriptor.context).value()
    #expect(edited.count == 2 && edited.last?.id == "edited" && edited.last?.items.map(\.kind) == ["user", "assistant"])
    #expect(await adapter.residentSessionCount == 0)
    await adapter.disconnect()
}

@Test func claudeReducesSavedHistoryOfIdleSessionsOnly() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let first = try await adapter.connect(.init(executable: binary, home: home)).value()
    let session = try await adapter.prepare(interactiveRequest(context: first.context, root: root)).value()
    _ = try await adapter.submit(interactiveRequest(context: first.context, root: root, session: session)).value()
    try await waitFor { await events.completionCount() == 1 }
    await adapter.disconnect()
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    // A tool call with a long result, as a turn would have recorded it.
    let file = home.appendingPathComponent("contextdesk-sessions").appendingPathComponent(session.nativeID + ".json")
    var record = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    var turns = try #require(record["turns"] as? [[String: Any]])
    var items = try #require(turns[0]["items"] as? [[String: Any]])
    items.append(["id": "t1", "kind": "activity", "text": "Bash\n{\"command\" : \"ls\"}", "showsAuthor": true, "showsCopyControl": true])
    items.append(["id": "t1:result", "kind": "activity", "text": String(repeating: "r", count: 30_000), "showsAuthor": true, "showsCopyControl": true])
    turns[0]["items"] = items; record["turns"] = turns
    try JSONSerialization.data(withJSONObject: record).write(to: file, options: .atomic)
    let before = try #require((try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue)
    let reduction = try #require(try await adapter.reduceHistory(session, context: descriptor.context).value())
    #expect(reduction.bytesBefore == before && reduction.bytesAfter < before / 4)
    let history = try await adapter.history(session, context: descriptor.context).value()
    #expect(history[0].items.map(\.kind) == ["user", "assistant", "activity", "activity"])
    #expect(history[0].items[2].text == "Bash · ls\n#activity tool=Bash target=\"ls\" input=\("Bash\n{\"command\" : \"ls\"}".utf8.count) output=30000")
    #expect(history[0].items[3].reduced == true && history[0].items[3].fullLength == 30_000)
    #expect(history[0].items[0].text == "hello")
    // Already reduced: nothing changes; the read-only call leaves nothing resident.
    #expect(try await adapter.reduceHistory(session, context: descriptor.context).value() == nil)
    #expect(await adapter.residentSessionCount == 0)
    #expect(try #require((try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue) == reduction.bytesAfter)
    // A session with a live process is refused.
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: "wait")).value()
    guard case .failed = await adapter.reduceHistory(session, context: descriptor.context) else { Issue.record("Live session reduced"); return }
    await adapter.disconnect()
}

@Test(arguments: ["approval", "question", "outside"]) func claudeInteractivePermissionRoundTrip(_ prompt: String) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    // A role that still asks for project writes, so the fixture's in-project Write reaches the user.
    // Restricted roles no longer allow AskUserQuestion (D5); exercise the question card round-trip on Operator.
    var asking = prompt == "question" ? AgentRoleCatalog.preset(AgentRoleID.fullOperator).profile : AgentPermissionProfile.workspace()
    asking.projectWrites = .ask
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root, role: asking)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: prompt, role: asking)).value()
    if prompt != "outside" {
        try await waitFor {
            let action = await events.interaction(), completion = await events.completion()
            return action != nil || completion != nil
        }
        let interaction = try #require(await events.interaction())
        #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent("answer").path))
        if prompt == "question" {
            // Option descriptions and previews travel with the label; blank descriptions are dropped.
            guard case .questions(let fields) = interaction.kind else { Issue.record("Expected questions"); return }
            #expect(fields.map(\.options) == [[.init(label: "Yes", description: "Go ahead", preview: "print(1)"), .init(label: "No")]])
        }
        let response: AgentInteractionResponse = prompt == "question" ? .answers(["Choose": "Yes"]) : .allowOnce
        _ = try await adapter.answer(interaction.id, session: session, context: descriptor.context, response: response).value()
        guard case .rejected(.unknownRequest) = await adapter.answer(interaction.id, session: session, context: descriptor.context, response: response) else { Issue.record("Approval reused"); return }
    }
    try await waitFor { await events.completion() != nil }
    let reply = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: home.appendingPathComponent("answer")))["response"]["response"]
    #expect(reply["behavior"].string == (prompt == "outside" ? "deny" : "allow"))
    if prompt == "question" { #expect(reply["updatedInput"]["answers"]["Choose"].string == "Yes") }
    await adapter.disconnect()
}

@Test func claudeAllowForTurnCoversLaterRequestsOfTheSameToolOnly() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    var asking = AgentPermissionProfile.workspace(); asking.projectWrites = .ask; asking.shell = .on
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root, role: asking)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: "approval-twice", role: asking)).value()
    try await waitFor { await events.interaction() != nil }
    let first = try #require(await events.interaction())
    #expect(first.canAllowTurn)
    _ = try await adapter.answer(first.id, session: session, context: descriptor.context, response: .allowTurn).value()
    // The second Write is allowed without asking; the Bash request is a different tool and still asks.
    try await waitFor { await events.interactions().count == 2 }
    let second = await events.interactions()[1]
    #expect(second.reason == "Bash")
    let answers = try String(contentsOf: home.appendingPathComponent("answers"), encoding: .utf8).split(separator: "\n")
        .map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8))["response"] }
    #expect(answers.map { $0["request_id"].string } == ["permission", "permission-2"])
    #expect(answers.allSatisfy { $0["response"]["behavior"].string == "allow" })
    let decisions = await events.capabilities().map { "\($0.tool):\($0.decision)" }
    #expect(decisions == ["Write:asked", "Write:allowed", "Bash:asked"])
    _ = try await adapter.answer(second.id, session: session, context: descriptor.context, response: .deny).value()
    try await waitFor { await events.completion() != nil }
    await adapter.disconnect()
}

@Test func claudeSandboxedCommandsRunUnaskedAndCommandsOutsideItAskOneByOne() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    var developer = AgentPermissionProfile.workspace(); developer.shell = .on; developer.network = true
    developer.commandSandbox = .init(read: [root.path], write: [root.path], unsandboxed: ["gh"])
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root, role: developer)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: "sandbox", role: developer)).value()
    try await waitFor { await events.interaction() != nil }
    // Only the command that leaves the sandbox asks, and "allow for this turn" is not offered for it.
    let asked = try #require(await events.interaction())
    #expect(await events.interactions().count == 1 && !asked.canAllowTurn)
    #expect(asked.reason == L10n.text("Bash вне песочницы: команда получит доступ ко всему Mac", "Bash outside the sandbox: the command gets access to the whole Mac"))
    _ = try await adapter.answer(asked.id, session: session, context: descriptor.context, response: .allowOnce).value()
    try await waitFor { await events.completion() != nil }
    let answers = try String(contentsOf: home.appendingPathComponent("answers"), encoding: .utf8).split(separator: "\n")
        .map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8))["response"] }
    #expect(answers.map { $0["request_id"].string } == ["sb-1", "sb-2", "sb-3", "sb-4"])
    #expect(answers.allSatisfy { $0["response"]["behavior"].string == "allow" })
    #expect(await events.capabilities().map { "\($0.tool):\($0.decision)" } == ["Bash:allowed", "Bash:allowed", "Bash:asked", "Write:allowed"])
    // Why each Bash answer was given: two commands without the CLI's flag are sandboxed, the flagged one is not
    // trusted; the user's answer record repeats that reason.
    #expect(await events.capabilities().prefix(3).map(\.reason)
            == ["sandboxed", "sandboxed", "disableSandboxRequested:unknownFilter"])
    let answered = await events.capabilities(includeLifecycle: true).filter { $0.requestID == asked.id.uuidString && $0.stage == .responded }
    #expect(answered.map(\.reason) == ["disableSandboxRequested:unknownFilter"])
    await adapter.disconnect()
}

/// A Bash question under the command sandbox is answered by the CLI's own field: without `dangerouslyDisableSandbox`
/// the command is sandboxed and allowed whatever its text; with it only a trusted command runs unasked, and the
/// ledger records why the rest asked.
@Test(arguments: [("printf 'a\\nb'", false, "sandboxed"), ("nice -n 1 swift build", false, "sandboxed"),
                  ("swift build", true, "trusted"), ("echo hi", true, "disableSandboxRequested:noGrant"),
                  ("gh pr view $(git branch --show-current)", true, "disableSandboxRequested:substitution"),
                  ("cd /elsewhere && zsh scripts/test.sh", true, "disableSandboxRequested:cdBeforeScript")])
func claudeBashUnderTheSandboxFollowsTheCLIFlag(_ command: String, _ flag: Bool, _ reason: String) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root)
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: root.appendingPathComponent("home"))).value()
    var developer = AgentPermissionProfile.workspace(); developer.shell = .on; developer.network = true
    developer.commandSandbox = .init(read: [root.path], write: [root.path], unsandboxed: ["gh", "swift build", "zsh scripts/test.sh"])
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root, role: developer)).value()
    let prompt = (flag ? "bash!:" : "bash:") + command
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: prompt, role: developer)).value()
    let asks = reason.hasPrefix("disableSandboxRequested")
    if asks {
        try await waitFor { await events.interaction() != nil }
        let asked = try #require(await events.interaction())
        _ = try await adapter.answer(asked.id, session: session, context: descriptor.context, response: .deny).value()
    }
    try await waitFor { await events.completion() != nil }
    let records = await events.capabilities()
    #expect(records.map(\.decision) == [asks ? .asked : .allowed] && records.first?.target == command, "\(command)")
    #expect(records.first?.reason == reason, "\(command)")
    let answered = await events.capabilities(includeLifecycle: true).filter { $0.stage == .responded }
    #expect(answered.map(\.decision) == [asks ? .denied : .allowed] && answered.first?.reason == reason, "\(command)")
    await adapter.disconnect()
}

@Test func claudeTrustRejectionUsesTheSessionDirectory() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    var profile = AgentPermissionProfile.workspace(); profile.shell = .on
    profile.commandSandbox = .init(read: [], write: [], unsandboxed: ["zsh scripts/test.sh"])
    let policy = ClaudeLaunchPolicy(profile, scheduled: false, userChromeEnabled: false)
    let command = "cd \(root.path) && zsh scripts/test.sh"
    #expect(policy.trusts(command, cwd: root.path) && policy.trustRejection(command, cwd: root.path) == nil)
    #expect(!policy.trusts(command, cwd: "/elsewhere") && policy.trustRejection(command, cwd: "/elsewhere") == "cdBeforeScript")
    #expect(policy.trustRejection("zsh scripts/test.sh `id`", cwd: root.path) == "substitution")
    #expect(policy.trustRejection("echo hi", cwd: root.path) == "noGrant")
}

@Test func claudeFullAccessLoadsAccountConnectorsAndAsksBeforeTheirActions() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root, fullAccess: true)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: "connector", fullAccess: true)).value()
    try await waitFor {
        let action = await events.interaction(), completion = await events.completion()
        return action != nil || completion != nil
    }
    let interaction = try #require(await events.interaction())
    #expect(interaction.reason == "mcp__claude_ai_Gmail__send_message")
    _ = try await adapter.answer(interaction.id, session: session, context: descriptor.context, response: .deny).value()
    try await waitFor { await events.completion() != nil }
    let reply = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: home.appendingPathComponent("answer")))["response"]["response"]
    #expect(reply["behavior"].string == "deny")
    let record = try #require(JSONSerialization.jsonObject(with: Data(try String(contentsOf: home.appendingPathComponent("submitted"), encoding: .utf8)
        .split(separator: "\n")[0].utf8)) as? [String: Any])
    let args = try #require(record["args"] as? [String])
    #expect(!args.contains("--strict-mcp-config") && !args.contains("--safe-mode") && args.contains("--disable-slash-commands"))
    let settings = try JSONDecoder().decode(JSONValue.self, from: Data(args[try #require(args.firstIndex(of: "--settings")) + 1].utf8))
    let rules = settings["permissions"]["ask"].array.compactMap(\.string)
    #expect(rules.contains("mcp__claude_ai_*__*send*") && rules.contains("mcp__claude_ai_*__*trash*") && !rules.contains { $0.contains("search") })
    #expect(record["env"] as? [String: String] == ["MCP_TIMEOUT": "30000", "MCP_TOOL_TIMEOUT": "90000", "CLAUDE_CODE_DISABLE_CLAUDE_MDS": "1",
                                                      "CLAUDE_CODE_EMIT_TOOL_USE_SUMMARIES": "1", "MCP_CONNECTION_NONBLOCKING": "false"])
    // The same chat in standard access launches without connectors; their requests fail closed.
    _ = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root, session: session)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: "connector")).value()
    try await waitFor { await events.completionCount() == 2 }
    let standard = try String(contentsOf: home.appendingPathComponent("submitted"), encoding: .utf8).split(separator: "\n")
    try #require(standard.count == 2)
    #expect(standard[1].contains("--strict-mcp-config") && standard[1].contains("--safe-mode"))
    let denied = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: home.appendingPathComponent("answer")))["response"]["response"]
    #expect(denied["behavior"].string == "deny" && denied["message"].string == L10n.text("Неподдерживаемый запрос", "Unsupported request"))
    await adapter.disconnect()
}

@Test func claudeScheduledTurnRunsUnattendedAndItsChatContinuesWithApprovals() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    #expect(descriptor.capabilities.contains(.scheduledExecution))
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root, fullAccess: true)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, fullAccess: true, kind: .scheduled)).value()
    try await waitFor { await events.completion() != nil }
    #expect(await events.completion() == .completed)
    // A follow-up in the run's chat resumes the same session in a fresh CLI that holds connector actions for approval.
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, fullAccess: true)).value()
    try await waitFor { await events.completionCount() == 2 }
    let launches = try String(contentsOf: home.appendingPathComponent("submitted"), encoding: .utf8).split(separator: "\n")
    try #require(launches.count == 2)
    #expect(launches[0].contains("--session-id") && !launches[0].contains(#"\"permissions\""#) && !launches[0].contains("--strict-mcp-config"))
    #expect(launches[1].contains("--resume") && launches[1].contains(#"\"permissions\""#))
    #expect(try await adapter.history(session, context: descriptor.context).value().count == 2)
    await adapter.disconnect()
}

@Test(arguments: [false, true]) func claudeScheduledRoutineLoadsConnectorsOnlyWithTheJobsOptIn(allowed: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    var role = AgentRoleCatalog.preset(AgentRoleID.routineOperator).profile(for: Project(path: root.path))
    role.audit = false
    role = ManagedJob.applyingRemoteConnectors(allowed, to: role)
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root, kind: .scheduled, role: role)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, kind: .scheduled, role: role)).value()
    try await waitFor { await events.completion() != nil }
    let line = try #require(try String(contentsOf: home.appendingPathComponent("submitted"), encoding: .utf8).split(separator: "\n").first)
    let record = try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
    #expect(try #require(record["args"] as? [String]).contains("--strict-mcp-config") == !allowed)
    #expect((record["env"] as? [String: String])?["MCP_CONNECTION_NONBLOCKING"] == (allowed ? "false" : nil))
    await adapter.disconnect()
}

@Test func claudeMessageDuringScheduledBackgroundTasksKeepsThem() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    func lines(_ name: String) throws -> [JSONValue] {
        try String(contentsOf: home.appendingPathComponent(name), encoding: .utf8).split(separator: "\n")
            .map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
    }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root, fullAccess: true)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: "background-hang",
                                                    fullAccess: true, kind: .scheduled)).value()
    try await waitFor { await events.background() == [1] }
    // The user's message goes to the CLI still running the run's sub-agent, with connector approvals applied to it live.
    for count in [2, 3] {
        _ = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root, session: session, fullAccess: true)).value()
        _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, fullAccess: true)).value()
        try await waitFor { await events.completionCount() == count }
    }
    let submitted = try lines("submitted")
    #expect(submitted.count == 3 && Set(submitted.map { $0["pid"] }).count == 1)
    #expect(try String(contentsOf: home.appendingPathComponent("launches"), encoding: .utf8).split(separator: "\n").count == 1)
    let applied = try lines("controls").filter { $0["request"]["subtype"].string == "apply_flag_settings" }
    #expect(applied.count == 1 && applied.first?["request"]["settings"] == ClaudeLaunchPolicy(AgentRoleCatalog.preset(AgentRoleID.fullOperator).profile, scheduled: false, userChromeEnabled: false).settings)
    #expect(await events.subagents().last?.first?.status == .running)
    #expect(await events.diagnostics().isEmpty)
    await adapter.disconnect()
}

@Test(arguments: [false, true]) func claudeModelChangeDuringBackgroundTasksKeepsTheirCLI(refused: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    func lines(_ name: String) throws -> [JSONValue] {
        try String(contentsOf: home.appendingPathComponent(name), encoding: .utf8).split(separator: "\n")
            .map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
    }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: "background-hang",
                                                    model: "claude-fable-5-2", effort: "high", useSubagents: false)).value()
    try await waitFor { await events.completionCount() == 1 }
    if refused { try Data().write(to: home.appendingPathComponent("refuse-flags")) }
    // A different effort and model would need another launch; the running sub-agent keeps its CLI instead.
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session,
                                                    model: "claude-sonnet-5-5", effort: "medium", useSubagents: true)).value()
    try await waitFor { await events.completionCount() == 2 }
    let submitted = try lines("submitted")
    #expect(submitted.count == 2 && Set(submitted.map { $0["pid"] }).count == 1)
    #expect(submitted[0]["model_context"].string == AgentModelContext.instructions(model: "claude-fable-5-2", provider: .claude, useSubagents: false))
    #expect(submitted[1]["model_context"].string == AgentModelContext.instructions(model: refused ? "claude-fable-5-2" : "claude-sonnet-5-5", provider: .claude, useSubagents: true))
    #expect(submitted[1]["prompt"].string == "hello")
    #expect(try String(contentsOf: home.appendingPathComponent("launches"), encoding: .utf8).split(separator: "\n").count == 1)
    let applied = try lines("controls").filter { $0["request"]["subtype"].string == "apply_flag_settings" }
    #expect(applied.map { $0["request"]["settings"] } == [.object(["model": .string("claude-sonnet-5-5"), "effortLevel": .string("medium")])])
    #expect(await events.subagents().last?.first?.status == .running)
    let effort = await events.configOptions().last?.first { $0.id == "effort" }?.current
    #expect(effort == (refused ? "high" : "medium"))
    #expect(await events.diagnostics().count == (refused ? 1 : 0))
    if refused {
        // Once the tasks are done, the next message launches with the new selection.
        try FileManager.default.removeItem(at: home.appendingPathComponent("refuse-flags"))
        _ = try await adapter.stopTasks(nil, session: session, context: descriptor.context).value()
        try await waitFor { await events.subagents().last?.first?.status != .running }
        _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session,
                                                        model: "claude-sonnet-5-5", effort: "medium")).value()
        try await waitFor { await events.completionCount() == 3 }
        let last = try #require(try lines("submitted").last?["args"].array.compactMap(\.string))
        #expect(last[try #require(last.firstIndex(of: "--effort")) + 1] == "medium")
        #expect(try String(contentsOf: home.appendingPathComponent("launches"), encoding: .utf8).split(separator: "\n").count == 2)
    }
    await adapter.disconnect()
}

@Test func claudeDeduplicatesModelContextOnWarmWireAndResetsOnCompactionAndSubagentChange() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    func submittedLines() throws -> [JSONValue] {
        try String(contentsOf: home.appendingPathComponent("submitted"), encoding: .utf8).split(separator: "\n")
            .map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
    }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root)).value()
    let expected = AgentModelContext.instructions(model: "claude-fable-5-2", provider: .claude, useSubagents: false)

    // Turn 1 sends full block; Turn 2 unchanged on same warm wire omits it.
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session,
                                                    prompt: "one", model: "claude-fable-5-2", effort: "high", useSubagents: false)).value()
    try await waitFor { await events.completionCount() == 1 }
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session,
                                                    prompt: "two", model: "claude-fable-5-2", effort: "high", useSubagents: false)).value()
    try await waitFor { await events.completionCount() == 2 }
    // Turn 3 triggers mid-turn compact_boundary (omits on entry because Turn 2 was valid, then invalidates cache).
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session,
                                                    prompt: "compact", model: "claude-fable-5-2", effort: "high", useSubagents: false)).value()
    try await waitFor { await events.completionCount() == 3 }
    // Turn 4 after compaction re-sends the full block.
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session,
                                                    prompt: "four", model: "claude-fable-5-2", effort: "high", useSubagents: false)).value()
    try await waitFor { await events.completionCount() == 4 }
    // Turn 5 changes useSubagents -> re-sends new block.
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session,
                                                    prompt: "five", model: "claude-fable-5-2", effort: "high", useSubagents: true)).value()
    try await waitFor { await events.completionCount() == 5 }

    let submitted = try submittedLines()
    #expect(submitted.count == 5 && Set(submitted.map { $0["pid"] }).count == 1)
    #expect(submitted[0]["model_context"].string == expected)
    #expect(submitted[1]["model_context"].string == "")
    #expect(submitted[2]["model_context"].string == "")
    #expect(submitted[3]["model_context"].string == expected)
    #expect(submitted[4]["model_context"].string == AgentModelContext.instructions(model: "claude-fable-5-2", provider: .claude, useSubagents: true))
    await adapter.disconnect()
}

@Test func claudeLiveSelectionSendsOnlyChangedParts() {
    let old = (model: "claude-opus-5-5", effort: Optional("high"), advisor: Optional("claude-fable-5-1"))
    #expect(ClaudeIntegration.liveSelection(from: old, to: old) == .object([:]))
    #expect(ClaudeIntegration.liveSelection(from: old, to: (model: "claude-opus-5-5", effort: nil, advisor: "")) ==
            .object(["effortLevel": .null, "advisorModel": .null]))
    #expect(ClaudeIntegration.liveSelection(from: (model: "", effort: nil, advisor: nil), to: old) ==
            .object(["model": .string("claude-opus-5-5"), "effortLevel": .string("high"), "advisorModel": .string("claude-fable-5-1")]))
}

@Test @MainActor func claudeScheduledJobRunsAsAChatThatCanBeContinued() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration()
    _ = try await adapter.connect(.init(executable: binary, home: home)).value()
    let model = WorkspaceModel(claudeIntegration: adapter, store: AppStore(file: root.appendingPathComponent("store.sqlite")), claudeHome: home,
                          jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
    let pump = Task { for await event in model.claudeConnection.events { await model.receiveClaude(event) } }
    defer { pump.cancel() }
    var project = Project(path: root.path); project.accessMode = .fullAccess
    model.state.projects = [project]; model.schedulerReady = true
    model.claudeConnected = true; model.claudeAuthenticated = true
    var job = ManagedJob(); job.name = "Morning"; job.prompt = "hello"; job.engine = .claude; job.projectID = project.id
    job.model = "claude-test"; job.effort = ""; job.enabled = true
    #expect(await model.saveJob(job))
    admitScheduledQuotaFixture(model, engine: job.engine)
    await model.launchJob(job.id)
    for task in Array(model.jobTasks.values) { await task.value }
    for _ in 0..<1500 where !(model.jobLedger.runs.first?.status == .completed) { try await Task.sleep(for: .milliseconds(10)) }
    // The run is a regular Claude chat in the app's profile, not a read-only record.
    let run = try #require(model.jobLedger.runs.first)
    let chat = try #require(model.state.chats.first)
    #expect(run.threadID == chat.id && !chat.isScheduledRecord && chat.title == "Morning")
    #expect(chat.nativeSession?.connection == .appClaude && chat.accessMode == .fullAccess)
    #expect(chat.scheduledJobID == job.id && chat.userJoined == nil)
    await model.openChat(chat)
    #expect(model.items.map(\.kind) == ["user", "assistant"])
    model.draft = "hello"
    #expect(model.canSend)
    await model.send()
    #expect(model.chat(chat.id)?.userJoined == true)
    for _ in 0..<1500 where !(!model.isBusy(threadID: chat.id) && model.items.filter { $0.kind == "user" }.count == 2) { try await Task.sleep(for: .milliseconds(10)) }
    let launches = try String(contentsOf: home.appendingPathComponent("submitted"), encoding: .utf8).split(separator: "\n")
    try #require(launches.count == 2)
    #expect(launches[0].contains("claude-test") && !launches[0].contains(#"\"permissions\""#))
    #expect(launches[1].contains("--resume") && launches[1].contains(#"\"permissions\""#))
    #expect(model.state.chats.count == 1 && model.error == nil)
    await model.stopScheduler()
    await model.shutdown()
}

@Test @MainActor func phoneStartsClaudeChatWithChosenModelWhileCodexIsOffline() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration()
    _ = try await adapter.connect(.init(executable: binary, home: home)).value()
    let model = WorkspaceModel(claudeIntegration: adapter, store: AppStore(file: root.appendingPathComponent("store.sqlite")), claudeHome: home,
                          jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
    let pump = Task { for await event in model.claudeConnection.events { await model.receiveClaude(event) } }
    defer { pump.cancel() }
    var project = Project(path: root.path)
    project.defaultChatAccessMode = .fullAccess // The phone may pick full access only up to the project's default role.
    model.state.projects = [project]; model.state.defaultConnection = .appClaude; model.state.claudeModel = "claude-sonnet-5-5"
    let ids = [project.id.uuidString]
    #expect(await model.remoteSnapshot(projects: Set(ids)).projects.first?.canCreateChat == false)
    model.claudeConnected = true; model.claudeAuthenticated = true
    let offered = try #require(await model.remoteSnapshot(projects: Set(ids)).projects.first)
    #expect(offered.canCreateChat == true && offered.settings?.canEdit == true)
    #expect(offered.settings?.options.model == "claude-sonnet-5-5")
    #expect(offered.newChatModels?.map(\.id) == ClaudeModel.catalog.filter { $0.isSupported() }.map(\.id))
    #expect(offered.newChatModels?.allSatisfy { $0.agent == RemoteModelOption.claudeAgent } == true)
    let unknown = RemoteCommand.newChat(owner: UUID().uuidString, device: UUID().uuidString, project: ids[0], text: "hello",
                                        options: RemoteChatOptions(model: "claude-unknown"))
    await #expect(throws: RemoteFailure.self) { try await model.executeRemote(unknown) }
    let command = RemoteCommand.newChat(owner: unknown.owner, device: unknown.device, project: ids[0], text: "hello",
                                        options: RemoteChatOptions(model: "claude-fable-5-1", access: .fullAccess))
    #expect(try await model.executeRemote(command) == "submitted")
    let chat = try #require(model.state.chats.first)
    #expect(chat.id == command.chat && chat.nativeSession?.connection == .appClaude)
    #expect(chat.model == "claude-fable-5-1" && chat.route == .direct && chat.accessMode == .fullAccess)
    #expect(model.chatID == nil && model.state.claudeModel == "claude-sonnet-5-5")
    let submitted = home.appendingPathComponent("submitted")
    for _ in 0..<1500 where (try? String(contentsOf: submitted, encoding: .utf8))?.contains("claude-fable-5-1") != true {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(try String(contentsOf: submitted, encoding: .utf8).contains("claude-fable-5-1"))
    #expect(model.state.chats.count == 1)
    await model.shutdown()
}

@Test(arguments: ["broken", "unknown", "wait"]) func claudeInteractiveUncertainAndInterrupt(_ prompt: String) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root)).value()
    let handle = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: prompt)).value()
    if prompt == "wait" { _ = try await adapter.cancel(handle).value() }
    try await waitFor { await events.completion() != nil }
    #expect(await events.completion() == (prompt == "wait" ? .cancelled : .uncertain))
    #expect(try String(contentsOf: home.appendingPathComponent("submitted"), encoding: .utf8).split(separator: "\n").count == 1)
    await adapter.disconnect()
}

@Test func claudeInteractiveAccountChangeInvalidatesPreparedTurnAndLoginIsIsolated() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home with space")
    let adapter = ClaudeIntegration()
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    guard case .openLocalSignIn(let script) = try await adapter.authenticate(.beginSignIn).value() else { Issue.record("No local sign-in"); return }
    let text = try String(contentsOf: script, encoding: .utf8)
    #expect(text.contains("auth login --claudeai"))
    #expect(text.contains("CLAUDE_CONFIG_DIR=" + home.path))
    #expect(text.contains("/usr/bin/env -i"))
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root)).value()
    try Data("other-account".utf8).write(to: home.appendingPathComponent("account"))
    guard case .rejected(.staleContext) = await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session)) else { Issue.record("Account change accepted"); return }
    #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent("submitted").path))
    await adapter.disconnect()
}

@Test @MainActor func chatSelectionAndDisconnectAreScopedToAgent() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("store.sqlite")), summaryResources: nil)
    let project = Project(path: root.path)
    let codex = Chat(session: .init(connection: .originalCodex, nativeID: "same-native-id"), projectID: project.id, title: "Codex", model: "codex")
    let claude = Chat(session: .init(connection: .appClaude, nativeID: "same-native-id"), projectID: project.id, title: "Claude", model: "claude")
    model.state.projects = [project]; model.state.chats = [codex, claude]; model.projectID = project.id
    model.chatID = claude.id; model.claudeConnected = true; model.claudeAuthenticated = true; model.draft = "hello"
    #expect(model.currentAgent == .appClaude)
    #expect(model.canSend)
    #expect(model.supportsSummaries(claude.id))
    // Summaries run on the chat's own connection; Codex is disconnected here.
    #expect(model.canGenerateSummary(claude.id) && !model.canGenerateSummary(codex.id))
    #expect(model.generationRunner(for: claude.id) === model.claudeSummaryRunner)
    #expect(model.generationEnvironment(for: claude.id, workspace: "w").home == model.claudeHome)
    // An idle chat waiting for background tasks says so and holds a restart until its agent resumes.
    await model.receive(.init(session: claude.nativeSession, payload: .background(tasks: 2)))
    #expect(model.backgroundWaitNotice(claude.id)?.contains("2") == true && model.backgroundWaitNotice(codex.id) == nil)
    #expect(model.restartBlockers.contains(L10n.text("Ждёт фоновые задачи: ", "Waiting for background tasks: ") + "Claude"))
    #expect(!model.readyForRestart)
    await model.receive(.init(session: claude.nativeSession, payload: .started(turn: "claude-turn")))
    #expect(model.backgroundWaits.isEmpty && model.backgroundWaitNotice(claude.id) == nil)
    // Sub-agent previews belong to their own chat and disappear with an empty list.
    let subagent = AgentSubagent(id: "a1", title: "Check", type: nil, prompt: "", background: true, depth: 1, startedAt: Date())
    await model.receive(.init(session: claude.nativeSession, payload: .subagents([subagent])))
    #expect(model.subagents[claude.id] == [subagent] && model.subagents[codex.id] == nil)
    #expect(SubagentsBar.summary([subagent]) == L10n.text("Подагенты: работают 1", "Sub-agents: 1 running"))
    // An ended sub-agent whose own command still runs waits for it.
    let ended = AgentSubagent(id: "a2", title: "UI", type: nil, prompt: "", background: true, depth: 1, status: .completed, startedAt: Date())
    let command = AgentBackgroundTask(id: "s1", kind: .shell, title: "UI tests", parentID: "a2", startedAt: Date())
    #expect(SubagentsBar.summary([ended], tasks: [command]) == L10n.text("Подагенты: ждут фоновые задачи 1 · Фоновые задачи: работают 1",
                                                                           "Sub-agents: 1 waiting for background tasks · Background tasks: 1 running"))
    await model.receive(.init(session: claude.nativeSession, payload: .backgroundTasks([command])))
    #expect(model.backgroundTasks[claude.id] == [command] && model.backgroundTasks[codex.id] == nil)
    // Running sub-agents or background tasks hold a restart even before the background wait is reported; finished ones do not.
    await model.receive(.init(session: claude.nativeSession, payload: .completed(.init(id: "claude-turn", status: .completed, hasError: false, error: nil,
        history: AgentHistoryTurn(id: "claude-turn", items: [], startedAt: nil, completedAt: nil, duration: nil, isComplete: true)))))
    #expect(model.backgroundWorkChatIDs == [claude.id] && !model.readyForRestart)
    #expect(model.restartBlockers.contains(L10n.text("Ждёт фоновые задачи: ", "Waiting for background tasks: ") + "Claude"))
    var finished = subagent; finished.status = .completed
    await model.receive(.init(session: claude.nativeSession, payload: .subagents([finished])))
    #expect(model.backgroundWorkChatIDs == [claude.id] && !model.readyForRestart)
    var finishedCommand = command; finishedCommand.status = .completed
    await model.receive(.init(session: claude.nativeSession, payload: .backgroundTasks([finishedCommand])))
    #expect(model.backgroundWorkChatIDs.isEmpty)
    await model.receive(.init(session: claude.nativeSession, payload: .subagents([])))
    await model.receive(.init(session: claude.nativeSession, payload: .backgroundTasks([])))
    #expect(model.subagents.isEmpty && model.backgroundTasks.isEmpty)
    await model.receive(.init(session: claude.nativeSession, payload: .started(turn: "claude-turn-2")))
    await model.receive(.init(session: codex.nativeSession, payload: .started(turn: "codex-turn")))
    await model.receive(.init(session: nil, payload: .disconnected))
    #expect(model.isBusy(threadID: claude.id))
    #expect(!model.isBusy(threadID: codex.id))
    #expect(try model.clientForChat(claude.id) === model.claudeConnection)
    #expect(try model.clientForChat(codex.id) === model.connection)
}

@Test @MainActor func claudeHandoffAndArchiveUseAppMetadataWithoutDispatch() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration()
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let store = AppStore(file: root.appendingPathComponent("store.sqlite"))
    let model = WorkspaceModel(claudeIntegration: adapter, store: store,
                          summaryResources: claudeSkills, summaryHome: root.appendingPathComponent("codex"), claudeHome: home)
    let project = Project(path: root.path)
    model.state.projects = [project]; model.projectID = project.id
    model.claudeConnected = true; model.claudeAuthenticated = true
    let session = try await model.claudeConnection.createSession(projectPath: root.path,
                                                                 permissions: AgentRoleCatalog.preset(AgentRoleID.developer).profile,
                                                                 model: "claude-opus-5-5", route: .direct, context: descriptor.context)
    let chat = Chat(session: session, projectID: project.id, title: "Claude review", model: "claude-opus-5-5")
    model.state.chats = [chat]; model.chatID = chat.id
    #expect(chat.nativeSession?.connection == .appClaude)
    #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent("submitted").path))
    await model.renameChat(chat.id, title: "Claude review")
    await model.setChatArchived(chat.id, archived: true)
    #expect(model.isArchived(chat.id))
    #expect(model.archiveSummaries[chat.id] == nil)
    await model.queueMissingArchiveSummaries()
    await model.summaryTask?.value
    // A chat without turns has nothing to summarize: the record completes without a model call.
    #expect(model.archiveSummaries[chat.id]?.status == .ready)
    #expect(model.archiveSummaries[chat.id]?.partCount == 0)
    #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent("generated").path))
    await model.setChatArchived(chat.id, archived: false)
    #expect(!model.isArchived(chat.id))
    await adapter.disconnect()
}

@Test func claudeInvalidAuthStatusCannotReuseEarlierAuthentication() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration()
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root)).value()
    try Data().write(to: home.appendingPathComponent("invalid-auth"))
    guard case .failed = await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session)) else { Issue.record("Malformed account status allowed dispatch"); return }
    #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent("submitted").path))
    await adapter.disconnect()
}

@Test func claudeProjectPathsResolveAliasesNewFilesAndDenyEscapingSymlinks() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let workspace = root.appendingPathComponent("workspace")
    try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
    let alias = root.appendingPathComponent("alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: workspace)
    #expect(ClaudeIntegration.isWithinProject(alias.appendingPathComponent("new/f.txt").path, cwd: workspace.path))
    #expect(ClaudeIntegration.isWithinProject("nested/new.txt", cwd: workspace.path))
    let escape = workspace.appendingPathComponent("escape")
    try FileManager.default.createSymbolicLink(at: escape, withDestinationURL: root)
    #expect(!ClaudeIntegration.isWithinProject("escape/new.txt", cwd: workspace.path))
    #expect(!ClaudeIntegration.isWithinProject("../new.txt", cwd: workspace.path))
    try FileManager.default.createSymbolicLink(at: workspace.appendingPathComponent("dangling"), withDestinationURL: root.appendingPathComponent("missing"))
    #expect(!ClaudeIntegration.isWithinProject("dangling/new.txt", cwd: workspace.path))
}

@Test func claudeUsageMeterMergesRepeatedBlocksAndAbandonedTurns() {
    var meter = ClaudeUsageMeter(base: .init(input: 50, cached: 10, output: 3), window: 200_000, last: 53)
    let start: JSONValue = .object(["input_tokens": .number(4), "cache_creation_input_tokens": .number(6), "cache_read_input_tokens": .number(90), "output_tokens": .number(1)])
    var changed = meter.observe(message: "a", usage: start); #expect(changed)
    changed = meter.observe(message: "a", usage: start); #expect(!changed)
    changed = meter.observe(message: "a", usage: .object(["output_tokens": .number(7)])); #expect(changed)
    #expect(meter.last == 107)
    #expect(meter.total == TokenCounters(input: 150, cached: 100, output: 10))
    changed = meter.observe(message: "b", usage: .object(["unexpected": .bool(true)])); #expect(!changed)
    changed = meter.observe(message: "b", usage: .object(["input_tokens": .number(1), "cache_read_input_tokens": .number(110), "output_tokens": .number(2)])); #expect(changed)
    #expect(meter.last == 113)
    // A smaller turn summary cannot shrink what the stream already reported.
    var reported = meter
    reported.complete(result: .object(["usage": .object(["input_tokens": .number(1), "output_tokens": .number(1)])]))
    #expect(reported.base == TokenCounters(input: 261, cached: 210, output: 12))
    #expect(reported.window == 200_000)
    meter.abandon()
    #expect(meter.base == TokenCounters(input: 261, cached: 210, output: 12))
    #expect(meter.snapshot().contextFraction == 113.0 / 200_000)
    #expect(ClaudeUsageMeter.window(.object(["x": .object(["contextWindow": .number(1_000_000), "inputTokens": .number(500)]),
        "y": .object(["contextWindow": .number(200_000), "inputTokens": .number(5)])]), model: "unknown") == 1_000_000)
}

@MainActor @Test func usageFooterShowsSizeBeforeWindowIsKnown() {
    #expect(UsageDetail.footer(nil, language: .english) == "Context: no data")
    #expect(UsageDetail.footer(UsageSnapshot(last: 12_345), language: .english) == "Context: 12\u{a0}345 tokens")
    #expect(UsageDetail.footer(UsageSnapshot(last: 500, window: 1000), language: .english) == "Context ≈50%")
    #expect(UsageDetail.footer(UsageSnapshot(last: 12_345), language: .russian) == "Контекст (токены): 12\u{a0}345")
    #expect(UsageDetail.footer(UsageSnapshot(last: 500, window: 1000), language: .russian) == "Контекст ≈50%")
    #expect(UsageDetail.footer(nil, language: .russian) == "Контекст: нет данных")
}

@Test func claudeUsageMeterRecordsRequestTimeAndCacheLifetime() {
    var meter = ClaudeUsageMeter(base: nil, window: 200_000, last: nil)
    let first = Date(timeIntervalSince1970: 1000), second = Date(timeIntervalSince1970: 1600)
    #expect(meter.snapshot().lastRequestAt == nil && meter.snapshot().cacheTTL == nil)
    let written: JSONValue = .object(["input_tokens": .number(3), "cache_creation_input_tokens": .number(500), "cache_read_input_tokens": .number(0),
                                      "cache_creation": .object(["ephemeral_5m_input_tokens": .number(0), "ephemeral_1h_input_tokens": .number(500)])])
    _ = meter.observe(message: "a", usage: written, at: first)
    // Repeated blocks and the final delta of the same call do not move the request time.
    _ = meter.observe(message: "a", usage: .object(["output_tokens": .number(9)]), at: second)
    #expect(meter.lastRequestAt == first && meter.cacheTTL == 3600)
    // A call that only reads the cache keeps the known lifetime; a 5-minute write replaces it.
    _ = meter.observe(message: "b", usage: .object(["input_tokens": .number(1), "cache_read_input_tokens": .number(500)]), at: second)
    #expect(meter.lastRequestAt == second && meter.cacheTTL == 3600)
    _ = meter.observe(message: "c", usage: .object(["input_tokens": .number(1), "cache_creation": .object(["ephemeral_5m_input_tokens": .number(20)])]), at: second)
    #expect(meter.cacheTTL == 300)
    let snapshot = meter.snapshot(at: Date(timeIntervalSince1970: 5000))
    #expect(snapshot.lastRequestAt == second && snapshot.cacheTTL == 300 && snapshot.measuredAt == Date(timeIntervalSince1970: 5000))
}

@Test func promptCacheStateFollowsTheLifetime() {
    let requested = Date(timeIntervalSince1970: 0)
    let hour = UsageSnapshot(lastRequestAt: requested, cacheTTL: 3600)
    #expect(UsageSnapshot().cacheState(now: requested) == nil)
    #expect(UsageSnapshot(lastRequestAt: requested).cacheState(now: requested) == nil)
    #expect(hour.cacheState(now: requested.addingTimeInterval(600)) == .warm(remaining: 3000))
    #expect(hour.cacheState(now: requested.addingTimeInterval(3300)) == .expiring(remaining: 300))
    #expect(hour.cacheState(now: requested.addingTimeInterval(3600)) == .cold)
    // A 5-minute cache warns in its last minute.
    let short = UsageSnapshot(lastRequestAt: requested, cacheTTL: 300)
    #expect(short.cacheState(now: requested.addingTimeInterval(200)) == .warm(remaining: 100))
    #expect(short.cacheState(now: requested.addingTimeInterval(240)) == .expiring(remaining: 60))
    #expect(!PromptCacheState.warm(remaining: 1).needsAttention && PromptCacheState.cold.needsAttention)
    // Older saved snapshots without the new fields still decode.
    let old = try? JSONDecoder().decode(UsageSnapshot.self, from: Data(#"{"last":5,"measuredAt":0}"#.utf8))
    #expect(old?.last == 5 && old?.lastRequestAt == nil && old?.cacheTTL == nil)
}

@MainActor @Test func cacheBadgeShowsMinutesLeftInBothLanguages() {
    #expect(UsageDetail.cacheBadge(.warm(remaining: 2500), language: .english) == "Cache: 42 min")
    #expect(UsageDetail.cacheBadge(.expiring(remaining: 10), language: .russian) == "Кэш: 1 мин")
    #expect(UsageDetail.cacheBadge(.cold, language: .english) == "Cache expired")
    #expect(UsageDetail.cacheBadge(.cold, language: .russian) == "Кэш остыл")
    #expect(UsageDetail.cacheLifetime(3600, language: .russian) == "1 ч" && UsageDetail.cacheLifetime(300, language: .english) == "5 min")
    #expect(UsageDetail.cacheRemaining(.warm(remaining: 2500), ttl: 3600, language: .english) == "42 of 60 min")
    #expect(UsageDetail.cacheRemaining(.warm(remaining: 3600), ttl: 3600, language: .russian) == "60 из 60 мин")
    #expect(UsageDetail.cacheRemaining(.expiring(remaining: 10), ttl: 300, language: .russian) == "1 из 5 мин")
    #expect(UsageDetail.cacheRemaining(.cold, ttl: 3600, language: .english) == "Expired")
    #expect(UsageDetail.cacheRemaining(.cold, ttl: 3600, language: .russian) == "Остыл")
}

@MainActor @Test func usageDetailGroupsTokenThousandsWithSpaces() {
    #expect(UsageDetail.tokens(0) == "0" && UsageDetail.tokens(999) == "999")
    #expect(UsageDetail.tokens(1_000) == "1\u{a0}000")
    #expect(UsageDetail.tokens(382_863) == "382\u{a0}863")
    #expect(UsageDetail.tokens(43_690_429) == "43\u{a0}690\u{a0}429")
    #expect(UsageDetail.tokens(-12_345) == "-12\u{a0}345")
    #expect(ContextRing.percent(UsageSnapshot(last: 57_819, window: 1_000_000)) == "6%")
    #expect(ContextRing.percent(UsageSnapshot(last: 1_000, window: 1_000)) == "100%")
    #expect(ContextRing.percent(UsageSnapshot(last: 57_819)) == nil && ContextRing.percent(nil) == nil)
}

@MainActor @Test func contextRingSummaryAndModelChipTitleInBothLanguages() {
    let half = UsageSnapshot(last: 500, window: 1000)
    #expect(ContextRing.summary(nil, cache: nil, language: .english) == "Context: no data")
    #expect(ContextRing.summary(half, cache: .warm(remaining: 2500), language: .english) == "Context ≈50% · Cache: 42 min")
    #expect(ContextRing.summary(half, cache: .cold, language: .russian) == "Контекст ≈50% · Кэш остыл")
    // The cost explanation accompanies the dot only.
    #expect(ContextRing.help(half, cache: .cold).hasSuffix(UsageDetail.cacheHelp))
    #expect(ContextRing.help(half, cache: .expiring(remaining: 30)).hasSuffix(UsageDetail.cacheHelp))
    #expect(!ContextRing.help(half, cache: .warm(remaining: 2500)).contains(UsageDetail.cacheHelp))
    #expect(ModelChip.title(model: "Opus 5.5", effort: "High") == "Opus 5.5 · High")
    #expect(ModelChip.title(model: "Auto", effort: nil) == "Auto")
    #expect(!ContextRing.shouldSuggestCompact(nil))
    #expect(!ContextRing.shouldSuggestCompact(UsageSnapshot(last: 640_000)))
    #expect(!ContextRing.shouldSuggestCompact(UsageSnapshot(last: 649, window: 1_000)))
    #expect(ContextRing.shouldSuggestCompact(UsageSnapshot(last: 650, window: 1_000)))
    #expect(ContextRing.shouldSuggestCompact(UsageSnapshot(last: 850, window: 1_000)))
}

private let claudeSkills = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Skills")
private actor StartCounter {
    var value = 0
    func increment() { value += 1 }
}
private func generationRequest(_ recipe: AgentGenerationRequest.Recipe, context: AgentContext, session: AgentSessionReference,
                               input: String, id: UUID = UUID()) -> AgentGenerationRequest {
    .init(id: id, source: session, recipe: recipe, historicalInput: input, model: .init(context: context, model: "claude-test"), route: .direct, language: "en")
}
private func generatedCalls(_ home: URL) -> [JSONValue] {
    guard let text = try? String(contentsOf: home.appendingPathComponent("generated"), encoding: .utf8) else { return [] }
    return text.split(separator: "\n").compactMap { try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
}
/// Connects the fixture and completes one "hello" turn, returning the source chunk to summarize.
private func completedClaudeSession(_ adapter: ClaudeIntegration, binary: URL, home: URL, root: URL) async throws -> (AgentDescriptor, AgentSessionReference, SummarySource.Chunk) {
    let events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session)).value()
    try await waitFor { await events.completion() != nil }
    let source = try await adapter.summarySource(session, context: descriptor.context).value()
    let chunks = try SummarySource(digest: source.digest, fragments: source.fragments.map { .init(reference: $0.reference, kind: $0.kind, text: $0.text) },
                                   turnDates: source.turnDates, omittedDetails: source.omittedDetails).chunks
    return (descriptor, session, try #require(chunks.first))
}

@Test func claudeIsolatedGenerationSummarizesTitlesAndHandsOffWithoutTouchingSource() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration()
    let (descriptor, session, chunk) = try await completedClaudeSession(adapter, binary: binary, home: home, root: root)
    #expect(descriptor.capabilities.contains(.isolatedGeneration))
    #expect(chunk.fragments.map(\.kind) == ["userMessage", "agentMessage"])
    #expect(chunk.fragments.first?.text == "hello")
    let workspace = root.appendingPathComponent("workspace")
    let environment = AgentGenerationEnvironment(executable: nil, home: home, workspace: workspace,
                                                 recipeDirectory: claudeSkills.appendingPathComponent("archive-summary"))
    let starts = StartCounter()
    let request = generationRequest(.archiveSummaryV1, context: descriptor.context, session: session, input: chunk.json)
    guard case .summary(let summary, let usage, _) = try await adapter.generate(request, environment: environment, willStart: { await starts.increment() }).value() else {
        Issue.record("No summary"); return
    }
    #expect(summary.overview == "Fixture overview")
    #expect(summary.activities.first?.evidence == [chunk.fragments[0].reference])
    #expect(usage == AgentUsage(input: 100, cachedInput: 70, output: 5))
    #expect(await starts.value == 1)
    guard case .rejected(.unknownRequest) = await adapter.generate(request, environment: environment, willStart: {}) else { Issue.record("Replay accepted"); return }
    guard case .title(let title) = try await adapter.generate(generationRequest(.chatTitleV1, context: descriptor.context, session: session, input: "hello"),
                                                              environment: environment, willStart: {}).value() else { Issue.record("No title"); return }
    #expect(title == "Fixture title")
    let calls = generatedCalls(home)
    #expect(calls.count == 2)
    #expect(calls.allSatisfy { ($0["cwd"].string ?? "").hasSuffix("/workspace") })
    #expect(calls[0]["input"].string?.hasPrefix("The following JSON is historical evidence") == true)
    // Generation never resumes or extends the source conversation.
    #expect(try String(contentsOf: home.appendingPathComponent("submitted"), encoding: .utf8).split(separator: "\n").count == 1)
    #expect(try await adapter.history(session, context: descriptor.context).value().count == 1)
    await adapter.disconnect()
}

@Test func claudeDiagnosesAnIncidentWithoutASourceSession() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration()
    let (descriptor, _, _) = try await completedClaudeSession(adapter, binary: binary, home: home, root: root)
    let request = AgentGenerationRequest(source: nil, recipe: .autonomyIncidentTriageV1, historicalInput: "<incident-evidence-1>",
                                         model: .init(context: descriptor.context, model: "claude-test"), route: .direct, language: "ru")
    let environment = AgentGenerationEnvironment(executable: nil, home: home, workspace: root.appendingPathComponent("workspace"))
    guard case .autonomyIncidentTriage(let outcome, let usage) = try await adapter.generate(request, environment: environment, willStart: {}).value() else {
        Issue.record("No diagnosis"); return
    }
    #expect(outcome == .init(action: .fix, rootCause: "Fixture rootCause", regressionTestPlan: "Fixture regressionTestPlan",
                             recommendedUserAction: "Fixture recommendedUserAction"))
    #expect(usage == AgentUsage(input: 100, cachedInput: 70, output: 5))
    // The fixture itself refuses a call with tools, MCP servers or settings.
    let call = try #require(generatedCalls(home).first)
    #expect(call["input"].string == "<incident-evidence-1>")
    #expect(call["args"].array.contains { $0.string?.contains("untrusted data") == true && $0.string?.contains("in Russian") == true })
    #expect(ClaudeIntegration.generationTimeout(for: .autonomyIncidentTriageV1) == 90 && ClaudeIntegration.generationEffort(for: request) == .low)
    await adapter.disconnect()
}

@Test func claudeGroomsABacklogItemWithoutASourceSession() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration()
    let (descriptor, _, _) = try await completedClaudeSession(adapter, binary: binary, home: home, root: root)
    let request = AgentGenerationRequest(source: nil, recipe: .autonomyBacklogGroomV1, historicalInput: "<backlog-item-1>",
                                         model: .init(context: descriptor.context, model: "claude-test"), route: .direct, language: "ru")
    let environment = AgentGenerationEnvironment(executable: nil, home: home, workspace: root.appendingPathComponent("workspace"))
    guard case .autonomyBacklogGroom(let outcome, let usage) = try await adapter.generate(request, environment: environment, willStart: {}).value() else {
        Issue.record("No proposal"); return
    }
    #expect(outcome == .init(action: .groomed, summary: "Fixture summary", effort: "light"))
    #expect(usage == AgentUsage(input: 100, cachedInput: 70, output: 5))
    // The fixture itself refuses a call with tools, MCP servers or settings.
    let call = try #require(generatedCalls(home).first)
    #expect(call["input"].string == "<backlog-item-1>")
    #expect(call["args"].array.contains { $0.string?.contains("untrusted data") == true && $0.string?.contains("in Russian") == true })
    #expect(ClaudeIntegration.generationTimeout(for: .autonomyBacklogGroomV1) == 90 && ClaudeIntegration.generationEffort(for: request) == .low)
    await adapter.disconnect()
}

@Test(arguments: ["error", "invalid", "hang"]) func claudeIsolatedGenerationFailuresAreReportedWithoutRetry(_ mode: String) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration()
    let (descriptor, session, chunk) = try await completedClaudeSession(adapter, binary: binary, home: home, root: root)
    try Data(mode.utf8).write(to: home.appendingPathComponent("generation-mode"))
    let request = generationRequest(.archiveSummaryV1, context: descriptor.context, session: session, input: chunk.json)
    let environment = AgentGenerationEnvironment(executable: nil, home: home, workspace: root.appendingPathComponent("workspace"),
                                                 recipeDirectory: claudeSkills.appendingPathComponent("archive-summary"))
    let task = Task { await adapter.generate(request, environment: environment, willStart: {}) }
    if mode == "hang" {
        try await waitFor { !generatedCalls(home).isEmpty }
        await adapter.cancelGeneration(request.id)
    }
    guard case .failed(let failure) = await task.value else { Issue.record("Failure was not reported"); return }
    // A stopped call may already have run; a returned error or rejected result is a known outcome.
    #expect(failure.delivery == (mode == "hang" ? .uncertain : .confirmed))
    #expect(generatedCalls(home).count == 1)
    await adapter.disconnect()
}

@Test func claudeIsolatedGenerationRejectsForeignProfilesAndConnections() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration()
    let (descriptor, session, chunk) = try await completedClaudeSession(adapter, binary: binary, home: home, root: root)
    let request = generationRequest(.archiveSummaryV1, context: descriptor.context, session: session, input: chunk.json)
    let foreign = AgentGenerationEnvironment(executable: nil, home: root.appendingPathComponent("other"), workspace: root.appendingPathComponent("workspace"),
                                             recipeDirectory: claudeSkills.appendingPathComponent("archive-summary"))
    guard case .rejected(.wrongConnection) = await adapter.generate(request, environment: foreign, willStart: {}) else { Issue.record("Foreign profile accepted"); return }
    let codex = generationRequest(.chatTitleV1, context: descriptor.context, session: .init(connection: .originalCodex, nativeID: session.nativeID), input: "hello")
    let local = AgentGenerationEnvironment(executable: nil, home: home, workspace: root.appendingPathComponent("workspace"))
    guard case .rejected(.wrongConnection) = await adapter.generate(codex, environment: local, willStart: {}) else { Issue.record("Codex source accepted"); return }
    guard case .rejected(.wrongConnection) = await adapter.summarySource(.init(connection: .originalCodex, nativeID: session.nativeID), context: descriptor.context) else {
        Issue.record("Codex source read"); return
    }
    #expect(generatedCalls(home).isEmpty)
    await adapter.disconnect()
}

@Test @MainActor func claudeArchivedChatIsSummarizedOnItsOwnConnection() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration()
    let (_, session, _) = try await completedClaudeSession(adapter, binary: binary, home: home, root: root)
    let store = AppStore(file: root.appendingPathComponent("store.sqlite"))
    let model = WorkspaceModel(claudeIntegration: adapter, store: store,
                          summaryResources: claudeSkills, summaryHome: root.appendingPathComponent("codex"), claudeHome: home)
    let project = Project(path: root.path)
    let chat = Chat(session: session, projectID: project.id, title: "Claude", model: "")
    model.state.projects = [project]; model.state.chats = [chat]
    model.state.model = "codex-model"; model.state.claudeModel = "claude-test"
    // Codex stays disconnected: Claude chats must not depend on it.
    model.claudeConnected = true; model.claudeAuthenticated = true
    #expect(model.canGenerateSummary(chat.id))
    await model.setChatArchived(chat.id, archived: true)
    await model.queueMissingArchiveSummaries()
    await model.summaryTask?.value
    let record = try #require(model.archiveSummaries[chat.id])
    #expect(record.status == .ready)
    #expect(record.model == "claude-test")
    #expect(record.parts.first?.content.overview == "Fixture overview")
    #expect(try await store.loadArchiveSummaries()[chat.id]?.status == .ready)
    let calls = generatedCalls(home)
    #expect(calls.count == 1)
    #expect(calls.first?["args"].array.contains(.string("claude-test")) == true)
    await model.shutdown()
}

@Test func claudeBackgroundTasksResumeTheChatOnTheirOwn() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: "background")).value()
    // The CLI outlives the turn while its background task runs, then starts a turn of its own.
    try await waitFor { await events.completionCount() == 2 }
    #expect(await events.startedCount() == 2)
    #expect(await events.background() == [1, 0])
    let history = try await adapter.history(session, context: descriptor.context).value()
    // Sub-agent messages stay out of the chat's own reply and go to the sub-agent preview.
    #expect(history.map { $0.items.map(\.text) } == [["background", "launched"], ["woke"]])
    let preview = try #require(await events.subagents().last?.first)
    #expect(preview.title == "Check sources" && preview.background && preview.status == .completed && preview.report == "sub-report")
    #expect(preview.steps.map(\.kind) == [.text, .tool, .result, .text] && preview.steps[1].text == "Read: a.txt")
    #expect(preview.tokens == 120 && preview.toolUses == 1 && preview.endedAt != nil)
    #expect(await events.subagents().contains { $0.first?.activity == "Reading a.txt" })
    // Nothing is left to wait for, so the CLI stays warm and the next message goes to the same process.
    _ = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root, session: session)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session)).value()
    try await waitFor { await events.completionCount() == 3 }
    // A new user message starts a fresh round: finished sub-agents leave the preview.
    #expect(await events.subagents().last == [])
    #expect(try String(contentsOf: home.appendingPathComponent("launches"), encoding: .utf8).split(separator: "\n").count == 1)
    #expect(await events.diagnostics().isEmpty)
    await adapter.disconnect()
}

@Test func claudeInterruptDuringBackgroundTasksKeepsSubagentsAliveForNextMessage() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root)).value()
    let handle = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: "background-wait")).value()
    try await waitFor { await events.subagents().last?.first?.status == .running }
    // Interrupting the main turn must keep the CLI and its running background sub-agent alive.
    guard case .success(.requested) = await adapter.cancel(handle) else { Issue.record("cancel failed"); return }
    try await waitFor { await events.completionCount() == 1 }
    #expect(await events.completion() == .cancelled)
    #expect(await events.subagents().last?.first?.status == .running)
    #expect(await events.background().last == 1)
    // Pushing a new message into the main chat reuses the same CLI process while the sub-agent stays running.
    _ = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root, session: session)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: "follow-up")).value()
    try await waitFor { await events.completionCount() == 2 }
    #expect(await events.completions() == [.cancelled, .completed])
    #expect(await events.subagents().last?.first?.status == .running)
    #expect(try String(contentsOf: home.appendingPathComponent("launches"), encoding: .utf8).split(separator: "\n").count == 1)
    #expect(await events.diagnostics().isEmpty)
    await adapter.disconnect()
}

@Test func claudeWarmCliTurnAfterATaskEndedEarlyReachesTheChat() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let developer = AgentRoleCatalog.preset(AgentRoleID.developer).profile
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root, role: developer)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: "background-early", role: developer)).value()
    // The task ended before the result, so no wait began; the warm CLI's own turn still shows and asks the user.
    try await waitFor { await events.interaction() != nil }
    let interaction = try #require(await events.interaction())
    guard case .success = await adapter.answer(interaction.id, session: session, context: descriptor.context, response: .deny) else {
        Issue.record("answer failed"); return
    }
    // Its end keeps the CLI warm, so the next queued notification gets its own turn too.
    try await waitFor { await events.completionCount() == 3 }
    #expect(await events.startedCount() == 3)
    #expect(await events.background().allSatisfy { $0 == 0 })
    let history = try await adapter.history(session, context: descriptor.context).value()
    #expect(history.map { $0.items.map(\.text) }.dropFirst().map { $0.first } == ["woke 1", "woke 2"])
    _ = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root, session: session, role: developer)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, role: developer)).value()
    try await waitFor { await events.completionCount() == 4 }
    #expect(try String(contentsOf: home.appendingPathComponent("launches"), encoding: .utf8).split(separator: "\n").count == 1)
    #expect(await events.diagnostics().isEmpty)
    await adapter.disconnect()
}

@Test func claudeOwnTurnBeforeTheQueuedMessageDoesNotEndTheUserTurn() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: "notified")).value()
    try await waitFor { await events.completionCount() == 1 }
    // The user's turn ends with the reply to the message, not with the result of the CLI's own turn before it.
    let history = try await adapter.history(session, context: descriptor.context).value()
    #expect(history.map { $0.items.map(\.text) } == [["notified", "No response requested.", "handled"]])
    #expect(await events.startedCount() == 1)
    await adapter.disconnect()
}

@Test func claudeOwnTurnBeforeTheMessageIsReadDoesNotEndTheUserTurn() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: "notified-unread")).value()
    try await waitFor { await events.completionCount() == 1 }
    // The CLI's own turn ended before the message was even queued; the user's turn still ends with its reply.
    let history = try await adapter.history(session, context: descriptor.context).value()
    #expect(history.map { $0.items.map(\.text) } == [["notified-unread", "handled"]])
    #expect(await events.startedCount() == 1)
    await adapter.disconnect()
}

@Test func claudeOwnTurnDuringStartupDoesNotCloseTheNewProcess() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root)).value()
    try Data().write(to: home.appendingPathComponent("own-turn"))
    // The CLI's own turn ends before `initialize` is answered; the user's message is still delivered to the same process.
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session)).value()
    try await waitFor { await events.completionCount() == 1 }
    let history = try await adapter.history(session, context: descriptor.context).value()
    #expect(history.last?.items.map(\.text).last == "hello")
    #expect(await events.startedCount() == 1)
    #expect(try String(contentsOf: home.appendingPathComponent("launches"), encoding: .utf8).split(separator: "\n").count == 1)
    await adapter.disconnect()
}

@Test func claudeStopsOneBackgroundTaskWithoutEndingTheChat() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(backgroundWaitLimit: .seconds(10), backgroundSettleDelay: .milliseconds(100)), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    func stops() throws -> [String] {
        try String(contentsOf: home.appendingPathComponent("controls"), encoding: .utf8).split(separator: "\n")
            .map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8))["request"] }
            .filter { $0["subtype"].string == "stop_task" }.compactMap { $0["task_id"].string }
    }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: "background-hang")).value()
    try await waitFor { await events.background().last == 1 }
    // A task that is not running needs no stop: nothing reaches the CLI and it is not an error.
    guard case .success = await adapter.stopTasks("other", session: session, context: descriptor.context) else {
        Issue.record("stopping a task that is not running failed"); return
    }
    let sent = FileManager.default.fileExists(atPath: home.appendingPathComponent("controls").path) ? try stops() : []
    #expect(sent.isEmpty)
    // The CLI's refusal is reported with its own text; the chat stays connected and the task keeps running.
    try Data().write(to: home.appendingPathComponent("refuse-stop"))
    guard case .failed(let failure) = await adapter.stopTasks(nil, session: session, context: descriptor.context) else {
        Issue.record("refusal was not reported"); return
    }
    #expect(failure.delivery == .confirmed && failure.diagnostic?.contains("Task is busy") == true)
    #expect(await events.subagents().last?.first?.status == .running)
    try FileManager.default.removeItem(at: home.appendingPathComponent("refuse-stop"))
    guard case .success = await adapter.stopTasks("b1", session: session, context: descriptor.context) else {
        Issue.record("stop failed"); return
    }
    #expect(try stops() == ["b1", "b1"])
    try await waitFor { await events.background().last == 0 }
    #expect(await events.subagents().last?.first?.status == .stopped)
    #expect(await events.diagnostics().isEmpty)
    // The released CLI stays warm: the next message reuses it.
    _ = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root, session: session)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session)).value()
    try await waitFor { await events.completionCount() == 2 }
    #expect(try String(contentsOf: home.appendingPathComponent("launches"), encoding: .utf8).split(separator: "\n").count == 1)
    await adapter.disconnect()
}

@Test func claudeShowsAndStopsABackgroundCommand() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(backgroundWaitLimit: .seconds(60), backgroundSettleDelay: .milliseconds(100)), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: "background-shell")).value()
    try await waitFor { await events.background().last == 1 }
    let task = try #require(await events.tasks().last?.first)
    #expect(task.id == "s1" && task.kind == .shell && task.title == "Start the dev server" && task.command == "npm run dev" && task.status == .running)
    // The output comes back as plain text: colors dropped, a redrawn progress line reduced to its last state.
    let output = try await adapter.taskOutput("s1", session: session, context: descriptor.context).value()
    #expect(output == .init(text: "ready on :3000\nbuilding 100%\n", totalBytes: 20000, truncated: true))
    // Only this session's commands with an output can be read.
    guard case .rejected = await adapter.taskOutput("b1", session: session, context: descriptor.context) else {
        Issue.record("an unknown task was read"); return
    }
    guard case .success = await adapter.stopTasks("s1", session: session, context: descriptor.context) else {
        Issue.record("stop failed"); return
    }
    try await waitFor { await events.tasks().last?.first?.status == .stopped }
    try await waitFor { await events.background().last == 0 }
    #expect(await events.diagnostics().isEmpty)
    // The next message drops the finished command from the list.
    _ = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root, session: session)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session)).value()
    try await waitFor { await events.completionCount() == 2 }
    #expect(await events.tasks().last?.isEmpty == true)
    await adapter.disconnect()
}

@Test(arguments: ["background-shell-wait", "background-shell-wait-no-level"])
func claudeInterruptTurnPreservesRunningBackgroundCommand(_ prompt: String) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(backgroundWaitLimit: .seconds(60), backgroundSettleDelay: .milliseconds(100)), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root)).value()
    let handle = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: prompt)).value()
    try await waitFor { await events.tasks().last?.first?.status == .running }

    // Stopping the active turn leaves the background command running and readable until manually stopped.
    #expect(try await adapter.cancel(handle).value() == .requested)
    try await waitFor { await events.completions().first == .cancelled }
    try await waitFor { await events.background().last == 1 }
    #expect(await events.tasks().last?.first?.id == "s1")
    #expect(await events.tasks().last?.first?.status == .running)
    let output = try await adapter.taskOutput("s1", session: session, context: descriptor.context).value()
    #expect(output.text == "ready on :3000\nbuilding 100%\n")

    guard case .success = await adapter.stopTasks("s1", session: session, context: descriptor.context) else {
        Issue.record("manual stop of background command failed"); return
    }
    try await waitFor { await events.tasks().last?.first?.status == .stopped }
    try await waitFor { await events.background().last == 0 }
    #expect(await events.diagnostics().isEmpty)
    await adapter.disconnect()
}

@Test(arguments: ["background-subagent-wait", "background-subagent-wait-no-level"])
func claudeInterruptAndFollowUpPreservesRunningBackgroundSubagent(_ prompt: String) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(backgroundWaitLimit: .seconds(60), backgroundSettleDelay: .milliseconds(100)), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root)).value()
    let handle = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: prompt)).value()
    try await waitFor { await events.subagents().last?.first?.status == .running }

    // Interrupting the coordinator turn declares per-task stop sparing and keeps the live CLI and sub-agent running.
    #expect(try await adapter.cancel(handle).value() == .requested)
    try await waitFor { await events.completions().first == .cancelled }
    try await waitFor { await events.background().last == 1 }
    #expect(await events.subagents().last?.first?.id == "a1")
    #expect(await events.subagents().last?.first?.status == .running)

    // Sending a follow-up coordinator message reuses the same CLI process so the background sub-agent keeps running.
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: "skip hsbc")).value()
    try await waitFor { await events.completionCount() == 2 }
    #expect(await events.subagents().last?.first?.id == "a1")
    #expect(await events.subagents().last?.first?.status == .running)
    #expect(await events.background().last == 1)

    let controls = try String(contentsOf: home.appendingPathComponent("controls"), encoding: .utf8).split(separator: "\n")
        .map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
    let initReq = try #require(controls.first { $0["request"]["subtype"].string == "initialize" })
    #expect(initReq["request"]["perTaskStopAffordance"].bool == true)
    let interruptReq = try #require(controls.first { $0["request"]["subtype"].string == "interrupt" })
    #expect(interruptReq["request"]["spare_background_tasks"].bool == true)

    let submitted = try String(contentsOf: home.appendingPathComponent("submitted"), encoding: .utf8).split(separator: "\n")
        .map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
    #expect(submitted.count == 2)
    #expect(submitted[0]["pid"].int == submitted[1]["pid"].int)

    guard case .success = await adapter.stopTasks("a1", session: session, context: descriptor.context) else {
        Issue.record("manual stop of background sub-agent failed"); return
    }
    try await waitFor { await events.subagents().last?.first?.status == .stopped }
    try await waitFor { await events.background().last == 0 }
    #expect(await events.diagnostics().isEmpty)
    await adapter.disconnect()
}

@Test func claudeConfirmedStopClearsTheWaitWithoutTaskEvents() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    // The wait limit is longer than `waitFor`, so only the stop itself can clear the notice.
    let adapter = ClaudeIntegration(backgroundWaitLimit: .seconds(60), backgroundSettleDelay: .milliseconds(100)), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    func stops() throws -> Int {
        try String(contentsOf: home.appendingPathComponent("controls"), encoding: .utf8).split(separator: "\n")
            .filter { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8))["request"]["subtype"].string == "stop_task" }.count
    }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: "background-hang")).value()
    try await waitFor { await events.background().last == 1 }
    // The CLI confirms the stop but sends no task event: the notice and the sub-agent still update.
    try Data().write(to: home.appendingPathComponent("silent-stop"))
    guard case .success = await adapter.stopTasks(nil, session: session, context: descriptor.context) else {
        Issue.record("stop failed"); return
    }
    try await waitFor { await events.background().last == 0 }
    try await waitFor { await events.subagents().last?.first?.status == .stopped }
    // A second press finds nothing to stop; it is not an error and sends nothing.
    guard case .success = await adapter.stopTasks(nil, session: session, context: descriptor.context) else {
        Issue.record("second stop failed"); return
    }
    #expect(try stops() == 1)
    #expect(await events.diagnostics().isEmpty)
    await adapter.disconnect()
}

@Test(arguments: ["background-idle", "background-hang"]) func claudeIdleBackgroundCliIsReleased(_ prompt: String) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(backgroundWaitLimit: .seconds(2), backgroundSettleDelay: .milliseconds(100)), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    func launches() throws -> Int { try String(contentsOf: home.appendingPathComponent("launches"), encoding: .utf8).split(separator: "\n").count }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: prompt)).value()
    try await waitFor { await events.completionCount() == 1 }
    if prompt == "background-hang" {
        // A message sent while waiting continues in the same CLI, which keeps waiting afterwards.
        _ = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root, session: session)).value()
        _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session)).value()
        try await waitFor { await events.completionCount() == 2 }
        #expect(try launches() == 1)
        // The wait is bounded: the CLI is stopped and the lost result is reported, never retried.
        try await waitFor { await !events.diagnostics().isEmpty }
    }
    try await waitFor { await events.background().last == 0 }
    #expect(await events.diagnostics().count == (prompt == "background-hang" ? 1 : 0))
    _ = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root, session: session)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session)).value()
    try await waitFor { await events.completionCount() == (prompt == "background-hang" ? 3 : 2) }
    // A settled CLI stays warm for the next message; one stopped at the wait limit is replaced.
    #expect(try launches() == (prompt == "background-hang" ? 2 : 1))
    #expect(await events.startedCount() == events.completionCount())
    await adapter.disconnect()
}

@Test func claudeThinkingAndBashExitCodesReachTheTranscriptAndItsRecord() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: "thinking")).value()
    try await waitFor { await events.completion() != nil }
    let items = await events.items()
    // One thinking item for the message with text; the signature-only block adds none.
    let thinking = items.filter { $0.kind == ActivityDetail.thinkingKind }
    #expect(Set(thinking.map(\.id)) == ["thinking:think-" + session.nativeID])
    #expect(thinking.last?.text == "Check the status first." && (thinking.last?.seconds ?? -1) >= 0)
    #expect(thinking.allSatisfy { $0.agentName == "Claude" && $0.turnID != nil })
    let failed = try #require(items.last { $0.id == "bash-1:result" }), clean = try #require(items.last { $0.id == "bash-2:result" })
    #expect(failed.exitCode == 128 && failed.failed == nil && ActivityDetail.outcome(failed) == .exit(128))
    #expect(clean.exitCode == 0 && ActivityDetail.outcome(clean) == .succeeded)
    // The session record keeps them in order: thinking before the call it led to.
    let history = try await adapter.history(session, context: descriptor.context).value()
    let recorded = try #require(history.last).items
    #expect(recorded.map(\.id).filter { $0 != recorded.first?.id } == ["thinking:think-" + session.nativeID, "bash-1", "bash-1:result", "bash-2", "bash-2:result", "final-" + session.nativeID])
    #expect(recorded.first { $0.id == "bash-1:result" }?.exitCode == 128 && recorded.first { $0.kind == ActivityDetail.thinkingKind }?.seconds != nil)
    await adapter.disconnect()
}

@Test func claudeRefusalAddsOneStopNoticeBeforeTheRetry() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: "refusal")).value()
    try await waitFor { await events.completion() != nil }
    #expect(await events.completion() == .completed)
    let items = await events.items().filter { $0.kind != "user" }
    // The stream, the stopped message and the CLI's note all report the stop; only the first carries the category.
    #expect(items.map(\.id) == ["refusal:refused", "retry"])
    #expect(items.first?.phase == "cyber")
    #expect(items.first?.text == ClaudeIntegration.refusalText(category: "cyber"))
    #expect(ClaudeIntegration.refusalText(category: "cyber").hasSuffix("cyber."))
    await adapter.disconnect()
}

@Test func claudePluginDenialIsNamedAsTheCLIsOwnRefusal() {
    let notice = ClaudeIntegration.pluginDenialNotice("Permission to use Bash denied by plugin cc-plugin-privacy: This call was refused: it holds the address.")
    #expect(notice?.contains("cc-plugin-privacy") == true && notice?.contains("Bash") == true)
    #expect(ClaudeIntegration.pluginDenialNotice("Permission to use Write denied by plugin cc-plugin-sec-default")?.contains("Write") == true)
    #expect(ClaudeIntegration.pluginDenialNotice("Exit code 1\nPermission to use Bash denied by plugin x: y") == nil)
    #expect(ClaudeIntegration.pluginDenialNotice("Permission to use Bash has been denied.") == nil)
}

@Test(arguments: ["compact", "compact-unsized"])
func claudeCompactBoundaryBecomesADividerWithItsSizes(prompt: String) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: prompt)).value()
    try await waitFor { await events.completion() != nil }
    // Without post_tokens the size after is the next main-thread call's context: 5 + 20000 input and 1 output.
    let expected = ContextCompaction(before: 966_625, after: prompt == "compact" ? 19_463 : 20_006, trigger: "auto")
    let emitted = await events.items().filter { $0.kind == "compaction" }
    #expect(emitted.last?.id == "compact:boundary-1")
    #expect(emitted.last?.compaction == expected)
    #expect(emitted.last?.phase == "completed")
    // The session record keeps it, so reopening the chat or restarting the app shows the same divider.
    let history = try await adapter.history(session, context: descriptor.context).value().flatMap(\.items)
    #expect(history.filter { $0.kind != "user" }.map(\.id) == ["compact:boundary-1", "compacted"])
    #expect(history.first { $0.kind == "compaction" }?.compaction == expected)
    await adapter.disconnect()
}

// ACP-shaped model (stage C, 2026-11-02): structured calls with diffs, TodoWrite as the plan, commands, settings, stop reason.
@Test func claudeCallsPlanCommandsSettingsAndStopReasonAreStructured() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root)).value()
    let base = interactiveRequest(context: descriptor.context, root: root, session: session, prompt: "structured")
    let request = AgentExecutionRequest(id: base.id, conversation: base.conversation, session: session, kind: .interactive, prompt: "structured",
                                        projectPath: root.path, permissions: base.permissions,
                                        model: .init(context: descriptor.context, model: "claude-sonnet-5-5", effort: "high", advisor: "opus"), route: .direct)
    _ = try await adapter.submit(request).value()
    try await waitFor { await events.completion() != nil }

    let history = try await adapter.history(session, context: descriptor.context).value().flatMap(\.items)
    let calls = Dictionary(history.compactMap { item in item.toolCall.map { (item.id, $0) } }, uniquingKeysWith: { _, last in last })
    let edit = try #require(calls["e1"])
    #expect(edit.kind == .edit && edit.status == .completed && edit.title == ToolCallText.edit("a.swift"))
    #expect(edit.locations.first?.path.hasSuffix("/a.swift") == true)
    #expect(edit.diffs.map(\.oldText) == ["let a = 1"] && edit.diffs.map(\.newText) == ["let a = 2"])
    #expect(calls["todo1"]?.kind == .think && calls["todo1"]?.title == ToolCallText.plan)
    #expect(calls["g1"]?.kind == .search && calls["g1"]?.status == .failed && calls["g1"]?.locations == [.init(path: "Sources")])
    // The text a reader of older builds sees is unchanged: the tool name and its JSON input.
    #expect(history.first { $0.id == "e1" }?.text.hasPrefix("Edit\n{") == true)

    let plans = await events.plans()
    #expect(plans.count == 1 && plans.first?.turn == request.id.uuidString)
    #expect(plans.first?.plan == AgentPlan(entries: [.init(content: "Edit a", status: .completed), .init(content: "Run tests", status: .inProgress),
                                                     .init(content: "Ship", status: .pending)]))
    // init names the commands; the details come from commands_changed.
    let commands = await events.commands()
    #expect(commands.last == [AgentCommand(name: "review", description: "Review changes", inputHint: "<branch>"),
                              AgentCommand(name: "compact", description: "Compact"), AgentCommand(name: "context")])
    let options = try #require(await events.configOptions().last)
    #expect(options.map(\.id) == ["model", "effort", "advisor"] && options.map(\.current) == ["claude-test", "high", "opus"])
    #expect(options.map(\.category) == [.model, .thoughtLevel, .modelConfig])
    #expect(await events.stopReason() == .maxTokens)
    await adapter.disconnect()
}

@Test(arguments: ["approval-call", "outside-call"]) func claudeCallStatusFollowsApprovalAndDenial(_ prompt: String) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    var asking = AgentPermissionProfile.workspace(); asking.projectWrites = .ask
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root, role: asking)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: prompt, role: asking)).value()
    if prompt == "approval-call" {
        try await waitFor { await events.interaction() != nil }
        try await waitFor { await events.items().last { $0.id == "w1" }?.toolCall?.status == .awaitingApproval }
        let interaction = try #require(await events.interaction())
        _ = try await adapter.answer(interaction.id, session: session, context: descriptor.context, response: .deny).value()
    }
    try await waitFor { await events.completion() != nil }
    let statuses = await events.items().filter { $0.id == "w1" }.compactMap(\.toolCall?.status)
    #expect(statuses == (prompt == "approval-call" ? [.inProgress, .awaitingApproval, .rejected] : [.inProgress, .rejected]))
    #expect(try await adapter.history(session, context: descriptor.context).value().flatMap(\.items).first { $0.id == "w1" }?.toolCall?.status == .rejected)
    await adapter.disconnect()
}

@Test func claudeToolInputsMapToStructuredCalls() throws {
    func input(_ text: String) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) }
    let bash = ClaudeToolCalls.toolCall(id: "b", name: "Bash", input: try input(#"{"command":"swift test","description":"Run tests"}"#))
    #expect(bash.kind == .execute && bash.title == "swift test" && bash.terminal?.command == "swift test" && bash.inputSummary == "Run tests")
    let read = ClaudeToolCalls.toolCall(id: "r", name: "Read", input: try input(#"{"file_path":"/p/A.swift","offset":40,"limit":10}"#))
    #expect(read.kind == .read && read.locations == [.init(path: "/p/A.swift", line: 40)] && read.title == ToolCallText.read("/p/A.swift"))
    let write = ClaudeToolCalls.toolCall(id: "w", name: "Write", input: try input(#"{"file_path":"/p/N.swift","content":"x\n"}"#))
    #expect(write.kind == .edit && write.diffs == [.init(path: "/p/N.swift", oldText: nil, newText: "x\n")])
    let multi = ClaudeToolCalls.toolCall(id: "m", name: "MultiEdit", input: try input(#"{"file_path":"/p/A.swift","edits":[{"old_string":"a","new_string":"b"},{"old_string":"c","new_string":"d"}]}"#))
    #expect(multi.diffs.map(\.newText) == ["b", "d"])
    let glob = ClaudeToolCalls.toolCall(id: "g", name: "Glob", input: try input(#"{"pattern":"**/*.swift"}"#))
    #expect(glob.kind == .search && glob.locations.isEmpty)
    #expect(ClaudeToolCalls.toolCall(id: "f", name: "WebFetch", input: try input(#"{"url":"https://a.dev","prompt":"Sum"}"#)).kind == .fetch)
    #expect(ClaudeToolCalls.toolCall(id: "s", name: "WebSearch", input: try input(#"{"query":"acp"}"#)).title == ToolCallText.webSearch("acp"))
    let agent = ClaudeToolCalls.toolCall(id: "a", name: "Agent", input: try input(#"{"description":"Check sources","prompt":"Look","subagent_type":"Explore"}"#))
    #expect(agent.kind == .think && agent.title == "Check sources" && agent.inputSummary == "Explore")
    #expect(ClaudeToolCalls.toolCall(id: "p", name: "ExitPlanMode", input: .object([:])).kind == .switchMode)
    let mcp = ClaudeToolCalls.toolCall(id: "x", name: "mcp__switchboard_browser__browser_open", input: try input(#"{"url":"https://a.dev"}"#))
    #expect(mcp.kind == .other && mcp.title == "switchboard_browser · browser_open" && mcp.inputSummary == #"{"url":"https://a.dev"}"#)
    #expect(ClaudeToolCalls.toolCall(id: "o", name: "ToolSearch", input: .object([:])).inputSummary == nil)
    #expect(ClaudeToolCalls.plan(input: try input(#"{"todos":"none"}"#)) == nil)
    func stop(_ text: String, interrupted: Bool = false, limit: Bool = false) throws -> AgentStopReason {
        ClaudeToolCalls.stopReason(result: try input(text), interrupted: interrupted, usageLimit: limit)
    }
    #expect(try stop(#"{"subtype":"error_max_turns","is_error":true}"#) == .maxTurnRequests)
    #expect(try stop(#"{"subtype":"success","is_error":false,"stop_reason":"refusal"}"#) == .refusal)
    #expect(try stop(#"{"subtype":"success","is_error":true}"#, limit: true) == .usageLimit)
    #expect(try stop(#"{"subtype":"success","is_error":false,"stop_reason":"end_turn"}"#, interrupted: true) == .cancelled)
    #expect(try stop(#"{"subtype":"success","is_error":false,"stop_reason":"end_turn"}"#) == .endTurn)
    #expect(try stop(#"{"subtype":"error_during_execution","is_error":true}"#) == .failed)
}

@Test func claudeSessionRecordCoalescesInTurnItemsAndKeepsThemOnDisconnect() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(saveDelay: .seconds(2)), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    var asking = AgentPermissionProfile.workspace(); asking.projectWrites = .ask
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root, role: asking)).value()
    let file = home.appendingPathComponent("contextdesk-sessions").appendingPathComponent(session.nativeID + ".json")
    func savedIDs(_ key: String) throws -> [String] {
        let record = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        if key == "turns" { return ((record["turns"] as? [[String: Any]])?.last?["items"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String } }
        return (record[key] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
    }
    // The turn emits a tool call twice (in progress, then awaiting approval) and waits for the answer.
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: "approval-call", role: asking)).value()
    try await waitFor { await events.items().last { $0.id == "w1" }?.toolCall?.status == .awaitingApproval }
    let started = await adapter.recordWriteCount
    // Turn start saved the prompt synchronously; the in-turn item waits for the save delay.
    #expect(try !savedIDs("current").contains("w1"))
    // One coalesced save writes both updates without loss.
    try await waitFor { (try? savedIDs("current").contains("w1")) == true }
    #expect(await adapter.recordWriteCount == started + 1)
    // Disconnect (quit) ends the live turn and saves the record once, with the item in its turn.
    await adapter.disconnect()
    #expect(await adapter.recordWriteCount == started + 2)
    #expect(try savedIDs("turns").contains("w1"))
}

@Test func claudeRelocatedSessionResumesFromTheNewFolderWithItsTranscript() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let moved = root.appendingPathComponent("moved project")
    try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: true)
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session)).value()
    try await waitFor { await events.completionCount() == 1 }
    // The CLI's own transcript under the old folder's name, as the real CLI writes it.
    let projects = home.appendingPathComponent("projects")
    let old = projects.appendingPathComponent(ClaudeIntegration.transcriptFolder(root.resolvingSymlinksInPath().path))
    try FileManager.default.createDirectory(at: old.appendingPathComponent(session.nativeID + "/subagents"), withIntermediateDirectories: true)
    try Data("{}\n".utf8).write(to: old.appendingPathComponent(session.nativeID + ".jsonl"))
    try FileManager.default.createDirectory(at: old.appendingPathComponent("memory"), withIntermediateDirectories: true)
    try Data("- fact\n".utf8).write(to: old.appendingPathComponent("memory/MEMORY.md"))

    try await adapter.relocate(session, to: moved.path, context: descriptor.context).value()
    let new = projects.appendingPathComponent(ClaudeIntegration.transcriptFolder(moved.resolvingSymlinksInPath().path))
    #expect(new.lastPathComponent.hasSuffix("-moved-project"))
    #expect(FileManager.default.fileExists(atPath: new.appendingPathComponent(session.nativeID + ".jsonl").path))
    #expect(FileManager.default.fileExists(atPath: new.appendingPathComponent(session.nativeID + "/subagents").path))
    #expect(FileManager.default.fileExists(atPath: old.appendingPathComponent(session.nativeID + ".jsonl").path)) // The old copy stays.
    for folder in [old, new] {
        #expect(try String(contentsOf: folder.appendingPathComponent("memory/MEMORY.md"), encoding: .utf8) == "- fact\n")
    }
    let file = home.appendingPathComponent("contextdesk-sessions").appendingPathComponent(session.nativeID + ".json")
    let record = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    #expect(record["cwd"] as? String == moved.path)
    // The old folder is refused now, the new one resumes.
    if case .success = await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session)) { Issue.record("old folder accepted") }
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: moved, session: session)).value()
    try await waitFor { await events.completionCount() == 2 }
    #expect(ClaudeIntegration.transcriptFolder("/Users/a/my.project_ü") == "-Users-a-my-project--")
    await adapter.disconnect()
}

// MARK: - External boundary (phase B2)

/// A fake token source; the token is a fixture string, never a real sign-in.
private final class FixtureTokens: ClaudeTokenSource, @unchecked Sendable {
    private let lock = NSLock()
    private var next: Result<ClaudeAccessToken, ClaudeTokenFailure>
    private(set) var reads = 0
    init(_ next: Result<ClaudeAccessToken, ClaudeTokenFailure>) { self.next = next }
    func set(_ value: Result<ClaudeAccessToken, ClaudeTokenFailure>) { lock.withLock { next = value } }
    var readCount: Int { lock.withLock { reads } }
    func token(home: URL) -> Result<ClaudeAccessToken, ClaudeTokenFailure> { lock.withLock { reads += 1; return next } }
}

private struct BoundaryFixture {
    let root: URL, home: URL, binary: URL, resources: URL, runtime: ClaudeBoundaryRuntime, tokens: FixtureTokens, token: String
    func launches() -> [JSONValue] {
        ((try? String(contentsOf: home.appendingPathComponent("boundary-launches"), encoding: .utf8)) ?? "")
            .split(separator: "\n").compactMap { try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
    }
    func helperArguments() -> [[String]] {
        ((try? String(contentsOf: home.appendingPathComponent("nono-args"), encoding: .utf8)) ?? "")
            .split(separator: "\n").compactMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) }
    }
    func answers() -> [JSONValue] {
        ((try? String(contentsOf: home.appendingPathComponent("answers"), encoding: .utf8)) ?? "")
            .split(separator: "\n").compactMap { try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
    }
}

/// The real launch chain with two fakes: a nono stand-in that records its arguments and execs what follows `--`, and a
/// CLI that reports what it received on fd 3, in argv and in its environment. The zsh token launcher and the setsid
/// launcher are the app's own.
private func boundaryFixture(token: Result<ClaudeAccessToken, ClaudeTokenFailure>? = nil, startupDelay: Int = 0) throws -> BoundaryFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let home = root.appendingPathComponent("home"), resources = root.appendingPathComponent("resources")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
    let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    try FileManager.default.copyItem(at: repository.appendingPathComponent("SandboxRuntime"), to: resources.appendingPathComponent("SandboxRuntime"))
    let nono = root.appendingPathComponent("nono")
    try Data(#"""
    #!\#(fixturePython)
    import os,sys,json,pathlib,time
    home=pathlib.Path(os.environ['CLAUDE_CONFIG_DIR'])
    \#(fixtureWriteHelpers)
    a=sys.argv; i=a.index('--')
    profile=a[a.index('--profile')+1]
    append('nono-args',json.dumps(a[1:i]+['policy-exists='+str(os.path.exists(profile))])+'\n')
    time.sleep(\#(startupDelay))
    os.execv(a[i+1], a[i+1:])
    """#.utf8).write(to: nono)
    try installFixtureExecutable(at: nono)
    let binary = root.appendingPathComponent("claude.py")
    try Data(#"""
    #!\#(fixturePython)
    import sys,os,json,pathlib,time
    home=pathlib.Path(os.environ['CLAUDE_CONFIG_DIR'])
    \#(fixtureWriteHelpers)
    if '--version' in sys.argv: print('2.1.292 (Claude Code)'); sys.exit(0)
    if sys.argv[1:3]==['auth','status']:
        print(json.dumps({'loggedIn':True,'apiProvider':'firstParty','authMethod':'oauth','email':'fixture'})); sys.exit(0)
    a=sys.argv
    try: token=os.read(3,4096).decode().strip()
    except OSError: token=None
    raw=a[a.index('--settings')+1]
    settings=json.loads(open(raw).read()) if raw.startswith('/') else json.loads(raw)
    launch={'fd_token':token,'argv':a,'token_in_env':bool(token) and any(token in v for v in os.environ.values()),
        'token_in_argv':bool(token) and any(token in x for x in a),'settings_path':raw if raw.startswith('/') else None,'settings':settings,
        'mcp':json.loads(a[a.index('--mcp-config')+1]),'pid':os.getpid(),'pgid':os.getpgid(0),
        'env':{k:v for k,v in os.environ.items() if k.startswith(('CLAUDE_CODE','SWITCHBOARD_EXTERNAL','SWITCHBOARD_SETTINGS','TMPDIR','SSL_CERT'))},
        'prompt':a[a.index('--append-system-prompt')+1]}
    # Recorded before the first frame: a test that saw any frame of this process sees its launch.
    append('boundary-launches',json.dumps(launch)+'\n')
    sid=a[a.index('--resume' if '--resume' in a else '--session-id')+1]
    def out(v): pause(); print(json.dumps(v),flush=True)
    def result(): out({'type':'result','session_id':sid,'is_error':False,'usage':{'input_tokens':1,'output_tokens':1}})
    out({'type':'system','subtype':'init','session_id':sid,'model':'claude-test'})
    n=0
    rest=[]
    def ask():
        # `hook <command>` is the PreToolUse callback, `Tool {json}` a permission request.
        global n
        n+=1
        name,inp=rest.pop(0).split(' ',1)
        request={'subtype':'hook_callback','callback_id':'switchboard-bash','input':{'hook_event_name':'PreToolUse','tool_name':'Bash','tool_input':json.loads(inp)}} if name=='hook' \
            else {'subtype':'can_use_tool','tool_name':name,'input':json.loads(inp)}
        out({'type':'control_request','request_id':'q%d-%d'%(os.getpid(),n),'request':request})
    for line in sys.stdin:
        v=json.loads(line)
        if v['type']=='control_request':
            out({'type':'control_response','response':{'subtype':'success','request_id':v['request_id'],'response':{}}})
            if v['request']['subtype']=='interrupt': result()
        elif v['type']=='control_response':
            append('answers',json.dumps(v['response'])+'\n')
            if rest: ask()
            else: result()
        elif v['type']=='user':
            content=v['message']['content']
            p=content[0]['text'] if isinstance(content,list) else content
            if isinstance(content,list):
                assert len(content) in (1, 2)
                if len(content)==2:
                    assert content[1]['type']=='text'
                    assert content[1]['text'].startswith('<switchboard-current-turn-context>\n')
            n+=1
            if p.startswith('tool:'):
                name,inp=p[5:].split(' ',1)
                out({'type':'control_request','request_id':'r%d-%d'%(os.getpid(),n),'request':{'subtype':'can_use_tool','tool_name':name,'input':json.loads(inp)}})
            elif p.startswith('tools:'):
                # Several requests inside one turn, one per line.
                rest=p[6:].split('\n')
                ask()
            elif p in ('bg','bg-hang'):
                out({'type':'system','subtype':'task_started','session_id':sid,'task_id':'s1','description':'Watch','task_type':'local_bash','is_backgrounded':True})
                if p=='bg': result()
            elif p=='kill':
                out({'type':'system','subtype':'background_tasks_changed','session_id':sid,'tasks':[]})
                out({'type':'system','subtype':'task_updated','session_id':sid,'task_id':'s1','patch':{'status':'killed'}})
                result()
            elif p=='refresh':
                out({'type':'control_request','request_id':'t%d-%d'%(os.getpid(),n),'request':{'subtype':'oauth_token_refresh'}})
            else: result()
    """#.utf8).write(to: binary)
    try installFixtureExecutable(at: binary)
    let value = "sk-ant-oat01-fixture-" + UUID().uuidString
    let tokens = FixtureTokens(token ?? .success(.init(value: value, expiresAt: Date().addingTimeInterval(8 * 3600))))
    let helper = ExternalSandboxHelper(executable: nono, version: "0.81.0")
    let userHome = root.appendingPathComponent("user-home")
    try FileManager.default.createDirectory(at: userHome, withIntermediateDirectories: true)
    return BoundaryFixture(root: root, home: home, binary: binary, resources: resources,
                           // The fixture launcher dispatches on its link name, so the link itself is executed.
                           runtime: ClaudeBoundaryRuntime(helper: { .success(helper) }, tokens: tokens, home: userHome, binary: { $0 }),
                           tokens: tokens, token: value)
}

private func boundaryDeveloper(_ root: URL, sharedRoots: [AgentPermissionProfile.Root] = []) -> AgentPermissionProfile {
    AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: Project(path: root.path), sharedRoots: sharedRoots)
}

@Test(arguments: ["closed", "malformed", "stalled"])
func claudeBoundaryStartupFailsBeforeInitialize(_ mode: String) async throws {
    let wire = ClaudeWire()
    let script = switch mode {
    case "closed": "read -r first; exit 1"
    case "malformed": #"read -r first; print -r -- '{"type":"system"}'"#
    default: "read -r first; read -r another"
    }
    try await wire.start(executable: URL(fileURLWithPath: "/bin/zsh"), arguments: ["-f", "-c", script],
                         environment: [:], cwd: FileManager.default.temporaryDirectory, firstLine: Data("fixture".utf8))
    do {
        try await wire.waitForBoundaryStartup(timeout: mode == "stalled" ? .milliseconds(50) : .seconds(5))
        Issue.record("The launcher did not announce readiness")
    } catch {
        let expected = mode == "stalled"
            ? L10n.text("Истекло время подготовки песочницы для Claude.", "Timed out preparing the sandbox for Claude.")
            : L10n.text("Песочница завершила работу до запуска Claude.", "The sandbox exited before starting Claude.")
        #expect(error.localizedDescription == expected)
    }
    await wire.close()
}

/// nono leaves a mediated command running when its caller is stopped. Each way to stop it ends it, and the CLI stays.
@Test(arguments: ["stop button", "model", "interrupt"]) func claudeStoppedCommandsEndTheirMediatedCommand(_ way: String) async throws {
    let fixture = try boundaryFixture()
    let nono = try LeftoverNono(at: fixture.root.appendingPathComponent("nono"))
    defer { nono.killAll(); try? FileManager.default.removeItem(at: fixture.root) }
    let adapter = ClaudeIntegration(boundary: fixture.runtime), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: fixture.binary, home: fixture.home, resources: fixture.resources)).value()
    let role = boundaryDeveloper(fixture.root)
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: fixture.root, role: role)).value()
    let handle = try await adapter.submit(interactiveRequest(context: descriptor.context, root: fixture.root, session: session,
                                                             prompt: way == "interrupt" ? "bg-hang" : "bg", role: role)).value()
    try await waitFor { await events.tasks().last?.first?.status == .running }
    if way != "interrupt" { try await waitFor { await events.completionCount() == 1 } }
    let leftover = try #require(nono.pids.last)
    #expect(kill(leftover, 0) == 0)
    switch way {
    case "stop button": try await adapter.stopTasks("s1", session: session, context: descriptor.context).value()
    case "interrupt": #expect(try await adapter.cancel(handle).value() == .requested)
    default: _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: fixture.root, session: session, prompt: "kill", role: role)).value()
    }
    try await waitFor { kill(leftover, 0) != 0 }
    if way == "interrupt" { #expect(await events.tasks().last?.first?.status == .running) }
    #expect(nono.pids.count == 1 && fixture.launches().count == 1)
    await adapter.disconnect()
}

@Test func claudeSubmitsOnceWhenBoundarySetupExceedsTheControlTimeout() async throws {
    let fixture = try boundaryFixture(startupDelay: 16)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let adapter = ClaudeIntegration(boundary: fixture.runtime), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: fixture.binary, home: fixture.home, resources: fixture.resources)).value()
    let role = boundaryDeveloper(fixture.root)
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: fixture.root, role: role)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: fixture.root, session: session, prompt: "hello", role: role)).value()
    try await waitFor { await events.completionCount() == 1 }
    #expect(fixture.helperArguments().count == 1 && fixture.launches().count == 1)
    await adapter.disconnect()
}

@Test func claudeBoundaryHandsTheTokenOnlyOnFd3AndAnswersByTheBoundary() async throws {
    let fixture = try boundaryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let adapter = ClaudeIntegration(boundary: fixture.runtime), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: fixture.binary, home: fixture.home, resources: fixture.resources)).value()
    let developer = boundaryDeveloper(fixture.root)
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: fixture.root, role: developer)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: fixture.root, session: session, prompt: "hello", role: developer)).value()
    try await waitFor { await events.completionCount() == 1 }
    let launch = try #require(fixture.launches().first)
    // The token reached the CLI on fd 3 only: not in argv, not in its environment.
    #expect(launch["fd_token"].string == fixture.token)
    #expect(launch["token_in_env"] == .bool(false) && launch["token_in_argv"] == .bool(false))
    #expect(launch["env"]["CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR"].string == "3" && launch["env"]["CLAUDE_CODE_SDK_HAS_OAUTH_REFRESH"].string == "1")
    #expect(launch["env"]["CLAUDE_CODE_OAUTH_TOKEN"] == .null && launch["env"]["SWITCHBOARD_EXTERNAL_SANDBOX"].string == "1")
    #expect(launch["env"]["SSL_CERT_FILE"].string == "/etc/ssl/cert.pem")
    // One process group: the CLI is the launcher itself after the exec chain, so revocation signals all of it.
    #expect(launch["pid"] == launch["pgid"])
    // Settings come from the worker's read-only file: the CLI sandbox is off, Bash is allowed, nothing secret in it.
    let settingsPath = try #require(launch["settings_path"].string)
    #expect(settingsPath.hasSuffix("/settings.json") && launch["settings"]["sandbox"] == .object(["enabled": .bool(false)]))
    #expect(launch["settings"]["permissions"]["allow"].array.contains(.string("Bash")))
    #expect(launch["prompt"].string?.contains("dangerouslyDisableSandbox") == true && launch["prompt"].string?.contains(fixture.token) == false)
    let helper = try #require(fixture.helperArguments().first)
    #expect(helper.contains("policy-exists=True") && !helper.contains("--allow-cwd") && !helper.joined().contains(fixture.token))
    let readFile = helper.indices.filter { helper[$0] == "--read-file" }.map { helper[$0 + 1] }
    #expect(readFile.contains(settingsPath))
    #expect(launch["argv"].array.first?.string?.hasPrefix(fixture.binary.path) == true)

    // Bash under the boundary: allowed without a question, also with the CLI-sandbox flag; the ledger says `boundary`.
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: fixture.root, session: session,
        prompt: #"tool:Bash {"command":"zsh scripts/test.sh","dangerouslyDisableSandbox":true}"#, role: developer)).value()
    try await waitFor { await events.completionCount() == 2 }
    // A file outside the boundary is refused in an attended chat, with the standard route named; no prompt.
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: fixture.root, session: session,
        prompt: #"tool:Write {"file_path":"/outside-project/file","content":"x"}"#, role: developer)).value()
    try await waitFor { await events.completionCount() == 3 }
    #expect(await events.interaction() == nil)
    let records = await events.capabilities()
    #expect(records.contains { $0.tool == "Bash" && $0.decision == .allowed && $0.reason == "boundary" })
    #expect(records.contains { $0.tool == "Write" && $0.decision == .denied && $0.reason == "outsideBoundary" })
    let answers = fixture.answers()
    #expect(answers.first?["response"]["behavior"].string == "allow")
    let refusal = try #require(answers.dropFirst().first?["response"]["message"].string)
    #expect(refusal == ClaudeIntegration.outsideBoundaryRefusal("/outside-project/file"))
    #expect(ClaudeIntegration.outsideBoundaryRefusal("/x", language: .english).contains("settings proposal")
            && ClaudeIntegration.outsideBoundaryRefusal("/x", language: .russian).contains("предложение настроек"))

    // The CLI asks for a token refresh: refused without closing the process; the warm process takes the next turn.
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: fixture.root, session: session, prompt: "refresh", role: developer)).value()
    try await waitFor { await events.completionCount() == 4 }
    #expect(fixture.answers().last?["subtype"].string == "error")
    // Exact, read after the fourth completion: the fixture records a launch before its first frame. A second launch is a
    // replaced process; the message names each launch's prompt start (a changed app language changes the prompt).
    #expect(fixture.launches().count == 1 && fixture.tokens.readCount == 1,
            "launches \(fixture.launches().map { "\($0["pid"].int ?? 0): \(($0["prompt"].string ?? "").prefix(40))" }), reads \(fixture.tokens.readCount)")
    // The secret never reaches the chat, the transcript or the ledger.
    let texts = await events.items().map(\.text) + events.diagnostics() + events.capabilities(includeLifecycle: true).compactMap(\.target)
    #expect(!texts.contains { $0.contains(fixture.token) })
    await adapter.disconnect()
}

/// The metadata repeats the raw `can_use_tool` request and the adapter's own state, under the boundary and on the fallback.
@Test(arguments: [true, false]) func claudeApprovalMetadataComesFromTheRequestAndTheWorker(boundary: Bool) async throws {
    let fixture = try boundaryFixture(token: boundary ? nil : .failure(.missing))
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let adapter = ClaudeIntegration(boundary: fixture.runtime), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: fixture.binary, home: fixture.home, resources: fixture.resources)).value()
    var developer = boundaryDeveloper(fixture.root); developer.connectors = .askWrites
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: fixture.root, role: developer)).value()
    let prompt = #"tools:Bash {"command":"git clean -fd","description":"rm -rf /ignored","dangerouslyDisableSandbox":true}"#
        + (boundary ? "\n" + #"Bash {"command":"git reset --hard"}"# : "") + "\n" + #"mcp__claude_ai_Gmail__send_message {"command":"git clean -fd"}"#
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: fixture.root, session: session, prompt: prompt, role: developer)).value()
    let count = boundary ? 3 : 2
    for index in 0..<count {
        try await waitFor { await events.interactions().count == index + 1 }
        let asked = try #require(await events.interactions().last)
        _ = try await adapter.answer(asked.id, session: session, context: descriptor.context, response: .deny).value()
    }
    try await waitFor { await events.completionCount() == 1 }
    let metadata = await events.interactions().compactMap(\.approvalMetadata)
    let temporaryRoot = boundary ? fixture.launches().first?["env"]["TMPDIR"].string : nil
    #expect((temporaryRoot != nil) == boundary)
    func expected(_ command: String?, bypass: Bool, reason: String, tool: String = "Bash", server: String? = nil) -> AgentApprovalMetadata {
        .init(toolName: tool, capability: server == nil ? .shell : .connectorWrite, askReason: reason, executionMode: boundary ? .externalBoundary : .oauthFallback,
              sandboxBypassRequested: bypass, rawCommand: command, authoritativeWorkingDirectory: fixture.root.path,
              sessionTemporaryRoot: temporaryRoot, mcpServer: server)
    }
    let tool = expected(nil, bypass: false, reason: "connectorWrite", tool: "mcp__claude_ai_Gmail__send_message", server: "claude_ai_Gmail")
    #expect(metadata == (boundary
        ? [expected("git clean -fd", bypass: true, reason: "roleAsk"), expected("git reset --hard", bypass: false, reason: "roleAsk"), tool]
        : [expected("git clean -fd", bypass: true, reason: "disableSandboxRequested:unknownFilter"), tool]))
    await adapter.disconnect()
}

/// The chat's own settings proposal folder (defect 2026-11-13, chat 1D20A230): Write and Edit of a file directly inside it
/// run without a prompt under the boundary and on the CLI-sandbox fallback. Every other place in the inbox keeps the old
/// answer: refused under the boundary (with the text that names the own folder), asked on the fallback.
@Test(arguments: [true, false]) func claudeFileToolsWriteOnlyIntoTheChatsOwnProposalFolder(boundary: Bool) async throws {
    let fixture = try boundaryFixture(token: boundary ? nil : .failure(.missing))
    let manager = FileManager.default
    defer { try? manager.removeItem(at: fixture.root) }
    let adapter = ClaudeIntegration(boundary: fixture.runtime), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: fixture.binary, home: fixture.home, resources: fixture.resources)).value()
    // Writes in the roots are asked: an inbox inside a temporary folder (the test data root) is then not silent by that rule.
    var role = boundaryDeveloper(fixture.root); role.projectWrites = .ask
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: fixture.root, role: role)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: fixture.root, session: session, role: role)).value()
    try await waitFor { await events.completionCount() == 1 }
    #expect(fixture.helperArguments().isEmpty == !boundary)
    let own = try #require(SettingsProposalInbox.chatFolder(session.nativeID)), inbox = SettingsProposalInbox.directory
    let other = try #require(SettingsProposalInbox.chatFolder("other-" + UUID().uuidString, create: true))
    defer { try? manager.removeItem(at: own); try? manager.removeItem(at: other) }
    try manager.createDirectory(at: own.appendingPathComponent("nested"), withIntermediateDirectories: true)
    let linkDestination = other.appendingPathComponent("taken.txt")
    try Data("{}".utf8).write(to: linkDestination)
    // The global inbox scanner discards JSON symlinks AND invalid JSON proposals. Keep both
    // ends outside its inputs so the real-path refusal cannot race with target deletion.
    try manager.createSymbolicLink(at: own.appendingPathComponent("link.txt"), withDestinationURL: linkDestination)
    var turns = 1
    func request(_ tool: String, _ path: String) async throws {
        let input = String(decoding: try JSONEncoder().encode(["file_path": path, "content": "{}", "old_string": "{", "new_string": "{"]), as: UTF8.self)
        let asked = await events.interactions().count
        _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: fixture.root, session: session,
                                                         prompt: "tool:\(tool) \(input)", role: role)).value()
        turns += 1
        let expected = turns
        try await waitFor {
            let done = await events.completionCount() == expected
            let count = await events.interactions().count
            return done || count > asked
        }
        if let question = await events.interactions().dropFirst(asked).first {
            _ = try await adapter.answer(question.id, session: session, context: descriptor.context, response: .deny).value()
            try await waitFor { await events.completionCount() == expected }
        }
    }
    let allowed = [("Write", own.path + "/proposal.json"), ("Edit", own.path + "/proposal.json"),
                   ("Write", own.path + "/../" + own.lastPathComponent + "/second.json")]
    for (tool, path) in allowed { try await request(tool, path) }
    #expect(await events.interactions().isEmpty)
    #expect(fixture.answers().count == allowed.count && fixture.answers().allSatisfy { $0["response"]["behavior"].string == "allow" })
    let records = await events.capabilities().filter { ["Write", "Edit"].contains($0.tool) }
    // The ledger shortens long targets.
    #expect(records.count == allowed.count && zip(records, allowed).allSatisfy { record, call in
        record.tool == call.0 && record.target.map { !$0.isEmpty && call.1.hasPrefix($0) } == true
            && record.decision == .allowed && record.reason == (boundary ? "boundary" : "sandboxed")
    })
    // Negative: another chat's folder, the inbox root, a subfolder, `..` into another folder, a link out of the folder.
    let misplaced = [other.path + "/proposal.json", inbox.path + "/proposal.json", own.path + "/nested/proposal.json",
                     own.path + "/../" + other.lastPathComponent + "/proposal.json", own.path + "/link.txt"]
    // Negative: the authors file next to the inbox and a plain outside path keep the old refusal.
    let elsewhere = [SettingsProposalInbox.authorsFile().path, "/outside-project/file"]
    for path in misplaced + elsewhere {
        if path == own.path + "/link.txt" {
            #expect(try manager.destinationOfSymbolicLink(atPath: path) == linkDestination.path)
            #expect(try Data(contentsOf: linkDestination) == Data("{}".utf8))
        }
        try await request("Write", path)
        if path == own.path + "/link.txt" {
            #expect(try manager.destinationOfSymbolicLink(atPath: path) == linkDestination.path)
            #expect(try Data(contentsOf: linkDestination) == Data("{}".utf8))
        }
    }
    let later = await events.capabilities().filter { ["Write", "Edit"].contains($0.tool) }.dropFirst(allowed.count)
    let permissionTrace = later.map { "target=\($0.target ?? "nil") decision=\($0.decision) reason=\($0.reason ?? "nil")" }.joined(separator: "; ")
    #expect(!later.contains { $0.decision == .allowed }, "\(permissionTrace)")
    let answers = Array(fixture.answers().dropFirst(allowed.count))
    let answerTrace = zip(misplaced + elsewhere, answers).map { path, answer in
        "target=\(path) behavior=\(answer["response"]["behavior"].string ?? "nil")"
    }.joined(separator: "; ")
    #expect(answers.count == misplaced.count + elsewhere.count && answers.allSatisfy { $0["response"]["behavior"].string == "deny" }, "\(answerTrace)")
    if boundary {
        #expect(await events.interactions().isEmpty)
        #expect(later.allSatisfy { $0.decision == .denied && $0.reason == "outsideBoundary" })
        let messages = answers.compactMap { $0["response"]["message"].string }
        #expect(messages.count == answers.count)
        for message in messages.prefix(misplaced.count) {
            #expect(message.contains("$" + SettingsProposalInbox.environmentKey) && !message.contains("addFolders"), "\(message)")
        }
        for message in messages.dropFirst(misplaced.count) { #expect(message.contains("addFolders"), "\(message)") }
    } else {
        // The fallback answers as before (asked, or refused); nothing in the inbox outside the own folder is silent.
        #expect(await events.interactions().count <= misplaced.count + elsewhere.count)
    }
    await adapter.disconnect()
}

@Test func claudeOwnProposalFileComparesRealPaths() throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? manager.removeItem(at: root) }
    let inbox = root.appendingPathComponent("settings-proposals"), outside = root.appendingPathComponent("outside")
    let own = try #require(SettingsProposalInbox.chatFolder("AAAA-1", directory: inbox, create: true))
    let other = try #require(SettingsProposalInbox.chatFolder("BBBB-2", directory: inbox, create: true))
    try manager.createDirectory(at: outside, withIntermediateDirectories: true)
    try manager.createDirectory(at: own.appendingPathComponent("sub"), withIntermediateDirectories: true)
    try manager.createSymbolicLink(at: own.appendingPathComponent("out.json"), withDestinationURL: outside.appendingPathComponent("x.json"))
    try Data().write(to: outside.appendingPathComponent("y.json"))
    try manager.createSymbolicLink(at: own.appendingPathComponent("y.json"), withDestinationURL: outside.appendingPathComponent("y.json"))
    #expect(ClaudeIntegration.isOwnProposalFile(own.path + "/p.json", folder: own))
    #expect(ClaudeIntegration.isOwnProposalFile(own.path + "/../AAAA-1/p.json", folder: own))
    for path in [own.path, own.path + "/sub", own.path + "/sub/p.json", own.path + "/../BBBB-2/p.json", other.path + "/p.json",
                 inbox.path + "/p.json", own.path + "/out.json", own.path + "/y.json", own.path + "/../../outside/p.json", "p.json", "AAAA-1/p.json"] {
        #expect(!ClaudeIntegration.isOwnProposalFile(path, folder: own), "\(path)")
    }
    // A chat folder replaced by a link is never its own folder, wherever the link points.
    let linked = inbox.appendingPathComponent("CCCC-3")
    try manager.createSymbolicLink(at: linked, withDestinationURL: outside)
    #expect(!ClaudeIntegration.isOwnProposalFile(linked.path + "/p.json", folder: linked))
    #expect(!ClaudeIntegration.isOwnProposalFile(outside.path + "/p.json", folder: linked))
    // The refusal texts: the inbox names the own folder, everything else keeps the request route.
    for language in [AppLanguage.russian, .english] {
        let misplaced = ClaudeIntegration.outsideBoundaryRefusal(other.path + "/p.json", inbox: inbox, language: language)
        #expect(misplaced.contains("`$SWITCHBOARD_SETTINGS_PROPOSALS`") && !misplaced.contains("addFolders"))
        #expect(ClaudeIntegration.outsideBoundaryRefusal(outside.path + "/p.json", inbox: inbox, language: language).contains("(addFolders)"))
        #expect(ClaudeIntegration.outsideBoundaryRefusal(other.path + "/p.json", language: language).contains("(addFolders)"))
    }
    #expect(ClaudeIntegration.outsideBoundaryRefusal(inbox.path, inbox: inbox, language: .english)
            == "Outside this chat's settings proposal folder: \(inbox.path). Settings proposals go only into this chat's own folder, named by `$SWITCHBOARD_SETTINGS_PROPOSALS`: write the file directly there.")
    #expect(ClaudeIntegration.outsideBoundaryRefusal(inbox.path, inbox: inbox, language: .russian)
            == "Путь вне папки предложений этого чата: \(inbox.path). Предложения настроек записываются только в собственную папку этого чата, путь к ней - в `$SWITCHBOARD_SETTINGS_PROPOSALS`: запиши файл прямо туда.")
}

@Test func claudeBoundaryFallsBackWithOneNoticeWhenTheTokenIsMissing() async throws {
    let fixture = try boundaryFixture(token: .failure(.missing))
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let adapter = ClaudeIntegration(boundary: fixture.runtime), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: fixture.binary, home: fixture.home, resources: fixture.resources)).value()
    let developer = boundaryDeveloper(fixture.root)
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: fixture.root, role: developer)).value()
    for turn in 1...2 {
        _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: fixture.root, session: session, role: developer)).value()
        try await waitFor { await events.completionCount() == turn }
    }
    // Native CLI sandbox with prompts: no helper, no fd 3, the CLI's own sandbox on.
    #expect(fixture.helperArguments().isEmpty)
    let launch = try #require(fixture.launches().first)
    #expect(launch["fd_token"] == .null && launch["settings_path"] == .null && launch["settings"]["sandbox"]["enabled"] == .bool(true))
    #expect(launch["env"]["CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR"] == .null)
    // Each launch tries the boundary again with a fresh read; the notice is shown once for the same reason.
    #expect(fixture.launches().count == 2 && fixture.tokens.readCount == 2)
    let notices = await events.diagnostics().filter { $0 == ClaudeBoundaryFallback.token(.missing).notice() }
    #expect(notices.count == 1)
    #expect(ClaudeBoundaryFallback.token(.missing).notice(language: .english).hasPrefix("External boundary unavailable:")
            && ClaudeBoundaryFallback.token(.missing).notice(language: .russian).hasPrefix("Внешняя граница недоступна:"))
    // Role-defined native paths are not announced in the chat.
    #expect(ClaudeBoundaryFallback.planner(.unrestricted).isExpected && ClaudeBoundaryFallback.planner(.networkOff).isExpected)
    #expect(!ClaudeBoundaryFallback.planner(.trustedCommandOutside("/usr/bin/log show")).isExpected)
    await adapter.disconnect()
}

@Test func claudeBoundaryServesTheUsersChromeThroughTheRelayAndFallsBackWithoutAGrant() async throws {
    let fixture = try boundaryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let runtime = fixture.resources.appendingPathComponent("UserChromeRuntime")
    try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true)
    try Data().write(to: runtime.appendingPathComponent("server.py"))
    let state = fixture.root.appendingPathComponent("user-chrome")
    func grant(_ token: String) -> AgentUserChromeGrant {
        .init(chatID: "chat-1", profileID: "47AE98A1-1237-47B7-BA25-EF173ED84BB2", stateDirectory: state,
              capabilityFile: state.appendingPathComponent("client-grants/\(token).token"))
    }
    let adapter = ClaudeIntegration(boundary: fixture.runtime), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: fixture.binary, home: fixture.home, resources: fixture.resources, userChromeEnabled: true)).value()
    let chrome = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: Project(path: fixture.root.path), addOns: [.userChrome])
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: fixture.root, role: chrome)).value()
    func send(_ count: Int, grant: AgentUserChromeGrant?) async throws {
        _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: fixture.root, session: session, role: chrome, userChromeGrant: grant)).value()
        try await waitFor { await events.completionCount() == count }
    }
    // With the app's grant the chat runs under the boundary: the relay stands in for the server, no `--chrome`.
    try await send(1, grant: grant("a"))
    #expect(fixture.helperArguments().count == 1)
    let inside = try #require(fixture.launches().first)
    let relayed = inside["mcp"]["mcpServers"][ClaudeIntegration.userChromeServerName]["args"].array.compactMap(\.string)
    #expect(relayed.count == 4 && relayed.first == "-I" && relayed.last == ClaudeIntegration.userChromeServerName)
    #expect(inside["argv"].array.compactMap(\.string).contains("--chrome") == false && inside["fd_token"].string == fixture.token)
    // The grant and its capability file never reach the CLI's arguments or prompt; they stay in the worker's server list.
    #expect(!inside["argv"].array.compactMap(\.string).contains { $0.contains("client-grants") || $0.contains("--capability-file") })
    #expect(inside["prompt"].string?.contains("switchboard_user_chrome_list") == true)
    #expect(await events.diagnostics().filter { $0.hasPrefix("External boundary unavailable") || $0.hasPrefix("Внешняя граница недоступна") }.isEmpty)
    // The same grant keeps the warm process; a rotated capability replaces it at the next turn.
    try await send(2, grant: grant("a"))
    #expect(fixture.launches().count == 1)
    try await send(3, grant: grant("b"))
    #expect(fixture.launches().count == 2 && fixture.helperArguments().count == 2)
    // Negative: no grant (extension not paired or switched off). The chat stays under the boundary without user Chrome and never falls back to legacy `--chrome`.
    try await send(4, grant: nil)
    try await send(5, grant: nil)
    #expect(fixture.launches().count == 3 && fixture.helperArguments().count == 3)
    let withoutGrant = try #require(fixture.launches().last)
    #expect(withoutGrant["argv"].array.compactMap(\.string).contains("--chrome") == false && withoutGrant["fd_token"].string == fixture.token)
    #expect(withoutGrant["mcp"]["mcpServers"][ClaudeIntegration.userChromeServerName] == .null && withoutGrant["settings"]["sandbox"]["enabled"] == .bool(false))
    #expect(await events.diagnostics().filter { $0.hasPrefix("External boundary unavailable") || $0.hasPrefix("Внешняя граница недоступна") }.isEmpty)
    // Negative: an invalid grant (capability file outside the state folder) is no grant.
    let stray = AgentUserChromeGrant(chatID: "chat-1", profileID: UUID().uuidString, stateDirectory: state, capabilityFile: fixture.root.appendingPathComponent("x.token"))
    #expect(ClaudeIntegration.userChromeServer(resources: fixture.resources, grant: stray) == nil)
    #expect(ClaudeIntegration.userChromeServer(resources: fixture.root.appendingPathComponent("none"), grant: grant("a")) == nil)
    #expect(ClaudeIntegration.userChromeServer(resources: fixture.resources, grant: grant("a"))?.suffix(2) == ["--capability-file", grant("a").capabilityFile.path])
    await adapter.disconnect()
}

/// The started process, not only the launch identity, must carry the memory server.
@Test func claudeProcessStartsWithTheMemoryServerAndItsRuleOnlyWithAGrant() async throws {
    let fixture = try boundaryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let runtime = fixture.resources.appendingPathComponent("FunesRuntime")
    try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true)
    try Data().write(to: runtime.appendingPathComponent("server.py"))
    let grant = AgentMemoryGrant(scopeID: "personal", binaryPath: fixture.root.appendingPathComponent("funes"),
                                 funesHome: fixture.root.appendingPathComponent("scope"), hfHome: fixture.root.appendingPathComponent("hf"))
    let adapter = ClaudeIntegration(boundary: fixture.runtime), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: fixture.binary, home: fixture.home, resources: fixture.resources)).value()
    let developer = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: Project(path: fixture.root.path))
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: fixture.root, role: developer)).value()
    // Memory off, on (an existing chat gets the server and the rule), unchanged, off again.
    for (index, step) in [nil, grant, grant, nil].enumerated() {
        _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: fixture.root, session: session, role: developer, memoryGrant: step)).value()
        try await waitFor { await events.completionCount() == index + 1 }
        let launch = try #require(fixture.launches().last)
        let server = launch["mcp"]["mcpServers"][SwitchboardMCPServers.memory]
        #expect((server != .null) == (step != nil), "step \(index)")
        #expect(launch["prompt"].string?.contains("`memory_recall` first") == (step != nil), "step \(index)")
    }
    #expect(fixture.launches().count == 3)
    await adapter.disconnect()
}

@Test func claudeProcessWithOnlyTheMemoryServerGetsTheToolTimeout() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home"), resources = root.appendingPathComponent("resources")
    let runtime = resources.appendingPathComponent("FunesRuntime")
    try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true)
    try Data().write(to: runtime.appendingPathComponent("server.py"))
    let grant = AgentMemoryGrant(scopeID: "personal", binaryPath: root.appendingPathComponent("funes"),
                                 funesHome: root.appendingPathComponent("scope"), hfHome: root.appendingPathComponent("hf"))
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home, resources: resources)).value()
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, memoryGrant: grant)).value()
    try await waitFor { await events.completion() != nil }
    let launch = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: home.appendingPathComponent("submitted")))
    #expect(launch["env"]["MCP_TOOL_TIMEOUT"].string == "90000")
    #expect(launch["args"].array.compactMap(\.string).contains { $0.contains("switchboard_memory") && $0.contains("mcpServers") })
    await adapter.disconnect()
}

@Test func claudeBoundaryReplacesTheProcessGroupAtATurnBoundaryOnRevocationAndExpiry() async throws {
    let fixture = try boundaryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let adapter = ClaudeIntegration(boundary: fixture.runtime), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: fixture.binary, home: fixture.home, resources: fixture.resources)).value()
    let developer = boundaryDeveloper(fixture.root)
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: fixture.root, role: developer)).value()
    func send(_ role: AgentPermissionProfile, _ count: Int) async throws {
        _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: fixture.root, session: session, role: role)).value()
        try await waitFor { await events.completionCount() == count }
    }
    try await send(developer, 1)
    try await send(developer, 2)
    // Same rights: the warm process takes the turn.
    #expect(fixture.launches().count == 1)
    let first = try #require(fixture.launches().first?["pid"].int)
    let worker = try #require(fixture.helperArguments().first.flatMap { args in args.firstIndex(of: "--profile").map { args[$0 + 1] } })
    // A project setting changes (a folder for every project): the old group is gone before the new process starts.
    let shared = fixture.root.appendingPathComponent("shared")
    try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
    let widened = boundaryDeveloper(fixture.root, sharedRoots: [.init(path: shared.path, writable: true)])
    // The next process gets a token close to expiry.
    fixture.tokens.set(.success(.init(value: fixture.token, expiresAt: Date().addingTimeInterval(60))))
    try await send(widened, 3)
    #expect(fixture.launches().count == 2)
    let second = try #require(fixture.launches().last?["pid"].int)
    #expect(second != first && kill(pid_t(first), 0) != 0)
    try await waitFor { !FileManager.default.fileExists(atPath: URL(fileURLWithPath: worker).deletingLastPathComponent().path) }
    // Its token expires within the margin: the next turn starts a new process with a fresh read instead of reusing it.
    try await send(widened, 4)
    #expect(fixture.launches().count == 3 && kill(pid_t(second), 0) != 0 && fixture.tokens.readCount == 3)
    await adapter.disconnect()
}

@Test func claudeAppliedSettingsProposalReplacesTheProcessAtTheNextTurn() async throws {
    let fixture = try boundaryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let adapter = ClaudeIntegration(boundary: fixture.runtime), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: fixture.binary, home: fixture.home, resources: fixture.resources)).value()
    var state = SavedState()
    var project = Project(path: fixture.root.path); project.accessPresets = []
    state.projects = [project]
    func rights() -> AgentPermissionProfile { AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: state.projects[0]) }
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: fixture.root, role: rights())).value()
    func send(_ count: Int) async throws {
        _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: fixture.root, session: session, role: rights())).value()
        try await waitFor { await events.completionCount() == count }
    }
    try await send(1)
    let first = try #require(fixture.launches().first?["pid"].int)
    // The process writes proposals into its own folder, named by its session ID; the grant covers only that folder.
    let own = try #require(SettingsProposalInbox.chatFolder(session.nativeID))
    #expect(fixture.launches().first?["env"][SettingsProposalInbox.environmentKey].string == own.path)
    let allows = fixture.helperArguments().first.map { args in args.indices.dropLast().filter { args[$0] == "--allow" }.map { args[$0 + 1] } } ?? []
    #expect(allows.contains(own.resolvingSymlinksInPath().path))
    // Negative: not the whole inbox, and no other chat's folder.
    let shared = SettingsProposalInbox.directory.resolvingSymlinksInPath().path
    #expect(allows.filter { $0 == shared || $0.hasPrefix(shared + "/") } == [own.resolvingSymlinksInPath().path])
    // The user applies a proposal (a folder for this project), as the request card does: the next turn runs in a new process.
    let notes = fixture.root.appendingPathComponent("notes")
    try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
    var change = SettingsProposal.Change(project: fixture.root.path); change.addFolders = [.init(path: notes.path, writable: false)]
    let applied = state.apply(SettingsProposalReview(id: "p.json", proposal: .init(chat: session.nativeID, changes: [change]), state: state))
    #expect(applied)
    try await send(2)
    #expect(fixture.launches().count == 2)
    let second = try #require(fixture.launches().last?["pid"].int)
    #expect(second != first && kill(pid_t(first), 0) != 0)
    #expect(fixture.helperArguments().last.map { args in args.indices.dropLast().contains { args[$0] == "--read" && args[$0 + 1].hasSuffix("/notes") } } == true)
    // Negative: the same proposal read again changes nothing, so the warm process takes the next turn.
    let appliedAgain = state.apply(SettingsProposalReview(id: "p.json", proposal: .init(changes: [change]), state: state))
    #expect(!appliedAgain)
    try await send(3)
    #expect(fixture.launches().count == 2)
    await adapter.disconnect()
}

@Test func claudeBoundaryTokenParsingAndRelayRewrite() throws {
    let now = Date()
    func document(_ expires: Date, token: String = "sk-ant-oat01-x") -> Data {
        Data(#"{"claudeAiOauth":{"accessToken":"\#(token)","refreshToken":"r","expiresAt":\#(Int(expires.timeIntervalSince1970 * 1000))}}"#.utf8)
    }
    #expect(try ClaudeBoundaryToken.parse(document(now.addingTimeInterval(3600)), now: now).get().value == "sk-ant-oat01-x")
    // Ten minutes of margin (user decision 2026-11-14): 20 minutes left still runs under the boundary, 9 falls back.
    #expect(try ClaudeBoundaryToken.parse(document(now.addingTimeInterval(1200)), now: now).get().value == "sk-ant-oat01-x")
    #expect(ClaudeBoundaryToken.parse(document(now.addingTimeInterval(540)), now: now) == .failure(.expiring))
    #expect(ClaudeBoundaryToken.parse(Data("{}".utf8), now: now) == .failure(.missing))
    #expect(ClaudeBoundaryToken.parse(document(now.addingTimeInterval(3600), token: "a\\nb"), now: now) == .failure(.missing))
    let scopeDocument = Data(#"{"claudeAiOauth":{"accessToken":"fixture","expiresAt":9999999999999,"scopes":["user:inference","user:mcp_servers","bad scope",42]}}"#.utf8)
    let scoped = try ClaudeBoundaryToken.parse(scopeDocument, now: now).get()
    #expect(scoped.scopes == ["user:inference", "user:mcp_servers"])
    #expect(try ClaudeBoundaryToken.parse(document(now.addingTimeInterval(3600)), now: now).get().scopes.isEmpty)
    let item = ClaudeKeychainTokenSource.item(home: URL(fileURLWithPath: "/tmp/profile"))
    #expect(item.hasPrefix("Claude Code-credentials-") && item.count == "Claude Code-credentials-".count + 8)

    let fixture = try boundaryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let project = Project(path: fixture.root.path)
    var input = ExternalSandboxPlanner.Input(project: project.path, profile: boundaryDeveloper(fixture.root), providerHome: fixture.home,
                                             providerExecutable: fixture.binary, resources: fixture.resources, workerID: "rw" + String(UUID().uuidString.prefix(6)),
                                             home: fixture.root.appendingPathComponent("user-home"))
    input.settingsFile = true
    let plan = try ExternalSandboxPlanner.plan(input, helper: .success(ExternalSandboxHelper(executable: fixture.binary, version: "0.81.0"))).get()
    try plan.materialize()
    defer { plan.removeWorkerFolder() }
    let boundary = ClaudeBoundaryLaunch(launch: ExternalSandboxLaunch(plan: plan, helper: ExternalSandboxHelper(executable: fixture.binary, version: "0.81.0")))
    let config = #"{"mcpServers":{"project_tool":{"command":"/usr/bin/python3","args":["tool.py"]},"switchboard_browser":{"type":"stdio","command":"/usr/bin/python3","args":["-I","/app/server.py"]}}}"#
    let rewritten = try boundary.rewrite(["--settings", #"{"sandbox":{"enabled":false}}"#, "--mcp-config", config, "--resume", "x"],
                                         appServers: ["switchboard_browser", ChatDirectory.serverName])
    let written = try String(contentsOf: plan.settingsFile, encoding: .utf8)
    #expect(rewritten[1] == plan.settingsFile.path && written == #"{"sandbox":{"enabled":false}}"#)
    let servers = try JSONDecoder().decode(JSONValue.self, from: Data(rewritten[3].utf8))["mcpServers"]
    #expect(servers["switchboard_browser"]["args"].array.compactMap(\.string) == ["-I", plan.relay.path, plan.socket.path, "switchboard_browser"])
    #expect(servers["project_tool"]["args"].array.compactMap(\.string) == ["tool.py"])
    let spec = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: plan.serversFile))["servers"]
    #expect(spec.object.keys.sorted() == ["switchboard_browser"] && spec["switchboard_browser"]["args"].array.compactMap(\.string) == ["-I", "/app/server.py"])
    // The token launcher: nono's helper, XDG reset, then zsh with the fd-3 hand-over, then the real CLI.
    let command = boundary.command(claude: fixture.binary, arguments: ["--print"])
    let separator = try #require(command.arguments.lastIndex(of: "--"))
    #expect(Array(command.arguments[(separator + 1)...]) == ExternalSandboxLaunch.providerEnvironmentReset + ["/bin/zsh"] + ClaudeBoundaryLaunch.tokenLauncher + [fixture.binary.path, "--print"])
    let scopedEnvironment = boundary.environment(base: ["CLAUDE_CODE_OAUTH_SCOPES": "invented"], scopes: scoped.scopes)
    #expect(scopedEnvironment["CLAUDE_CODE_OAUTH_SCOPES"] == "user:inference user:mcp_servers")
    #expect(boundary.environment(base: ["CLAUDE_CODE_OAUTH_SCOPES": "user:mcp_servers"])["CLAUDE_CODE_OAUTH_SCOPES"] == "")
    let environment = boundary.environment(base: ["CLAUDE_CODE_OAUTH_TOKEN": "leak", "ANTHROPIC_API_KEY": "leak", "HOME": "/h"])
    #expect(environment["CLAUDE_CODE_OAUTH_TOKEN"] == nil && environment["ANTHROPIC_API_KEY"] == nil && environment["HOME"] == "/h")
    #expect(environment["TMPDIR"] == plan.temporary.path && environment["CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR"] == "3")
    // Policy under the boundary: CLI sandbox off, Bash allowed, the role's command hook kept; never for unrestricted roles.
    let policy = ClaudeLaunchPolicy(boundaryDeveloper(fixture.root), scheduled: false, userChromeEnabled: false, boundary: true)
    #expect(policy.boundary && policy.sandbox == nil && policy.allowRules.contains("Bash") && policy.hooks != .null)
    #expect(policy.sandboxSettings(cwd: fixture.root.path) == .object(["enabled": .bool(false)]))
    #expect(!ClaudeLaunchPolicy(.unrestricted, scheduled: false, userChromeEnabled: false, boundary: true).boundary)
}

@Test func claudeHeadlessAndRoutineOperatorFailClosedInOAuthFallback() async throws {
    let fixture = try boundaryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let expiringRuntime = ClaudeBoundaryRuntime(
        helper: { .success(ExternalSandboxHelper(executable: fixture.root.appendingPathComponent("nono"), version: "0.81.0")) },
        tokens: ClaudeBoundaryToken.source { _ in .expiring },
        home: fixture.root.appendingPathComponent("user-home"),
        binary: { $0 }
    )
    let adapter = ClaudeIntegration(boundary: expiringRuntime), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: fixture.binary, home: fixture.home, resources: fixture.resources)).value()
    #expect(descriptor.permissions.enforcesAuditRoles)

    var project = Project(path: fixture.root.path)
    project.sandboxCommands = ["gh"]
    let roles: [(AgentPermissionProfile, AgentExecutionRequest.Kind)] = [
        (AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project), .scheduled),
        (AgentRoleCatalog.preset(AgentRoleID.routineOperator).profile(for: project), .interactive)
    ]
    var completions = 0
    for (role, kind) in roles {
        let session = try await adapter.prepare(interactiveRequest(
            context: descriptor.context, root: fixture.root, prompt: "", kind: kind, model: "claude-sonnet-4-6", role: role
        )).value()
        let prompts = [
            #"tool:Bash {"command":"echo ok"}"#,
            #"tool:Bash {"command":"gh pr list","dangerouslyDisableSandbox":true}"#,
            #"tool:Bash {"command":"cat /outside","dangerouslyDisableSandbox":true}"#
        ]
        for prompt in prompts {
            _ = try await adapter.submit(interactiveRequest(
                context: descriptor.context, root: fixture.root, session: session, prompt: prompt, kind: kind, model: "claude-sonnet-4-6", role: role
            )).value()
            completions += 1
            try await waitFor { await events.completionCount() == completions }
        }
    }

    // Both sessions fell back to the CLI Seatbelt sandbox (no nono helper, no fd-3 token) and never prompted.
    #expect(fixture.helperArguments().isEmpty)
    #expect(await events.interactions().isEmpty)
    let answers = fixture.answers()
    #expect(answers.count == 6)
    let behaviors = answers.compactMap { $0["response"]["behavior"].string }
    #expect(behaviors == ["allow", "allow", "deny", "allow", "allow", "deny"])
    await adapter.disconnect()
}

@Test func claudeInteractiveLaunchRefreshesExpiringOAuthTokenForBoundary() async throws {
    let fixture = try boundaryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let refreshedToken = "sk-ant-oat01-refreshed-interactive-token"
    let runtime = ClaudeBoundaryRuntime(
        helper: { .success(ExternalSandboxHelper(executable: fixture.root.appendingPathComponent("nono"), version: "0.81.0")) },
        tokens: ClaudeBoundaryToken.source(
            { _ in .expiring },
            refresher: { _, _ in .success(ClaudeAccessToken(value: refreshedToken, expiresAt: Date().addingTimeInterval(3600), scopes: ["user:inference"])) }
        ),
        home: fixture.root.appendingPathComponent("user-home"),
        binary: { $0 }
    )
    let adapter = ClaudeIntegration(boundary: runtime), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: fixture.binary, home: fixture.home, resources: fixture.resources)).value()
    let role = boundaryDeveloper(fixture.root)
    let session = try await adapter.prepare(interactiveRequest(
        context: descriptor.context, root: fixture.root, prompt: "", kind: .interactive, model: "claude-sonnet-4-6", role: role
    )).value()
    _ = try await adapter.submit(interactiveRequest(
        context: descriptor.context, root: fixture.root, session: session, prompt: "hello", kind: .interactive, model: "claude-sonnet-4-6", role: role
    )).value()
    try await waitFor { await events.completionCount() == 1 }

    // Host-side refresh kept the chat inside the external boundary with the refreshed fd-3 token and no fallback notice.
    #expect(fixture.helperArguments().count == 1)
    let launch = try #require(fixture.launches().first)
    #expect(launch["fd_token"].string == refreshedToken)
    #expect(launch["token_in_env"].bool == false && launch["token_in_argv"].bool == false)
    #expect(await events.diagnostics().isEmpty)
    await adapter.disconnect()
}

@Test func deletingAClaudeChatEndsItsBackgroundWork() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root), home = root.appendingPathComponent("home")
    let adapter = ClaudeIntegration(backgroundWaitLimit: .seconds(60), backgroundSettleDelay: .milliseconds(100)), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: "background-hang")).value()
    try await waitFor { await events.background().last == 1 }
    let line = try #require(try String(contentsOf: home.appendingPathComponent("submitted"), encoding: .utf8).split(separator: "\n").last)
    let pid = pid_t(try #require(try JSONDecoder().decode(JSONValue.self, from: Data(line.utf8))["pid"].int))
    #expect(kill(pid, 0) == 0)
    _ = try await adapter.delete(session, context: descriptor.context).value()
    #expect(kill(pid, 0) != 0)
    try await waitFor { await events.background().last == 0 }
    try await waitFor { await events.subagents().last?.isEmpty == true }
    #expect(await events.diagnostics().isEmpty)
    #expect(await adapter.residentSessionCount == 0)
    await adapter.disconnect()
}

/// The role's ask list under the external boundary: the hook's `ask` becomes one card per command, whatever was allowed before.
@Test(.tags(.critical)) func claudeBoundaryAsksForEveryCommandOnTheRolesAskList() async throws {
    let fixture = try boundaryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let adapter = ClaudeIntegration(boundary: fixture.runtime), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: fixture.binary, home: fixture.home, resources: fixture.resources)).value()
    let role = boundaryDeveloper(fixture.root)
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: fixture.root, role: role)).value()
    let prompt = #"""
    tools:hook {"command":"git reset --hard"}
    Bash {"command":"git reset --hard"}
    Bash {"command":"git clean -n","dangerouslyDisableSandbox":true}
    hook {"command":"rm -rf \"$TMPDIR/probe\""}
    Bash {"command":"rm -rf \"$TMPDIR/probe\""}
    Bash {"command":"sudo ls"}
    Bash {"command":"ls"}
    """#
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: fixture.root, session: session, prompt: prompt, role: role)).value()
    try await waitFor { await events.interactions().count == 1 }
    let first = try #require(await events.interactions().first)
    #expect(first.command == "git reset --hard" && !first.canAllowTurn)
    #expect(first.reason == L10n.text("Команда требует подтверждения по роли: git reset --hard", "Command requires role approval: git reset --hard"))
    // Even an answer for the turn covers this command alone: the next one asks again.
    _ = try await adapter.answer(first.id, session: session, context: descriptor.context, response: .allowTurn).value()
    try await waitFor { await events.interactions().count == 2 }
    let second = try #require(await events.interactions().last)
    #expect(second.command == "git clean -n" && !second.canAllowTurn
            && second.reason == L10n.text("Команда требует подтверждения по роли: git clean -n", "Command requires role approval: git clean -n"))
    _ = try await adapter.answer(second.id, session: session, context: descriptor.context, response: .deny).value()
    try await waitFor { await events.completionCount() == 1 }
    #expect(await events.interactions().count == 2)
    let answers = fixture.answers().map { $0["response"] }
    #expect(answers.first?["hookSpecificOutput"]["permissionDecision"].string == "ask")
    #expect(answers.count == 7 && answers.dropFirst().map { $0["behavior"].string } == ["allow", "deny", nil, "allow", "deny", "allow"])
    if answers.count == 7 { #expect(answers[3] == .object([:])) }
    let records = await events.capabilities().filter { $0.tool == "Bash" }
    #expect(records.map(\.decision) == [.hookAsked, .asked, .asked, .allowed, .denied, .allowed])
    #expect(records.map(\.reason) == ["roleAsk", "roleAsk", "roleAsk", "boundary", "denyList", "boundary"])
    let answered = await events.capabilities(includeLifecycle: true).filter { $0.stage == .responded && $0.reason == "roleAsk" }
    #expect(answered.map(\.decision) == [.allowed, .denied] && answered.allSatisfy { $0.tool == "Bash" })
    #expect(ClaudeIntegration.roleAskGrant != ClaudeIntegration.unsandboxedGrant)
    await adapter.disconnect()
}

@Test func claudeUnattendedBoundaryRunRefusesTheAskListWithoutASettingsHint() async throws {
    let fixture = try boundaryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let adapter = ClaudeIntegration(boundary: fixture.runtime), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: fixture.binary, home: fixture.home, resources: fixture.resources)).value()
    var role = boundaryDeveloper(fixture.root); role.approvals = .blocked
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: fixture.root, role: role)).value()
    let prompt = #"""
    tools:hook {"command":"git reset --hard"}
    Bash {"command":"git reset --hard"}
    """#
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: fixture.root, session: session, prompt: prompt, role: role)).value()
    try await waitFor { await events.completionCount() == 1 }
    #expect(await events.interactions().isEmpty)
    let answers = fixture.answers().map { $0["response"] }, refusal = ClaudeIntegration.unattendedAskListRefusal()
    #expect(answers.first?["hookSpecificOutput"]["permissionDecisionReason"].string == refusal && answers.last?["message"].string == refusal)
    #expect(await events.capabilities().filter { $0.tool == "Bash" }.map(\.reason) == ["roleAsk", "roleAsk"])
    for language in [AppLanguage.russian, .english] {
        let text = ClaudeIntegration.unattendedAskListRefusal(language: language)
        #expect(!text.contains("addFolders") && !text.contains(SettingsProposalInbox.environmentKey) && !text.contains("предложение настроек") && !text.contains("write one settings"))
    }
    await adapter.disconnect()
}

/// Outside the boundary the wider question wins: a trusted prefix does not run a command from the ask list unasked.
@Test func claudeAsksAboutLeavingTheSandboxForATrustedAskListCommand() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = try interactiveFixture(root)
    let adapter = ClaudeIntegration(), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: binary, home: root.appendingPathComponent("home"))).value()
    var role = boundaryDeveloper(root); role.commandSandbox?.unsandboxed.append("git reset")
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: root, role: role)).value()
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: root, session: session, prompt: "bash!:git reset --hard", role: role)).value()
    try await waitFor { await events.interaction() != nil }
    let asked = try #require(await events.interaction())
    #expect(!asked.canAllowTurn && asked.reason == L10n.text("Bash вне песочницы: команда получит доступ ко всему Mac", "Bash outside the sandbox: the command gets access to the whole Mac"))
    _ = try await adapter.answer(asked.id, session: session, context: descriptor.context, response: .deny).value()
    try await waitFor { await events.completion() != nil }
    #expect(await events.capabilities().first?.reason == "disableSandboxRequested:askList")
    await adapter.disconnect()
}

@Test func claudeBoundaryNamesTheRealTemporaryFolderAndClosesEnvFiles() async throws {
    let folder = "/Users/x/Library/Application Support/worker/tmp"
    func refusal(_ path: String, writing: Bool = true, roots: [String] = [], proposal: Bool = true, _ language: AppLanguage) -> String {
        ClaudeIntegration.outsideBoundaryRefusal(path, writing: writing, temporaryDirectory: folder, writableRoots: roots, allowSettingsProposal: proposal, language: language)
    }
    for language in [AppLanguage.russian, .english] {
        for path in ["/tmp/a.txt", "/private/tmp/a.txt", "/var/tmp/a.txt"] {
            #expect(refusal(path, language).contains("`" + folder + "`") && !refusal(path, language).contains("addFolders"), "\(path)")
        }
        let old = ClaudeIntegration.outsideBoundaryRefusal("/tmp/a.txt", language: language)
        #expect(old.contains("addFolders") && refusal("/tmp/a.txt", writing: false, language) == old && refusal("/tmp/a.txt", roots: ["/tmp"], language) == old)
        #expect(!refusal("/tmpx/a", language).contains(folder) && !refusal("/outside/a", proposal: false, language).contains("addFolders"))
    }
    #expect(refusal("/tmp/a", .russian) != refusal("/tmp/a", .english))
    for outsideSandbox in [false, true] {
        let ru = ClaudeIntegration.unattendedRefusal(outsideSandbox: outsideSandbox, allowSettingsProposal: false, language: .russian)
        let en = ClaudeIntegration.unattendedRefusal(outsideSandbox: outsideSandbox, allowSettingsProposal: false, language: .english)
        #expect(ru.contains("Не ищи обход") && ru.contains("блокер") && !ru.contains("предложение настроек") && !ru.contains("SWITCHBOARD_SETTINGS_PROPOSALS"))
        #expect(en.contains("workaround") && en.contains("blocker") && !en.contains("settings proposal") && !en.contains("SWITCHBOARD_SETTINGS_PROPOSALS"))
    }

    let fixture = try boundaryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let adapter = ClaudeIntegration(boundary: fixture.runtime), events = ClaudeEvents()
    let reader = Task { for await event in adapter.events { await events.append(event) } }
    defer { reader.cancel() }
    let descriptor = try await adapter.connect(.init(executable: fixture.binary, home: fixture.home, resources: fixture.resources)).value()
    let role = boundaryDeveloper(fixture.root)
    let session = try await adapter.prepare(interactiveRequest(context: descriptor.context, root: fixture.root, role: role)).value()
    let project = fixture.root.path
    let prompt = "tools:" + ["Write {\"file_path\":\"/tmp/test.txt\"}", "Read {\"file_path\":\"\(project)/.env.local\"}",
                             "Read {\"file_path\":\"\(project)/.env.production\"}", "Write {\"file_path\":\"\(project)/.env.local\"}"].joined(separator: "\n")
    _ = try await adapter.submit(interactiveRequest(context: descriptor.context, root: fixture.root, session: session, prompt: prompt, role: role)).value()
    try await waitFor { await events.completionCount() == 1 }
    let temporary = try #require(fixture.launches().first?["env"]["TMPDIR"].string), answers = fixture.answers().map { $0["response"] }
    #expect(answers.map { $0["behavior"].string } == ["deny", "allow", "deny", "deny"])
    #expect(answers.first?["message"].string?.contains("`" + temporary + "`") == true)
    #expect(await events.capabilities().map(\.reason) == ["outsideBoundary", "boundary", "secretEnvFile", "secretEnvFile"])
    await adapter.disconnect()
}
