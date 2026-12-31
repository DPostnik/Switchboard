import Foundation
import AgentContract

/// A change to project settings that an agent proposes and only the user applies (the agent can never change them).
/// The agent writes one JSON file into `SettingsProposalInbox.directory`; the app shows it as a review and applies it on
/// the user's click. The file is data: every field is checked against the current state before it is shown.
public struct SettingsProposal: Codable, Sendable {
    public struct Change: Codable, Sendable {
        /// The project's UUID, folder path (`~/` allowed), name or folder name (`SettingsProposalReview.resolveProject`).
        public var project: String
        public var sandbox: Bool?
        public var addPresets: [String]?
        public var removePresets: [String]?
        public var addFolders: [AgentPermissionProfile.Root]?
        public var removeFolders: [String]?
        public var addCommands: [String]?
        public var removeCommands: [String]?
        /// Named Keychain items (`KeychainItemRule`): exact service and optional account, never a pattern.
        public var addKeychainItems: [AgentPermissionProfile.KeychainItem]?
        public var removeKeychainItems: [AgentPermissionProfile.KeychainItem]?
        /// SSH targets (`SSHTargetRule`). The user and the host identify a target to remove.
        public var addSSHTargets: [AgentPermissionProfile.SSHTarget]?
        public var removeSSHTargets: [AgentPermissionProfile.SSHTarget]?
        /// The project's semantic memory group (`SemanticMemoryScope.proposed`).
        public var memoryScope: String?
        public init(project: String) { self.project = project }
    }
    /// The proposing chat's session ID. Agent-written, so it is read only for a file in the inbox root (sessions started
    /// before per-chat folders); a file in a chat's own folder gets its author from the folder and this field is ignored.
    /// It only chooses where the request card is shown; the message that chat later receives is fixed app text.
    public var chat: String?
    public var reason: String?
    public var changes: [Change]
    /// The app-wide semantic memory switch; it belongs to no project.
    public var semanticMemory: Bool?
    public init(chat: String? = nil, reason: String? = nil, changes: [Change]) { self.chat = chat; self.reason = reason; self.changes = changes }
}

/// One proposal checked against the current state: only the parts that would change something.
public struct SettingsProposalReview: Identifiable, Equatable, Sendable {
    public struct ProjectDiff: Equatable, Sendable {
        public var projectID: UUID
        public var name: String
        public var sandbox: Bool?
        public var addPresets: [String] = []
        public var removePresets: [String] = []
        /// New folders and folders whose write flag changes.
        public var addFolders: [AgentPermissionProfile.Root] = []
        public var removeFolders: [String] = []
        public var addCommands: [String] = []
        public var removeCommands: [String] = []
        /// Checked items (`KeychainItemRule.checked`) the project does not have yet, and listed items to remove.
        public var addKeychainItems: [AgentPermissionProfile.KeychainItem] = []
        public var removeKeychainItems: [AgentPermissionProfile.KeychainItem] = []
        /// Checked targets (`SSHTargetRule.checked`) the project does not have yet, and its own targets to remove.
        public var addSSHTargets: [AgentPermissionProfile.SSHTarget] = []
        public var removeSSHTargets: [AgentPermissionProfile.SSHTarget] = []
        public var memoryScope: SemanticMemoryScope?
        public var isEmpty: Bool { memoryScope == nil && !changesAccess }
        /// Whether anything besides the memory group changes, so running workers of the project hold outdated rights.
        public var changesAccess: Bool {
            !(sandbox == nil && addPresets.isEmpty && removePresets.isEmpty && addFolders.isEmpty && removeFolders.isEmpty
                && addCommands.isEmpty && removeCommands.isEmpty && addKeychainItems.isEmpty && removeKeychainItems.isEmpty
                && addSSHTargets.isEmpty && removeSSHTargets.isEmpty)
        }
    }
    /// The file's path relative to the inbox: `<name>.json` in the root, `<folder>/<name>.json` in a chat's folder.
    public var id: String
    /// The session ID of the chat that asked. For a file in a chat's folder the app sets it from the folder
    /// (`folder` is non-nil); for a root file it is the agent-written `chat` field.
    public var chat: String?
    /// The per-chat folder the file lies in, chosen by the app at launch; nil for a file in the inbox root.
    public var folder: String?
    public var reason: String?
    public var projects: [ProjectDiff]
    /// The new state of the app-wide semantic memory switch; nil when it does not change.
    public var semanticMemory: Bool?
    public var changesNothing: Bool { projects.isEmpty && semanticMemory == nil }
    /// Parts that were dropped, in the user's language (unknown project, relative path, unknown set).
    public var skipped: [String]
    /// At least one change named a known project. With no diff and nothing skipped, the request asks for settings that
    /// are already in effect (`SettingsProposalOutcome.alreadyGranted`).
    public var namesKnownProject = false

    static let maximumText = 300

    /// `author` is the app's mapping of `folder` to a session ID; with a folder the proposal's own `chat` is ignored.
    public init(id: String, proposal: SettingsProposal, state: SavedState, home: String = NSHomeDirectory(), folder: String? = nil, author: String? = nil) {
        self.id = id
        self.folder = folder
        chat = folder == nil ? proposal.chat.map { String($0.prefix(80)) } : author
        reason = proposal.reason.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maximumText)) }.flatMap { $0.isEmpty ? nil : $0 }
        var projects: [ProjectDiff] = [], skipped: [String] = []
        for change in proposal.changes.prefix(32) {
            let target = change.project.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let project = Self.resolveProject(target, in: state.projects, home: home) else {
                skipped.append(L10n.text("Проект не найден: \(target.prefix(120))", "Project not found: \(target.prefix(120))")); continue
            }
            namesKnownProject = true
            var diff = projects.first { $0.projectID == project.id } ?? ProjectDiff(projectID: project.id, name: project.name)
            if let sandbox = change.sandbox, sandbox != project.usesCommandSandbox { diff.sandbox = sandbox }
            if let raw = change.memoryScope {
                if let scope = SemanticMemoryScope.proposed(raw) {
                    diff.memoryScope = scope == project.resolvedMemoryScope ? nil : scope
                } else {
                    skipped.append(L10n.text("Неизвестная группа памяти: \(raw.prefix(60))", "Unknown memory group: \(raw.prefix(60))"))
                }
            }
            let presets = Set(project.accessPresets ?? [])
            for id in change.addPresets ?? [] {
                guard AccessPresetCatalog.preset(id) != nil else { skipped.append(L10n.text("Неизвестный набор: \(id.prefix(40))", "Unknown set: \(id.prefix(40))")); continue }
                if !presets.contains(id), !diff.addPresets.contains(id) { diff.addPresets.append(id) }
            }
            for id in change.removePresets ?? [] where presets.contains(id) && !diff.removePresets.contains(id) { diff.removePresets.append(id) }
            let roots = project.extraRoots ?? []
            for folder in change.addFolders ?? [] {
                guard let path = Self.absolute(folder.path, home: home), path != project.path, path != "/" else {
                    skipped.append(L10n.text("Папка должна быть полным путём: \(folder.path.prefix(120))", "A folder must be a full path: \(folder.path.prefix(120))")); continue
                }
                if roots.contains(.init(path: path, writable: folder.writable)) || diff.addFolders.contains(where: { $0.path == path }) { continue }
                diff.addFolders.append(.init(path: path, writable: folder.writable))
            }
            for raw in change.removeFolders ?? [] {
                if let path = Self.absolute(raw, home: home), roots.contains(where: { $0.path == path }), !diff.removeFolders.contains(path) { diff.removeFolders.append(path) }
            }
            let commands = project.sandboxCommands ?? []
            for raw in change.addCommands ?? [] {
                let command = raw.trimmingCharacters(in: .whitespaces)
                guard !command.isEmpty, command.count <= Self.maximumText, !command.contains(where: \.isNewline) else {
                    skipped.append(L10n.text("Команда пустая, длинная или в несколько строк", "A command is empty, too long or has several lines")); continue
                }
                if !commands.contains(command), !diff.addCommands.contains(command) { diff.addCommands.append(command) }
            }
            for raw in change.removeCommands ?? [] {
                let command = raw.trimmingCharacters(in: .whitespaces)
                if commands.contains(command), !diff.removeCommands.contains(command) { diff.removeCommands.append(command) }
            }
            let items = KeychainItemRule.usable(project.keychainItems ?? [])
            for raw in change.removeKeychainItems ?? [] {
                if case .success(let item) = KeychainItemRule.checked(raw), items.contains(item), !diff.removeKeychainItems.contains(item) {
                    diff.removeKeychainItems.append(item)
                }
            }
            for raw in (change.addKeychainItems ?? []).prefix(KeychainItemRule.maximumPerChange) {
                switch KeychainItemRule.checked(raw) {
                case .failure(let rejection): skipped.append(rejection.message(raw))
                case .success(let item):
                    if items.contains(item) || diff.addKeychainItems.contains(item) { continue }
                    let kept = items.filter { !diff.removeKeychainItems.contains($0) }.count + diff.addKeychainItems.count
                    guard kept < KeychainItemRule.maximumPerProject else {
                        let line = KeychainItemRule.limitMessage()
                        if !skipped.contains(line) { skipped.append(line) }
                        continue
                    }
                    diff.addKeychainItems.append(item)
                }
            }
            Self.reviewSSHTargets(of: change, in: project, diff: &diff, skipped: &skipped)
            if let index = projects.firstIndex(where: { $0.projectID == project.id }) { projects[index] = diff } else { projects.append(diff) }
        }
        self.projects = projects.filter { !$0.isEmpty }
        if let enabled = proposal.semanticMemory, enabled != state.isSemanticMemoryEnabled { semanticMemory = enabled }
        self.skipped = skipped
    }

    /// Removals first: a new key or port for a known user and host needs the old target removed in the same request.
    private static func reviewSSHTargets(of change: SettingsProposal.Change, in project: Project, diff: inout ProjectDiff, skipped: inout [String]) {
        let current = SSHTargetRule.usable(project.sshTargets ?? [])
        func same(_ a: AgentPermissionProfile.SSHTarget, _ b: AgentPermissionProfile.SSHTarget) -> Bool { SSHTargetRule.destination(a) == SSHTargetRule.destination(b) }
        for raw in change.removeSSHTargets ?? [] {
            guard case .success(let target) = SSHTargetRule.checked(raw), let known = current.first(where: { same($0, target) }),
                  !diff.removeSSHTargets.contains(known) else { continue }
            diff.removeSSHTargets.append(known)
        }
        for raw in (change.addSSHTargets ?? []).prefix(SSHTargetRule.maximumPerChange) {
            // The key name stays out of these lines: the web client shows them too.
            func skip(_ rejection: SSHTargetRule.Rejection) {
                let name = String("\(raw.user.prefix(64))@\(raw.host.prefix(120))".map { $0.isNewline ? " " : $0 })
                let line = rejection == .limit ? rejection.message() : L10n.text("SSH-цель \(name): ", "SSH target \(name): ") + rejection.message()
                if !skipped.contains(line) { skipped.append(line) }
            }
            switch SSHTargetRule.checked(raw) {
            case .failure(let rejection): skip(rejection)
            case .success(let target):
                if current.contains(target) || diff.addSSHTargets.contains(target) { continue }
                let kept = current.filter { !diff.removeSSHTargets.contains($0) } + diff.addSSHTargets
                if kept.contains(where: { same($0, target) }) { skip(.duplicate); continue }
                guard kept.count < SSHTargetRule.maximumPerProject else { skip(.limit); continue }
                diff.addSSHTargets.append(target)
            }
        }
    }

    /// The app chat that asked: an existing, unarchived, interactive chat whose agent session ID (or app chat ID) equals
    /// `chat`. Nil otherwise; such a proposal stays a global review with `unknownAuthorNotice`. For a root file the label
    /// is agent-written, so it only picks where the card is shown: the chat later receives fixed app text
    /// (`SettingsProposalOutcome.message`), never its strings.
    public func requestingChat(in chats: [Chat]) -> Chat? { Self.chat(labeled: chat, in: chats) }
    public static func chat(labeled label: String?, in chats: [Chat]) -> Chat? {
        guard let label, !label.isEmpty else { return nil }
        return chats.first { chat in
            !chat.isArchived && !chat.isScheduledRecord && (chat.nativeSession?.nativeID == label || chat.id == label)
        }
    }
    /// Reviews by the ID of their `requestingChat`, in one pass over the chats; reviews without one are left out.
    public static func proposalsByChat(_ reviews: [SettingsProposalReview], in chats: [Chat]) -> [String: [SettingsProposalReview]] {
        guard !reviews.isEmpty else { return [:] }
        let chatIDs = chatIDsByLabel(in: chats)
        var result: [String: [SettingsProposalReview]] = [:]
        for review in reviews { if let label = review.chat, let id = chatIDs[label] { result[id, default: []].append(review) } }
        return result
    }
    /// `chat(labeled:in:)` for many labels: the first chat that has a label keeps it.
    static func chatIDsByLabel(in chats: [Chat]) -> [String: String] {
        var result: [String: String] = [:]
        for chat in chats where !chat.isArchived && !chat.isScheduledRecord {
            for label in [chat.id, chat.nativeSession?.nativeID] {
                if let label, !label.isEmpty, result[label] == nil { result[label] = chat.id }
            }
        }
        return result
    }

    public static func memoryScopeLine(_ scope: SemanticMemoryScope, language: AppLanguage = L10n.language) -> String {
        L10n.text("Группа памяти: ", "Memory group: ", language: language) + scope.displayName(language: language)
    }
    public static func semanticMemoryLine(_ enabled: Bool, language: AppLanguage = L10n.language) -> String {
        enabled
            ? L10n.text("Включить семантическую память: агенты смогут искать по чатам всех проектов своей группы",
                        "Turn semantic memory on: agents can search the chats of every project in their group", language: language)
            : L10n.text("Выключить семантическую память", "Turn semantic memory off", language: language)
    }

    /// Shown on a global review (no requesting chat): nothing continues the task after the decision.
    public static func unknownAuthorNotice(language: AppLanguage = L10n.language) -> String {
        L10n.text("Неизвестно, какой чат запросил это изменение, поэтому после «Применить» задача сама не продолжится: вернись в тот чат и скажи ему продолжить.",
                  "The chat that requested this change is unknown, so after Apply the task will not continue by itself: return to that chat and tell it to continue.",
                  language: language)
    }

    /// Display and Apply use a fresh filesystem check, not proposal-time state. This never creates a folder.
    public var missingFolders: [String] {
        projects.flatMap(\.addFolders).map(\.path).filter { !FileManager.default.fileExists(atPath: $0) }
    }
    public static func missingFolderWarning(language: AppLanguage = L10n.language) -> String {
        L10n.text("Папка отсутствует. Доступ сохранится, но внешняя граница не включит этот путь до создания папки. Приложение не создаст её и не даст доступ к родительской папке. После создания граница заново скомпилирует сохранённые права со следующего сообщения; повторный запрос не нужен.",
                  "The folder does not exist. Access will be saved, but the external boundary omits this path until the folder exists. The app will not create it or grant its parent. After creation, the boundary recompiles saved grants on the next message; no repeated request is needed.", language: language)
    }

    /// The project an agent names by UUID, folder path, name or folder name, in that order. The first kind that matches
    /// decides; nil when it matches several projects. Removed projects never match.
    static func resolveProject(_ raw: String, in projects: [Project], home: String) -> Project? {
        let target = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return nil }
        let active = projects.filter { !$0.isRemoved }
        let folded = target.lowercased()
        func url(_ path: String) -> URL { URL(fileURLWithPath: path).standardizedFileURL }
        var tiers: [(Project) -> Bool] = [{ $0.id.uuidString.lowercased() == folded }]
        if let path = absolute(target, home: home) {
            tiers.append { url($0.path).path == path }
            let resolved = url(path).resolvingSymlinksInPath().path
            tiers.append { url($0.path).resolvingSymlinksInPath().path == resolved }
        }
        tiers += [{ $0.name == target }, { $0.name.lowercased() == folded }, { url($0.path).lastPathComponent.lowercased() == folded }]
        for matches in tiers {
            let found = active.filter(matches)
            if !found.isEmpty { return found.count == 1 ? found[0] : nil }
        }
        return nil
    }

    /// `~/` expanded, standardized; nil for relative paths and `..` components.
    static func absolute(_ raw: String, home: String) -> String? {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if path == "~" { path = home } else if path.hasPrefix("~/") { path = home + path.dropFirst(1) }
        guard path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { return nil }
        return URL(fileURLWithPath: path).standardizedFileURL.path
    }
}

extension SavedState {
    /// Applies a reviewed proposal; returns whether anything changed.
    @discardableResult public mutating func apply(_ review: SettingsProposalReview, now: Date = Date()) -> Bool {
        var changed = false
        if let enabled = review.semanticMemory, enabled != isSemanticMemoryEnabled {
            semanticMemoryEnabled = enabled ? true : nil
            changed = true
        }
        for diff in review.projects {
            guard let index = projects.firstIndex(where: { $0.id == diff.projectID }) else { continue }
            let previous = projects[index]
            var project = previous
            if let sandbox = diff.sandbox { project.commandSandbox = sandbox ? nil : false }
            if let scope = diff.memoryScope { project.memoryScope = scope == .isolated ? nil : scope }
            var presets = (project.accessPresets ?? []).filter { !diff.removePresets.contains($0) }
            presets += diff.addPresets.filter { !presets.contains($0) }
            project.accessPresets = AccessPresetCatalog.all.map(\.id).filter(presets.contains)
            var roots = (project.extraRoots ?? []).filter { root in !diff.removeFolders.contains(root.path) && !diff.addFolders.contains { $0.path == root.path } }
            roots += diff.addFolders
            project.extraRoots = roots
            var commands = (project.sandboxCommands ?? []).filter { !diff.removeCommands.contains($0) }
            commands += diff.addCommands.filter { !commands.contains($0) }
            project.sandboxCommands = commands.isEmpty ? nil : commands
            var items = KeychainItemRule.usable(project.keychainItems ?? []).filter { !diff.removeKeychainItems.contains($0) }
            items += diff.addKeychainItems.filter { !items.contains($0) }
            items = Array(items.prefix(KeychainItemRule.maximumPerProject))
            project.keychainItems = items.isEmpty ? nil : items
            let removed = Set(diff.removeSSHTargets.map(SSHTargetRule.destination))
            var targets = SSHTargetRule.usable(project.sshTargets ?? []).filter { !removed.contains(SSHTargetRule.destination($0)) }
            let kept = Set(targets.map(SSHTargetRule.destination))
            targets += diff.addSSHTargets.filter { !kept.contains(SSHTargetRule.destination($0)) }
            targets = Array(targets.prefix(SSHTargetRule.maximumPerProject))
            project.sshTargets = targets.isEmpty ? nil : targets
            project.reconcileGrantOrigins(previous: previous, source: "proposal", chatID: review.chat, reason: review.reason, now: now)
            if project != previous { projects[index] = project; changed = true }
        }
        return changed
    }
}

/// The user's decision on a proposal, and the one fixed message the requesting chat receives for it. The message never
/// carries text from the proposal (paths, commands, reason): any chat can name another chat in its proposal.
public enum SettingsProposalOutcome: Sendable {
    /// `appliedWithoutEffect`: applied, but every added trusted command stays inside this chat's external boundary
    /// (`SettingsProposalOutcome.afterApply(_:notes:)`), so nothing new applies and a retry would fail the same way.
    /// `unusable`: not a decision. The file in the chat's own folder did not decode or changed nothing, so the app removed
    /// it unseen; the chat learns that and gets the format once more instead of believing the request waits.
    /// `alreadyGranted`: not a decision either. The file named a known project and asked only for settings it already has,
    /// so it must distinguish saved settings from the process's effective grants and report the refusal, not ask again.
    case applied, appliedPendingFolders, appliedWithoutEffect, rejected, unusable, alreadyGranted
    public func message(language: AppLanguage = L10n.language) -> String {
        switch self {
        case .alreadyGranted: L10n.text(
            "Switchboard: твой запрос на изменение настроек проекта ничего не меняет: всё запрошенное у проекта уже есть. Приложение удалило файл, пользователь его не видел. Не отправляй этот запрос снова. Сохранённый доступ может ещё не действовать в процессе: отсутствующая папка не входит во внешнюю границу; после её создания процесс обновится со следующего сообщения. Не создавай её через обход и не запрашивай родительскую папку. Сообщи точную команду или путь и полный текст ошибки, затем продолжай независимую часть задачи.",
            "Switchboard: your project settings request changes nothing: the project already has everything it asks for. The app removed the file and the user never saw it. Do not send this request again. Saved access may not yet be effective in the process: a missing folder is omitted from the external boundary; after creation the process refreshes on the next message. Do not create it through a workaround or request its parent. Report the exact command or path and full error text, then continue independent work.",
            language: language)
        case .unusable: L10n.text(
            "Switchboard: твой запрос на изменение настроек проекта не принят: файл не соответствует формату или ничего не меняет (например, указан неизвестный проект). Приложение удалило его, пользователь его не видел. Если доступ всё ещё нужен, запиши запрос заново в папку \"$\(SettingsProposalInbox.environmentKey)\" строго в формате: \(SettingsProposalInbox.format()). Не придумывай другие поля.",
            "Switchboard: your project settings request was not accepted: the file does not match the format or changes nothing (for example, an unknown project). The app removed it and the user never saw it. If you still need the access, write the request again into the folder \"$\(SettingsProposalInbox.environmentKey)\" in exactly this format: \(SettingsProposalInbox.format()). Do not invent other fields.",
            language: language)
        case .applied: L10n.text(
            "Switchboard: пользователь применил твой запрос на изменение настроек проекта. Процесс обновит доступ с этого сообщения. Отсутствующие папки не входят во внешнюю границу до их создания и следующего сообщения. Можно повторить только шаг с подтверждённым отказом до выполнения; действие с неопределённым результатом не повторяй. Продолжай задачу.",
            "Switchboard: the user applied your project settings request. The process refreshes access from this message. Missing folders remain outside the external boundary until created and the next message starts. Retry only a step confirmed refused before execution; never repeat an action with an uncertain outcome. Continue the task.",
            language: language)
        case .appliedPendingFolders: L10n.text(
            "Switchboard: пользователь применил настройки проекта. Доступ сохранён, но некоторые добавленные папки отсутствуют: внешняя граница пока не включает их. Приложение не создаёт папки и не даёт доступ к их родителям. Сообщи, какая папка отсутствует; после её создания доступ обновится со следующего сообщения. Не отправляй тот же запрос снова и не повторяй действие с неопределённым результатом. Продолжай независимую часть задачи.",
            "Switchboard: the user applied the project settings. Access is saved, but some added folders do not exist: the external boundary omits them for now. The app does not create folders or grant their parents. Report the missing folder; after creation access refreshes on the next message. Do not submit the same request again or replay an action with an uncertain outcome. Continue independent work.", language: language)
        case .appliedWithoutEffect: L10n.text(
            "Switchboard: пользователь применил твой запрос на изменение настроек проекта, но этот чат работает под внешней границей: добавленная доверенная команда всё равно выполняется внутри неё и не получает дополнительного доступа. Не повторяй тот же шаг. Сообщи, что задача заблокирована, или запроси правильный доступ: набор доступа с командой-посредником, папку, запись Связки ключей (`addKeychainItems`) или инструмент приложения.",
            "Switchboard: the user applied your project settings request, but this chat runs under the external boundary: the added trusted command still runs inside it and gets no extra access. Do not retry the same step. Report that the task is blocked, or request the right access: an access set with a mediated command, a folder, a Keychain item (`addKeychainItems`) or an app-owned tool.",
            language: language)
        case .rejected: L10n.text(
            "Switchboard: пользователь отклонил твой запрос на изменение настроек проекта. Не ищи другой способ получить тот же доступ. Продолжай независимую часть задачи или сообщи, что без этого доступа задача заблокирована.",
            "Switchboard: the user rejected your project settings request. Do not look for another way to get the same access. Continue the independent part of the task, or report that the task is blocked without this access.",
            language: language)
        }
    }
}

/// The folder agents write proposals to and its reader. Each chat's provider process gets its own subfolder, chosen by the
/// app at launch (`chatFolder`): the variable points there and the write grant covers only it, so the app knows the author
/// of a proposal from the folder it lies in, without any agent-written field. Files in the root come from sessions started
/// before per-chat folders and keep the old rule (the agent-written `chat`).
public enum SettingsProposalInbox {
    public static let environmentKey = "SWITCHBOARD_SETTINGS_PROPOSALS"
    public static var directory: URL { Locations.root.appendingPathComponent("settings-proposals", isDirectory: true) }
    static let maximumFiles = 20, maximumSize = 64 * 1024, maximumFolders = 500
    /// An empty folder of no current chat is removed only after this long, so a launch that has just created it (a new
    /// Codex thread before its ID is known) never loses it.
    static let staleFolderAge: TimeInterval = 3600

    /// A folder name the app chose: a session ID or an app token. ASCII letters, digits, `-` and `_` only, starting with a
    /// letter or digit, so it can never be `..`, a nested path or hidden.
    public static func isFolderName(_ name: String) -> Bool {
        (1...100).contains(name.count) && name.first.map { $0.isASCII && ($0.isLetter || $0.isNumber) } == true
            && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }
    /// One chat's folder: `name` is the session ID the app launched the process for (Claude) or an app token (a Codex
    /// worker). Nil for a name the app would not create. With `create`, the folder exists afterwards.
    public static func chatFolder(_ name: String, directory: URL = directory, create: Bool = false) -> URL? {
        guard isFolderName(name) else { return nil }
        let folder = directory.appendingPathComponent(name, isDirectory: true)
        if create { try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        return folder
    }
    /// Where the app records which session a token folder belongs to (a new Codex thread gets its ID only after its worker
    /// started). Next to the inbox, never inside it: no agent grant covers it.
    public static func authorsFile(directory: URL = directory) -> URL {
        directory.deletingLastPathComponent().appendingPathComponent(directory.lastPathComponent + "-authors.json")
    }
    /// Records that `folder` belongs to `session`; entries of folders that no longer exist are dropped. Called by the app
    /// only, with a name it chose and the session ID the provider returned.
    public static func recordAuthor(folder: String, session: String, directory: URL = directory) {
        guard isFolderName(folder), !session.isEmpty, session.count <= 100 else { return }
        var map = authors(directory: directory).filter { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0.key).path) }
        map[folder] = session
        guard let data = try? JSONEncoder().encode(map) else { return }
        try? data.write(to: authorsFile(directory: directory), options: .atomic)
    }
    static func authors(directory: URL) -> [String: String] {
        guard let data = try? Data(contentsOf: authorsFile(directory: directory)),
              let map = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return map.filter { isFolderName($0.key) }
    }
    /// Removes a folder only while it is empty (`rmdir`): a file written meanwhile is never deleted with it.
    public static func removeEmptyFolder(_ folder: URL) { _ = rmdir(folder.path) }

    /// Pending proposals, oldest first. Unreadable or oversized files and proposals that change nothing are removed.
    /// Reads the root and one level of per-chat folders; links are never followed. A file in a folder is authored by the
    /// session the folder belongs to; an empty folder of no current chat is removed once it is stale.
    /// `unusable` receives the author label (the folder's session) of each removed file from a chat's own folder and why it
    /// was removed: `.unusable` (did not decode, or named no known project) or `.alreadyGranted` (a known project already has
    /// everything it asks for). Root files have no known author and are removed silently, as before.
    public static func load(state: SavedState, directory: URL = directory, manager: FileManager = .default, now: Date = Date(),
                            unusable: ((String, SettingsProposalOutcome) -> Void)? = nil) -> [SettingsProposalReview] {
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        let entries = (try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
        let map = authors(directory: directory)
        func proposalFiles(_ urls: [URL]) -> [URL] { urls.filter { $0.pathExtension == "json" && !$0.lastPathComponent.hasPrefix(".") } }
        var files: [(url: URL, folder: String?)] = proposalFiles(entries).map { ($0, nil) }
        var folders = 0
        lazy var chatIDs = SettingsProposalReview.chatIDsByLabel(in: state.chats)
        for entry in entries where isFolderName(entry.lastPathComponent) {
            let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey])
            guard values?.isDirectory == true, values?.isSymbolicLink != true else { continue }
            folders += 1
            guard folders <= maximumFolders else { break }
            let name = entry.lastPathComponent
            let inside = proposalFiles((try? manager.contentsOfDirectory(at: entry, includingPropertiesForKeys: keys)) ?? [])
            if inside.isEmpty {
                if chatIDs[map[name] ?? name] == nil,
                   now.timeIntervalSince(values?.contentModificationDate ?? now) > staleFolderAge { removeEmptyFolder(entry) }
                continue
            }
            files += inside.map { ($0, name) }
        }
        func id(_ file: (url: URL, folder: String?)) -> String { (file.folder.map { $0 + "/" } ?? "") + file.url.lastPathComponent }
        files.sort { (date($0.url) ?? .distantPast, id($0)) < (date($1.url) ?? .distantPast, id($1)) }
        var result: [SettingsProposalReview] = []
        for file in files.prefix(maximumFiles) {
            let values = try? file.url.resourceValues(forKeys: Set(keys))
            let author = file.folder.map { map[$0] ?? $0 }
            func discard(_ outcome: SettingsProposalOutcome = .unusable) {
                try? manager.removeItem(at: file.url)
                if let author, (try? manager.attributesOfItem(atPath: file.url.path)) == nil { unusable?(author, outcome) }
            }
            guard values?.isRegularFile == true, values?.isSymbolicLink != true, (values?.fileSize ?? .max) <= maximumSize,
                  let data = try? Data(contentsOf: file.url), let proposal = try? JSONDecoder().decode(SettingsProposal.self, from: data) else {
                discard(); continue
            }
            let review = SettingsProposalReview(id: id(file), proposal: proposal, state: state, folder: file.folder, author: author)
            if review.changesNothing && review.skipped.isEmpty { discard(review.namesKnownProject ? .alreadyGranted : .unusable); continue }
            result.append(review)
        }
        return result
    }
    /// Removes one proposal file; true when it is gone afterwards. A decided proposal is continued only after its file
    /// is gone, so a restart can never show it again and a continuation is sent at most once. The id is `<name>` or
    /// `<folder>/<name>` and never reaches outside the inbox: no `..`, no deeper path, no hidden name, no linked folder.
    @discardableResult public static func remove(_ id: String, directory: URL = directory) -> Bool {
        let parts = id.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard (1...2).contains(parts.count), let name = parts.last, !name.isEmpty, !name.hasPrefix(".") else { return false }
        var parent = directory
        if parts.count == 2 {
            guard isFolderName(parts[0]) else { return false }
            parent = directory.appendingPathComponent(parts[0], isDirectory: true)
            // `attributesOfItem` does not follow a link; a missing folder means the file is gone.
            guard let type = (try? FileManager.default.attributesOfItem(atPath: parent.path))?[.type] as? FileAttributeType else { return true }
            guard type == .typeDirectory else { return false }
        }
        let file = parent.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: file)
        return (try? FileManager.default.attributesOfItem(atPath: file.path)) == nil
    }
    /// The JSON shape of a proposal, as the instructions and the `unusable` continuation show it.
    public static func format(sharedChatVariable: String? = nil) -> String {
        let chat = sharedChatVariable.map { #""chat": "<$"# + $0 + #">", "# } ?? ""
        return "{" + chat + #""reason": "...", "changes": [{"project": "<project path or name>", "addPresets": ["vercel"], "removePresets": [], "addFolders": [{"path": "~/path", "writable": false}], "removeFolders": [], "addCommands": ["zsh scripts/build.sh"], "removeCommands": [], "addKeychainItems": [{"service": "example-api", "account": "me"}], "removeKeychainItems": [], "memoryScope": "shared:work", "sandbox": true}], "semanticMemory": true}"#
    }
    /// How a chat writes a proposal, shared by every provider whose sessions can write to the inbox. Without
    /// `sharedChatVariable` the variable names the chat's own folder and the app knows the author, so the format has no
    /// `chat`. With it (a process that writes to the shared root) `chat` is required and holds that variable's value.
    public static func instructions(sharedChatVariable: String? = nil, shellEnabled: Bool = true) -> String {
        let presets = AccessPresetCatalog.all.map(\.id).joined(separator: ", ")
        let format = format(sharedChatVariable: sharedChatVariable)
        let author = sharedChatVariable.map { variable in "- The `chat` field is REQUIRED: put the value of `$\(variable)` there. Without it the app does not know which chat asks, and the task will not continue by itself after the user decides." } ?? "- This folder belongs to this chat: the app knows which chat asks, so no `chat` field is needed."
        let shellRules = shellEnabled ? "\n" + [boundaryCommandRule(), keychainItemRule(), gitBoundaryRule()].joined(separator: "\n") : ""
        return """
            Project settings in Switchboard (the command sandbox, access sets, folders outside the project, commands outside the sandbox, Keychain items, semantic memory groups) are changed only by the user. When the task needs access that is missing, or the user asks to change these settings, propose the change:
            - Write one JSON file into the folder "$\(environmentKey)" (writable inside the sandbox), for example "$\(environmentKey)/<short-name>.json". Format: \(format). Omit fields you do not need; one file may cover several projects. Keep `reason` within \(SettingsProposalReview.maximumText) characters; the rest is cut.
            \(author)
            - Sets: \(presets).
            - `memoryScope` is the project's semantic memory group: `isolated`, `personal`, `shared:<name>` or `off`; projects in one group search each other's chats. `semanticMemory` turns semantic memory on or off for the whole app. Propose either only when the user asks.
            \(folderBoundaryRule())\(shellRules)
            - The app shows the user the list of changes in this chat; only the user applies them. Tell the user the proposal waits for their decision. Propose only what the task needs; commands outside the sandbox get access to the whole Mac.
            - When the user decides, this chat receives a message from the app. Until then continue the independent part of the task.
            """
    }
    /// Under the external boundary a trusted command stays inside (PERMISSIONS.md, section 1); shared with the Claude
    /// boundary instructions.
    /// How git works under the external boundary: the Keychain only for push, fetch and ls-remote.
    public static func gitBoundaryRule() -> String {
        "- Git under the external boundary: only `git push`, `git fetch` and `git ls-remote` get credentials. Instead of `git pull` run `git fetch`, then `git merge` (or `git rebase`, `git merge --ff-only`): the result is the same. Get a private repository with `git init`, `git remote add origin <https url>`, `git fetch`, `git checkout <branch>`; `git clone` runs without credentials, for public repositories only. https only; git gets a Keychain password for `github.com` only."
    }
    public static func folderBoundaryRule() -> String {
        "- Saved folder access and a running process's access can differ. A missing path is omitted from the external boundary; after creation the process refreshes on the next message. Do not submit the same request again, request the parent folder, or create the path through a workaround after refusal. Report the exact path and error; continue independent work. Subagent access refreshes with the parent process, never inside an already running process. Never replay actions with uncertain outcomes."
    }

    public static func boundaryCommandRule() -> String {
        "- Under the external boundary (`SWITCHBOARD_EXTERNAL_SANDBOX=1`) `addCommands` does not take a command outside: it still runs inside. For a Keychain item request `addKeychainItems`; for a credential or a network identity, an access set with a mediated command (`addPresets`); never a trusted command. Folders with credentials (`~/.docker`, `~/.ssh`, `~/.aws`, `~/.kube` and similar) stay closed under the boundary even after a folder grant; for the Docker daemon request the `docker` set."
    }
    /// How a project script reads a granted Keychain item under the external boundary, and the one request when it is missing.
    public static func keychainItemRule() -> String {
        "- Under the external boundary `security` reads only the Keychain items listed in the project settings, in the form `security find-generic-password -s <service> [-a <account>] -w`, called by name (not `/usr/bin/security`). A \"command policy denied security\" refusal means the item is not listed: write one proposal with `addKeychainItems` (exact service and account, no wildcards) and the reason. Never print the secret into a reply, a file or a log."
    }
    private static func date(_ file: URL) -> Date? { try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
}
