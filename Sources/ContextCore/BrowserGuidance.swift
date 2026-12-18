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
                 paramKeys: ["action", "expectedURL", "documentToken", "ref", "x", "y", "text", "key", "value", "checked", "deltaX", "deltaY", "frameId"],
                 shape: "input: {\"leaseId\":\"...\",\"params\":{\"action\":\"click|type|key|set_value|scroll|scroll_to\",\"expectedURL\":\"...\",\"documentToken\":\"...\",\"ref\":\"ref_N\",\"x\":0,\"y\":0,\"text\":\"...\",\"key\":\"Enter\",\"value\":\"...\",\"checked\":true,\"deltaX\":0,\"deltaY\":400,\"frameId\":\"...\"}}"),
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
                 shape: "browser_input: {\"session\":\"...\",\"action\":\"click|type|key|set_value|upload\",\"expectedURL\":\"...\",\"ref\":\"...\",\"text\":\"...\",\"value\":\"...\",\"key\":\"Enter\",\"files\":[\"/abs/file\"],\"x\":0,\"y\":0}"),
        ToolSpec(tool: "browser_verify", topLevelKeys: ["session", "url", "selector", "text"],
                 shape: "browser_verify: {\"session\":\"...\",\"url\":\"...\",\"selector\":\"...\",\"text\":\"...\"}"),
        ToolSpec(tool: "browser_screenshot", topLevelKeys: ["session"], shape: "browser_screenshot: {\"session\":\"...\"}"),
        ToolSpec(tool: "browser_eval", topLevelKeys: ["session", "expectedURL", "expression", "timeout"],
                 shape: "browser_eval: {\"session\":\"...\",\"expectedURL\":\"...\",\"expression\":\"...\",\"timeout\":5}"),
        ToolSpec(tool: "browser_close", topLevelKeys: ["session"], shape: "browser_close: {\"session\":\"...\"}"),
    ]

    static func renderCheatSheet(_ specs: [ToolSpec]) -> String {
        specs.map(\.shape).filter { !$0.isEmpty }.map { "  - \($0)" }.joined(separator: "\n")
    }

    /// Antigravity-specific guidance for `switchboard_user_chrome` (single language, <= 2,800 chars).
    public static func antigravityUserChrome(language: AppLanguage = L10n.language) -> String {
        let sheet = renderCheatSheet(userChromeSpecs)
        return L10n.text(
            """
            Chrome пользователя (`switchboard_user_chrome`):
            - Приоритет: если пользователь просит его браузер/Chrome, работай здесь. Иначе начинай с `switchboard_browser`; переходи сюда сам (кратко сообщи почему), если нет входа, сайт блокирует встроенный браузер или действие/загрузка не удались.
            - `actionId` опускай на обычных шагах (сервер ставит UUID); не выдумывай короткие ID (`list-1`, `open-gmail-1`).
            - DOM сначала: используй `find` (по словам из подписи) и `read` с `params.mode="controls"` или `"text"`. При `controlsTruncated`/`textTruncated` листай `controlsOffset`/`textOffset` (используй `nextControlsOffset`/`nextTextOffset`); при `truncated: true` ищи через `find`.
            - Скриншоты в Antigravity выгружаются в `media_*.jpg` и стоят 2 хода: бери `screenshot` только для canvas, нестандартных виджетов, визуальной проверки или сбоя DOM; не делай `full` + `clip` подряд, если первый кадр читаем.
            - Действия по `ref` сами прокручивают элемент — не вызывай `scroll` перед `ref`. Для `<select>`, чекбоксов и радио используй `set_value`. Независимые поля заполняй под текущим `documentToken` без скриншота после каждого поля; мутации на одной вкладке не запускай параллельно; переиспользуй одну вкладку сайта.
            - Безопасность: файлы загружай только через `switchboard_user_chrome_upload` (не кликай поле файла/кнопку загрузки). После неизвестного исхода не повторяй мутацию — сначала вызови `read`/`find`/`screenshot`/`verify` (сервер блокирует следующую мутацию до наблюдения). Закрывай только свои вкладки (`release`); вход на сайт не разрешает отправку, оплату или публикации без подтверждения.
            - Шпаргалка `ServerName="switchboard_user_chrome"` (все поля операции строго внутри `params`):
            \(sheet)
            """,
            """
            User's Chrome (`switchboard_user_chrome`):
            - Priority: when the user asks for their browser/Chrome, work here. Otherwise start with `switchboard_browser` and switch here on your own (state why briefly) if sign-in is missing, the site blocks the built-in browser, or an action/upload fails.
            - Omit `actionId` on ordinary steps (the server generates a UUID); never invent short IDs (`list-1`, `open-gmail-1`).
            - DOM first: use `find` (label words) and `read` with `params.mode="controls"` or `"text"`. On `controlsTruncated`/`textTruncated`, paginate via `controlsOffset`/`textOffset` (`nextControlsOffset`/`nextTextOffset`); on `truncated: true`, use `find`.
            - Screenshots in Antigravity offload to `media_*.jpg` and cost 2 turns: use `screenshot` only for canvas, custom widgets, visual checks, or DOM failure; never take `full` + `clip` back-to-back if the first frame is readable.
            - `ref` actions auto-scroll the element — never call `scroll` before `ref`. Use `set_value` for `<select>`, checkboxes, and radios. Fill independent fields under the current `documentToken` without a screenshot after each field; never run mutations in parallel on the same tab; reuse one tab per site.
            - Safety: upload files only via `switchboard_user_chrome_upload` (never click file inputs or upload buttons). Never replay a mutation with an unknown outcome — observe first with `read`/`find`/`screenshot`/`verify` (the server blocks the next mutation until observed). Close only your own tabs (`release`); sign-in does not authorize sends, purchases, or posts.
            - Cheat-sheet `ServerName="switchboard_user_chrome"` (all operation fields go inside `params`):
            \(sheet)
            """, language: language)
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
