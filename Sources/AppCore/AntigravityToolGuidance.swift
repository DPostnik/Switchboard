import Foundation

/// Compact, typed RU/EN MCP cheat sheets for Antigravity (`switchboard_chats` and `switchboard_mail`),
/// modeled after `BrowserGuidance` so Gemini calls lazy MCP tools directly without reading `*.json` schemas.
public enum AntigravityToolGuidance {
    public struct MailCapability: Equatable, Hashable, Sendable {
        public let allowWrites: Bool
        public init(allowWrites: Bool) { self.allowWrites = allowWrites }
    }

    /// Single source of truth for each tool's contract, verified bidirectionally against live `tools/list`.
    public struct ToolSpec: Equatable, Sendable {
        public let tool: String
        public let required: [String]
        public let enums: [String: [String]]
        public let shape: String

        public init(tool: String, required: [String] = [], enums: [String: [String]] = [:], shape: String) {
            self.tool = tool
            self.required = required
            self.enums = enums
            self.shape = shape
        }
    }

    public static let appLogCategories: [String] = [
        "app-store", "approvalProtocol", "browser", "chat-title", "checkpoints", "compatibility",
        "delivery", "dictation", "editor", "externalSandbox", "fringe", "lifecycle", "perf",
        "processes", "pull-requests", "remote", "sqlite-backup", "transcript", "turn-progress", "ui", "worktrees",
    ]

    public static func chatDirectorySpecs(for capabilities: ChatDirectory.Capabilities) -> [ToolSpec] {
        var specs: [ToolSpec] = []
        if capabilities.coreChats {
            let stateField = capabilities.appState && capabilities.coordinator ? #","include_coordinator_state":false"# : ""
            specs.append(ToolSpec(
                tool: "list_chats",
                enums: ["filter": ["waiting", "working", "all"]],
                shape: #"list_chats: {"filter":"waiting|working|all","project":""\#(stateField)}"#
            ))
            specs.append(ToolSpec(
                tool: "read_chat",
                required: ["chat_id"],
                shape: #"read_chat: {"chat_id*":"","last_n":8}"#
            ))
        }
        if capabilities.search {
            var searchEnums: [String: [String]] = ["match": ["all", "any"], "archived": ["all", "archived", "active"]]
            let scheduledField = capabilities.appState ? #","scheduled":"all|scheduled|interactive""# : ""
            if capabilities.appState {
                searchEnums["scheduled"] = ["all", "scheduled", "interactive"]
            }
            specs.append(ToolSpec(
                tool: "search_chats",
                enums: searchEnums,
                shape: #"search_chats: {"query":"","match":"all|any","agent":"","project":"","project_id":"","archived":"all|archived|active"\#(scheduledField),"since":"YYYY-MM-DD","until":"","limit":20,"offset":0}"#
            ))
            specs.append(ToolSpec(
                tool: "chat_outline",
                required: ["chat_id"],
                shape: #"chat_outline: {"chat_id*":""}"#
            ))
            specs.append(ToolSpec(
                tool: "read_messages",
                required: ["chat_id"],
                shape: #"read_messages: {"chat_id*":"","start":0,"count":20,"max_chars":50000}"#
            ))
        }
        if capabilities.inspect {
            specs.append(ToolSpec(
                tool: "inspect_chat",
                required: ["id"],
                shape: #"inspect_chat: {"id*":"<UUID>","events":40,"before":0,"kinds":["user","tool_call"],"query":"","message_chars":50000,"tool_chars":50000,"include_diagnostics":false}"#
            ))
        }
        if capabilities.diagnostics {
            specs.append(ToolSpec(
                tool: "project_diagnostics",
                required: ["operation"],
                enums: ["operation": ["load", "heavy_tasks", "app", "preflight", "all"]],
                shape: #"project_diagnostics: {"operation*":"preflight|load|heavy_tasks|app|all"}"#
            ))
        }
        if capabilities.hostLog {
            specs.append(ToolSpec(
                tool: "app_log",
                enums: ["category": appLogCategories, "level": ["default", "info", "debug"]],
                shape: #"app_log: {"minutes":5,"category":"","level":"default|info|debug","limit":100}"#
            ))
        }
        if capabilities.hostRestart {
            specs.append(ToolSpec(
                tool: "request_app_restart",
                shape: "request_app_restart: {}"
            ))
        }
        if capabilities.autonomySelfCheck {
            specs.append(ToolSpec(
                tool: "run_autonomy_self_check",
                enums: ["action": ["run", "status"], "scenario": ["all", "green_pipeline", "yellow_branch_ready", "red_non_blocking", "self_healing_priority"]],
                shape: #"run_autonomy_self_check: {"action":"run|status","scenario":"all|green_pipeline|yellow_branch_ready|red_non_blocking|self_healing_priority","run_id":"","wait_seconds":45}"#
            ))
        }
        if capabilities.handoff {
            specs.append(ToolSpec(
                tool: "list_projects",
                shape: "list_projects: {}"
            ))
            specs.append(ToolSpec(
                tool: "prepare_handoff",
                required: ["project", "title", "prompt"],
                shape: #"prepare_handoff: {"project*":"","title*":"","prompt*":"","worktree":false,"model":"","effort":"","replaces":""}"#
            ))
        }
        if capabilities.handoffPlan {
            specs.append(ToolSpec(
                tool: "create_handoff_plan",
                required: ["title"],
                enums: ["delivery_policy": ["plan_branch", "per_step"]],
                shape: #"create_handoff_plan: {"title*":"","steps_json":"[{\"project*\":\"\",\"title*\":\"\",\"prompt*\":\"\",\"worktree\":false,\"acceptance_criteria\":\"\",\"model\":\"\",\"effort\":\"\"}]","document_path":"","shared_context":"","replaces":"","delivery_policy":"plan_branch|per_step"}"#
            ))
            specs.append(ToolSpec(
                tool: "complete_handoff_step",
                required: ["summary"],
                enums: ["result": ["done", "not_done"]],
                shape: #"complete_handoff_step: {"summary*":"","result":"done|not_done","commit_sha":"","next_step_notes":"","plan_id":""}"#
            ))
        }
        if capabilities.crossReviewStart {
            specs.append(ToolSpec(
                tool: "start_cross_review",
                enums: [
                    "reviewer_effort": PlanReview.supportedEfforts,
                    "author_effort": PlanReview.supportedEfforts,
                ],
                shape: #"start_cross_review: {"task":"","rounds":2,"reviewer":"","reviewer_effort":"low|medium|high|xhigh|max","author":"","author_effort":"","resume":false}"#
            ))
        }
        if capabilities.planReview {
            specs.append(ToolSpec(
                tool: "review_plan",
                required: ["round"],
                shape: #"review_plan: {"round*":1,"material":"","summary":"","feedback_summary":"","reviewer":"","effort":"low|medium|high|xhigh|max"}"#
            ))
        }
        // `AgentAutonomy` names the values of `status` and `source` once for all four tools.
        let backlogStatuses = AutonomyBacklogStatus.allCases.map(\.rawValue)
        if capabilities.backlogRead {
            specs.append(ToolSpec(
                tool: "list_backlog",
                enums: ["source": ["all", "local", "hub"], "status": ["all"] + backlogStatuses, "view": ["short", "full"]],
                shape: #"list_backlog: {"source":"","project":"","status":"","view":"","item":""}"#
            ))
        }
        if capabilities.backlogWrite {
            specs.append(ToolSpec(
                tool: "add_backlog_item",
                required: ["title"],
                enums: ["status": backlogStatuses, "effort": ["light", "heavy"], "source": ["auto", "local", "hub"]],
                shape: #"add_backlog_item: {"title*":"","details":"","status":"","effort":"","source":"","project":""}"#
            ))
            specs.append(ToolSpec(
                tool: "update_backlog_item",
                required: ["item"],
                enums: ["status": backlogStatuses, "source": ["auto", "local", "hub"]],
                shape: #"update_backlog_item: {"item*":"","status":"","details_append":"","expected_content_hash":"","source":"","project":""}"#
            ))
            specs.append(ToolSpec(
                tool: "close_backlog_item",
                required: ["item"],
                enums: ["source": ["auto", "local", "hub"]],
                shape: #"close_backlog_item: {"item*":"","resolution":"","source":"","project":""}"#
            ))
        }
        if capabilities.appState {
            specs.append(ToolSpec(
                tool: "list_scheduled_jobs",
                shape: #"list_scheduled_jobs: {"project":"","enabled":true,"engine":"","include_recent_runs":3,"limit":20,"offset":0}"#
            ))
            specs.append(ToolSpec(
                tool: "get_scheduled_job",
                required: ["id"],
                shape: #"get_scheduled_job: {"id*":"","runs_limit":5,"include_prompt":true,"prompt_max_chars":2000}"#
            ))
            specs.append(ToolSpec(
                tool: "get_project_settings",
                shape: #"get_project_settings: {"project":"","include_hidden":true,"include_origins":false,"include_app":true,"limit":20,"offset":0}"#
            ))
            specs.append(ToolSpec(
                tool: "usage_summary",
                enums: [
                    "group_by": ["chat", "project", "agent", "day", "hour"],
                    "sort_by": ["tokens", "turns", "duration", "time"],
                ],
                shape: #"usage_summary: {"since":"","until":"","group_by":"chat|project|agent|day|hour","sort_by":"tokens|turns|duration|time","include_claude_subagents":false}"#
            ))
            specs.append(ToolSpec(
                tool: "query_capability_ledger",
                enums: ["mode": ["events", "summary", "daily"]],
                shape: #"query_capability_ledger: {"mode":"events|summary|daily","only_non_allowed":false,"reason":"","limit":20,"offset":0}"#
            ))
            specs.append(ToolSpec(
                tool: "get_account_limits",
                enums: ["agent": ["claude", "codex", "antigravity"]],
                shape: #"get_account_limits: {"agent":"claude|codex|antigravity","refresh":false}"#
            ))
            specs.append(ToolSpec(
                tool: "query_ui_actions",
                enums: [
                    "mode": ["summary", "events", "flows"],
                    "surface": ["mac", "web"],
                ],
                shape: #"query_ui_actions: {"mode":"summary|events|flows","surface":"mac|web"}"#
            ))
            specs.append(ToolSpec(
                tool: "assistant_decision_history",
                enums: ["mode": ["shadow", "live"]],
                shape: #"assistant_decision_history: {"project":"","mode":"shadow|live","include_dismissed":false,"limit":20,"offset":0}"#
            ))
        }
        if capabilities.scheduleWrite {
            let scheduleEnums = [
                "engine": ["codex", "claude", "antigravity"],
                "effort": ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"],
            ]
            specs.append(ToolSpec(
                tool: "create_scheduled_job",
                required: ["name", "project", "prompt", "rule", "time_zone", "model", "effort"],
                enums: scheduleEnums,
                shape: #"create_scheduled_job: {"name*":"","project*":"","prompt*":"","rule*":"","time_zone*":"","engine":"codex|claude|antigravity","model*":"","effort*":"low|medium|high","enabled":false,"allow_remote_connectors":false,"browser_session_import":{"profile":"Default","site":""}}"#
            ))
            specs.append(ToolSpec(
                tool: "update_scheduled_job",
                required: ["id"],
                enums: scheduleEnums,
                shape: #"update_scheduled_job: {"id*":"","name":"","prompt":"","rule":"","time_zone":"","engine":"","model":"","effort":"","enabled":true,"accept_external_policy":false,"allow_remote_connectors":false,"browser_session_import":{},"clear_browser_session_import":false}"#
            ))
        }
        if capabilities.codingWorker {
            specs.append(ToolSpec(
                tool: "run_coding_worker",
                required: ["goal"],
                enums: ["effort": CodingWorkerSettings.effortLevels],
                // Not `low|medium|…` as elsewhere: Gemini copied such a list as the value. Blank means the project's level.
                shape: #"run_coding_worker: {"goal*":"","files":[""],"decisions":[""],"constraints":[""],"spec":"","spec_path":"","verification_command":"","effort":"","max_turns":45,"timeout_seconds":1200}"#
            ))
        }
        if capabilities.chatArchive {
            specs.append(ToolSpec(
                tool: "archive_chat",
                required: ["chat_id"],
                shape: #"archive_chat: {"chat_id*":"","allow_unfinished_plan_step":false}"#
            ))
            specs.append(ToolSpec(
                tool: "unarchive_chat",
                required: ["chat_id"],
                shape: #"unarchive_chat: {"chat_id*":""}"#
            ))
        }
        if capabilities.autoArchiveControl {
            specs.append(ToolSpec(
                tool: "configure_auto_archive",
                shape: #"configure_auto_archive: {"enabled":true,"timeout_minutes":20|60|240|1440|4320}"#
            ))
        }
        if capabilities.coldOffloadControl {
            specs.append(ToolSpec(
                tool: "cold_offload",
                enums: ["action": ["status", "run", "cancel", "reset_skipped"]],
                shape: #"cold_offload: {"action":"status|run|cancel|reset_skipped","include_pending_retries":false}"#
            ))
        }
        if capabilities.settingsProposals {
            specs.append(ToolSpec(
                tool: "propose_settings_change",
                enums: ["autonomy_self_healing": AutonomySelfHealingMode.allCases.map(\.rawValue)],
                // The one exception to "skip schemas": the full field list would cost every prompt more than one schema read.
                shape: #"propose_settings_change: {"reason":"","changes":[{"project*":"","add_presets":[""],"add_folders":[{"path*":"","writable*":false}],"add_commands":[""]}],"semantic_memory":true} (other fields: read its schema)"#
            ))
        }
        if capabilities.batchPool {
            specs.append(ToolSpec(
                tool: "park_branch",
                required: ["title"],
                shape: #"park_branch: {"title*":"","needs_manual_live":false,"verify_hint":""}"#
            ))
        }
        if capabilities.assistantInvestigator {
            specs.append(ToolSpec(tool: "git_readonly_status", shape: "git_readonly_status: {}"))
            specs.append(ToolSpec(tool: "git_readonly_log", shape: #"git_readonly_log: {"rev":"HEAD","limit":10,"paths":[""],"include_patch":false}"#))
            specs.append(ToolSpec(tool: "git_readonly_show", required: ["rev"], shape: #"git_readonly_show: {"rev*":""}"#))
            specs.append(ToolSpec(tool: "git_readonly_diff", required: ["base_rev"], shape: #"git_readonly_diff: {"base_rev*":"","head_rev":"HEAD","paths":[""]}"#))
        }
        if capabilities.chatControl {
            specs.append(ToolSpec(
                tool: "send_chat_message",
                required: ["chat_id", "text", "reason"],
                shape: #"send_chat_message: {"chat_id*":"","text*":"","interrupt_if_busy":false,"reason*":""}"#
            ))
            specs.append(ToolSpec(
                tool: "stop_chat",
                required: ["chat_id", "reason"],
                shape: #"stop_chat: {"chat_id*":"","reason*":""}"#
            ))
            specs.append(ToolSpec(
                tool: "continue_chat",
                required: ["chat_id", "reason"],
                shape: #"continue_chat: {"chat_id*":"","text":"","reason*":""}"#
            ))
            specs.append(ToolSpec(
                tool: "set_chat_model",
                required: ["chat_id", "reason"],
                shape: #"set_chat_model: {"chat_id*":"","model":"","effort":"","reason*":""}"#
            ))
            specs.append(ToolSpec(tool: "list_pending_access_requests", shape: #"list_pending_access_requests: {"chat_id":""}"#))
            specs.append(ToolSpec(
                tool: "decide_access_request",
                required: ["chat_id", "request_id", "decision", "reason"],
                enums: ["decision": ["allow_once", "deny"]],
                shape: #"decide_access_request: {"chat_id*":"","request_id*":"","decision*":"allow_once|deny","reason*":""}"#
            ))
            specs.append(ToolSpec(tool: "launch_handoff", required: ["proposal_id", "reason"],
                                  shape: #"launch_handoff: {"proposal_id*":"","model":"","effort":"","reason*":""}"#))
            specs.append(ToolSpec(tool: "launch_plan", required: ["plan_id", "reason"],
                                  shape: #"launch_plan: {"plan_id*":"","auto_advance":true,"reason*":""}"#))
            specs.append(ToolSpec(tool: "pause_plan", required: ["plan_id", "reason"],
                                  shape: #"pause_plan: {"plan_id*":"","stop_active_step":false,"reason*":""}"#))
            specs.append(ToolSpec(tool: "resume_plan", required: ["plan_id", "reason"],
                                  shape: #"resume_plan: {"plan_id*":"","continue_active_step":false,"reason*":""}"#))
            specs.append(ToolSpec(tool: "set_plan_auto_advance", required: ["plan_id", "enabled", "reason"],
                                  shape: #"set_plan_auto_advance: {"plan_id*":"","enabled*":true,"reason*":""}"#))
            specs.append(ToolSpec(tool: "append_plan_step", required: ["plan_id", "project", "title", "prompt", "reason"],
                                  shape: #"append_plan_step: {"plan_id*":"","project*":"","title*":"","prompt*":"","worktree":false,"acceptance_criteria":"","model":"","effort":"","reason*":""}"#))
            specs.append(ToolSpec(tool: "update_plan_step", required: ["plan_id", "step_id", "reason"],
                                  shape: #"update_plan_step: {"plan_id*":"","step_id*":"","project":"","title":"","prompt":"","worktree":false,"acceptance_criteria":"","model":"","effort":"","skipped":false,"reason*":""}"#))
            specs.append(ToolSpec(tool: "advance_plan_step", required: ["plan_id", "reason"],
                                  shape: #"advance_plan_step: {"plan_id*":"","summary":"","reason*":""}"#))
            specs.append(ToolSpec(tool: "queue_plan", required: ["plan_id", "reason"], enums: ["priority": ["normal", "back_of_queue"]],
                                  shape: #"queue_plan: {"plan_id*":"","after_plan_id":"","after_chat_id":"","priority":"normal|back_of_queue","auto_advance":true,"reason*":""}"#))
            specs.append(ToolSpec(tool: "dequeue_plan", required: ["plan_id", "reason"],
                                  shape: #"dequeue_plan: {"plan_id*":"","reason*":""}"#))
        }
        return specs
    }

    public static func mailSpecs(for capability: MailCapability) -> [ToolSpec] {
        var specs: [ToolSpec] = [
            ToolSpec(tool: "mail_mailboxes", shape: "mail_mailboxes: {}"),
            ToolSpec(tool: "mail_list", shape: #"mail_list: {"mailbox":"INBOX","limit":20,"unread_only":false}"#),
            ToolSpec(
                tool: "mail_search",
                shape: #"mail_search: {"mailbox":"INBOX","query":"...","from_addr":"...","subject":"...","text":"...","since":"YYYY-MM-DD","before":"YYYY-MM-DD","unread_only":false,"limit":20}"#
            ),
            ToolSpec(
                tool: "mail_read",
                required: ["uid"],
                shape: #"mail_read: {"uid*":"...","mailbox":"INBOX","max_chars":12000}"#
            ),
        ]
        if capability.allowWrites {
            specs.append(ToolSpec(
                tool: "mail_draft",
                required: ["to", "subject", "body"],
                shape: #"mail_draft: {"to*":["..."],"cc":["..."],"subject*":"...","body*":"...","in_reply_to":"..."}"#
            ))
            specs.append(ToolSpec(
                tool: "mail_send",
                required: ["to", "subject", "body"],
                shape: #"mail_send: {"to*":["..."],"cc":["..."],"bcc":["..."],"subject*":"...","body*":"...","in_reply_to":"..."}"#
            ))
        }
        return specs
    }

    public static let memorySpecs: [ToolSpec] = [
        ToolSpec(
            tool: "memory_recall",
            required: ["query"],
            enums: ["block_type": ["text", "thinking", "tool_use", "tool_result"], "role": ["user", "assistant", "tool", "system"]],
            // `k`, not `limit`: the server refuses unknown arguments.
            shape: #"memory_recall: {"query*":"full question","k":5,"since":"YYYY-MM-DD","until":"YYYY-MM-DD"}"#
        ),
        ToolSpec(tool: "memory_get", required: ["session_id"], shape: #"memory_get: {"session_id*":"from a recall hit","from":0,"to":10}"#),
        ToolSpec(tool: "memory_sessions", shape: #"memory_sessions: {"since":"YYYY-MM-DD","limit":20,"offset":0}"#),
        ToolSpec(tool: "memory_status", shape: "memory_status: {}"),
    ]

    private static func render(_ specs: [ToolSpec]) -> String {
        specs.map { "- \($0.shape)" }.joined(separator: "\n")
    }

    /// Antigravity cheat sheet for `switchboard_chats` (`<= 2,220` chars without `appState`, `<= 5,460` chars with `.all`).
    public static func antigravityChatDirectory(_ capabilities: ChatDirectory.Capabilities) -> String? {
        let specs = chatDirectorySpecs(for: capabilities)
        guard !specs.isEmpty else { return nil }
        let sheet = render(specs)
        let categoriesNote: String
        if capabilities.hostLog {
            let cats = appLogCategories.joined(separator: "|")
            categoriesNote = "\n- `app_log` categories: `\(cats)`."
        } else {
            categoriesNote = ""
        }
        return """
            Cheat-sheet ServerName="switchboard_chats" via call_mcp_tool (skip schemas; *=required)
            \(sheet)\(categoriesNote)
            """
    }

    /// Antigravity's built-in `research` subagent wraps `run_command` in its own Seatbelt sandbox, which cannot start inside
    /// the external boundary (verified on 1.6.2; `guides/permissions/providers-and-gaps.md`, Known gaps).
    public static func antigravityResearchSubagent() -> String {
        "Subagents: `run_command` fails in the built-in `research` subagent here (nested Seatbelt sandbox). For exploration that needs the shell, use `invoke_subagent` with `TypeName=\"self\"` and tell it to work read-only."
    }

    /// Antigravity cheat sheet for `switchboard_mail` (`<= 600` chars even with `allowWrites == true`).
    public static func antigravityMail(_ capability: MailCapability) -> String {
        let sheet = render(mailSpecs(for: capability))
        return """
            Mail `switchboard_mail` (skip JSON reads; `*` = required):
            \(sheet)
            """
    }

    /// Antigravity cheat sheet for `switchboard_memory` (`<= 420` chars).
    public static func antigravityMemory() -> String {
        """
            Memory `switchboard_memory` (skip JSON reads; `*` = required; omit unused filters):
            \(render(memorySpecs))
            """
    }
}
