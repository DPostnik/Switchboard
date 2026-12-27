import Foundation
import CryptoKit
import AppCore
import AgentContract

// Claude Code under the external boundary (PERMISSIONS.md, channel 1; plan phase B2). The nono helper holds the CLI's
// whole process tree. The Keychain is closed inside, so the app reads its own profile's sign-in outside and hands only
// the bare access token to the CLI (credential option d, B1 probe): the token is the first line on the CLI's stdin, a
// zsh launcher inside the boundary moves it to fd 3 through a process-substitution pipe, and the CLI reads it from
// `CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR`. It is never in arguments, the environment, files, logs or the ledger.

/// The app profile's access token with its expiry. `value` is a secret: never log, store or print it.
public struct ClaudeAccessToken: Equatable, Sendable {
    public let value: String
    public let expiresAt: Date
    public var scopes: [String]
    public init(value: String, expiresAt: Date, scopes: [String] = []) {
        self.value = value; self.expiresAt = expiresAt; self.scopes = scopes
    }
}

public enum ClaudeTokenFailure: Error, Equatable, Sendable {
    /// No sign-in item for this profile, or it is not a Claude OAuth document.
    case missing
    /// The token expires within `ClaudeBoundaryToken.minimumLifetime`; the CLI cannot refresh it under the boundary.
    case expiring
}

/// Injectable OAuth token state for `ClaudeBoundaryToken` test seams.
public enum ClaudeBoundaryTokenState: Equatable, Sendable {
    /// Valid token with `remainingLifetime` seconds left (must exceed `ClaudeBoundaryToken.minimumLifetime` for `nono`).
    case valid(value: String = "fixture-oauth-token", remainingLifetime: TimeInterval = 3600, scopes: [String] = [])
    /// Token is inside the renewal fallback window (`<= minimumLifetime`), forcing CLI Seatbelt fallback.
    case expiring
    /// No OAuth token found in Keychain for this profile, forcing CLI Seatbelt fallback.
    case missing
}

/// Where the app reads the profile's token. Tests inject a fake; the app reads its Keychain item outside the boundary.
public protocol ClaudeTokenSource: Sendable {
    func token(home: URL) -> Result<ClaudeAccessToken, ClaudeTokenFailure>
    func token(home: URL, minimumLifetime: TimeInterval) -> Result<ClaudeAccessToken, ClaudeTokenFailure>
    func ensureToken(home: URL, minimumLifetime: TimeInterval) async -> ClaudeTokenRefreshOutcome
}

public extension ClaudeTokenSource {
    func token(home: URL, minimumLifetime: TimeInterval) -> Result<ClaudeAccessToken, ClaudeTokenFailure> {
        switch token(home: home) {
        case .success(let access):
            return access.expiresAt.timeIntervalSinceNow > minimumLifetime ? .success(access) : .failure(.expiring)
        case .failure(let error):
            return .failure(error)
        }
    }

    func ensureToken(home: URL, minimumLifetime: TimeInterval) async -> ClaudeTokenRefreshOutcome {
        switch token(home: home, minimumLifetime: minimumLifetime) {
        case .success(let access):
            return .valid(access)
        case .failure(.missing):
            return .missing
        case .failure(.expiring):
            return .refreshFailed(.unavailable)
        }
    }
}

private struct InjectedClaudeTokenSource: ClaudeTokenSource {
    let provider: @Sendable (URL) -> ClaudeBoundaryTokenState
    let now: @Sendable () -> Date
    let minimumLifetime: TimeInterval
    let refresher: (@Sendable (URL, TimeInterval) async -> Result<ClaudeAccessToken, ClaudeTokenRefreshError>)?

    func token(home: URL) -> Result<ClaudeAccessToken, ClaudeTokenFailure> {
        ClaudeBoundaryToken.resolve(provider(home), now: now(), minimumLifetime: minimumLifetime)
    }

    func token(home: URL, minimumLifetime: TimeInterval) -> Result<ClaudeAccessToken, ClaudeTokenFailure> {
        ClaudeBoundaryToken.resolve(provider(home), now: now(), minimumLifetime: minimumLifetime)
    }

    func ensureToken(home: URL, minimumLifetime: TimeInterval) async -> ClaudeTokenRefreshOutcome {
        switch token(home: home, minimumLifetime: minimumLifetime) {
        case .success(let access):
            return .valid(access)
        case .failure(.missing):
            return .missing
        case .failure(.expiring):
            guard let refresher else { return .refreshFailed(.unavailable) }
            switch await refresher(home, minimumLifetime) {
            case .success(let refreshed):
                guard refreshed.expiresAt.timeIntervalSince(now()) > minimumLifetime else {
                    return .refreshFailed(.refreshedTokenTooShort)
                }
                return .refreshed(refreshed)
            case .failure(let error):
                return .refreshFailed(error)
            }
        }
    }
}

public enum ClaudeBoundaryToken {
    /// A launch needs this much token lifetime left, and a live worker is relaunched at a turn boundary once less is left.
    /// The CLI cannot refresh a token handed over on fd 3 (B1: no `oauth_token_refresh` after a 401; CLI 2.1.323 asks its
    /// host only for the `claude-desktop`, `local-agent` and `claude-vscode` entrypoints). On the CLI sandbox fallback the
    /// CLI renews the Keychain item itself, but only once less than 5 minutes remain (2.1.323: `now + 300000 >= expiresAt`,
    /// no command forces it earlier). Every launch inside this margin falls back, so it is kept short: 10 minutes leave
    /// about 5 minutes of fallback per token, and a boundary turn that runs longer than its remaining lifetime ends with an
    /// authentication error (user decision 2026-11-14, was 30 minutes).
    public static let minimumLifetime: TimeInterval = 10 * 60
    /// Extra margin beyond a coding worker's wall-clock timeout so an OAuth token does not expire mid-run.
    public static let workerSafetyMargin: TimeInterval = 5 * 60
    /// Required remaining OAuth lifetime before launching a coding worker under the external boundary.
    public static func requiredWorkerLifetime(timeoutSeconds: Int) -> TimeInterval {
        max(minimumLifetime, TimeInterval(max(0, timeoutSeconds)) + workerSafetyMargin)
    }
    /// The OAuth document's `claudeAiOauth.accessToken` and `expiresAt` (milliseconds since 1970).
    public static func parse(_ data: Data, now: Date = Date(), minimumLifetime: TimeInterval = ClaudeBoundaryToken.minimumLifetime) -> Result<ClaudeAccessToken, ClaudeTokenFailure> {
        guard let document = try? JSONDecoder().decode(JSONValue.self, from: data),
              let value = document["claudeAiOauth"]["accessToken"].string, !value.isEmpty, !value.contains(where: \.isNewline),
              case .number(let milliseconds) = document["claudeAiOauth"]["expiresAt"] else { return .failure(.missing) }
        let expiresAt = Date(timeIntervalSince1970: milliseconds / 1000)
        guard expiresAt.timeIntervalSince(now) > minimumLifetime else { return .failure(.expiring) }
        // Scope names are metadata, not credentials. Never split a malformed entry into extra grants.
        let scopes = document["claudeAiOauth"]["scopes"].array.compactMap(\.string).filter {
            !$0.isEmpty && !$0.contains(where: \.isWhitespace)
        }
        return .success(.init(value: value, expiresAt: expiresAt, scopes: scopes))
    }
    /// Evaluates an injected token state through the same expiry threshold as `parse(_:now:minimumLifetime:)`.
    public static func resolve(_ state: ClaudeBoundaryTokenState, now: Date = Date(),
                               minimumLifetime: TimeInterval = ClaudeBoundaryToken.minimumLifetime) -> Result<ClaudeAccessToken, ClaudeTokenFailure> {
        switch state {
        case .valid(let value, let remaining, let scopes):
            guard !value.isEmpty, !value.contains(where: \.isNewline) else { return .failure(.missing) }
            guard remaining > minimumLifetime else { return .failure(.expiring) }
            return .success(ClaudeAccessToken(value: value, expiresAt: now.addingTimeInterval(remaining), scopes: scopes))
        case .expiring:
            return .failure(.expiring)
        case .missing:
            return .failure(.missing)
        }
    }
    /// Builds an injectable `ClaudeTokenSource` backed by a caller-supplied state provider (test seam).
    public static func source(_ provider: @escaping @Sendable (URL) -> ClaudeBoundaryTokenState,
                              now: @escaping @Sendable () -> Date = Date.init,
                              minimumLifetime: TimeInterval = ClaudeBoundaryToken.minimumLifetime,
                              refresher: (@Sendable (URL, TimeInterval) async -> Result<ClaudeAccessToken, ClaudeTokenRefreshError>)? = nil) -> any ClaudeTokenSource {
        InjectedClaudeTokenSource(provider: provider, now: now, minimumLifetime: minimumLifetime, refresher: refresher)
    }
}

/// Claude Code keeps the profile's sign-in in the login Keychain item `Claude Code-credentials-<sha256(config dir)[:8]>`.
/// The item is read through `/usr/bin/security` (the tool the CLI writes it with, so the read does not prompt; B1 probe),
/// outside the boundary; the output stays in memory.
struct ClaudeKeychainTokenSource: ClaudeTokenSource {
    static func item(home: URL) -> String {
        "Claude Code-credentials-" + SHA256.hash(data: Data(home.path.utf8)).map { String(format: "%02x", $0) }.joined().prefix(8)
    }
    static func readRawDocument(home: URL) -> Data? {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-a", NSUserName(), "-w", "-s", Self.item(home: home)]
        process.standardOutput = output; process.standardError = FileHandle.nullDevice; process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return data
    }
    static func writeRawDocument(home: URL, data: Data) -> Result<Void, ClaudeTokenRefreshError> {
        guard let command = ClaudeOAuthRefreshCodec.securityInteractiveCommand(
            account: NSUserName(),
            service: Self.item(home: home),
            data: data
        ) else {
            return .failure(.keychainDocumentTooLarge)
        }
        let process = Process(), input = Pipe(), err = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["-i"]
        process.standardInput = input; process.standardOutput = FileHandle.nullDevice; process.standardError = err
        guard (try? process.run()) != nil else { return .failure(.keychainWriteFailed) }
        input.fileHandleForWriting.write(command)
        try? input.fileHandleForWriting.close()
        let stderrData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0, stderrData.isEmpty else {
            return .failure(.keychainWriteFailed)
        }
        return .success(())
    }
    func token(home: URL) -> Result<ClaudeAccessToken, ClaudeTokenFailure> { token(home: home, minimumLifetime: ClaudeBoundaryToken.minimumLifetime) }
    func token(home: URL, minimumLifetime: TimeInterval) -> Result<ClaudeAccessToken, ClaudeTokenFailure> {
        guard let data = Self.readRawDocument(home: home) else { return .failure(.missing) }
        return ClaudeBoundaryToken.parse(data, minimumLifetime: minimumLifetime)
    }
    func ensureToken(home: URL, minimumLifetime: TimeInterval) async -> ClaudeTokenRefreshOutcome {
        await ClaudeOAuthRefresher.shared.ensureToken(home: home, minimumLifetime: minimumLifetime)
    }
}

/// What a chat launch needs to run under the boundary; nil in `ClaudeIntegration` keeps every chat on the CLI sandbox.
public struct ClaudeBoundaryRuntime: Sendable {
    let helper: @Sendable () -> Result<ExternalSandboxHelper, ExternalSandboxHelper.Failure>
    let tokens: any ClaudeTokenSource
    let home: URL
    /// The binary nono runs: the real CLI in the granted versions folder, not the `~/.local/bin` link to it.
    let binary: @Sendable (URL) -> URL
    public init(helper: @escaping @Sendable () -> Result<ExternalSandboxHelper, ExternalSandboxHelper.Failure>, tokens: any ClaudeTokenSource,
                home: URL = FileManager.default.homeDirectoryForCurrentUser, binary: @escaping @Sendable (URL) -> URL = { $0.resolvingSymlinksInPath() }) {
        self.helper = helper; self.tokens = tokens; self.home = home; self.binary = binary
    }
    /// The bundled, verified nono helper and the profile's Keychain item.
    public static var live: Self { .init(helper: { ExternalSandboxHelper.bundled() }, tokens: ClaudeKeychainTokenSource()) }
}

/// Why a chat that could run under the boundary runs on the CLI sandbox with prompts instead.
enum ClaudeBoundaryFallback: Error, Equatable, Sendable {
    case planner(ExternalSandboxPlanner.Ineligible)
    case token(ClaudeTokenFailure)
    /// Role-defined native paths are expected and logged, not shown: an unrestricted role, a role without network.
    var isExpected: Bool {
        if case .planner(let reason) = self { return reason == .unrestricted || reason == .networkOff }
        return false
    }
    func description(language: AppLanguage = L10n.language) -> String {
        switch self {
        case .planner(let reason): reason.description(language: language)
        case .token(.missing): L10n.text("вход в Claude в профиле приложения не найден", "the app profile's Claude sign-in was not found", language: language)
        case .token(.expiring): L10n.text("срок входа в Claude скоро истекает; CLI обновит его в этом запуске",
                                          "the Claude sign-in expires soon; the CLI renews it in this launch", language: language)
        }
    }
    /// The chat notice: once per change of reason, RU/EN.
    func notice(language: AppLanguage = L10n.language) -> String {
        ExternalSandboxPlanner.fallbackNotice(description(language: language), sandbox: ("песочницей CLI", "the CLI sandbox"), language: language)
    }
}

/// One CLI launch under the boundary: the plan, the verified helper and the token launcher.
struct ClaudeBoundaryLaunch: Sendable {
    let launch: ExternalSandboxLaunch
    var plan: ExternalSandboxPlan { launch.plan }
    static let readyLine = "switchboard-claude-launch-ready"
    /// Inside the boundary: read the token line from stdin, open it as fd 3 through a pipe, drop the variable, exec the CLI.
    /// nono closes every inherited descriptor above 2, so the descriptor has to be made inside (B1 probe, option d).
    static let tokenLauncher = ["-f", "-c", "IFS= read -r t || exit 1; exec 3< <(print -r -- \"$t\") || exit 1; unset t; print -r -- \(readyLine) || exit 1; exec \"$@\"", "zsh"]
    static let tokenEnvironment = ["CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR": "3", "CLAUDE_CODE_SDK_HAS_OAUTH_REFRESH": "1"]
    /// Credentials the CLI must not see from the app's own environment under the boundary.
    static let strippedEnvironment = ["CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN"]

    /// launcher (setsid) -> nono run ... -- /bin/zsh <token launcher> <claude> <arguments>
    func command(claude: URL, arguments: [String]) -> (executable: URL, arguments: [String]) {
        launch.command(provider: URL(fileURLWithPath: "/bin/zsh"), arguments: Self.tokenLauncher + [claude.path] + arguments)
    }
    func environment(base: [String: String], scopes: [String] = []) -> [String: String] {
        var result = base
        for key in Self.strippedEnvironment { result.removeValue(forKey: key) }
        result.merge(plan.environment) { _, new in new }
        result.merge(Self.tokenEnvironment) { _, new in new }
        // Override inherited scope metadata with this profile's actual grants only.
        result["CLAUDE_CODE_OAUTH_SCOPES"] = scopes.joined(separator: " ")
        return result
    }
    /// The launch arguments under the boundary: `--settings` moves into the worker's `settings.json` (read-only grant), and
    /// app-owned MCP servers (`switchboard_*`, the chat directory) run outside behind the relay; project servers stay inside.
    /// Writes `settings.json` and `servers.json`; call after `plan.materialize()`.
    func rewrite(_ arguments: [String], appServers: Set<String>) throws -> [String] {
        var result = arguments
        if let index = result.firstIndex(of: "--settings"), index + 1 < result.count {
            try Data(result[index + 1].utf8).write(to: plan.settingsFile, options: .atomic)
            result[index + 1] = plan.settingsFile.path
        }
        var servers: [String: ExternalSandboxServer] = [:]
        if let index = result.firstIndex(of: "--mcp-config"), index + 1 < result.count,
           let config = try? JSONDecoder().decode(JSONValue.self, from: Data(result[index + 1].utf8)) {
            var entries = config["mcpServers"].object
            for (name, entry) in entries where appServers.contains(name) {
                guard let command = entry["command"].string, command.hasPrefix("/") else { continue }
                var environment: [String: String] = [:]
                for (key, value) in entry["env"].object { if let text = value.string { environment[key] = text } }
                servers[name] = ExternalSandboxServer(command: command, arguments: entry["args"].array.compactMap(\.string), environment: environment)
                let relay = plan.relayCommand(for: name)
                entries[name] = .object(["type": .string("stdio"), "command": .string(relay.command), "args": .array(relay.arguments.map(JSONValue.string))])
            }
            let encoder = JSONEncoder(); encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
            result[index + 1] = String(decoding: try encoder.encode(JSONValue.object(["mcpServers": .object(entries)])), as: UTF8.self)
        }
        try plan.writeServers(servers)
        return result
    }
}

extension ClaudeIntegration {
    /// The app's own server for the user's Chrome (channel 3).
    public static let userChromeServerName = SwitchboardMCPServers.userChrome
    /// The command line (after `/usr/bin/python3`) of the app's user Chrome adapter for one chat, from the grant the app
    /// issued for it; nil without a valid grant or the bundled runtime. The capability stays in its private file.
    static func userChromeServer(resources: URL?, grant: AgentUserChromeGrant?) -> [String]? {
        SwitchboardMCPServers.userChromeArgumentsIfValid(resources: resources, grant: grant)
    }
    /// The refusal of a file tool outside the boundary, naming the standard route. A path inside the settings proposal
    /// `inbox` (its root, another chat's folder, a subfolder) is a misplaced proposal, not a missing folder: the text
    /// names the chat's own folder instead of `addFolders`.
    /// A write to the shared `/tmp` names the session's own temporary folder, unless a granted folder lies there.
    /// `allowSettingsProposal` is false where the agent has no proposal folder.
    static func outsideBoundaryRefusal(_ path: String, inbox: URL? = nil, writing: Bool = false, temporaryDirectory: String? = nil,
                                       writableRoots: [String] = [], allowSettingsProposal: Bool = true, language: AppLanguage = L10n.language) -> String {
        if let inbox, path.hasPrefix("/"), isWithinProject(path, cwd: inbox.path) {
            let variable = "`$" + SettingsProposalInbox.environmentKey + "`"
            return L10n.text("Путь вне папки предложений этого чата: \(path). Предложения настроек записываются только в собственную папку этого чата, путь к ней - в \(variable): запиши файл прямо туда.",
                             "Outside this chat's settings proposal folder: \(path). Settings proposals go only into this chat's own folder, named by \(variable): write the file directly there.",
                             language: language)
        }
        let shared = ["/tmp", "/private/tmp", "/var/tmp"]
        if writing, let temporaryDirectory, !temporaryDirectory.isEmpty, shared.contains(where: { path.hasPrefix($0 + "/") }),
           !writableRoots.contains(where: { root in shared.contains { root == $0 || root.hasPrefix($0 + "/") } }) {
            return L10n.text("Общая временная папка закрыта: \(path). Временная папка этого чата: `\(temporaryDirectory)`. Запиши файл туда по этому полному пути.",
                             "The shared temporary folder is closed: \(path). This chat's temporary folder is `\(temporaryDirectory)`. Write the file there, using this full path.",
                             language: language)
        }
        guard allowSettingsProposal else {
            return L10n.text("Путь вне границы проекта: \(path). Не ищи обход: если без него задача не решается, назови блокер в итоговом сообщении.",
                             "Outside the project's boundary: \(path). Do not look for a workaround: if the task cannot be done without it, name the blocker in the final message.",
                             language: language)
        }
        return L10n.text("Путь вне границы проекта: \(path). Не ищи обход: если он нужен задаче, запиши одно предложение настроек (addFolders) с точной папкой и причиной.",
                  "Outside the project's boundary: \(path). Do not look for a workaround: if the task needs it, write one settings proposal (addFolders) with the exact folder and the reason.",
                  language: language)
    }
    /// The refusal of a role deny-list command (`denyList`). It stays denied; the text names the app's tool where one
    /// covers the usual purpose, and rules out a workaround.
    /// `allowSettingsProposal` is false where the agent has no proposal folder.
    static func roleDenyRefusal(_ command: String, allowSettingsProposal: Bool = true, language: AppLanguage = L10n.language) -> String {
        let hint: (ru: String, en: String)
        switch command {
        case "osascript": hint = (" Для браузера используй инструменты браузера Switchboard.", " For a browser, use Switchboard's browser tools.")
        case "launchctl": hint = (" Перезапуск Switchboard запрашивай инструментом `request_app_restart`, если он подключён.",
                                  " To restart Switchboard, use the `request_app_restart` tool when it is attached.")
        case "security" where !allowSettingsProposal:
            hint = (" Скрипты проекта читают записи Связки ключей, перечисленные в настройках проекта.",
                    " Project scripts read the Keychain items listed in the project settings.")
        case "security": hint = (" Для подписи Apple нужен набор доступа `apple-signing` (предложение настроек с `addPresets: [\"apple-signing\"]`). Скрипты проекта читают записи Связки ключей, перечисленные в настройках проекта; если нужна другая запись, запиши одно предложение настроек с `addKeychainItems`.",
                                 " For Apple code signing, enable the `apple-signing` access set (settings proposal with `addPresets: [\"apple-signing\"]`). Project scripts read the Keychain items listed in the project settings; if another item is needed, write one settings proposal with `addKeychainItems`.")
        default: hint = ("", "")
        }
        return L10n.text("Команда запрещена ролью: \(command). Обход не допускается: не ищи другую команду, интерпретатор, путь или флаг с тем же действием.\(hint.ru) Если без неё задача не решается, сообщи об этом пользователю.",
                         "The role forbids this command: \(command). No workaround is allowed: do not look for another command, interpreter, path or flag with the same effect.\(hint.en) If the task cannot be done without it, report this to the user.",
                         language: language)
    }
    /// The refusal in a run that cannot ask (`unattended`, and an unattended ask-list hit): no wait, the standard route.
    /// `allowSettingsProposal` is false where the agent has no proposal folder.
    static func unattendedRefusal(outsideSandbox: Bool = false, allowSettingsProposal: Bool = true, language: AppLanguage = L10n.language) -> String {
        let inbox = "`$" + SettingsProposalInbox.environmentKey + "`"
        let route = allowSettingsProposal
            ? (ru: "Если доступ нужен задаче, запиши одно предложение настроек с точным доступом и причиной (если задан \(inbox)) и назови блокер в итоговом сообщении.",
               en: "If the task needs this access, write one settings proposal with the exact access and the reason (when \(inbox) is set) and name the blocker in the final message.")
            : (ru: "Если без этого доступа задача не решается, назови точный доступ и блокер в итоговом сообщении.",
               en: "If the task cannot be done without this access, name the exact access and the blocker in the final message.")
        return L10n.text((outsideSandbox ? "Команда вне песочницы; запуск без присмотра её не выполняет." : "Действие вне роли; запуск без присмотра не ждёт подтверждения.")
                         + " Не ищи обход. " + route.ru,
                         (outsideSandbox ? "A command outside the sandbox; an unattended run does not run it." : "Outside the role; an unattended run does not wait for approval.")
                         + " Do not look for a workaround. " + route.en,
                         language: language)
    }
    /// The refusal of a command on the role's ask list in a run that cannot ask, under the external boundary. No setting
    /// removes a command from the role's list, so the text names no settings proposal.
    static func unattendedAskListRefusal(language: AppLanguage = L10n.language) -> String {
        L10n.text("Роль требует подтверждения этой команды, а подтвердить её сейчас некому. Не ищи обход. Продолжи независимую часть задачи и назови команду в итоговом сообщении.",
                  "The role requires approval for this command, and nobody can approve it now. Do not look for a workaround. Continue the independent part of the task and name the command in the final message.",
                  language: language)
    }
    /// The refusal of a file tool for a secret env file (`secretEnvFile`).
    static func envFileRefusal(_ path: String, writing: Bool, language: AppLanguage = L10n.language) -> String {
        writing
            ? L10n.text("Файлы окружения закрыты для записи: \(path). Не ищи обход: опиши нужное изменение пользователю или измени шаблон `.env.example`.",
                        "Environment files are closed for writing: \(path). Do not look for a workaround: describe the needed change to the user or edit the `.env.example` template.",
                        language: language)
            : L10n.text("Файл окружения закрыт: \(path). Открыты только шаблоны и, если это разрешено в настройках проекта, его собственные файлы разработки. Не ищи обход.",
                        "This environment file is closed: \(path). Only templates and, when the project settings allow it, the project's own development files are open. Do not look for a workaround.",
                        language: language)
    }
    /// The refusal of a shell command in a role without one (`shellOff`). Only the user changes a chat's role.
    static func shellOffRefusal(language: AppLanguage = L10n.language) -> String {
        L10n.text("Роль этого чата не разрешает команды. Не выполняй команду другим способом; работай файловыми инструментами. Если задаче нужна командная строка, сообщи об этом пользователю: роль чата меняет только он.",
                  "This chat's role does not allow shell commands. Do not run the command another way; use the file tools. If the task needs a shell, report it to the user: only the user changes the chat's role.",
                  language: language)
    }
}
