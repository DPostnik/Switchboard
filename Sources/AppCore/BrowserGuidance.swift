import Foundation

/// App-owned browser operational guidance and structured parameter cheat-sheets (channel 3).
public enum BrowserGuidance {
    /// Antigravity CLI 1.5.26 offloads MCP `content[0].text` at 10,240 UTF-8 bytes (10 KiB;
    /// bisected live on 2026-12-18: ~10,210 B inline vs 10,260 B / 10,299 B offloaded).
    /// 9,000 UTF-8 bytes keeps 1,240 B headroom so compact observations stay inline.
    public static let antigravityObservationBudgetBytes = 9000

    /// The only wording of which browser to use (user decision 2026-12-24), shared by `AgentAutonomy` and `userChrome`.
    public static let browserPriorityRule = "If the user explicitly asks for the main browser, use `switchboard_user_chrome` directly; never substitute the agent browser or import a session. Otherwise start with `switchboard_browser`, then switch to `switchboard_user_chrome` (say why) on missing sign-in, a block or an error."

    public struct ToolSpec: Equatable, Sendable {
        public let tool: String
        public let topLevelKeys: [String]
        public let paramKeys: [String]
        public let shape: String

        public init(tool: String, topLevelKeys: [String], paramKeys: [String] = [], shape: String) {
            self.tool = tool
            self.topLevelKeys = topLevelKeys
            self.paramKeys = paramKeys
            self.shape = shape
        }
    }

    public static let userChromeSpecs: [ToolSpec] = [
        ToolSpec(tool: "switchboard_user_chrome_list", topLevelKeys: [], shape: "list/status: {}"),
        ToolSpec(tool: "switchboard_user_chrome_status", topLevelKeys: [], shape: ""),
        ToolSpec(tool: "switchboard_user_chrome_open", topLevelKeys: ["params"], paramKeys: ["url"],
                 shape: "open: {\"params\":{\"url\":\"https://...\"}} -> leaseId"),
        ToolSpec(tool: "switchboard_user_chrome_select", topLevelKeys: ["params"], paramKeys: ["tabId", "userSelected"],
                 shape: "select: {\"params\":{\"tabId\":1,\"userSelected\":true}}"),
        ToolSpec(tool: "switchboard_user_chrome_read", topLevelKeys: ["leaseId", "params"],
                 paramKeys: ["mode", "maxControls", "controlsOffset", "maxTextChars", "textOffset", "waitSeconds", "frameId"],
                 shape: "read: {\"leaseId\":\"...\",\"params\":{\"mode\":\"controls|text|full\",\"controlsOffset\":0,\"maxControls\":60,\"textOffset\":0,\"maxTextChars\":4000,\"waitSeconds\":1,\"frameId\":\"...\"}}"),
        ToolSpec(tool: "switchboard_user_chrome_find", topLevelKeys: ["leaseId", "params"],
                 paramKeys: ["query", "maxControls", "controlsOffset", "frameId"],
                 shape: "find: {\"leaseId\":\"...\",\"params\":{\"query\":\"...\",\"controlsOffset\":0,\"maxControls\":30,\"frameId\":\"...\"}}"),
        ToolSpec(tool: "switchboard_user_chrome_screenshot", topLevelKeys: ["leaseId", "params"],
                 paramKeys: ["waitSeconds", "clip"],
                 shape: "screenshot: {\"leaseId\":\"...\",\"params\":{\"waitSeconds\":1,\"clip\":{\"x\":0,\"y\":0,\"width\":400,\"height\":300}}}"),
        ToolSpec(tool: "switchboard_user_chrome_input", topLevelKeys: ["leaseId", "params"],
                 paramKeys: ["action", "expectedURL", "documentToken", "ref", "x", "y", "text", "key", "value", "checked", "deltaX", "deltaY", "frameId", "steps"],
                 shape: "input: {\"leaseId\":\"...\",\"params\":{\"action\":\"click|type|key|set_value|batch|scroll|scroll_to\",\"expectedURL\":\"...\",\"documentToken\":\"...\",\"ref\":\"ref_N\",\"text\":\"...\",\"key\":\"Enter\",\"value\":\"...\",\"checked\":true,\"steps\":[{\"action\":\"type\",\"ref\":\"ref_1\",\"text\":\"...\"}]}}"),
        ToolSpec(tool: "switchboard_user_chrome_upload", topLevelKeys: ["leaseId", "params"],
                 paramKeys: ["expectedURL", "documentToken", "ref", "x", "y", "paths", "frameId"],
                 shape: "upload: {\"leaseId\":\"...\",\"params\":{\"expectedURL\":\"...\",\"documentToken\":\"...\",\"ref\":\"ref_N\",\"x\":0,\"y\":0,\"paths\":[\"/abs/file\"],\"frameId\":\"...\"}}"),
        ToolSpec(tool: "switchboard_user_chrome_verify", topLevelKeys: ["leaseId", "params"],
                 paramKeys: ["expectedURL", "documentToken", "frameId"],
                 shape: "verify: {\"leaseId\":\"...\",\"params\":{\"expectedURL\":\"...\",\"documentToken\":\"...\",\"frameId\":\"...\"}}"),
        ToolSpec(tool: "switchboard_user_chrome_release", topLevelKeys: ["leaseId", "params"],
                 paramKeys: ["close"],
                 shape: "release: {\"leaseId\":\"...\",\"params\":{\"close\":true}}"),
    ]

    public static let browserSpecs: [ToolSpec] = [
        ToolSpec(tool: "browser_open", topLevelKeys: ["url"], shape: "browser_open: {\"url\":\"https://...\"}"),
        ToolSpec(tool: "browser_cards", topLevelKeys: ["session", "selectors"], shape: "browser_cards: {\"session\":\"...\",\"selectors\":{}}"),
        ToolSpec(tool: "browser_read", topLevelKeys: ["session", "mode", "filter", "selector", "ref", "maxChars", "limit"],
                 shape: "browser_read: {\"session\":\"...\",\"mode\":\"tree|inspect|text\",\"filter\":\"interactive\",\"selector\":\"...\",\"ref\":\"...\",\"maxChars\":4000,\"limit\":50}"),
        ToolSpec(tool: "browser_find", topLevelKeys: ["session", "query", "limit"],
                 shape: "browser_find: {\"session\":\"...\",\"query\":\"...\",\"limit\":20}"),
        ToolSpec(tool: "browser_input", topLevelKeys: ["session", "action", "expectedURL", "ref", "text", "value", "key", "files", "x", "y", "steps"],
                 shape: "browser_input: {\"session\":\"...\",\"action\":\"click|type|key|select|upload|batch\",\"expectedURL\":\"...\",\"ref\":\"...\",\"text\":\"...\",\"value\":\"...\",\"key\":\"Enter\",\"files\":[\"/abs/file\"],\"x\":0,\"y\":0,\"steps\":[{\"action\":\"type\",\"ref\":\"...\",\"text\":\"...\"}]}"),
        ToolSpec(tool: "browser_verify", topLevelKeys: ["session", "url", "selector", "text"],
                 shape: "browser_verify: {\"session\":\"...\",\"url\":\"...\",\"selector\":\"...\",\"text\":\"...\"}"),
        ToolSpec(tool: "browser_screenshot", topLevelKeys: ["session"], shape: "browser_screenshot: {\"session\":\"...\"}"),
        ToolSpec(tool: "browser_eval", topLevelKeys: ["session", "expectedURL", "expression", "timeout"],
                 shape: "browser_eval: {\"session\":\"...\",\"expectedURL\":\"...\",\"expression\":\"...\",\"timeout\":5}"),
        ToolSpec(tool: "browser_assist", topLevelKeys: ["action", "session", "reason", "seconds"],
                 shape: "browser_assist: {\"action\":\"park|status|wait|resume|close\",\"session\":\"...\",\"reason\":\"...\"}"),
        ToolSpec(tool: "browser_close", topLevelKeys: ["session", "closeBrowser"], shape: "browser_close: {\"session\":\"...\",\"closeBrowser\":true}"),
    ]

    static func renderCheatSheet(_ specs: [ToolSpec]) -> String {
        specs.map(\.shape).filter { !$0.isEmpty }.map { "  - \($0)" }.joined(separator: "\n")
    }

    public enum UserChromeStyle: Sendable {
        /// Standard MCP client (Claude, Codex): schemas come from MCP; no `media_*.jpg` offload note or cheat-sheet.
        case standard
        /// Antigravity ACP client: includes `media_*.jpg` offload note and compact parameter cheat-sheet (`<= 2,800` chars).
        case antigravity
    }

    /// Unified guidance for `switchboard_user_chrome` across Claude, Codex, and Antigravity.
    public static func userChrome(style: UserChromeStyle = .standard) -> String {
        let core = """
            User's Chrome (`switchboard_user_chrome`):
            - \(browserPriorityRule)
            - Tabs: call `switchboard_user_chrome_list` first; open own tab (`open` -> `leaseId`), `select` (`userSelected: true`) only if asked; close only own tabs (`release`). If Chrome/extension is disconnected, report briefly and continue; no restart or retry.
            - Safety: read first and pass exact `expectedURL` and `documentToken`; omit `actionId`. After an unknown outcome, observe first (`read`/`find`/`screenshot`/`verify`). Never parallelize mutations; reuse one tab per site. Sign-in does not authorize sends, applications, purchases, or posts.
            - DOM first: `find` and `read` (`mode="controls"|"text"|"full"`, `controlsOffset`/`textOffset`, `waitSeconds`, `frameId`). `ref` auto-scrolls; `set_value` is for `<select>`/checkboxes/radios (`type` for text, `key` accepts `cmd+a`/`shift+Tab`). Batch fields via `input(action="batch", steps=[...])` (up to 15 `ref`); on comboboxes use `options` from `input`.
            - Clicks & uploads: `click`/`double_click`/`triple_click`/`right_click` by `ref` or `x,y` of latest screenshot (`clip` zooms). Upload only via `switchboard_user_chrome_upload` (project paths, `ref` of field/button e.g. "Upload resume" or `x,y`, verify filename; never click file inputs).
            """
        guard style == .antigravity else { return core }
        let sheet = renderCheatSheet(userChromeSpecs)
        let extra = """
            - Screenshots (`media_*.jpg`, 2 turns): only for canvas, visual checks, or DOM failure; no `full` + `clip` if readable.
            - Cheat-sheet `ServerName="switchboard_user_chrome"` (fields in `params`):
            \(sheet)
            """
        return core + "\n" + extra
    }

    /// Antigravity-specific guidance for `switchboard_browser` (<= 1,500 chars).
    public static func antigravityBrowser() -> String {
        let sheet = renderCheatSheet(browserSpecs)
        return """
            Built-in browser (`switchboard_browser`):
            - DOM first: `browser_cards`, `browser_read(mode="tree", filter="interactive")`, `browser_find`, and `browser_read(mode="inspect", selector=...)` instead of `browser_eval`.
            - Keep `browser_eval` short: never await navigation or iframes or run two in parallel.
            - Use `changes` from `browser_input`, not extra reads. Screenshots (`media_*.jpg`) cost 2 turns: only for canvas or visual checks. Upload via `browser_input(action="upload")`. When done, always call `browser_close` (`closeBrowser` quits Chrome).
            - Cheat-sheet `ServerName="switchboard_browser"`:
            \(sheet)
            """
    }
}
