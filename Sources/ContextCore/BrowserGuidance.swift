import Foundation

/// App-owned browser operational guidance and structured parameter cheat-sheets (channel 3).
public enum BrowserGuidance {
    /// Antigravity CLI 1.5.26 offloads MCP `content[0].text` at 10,240 UTF-8 bytes (10 KiB;
    /// bisected live on 2026-12-18: ~10,210 B inline vs 10,260 B / 10,299 B offloaded).
    /// 9,000 UTF-8 bytes keeps 1,240 B headroom so compact observations stay inline.
    public static let antigravityObservationBudgetBytes = 9000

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
        ToolSpec(tool: "browser_input", topLevelKeys: ["session", "action", "expectedURL", "ref", "text", "value", "key", "files", "x", "y"],
                 shape: "browser_input: {\"session\":\"...\",\"action\":\"click|type|key|select|upload\",\"expectedURL\":\"...\",\"ref\":\"...\",\"text\":\"...\",\"value\":\"...\",\"key\":\"Enter\",\"files\":[\"/abs/file\"],\"x\":0,\"y\":0}"),
        ToolSpec(tool: "browser_verify", topLevelKeys: ["session", "url", "selector", "text"],
                 shape: "browser_verify: {\"session\":\"...\",\"url\":\"...\",\"selector\":\"...\",\"text\":\"...\"}"),
        ToolSpec(tool: "browser_screenshot", topLevelKeys: ["session"], shape: "browser_screenshot: {\"session\":\"...\"}"),
        ToolSpec(tool: "browser_eval", topLevelKeys: ["session", "expectedURL", "expression", "timeout"],
                 shape: "browser_eval: {\"session\":\"...\",\"expectedURL\":\"...\",\"expression\":\"...\",\"timeout\":5}"),
        ToolSpec(tool: "browser_assist", topLevelKeys: ["action", "session", "reason", "seconds"],
                 shape: "browser_assist: {\"action\":\"park|status|wait|resume\",\"session\":\"...\",\"reason\":\"...\",\"seconds\":60}"),
        ToolSpec(tool: "browser_close", topLevelKeys: ["session"], shape: "browser_close: {\"session\":\"...\"}"),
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

    /// Unified RU+EN guidance for `switchboard_user_chrome` across Claude, Codex, and Antigravity.
    public static func userChrome(style: UserChromeStyle = .standard, language: AppLanguage = L10n.language) -> String {
        let core = L10n.text(
            """
            Chrome пользователя (`switchboard_user_chrome`):
            - Приоритет: при запросе браузера/Chrome пользователя работай здесь. Иначе начни с `switchboard_browser` и перейди сюда сам (кратко сообщи почему), если нет входа, сайт блокирует его или действие/загрузка не удались.
            - Вкладки: сначала `switchboard_user_chrome_list`; открой свою (`open` -> `leaseId`), `select` (`userSelected: true`) только по просьбе; закрывай только свои (`release`). Если Chrome/расширение не подключены — сообщи кратко и продолжай работу без перезапуска и циклов.
            - Безопасность: перед мутацией читай страницу и передавай `expectedURL` и `documentToken`; `actionId` опускай (UUID). После неизвестного исхода сначала `read`/`find`/`screenshot`/`verify`. Мутации не распараллеливай; одна вкладка на сайт. Вход не разрешает отправку, заявки, оплату и публикации.
            - DOM сначала: `find` и `read` (`mode="controls"|"text"|"full"`, `controlsOffset`/`textOffset`, `waitSeconds`, `frameId`). `ref` авто-скроллит; `set_value` — `<select>`/чекбоксы/радио (`type` — текст, `key` — `cmd+a`/`shift+Tab`). Поля заполняй через `input(action="batch", steps=[...])` (до 15 `ref`); на комбобоксах бери `options` из `input`.
            - Клики и файлы: `click`/`double_click`/`triple_click`/`right_click` по `ref` или `x,y` скриншота (`clip` приближает). Файлы — только `switchboard_user_chrome_upload` (пути проекта, `ref` поля/кнопки вроде "Upload resume" или `x,y`, проверь имя; не кликай поле файла).
            """,
            """
            User's Chrome (`switchboard_user_chrome`):
            - Priority: when asked for the user's browser/Chrome, work here. Otherwise start with `switchboard_browser` and switch here (briefly state why) if sign-in is missing, the site blocks it, or an action/upload fails.
            - Tabs: call `switchboard_user_chrome_list` first; open own tab (`open` -> `leaseId`), `select` (`userSelected: true`) only if asked; close only own tabs (`release`). If Chrome/extension is disconnected, report briefly and continue without restarting or retrying.
            - Safety: read first and pass exact `expectedURL` and `documentToken`; omit `actionId` (server UUID). After an unknown outcome, observe first (`read`/`find`/`screenshot`/`verify`). Never parallelize mutations; reuse one tab per site. Sign-in does not authorize sends, applications, purchases, or posts.
            - DOM first: `find` and `read` (`mode="controls"|"text"|"full"`, `controlsOffset`/`textOffset`, `waitSeconds`, `frameId`). `ref` auto-scrolls; `set_value` is for `<select>`/checkboxes/radios (`type` for text, `key` accepts `cmd+a`/`shift+Tab`). Batch fields via `input(action="batch", steps=[...])` (up to 15 `ref`); on comboboxes use `options` from `input`.
            - Clicks & uploads: `click`/`double_click`/`triple_click`/`right_click` by `ref` or `x,y` of latest screenshot (`clip` zooms). Upload only via `switchboard_user_chrome_upload` (project paths, `ref` of field/button e.g. "Upload resume" or `x,y`, verify filename; never click file inputs).
            """, language: language)
        guard style == .antigravity else { return core }
        let sheet = renderCheatSheet(userChromeSpecs)
        let extra = L10n.text(
            """
            - Скриншот (`media_*.jpg`, 2 хода) — только для canvas, визуальной проверки или сбоя DOM; без `full` + `clip` подряд.
            - Шпаргалка `ServerName="switchboard_user_chrome"` (поля в `params`):
            \(sheet)
            """,
            """
            - Screenshots (`media_*.jpg`, 2 turns): only for canvas, visual checks, or DOM failure; no `full` + `clip` if readable.
            - Cheat-sheet `ServerName="switchboard_user_chrome"` (fields in `params`):
            \(sheet)
            """, language: language)
        return core + "\n" + extra
    }

    /// Antigravity-specific guidance for `switchboard_browser` (single language, <= 1,500 chars).
    public static func antigravityBrowser(language: AppLanguage = L10n.language) -> String {
        let sheet = renderCheatSheet(browserSpecs)
        return L10n.text(
            """
            Встроенный браузер (`switchboard_browser`):
            - DOM сначала: используй `browser_cards`, `browser_read(mode="tree", filter="interactive")`, `browser_find` и `browser_read(mode="inspect", selector=...)` вместо `browser_eval`.
            - `browser_eval` держи коротким и неблокирующим: не жди в нём навигацию или динамические iframe и не запускай два `browser_eval` параллельно.
            - Используй `changes` из ответа `browser_input` вместо лишнего чтения. Скриншот (`media_*.jpg`) стоит 2 хода — бери его только для canvas или визуальной проверки. Файлы загружай через `browser_input(action="upload")`. Закрывай вкладки `browser_close`.
            - Шпаргалка `ServerName="switchboard_browser"`:
            \(sheet)
            """,
            """
            Built-in browser (`switchboard_browser`):
            - DOM first: use `browser_cards`, `browser_read(mode="tree", filter="interactive")`, `browser_find`, and `browser_read(mode="inspect", selector=...)` instead of `browser_eval`.
            - Keep `browser_eval` short and non-blocking: never await navigation or dynamic iframes inside it, and never call two `browser_eval`s in parallel.
            - Use `changes` returned by `browser_input` instead of extra reads. Screenshots (`media_*.jpg`) cost 2 turns — use them only for canvas or visual checks. Upload files via `browser_input(action="upload")`. Close tabs with `browser_close`.
            - Cheat-sheet `ServerName="switchboard_browser"`:
            \(sheet)
            """, language: language)
    }
}
