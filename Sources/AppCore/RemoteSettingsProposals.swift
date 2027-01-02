import CryptoKit
import Foundation

/// Host-owned handles for reviewed settings requests. The phone sends only a decision and a handle,
/// never settings. Handles expire when the file, target settings, chat or host process changes.
public struct RemoteSettingsProposals {
    private struct Entry {
        var handle = UUID().uuidString
        var review: SettingsProposalReview
        var chat: String
        var chatProjectID: UUID
        var projects: [Project]
        var app: SettingsProposalAppSnapshot
        var notes: [SettingsProposalBoundaryNote] = []
        var published = false
        var canAllow: Bool {
            !review.changesNothing && review.allowsRemoteApproval && review.skipped.isEmpty
                && review.remoteDetails(boundaryNotes: notes).count <= RemoteApproval.detailsLimit
        }
        func hasSameContent(as other: Entry) -> Bool {
            review == other.review && chat == other.chat && chatProjectID == other.chatProjectID && projects == other.projects
                && app == other.app && notes == other.notes
        }
        /// SHA-256 of what the user reviews and of the settings it was reviewed against. Without missing folders, which are read from the
        /// disk each time, and without SSH key names, which never leave the Mac; a new key name still gives a new handle.
        var digest: String {
            struct Content: Encodable {
                var id: String, chat: String, chatProjectID: UUID
                var reason: String?
                var risk: SettingsProposalRisk
                var items: [SettingsProposalDiffItem], skipped: [String], notes: [String]
                var mcpFingerprints: [[String]]
                var projects: [Project], app: SettingsProposalAppSnapshot
            }
            let projects = projects.map { project in
                var project = project
                project.sshTargets = project.sshTargets?.map { var target = $0; target.keyName = ""; return target }
                return project
            }
            let content = Content(id: review.id, chat: chat, chatProjectID: chatProjectID, reason: review.reason, risk: review.risk,
                                  items: review.diffItems(language: .english), skipped: review.skipped, notes: notes.map { $0.text(language: .english) },
                                  mcpFingerprints: review.projects.flatMap { $0.approveMCPServers.map { [$0.name, $0.fingerprint] } }, projects: projects, app: app)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            guard let data = try? encoder.encode(content) else { preconditionFailure("Settings always encode") }
            return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        var payload: RemoteSettingsProposalPayload {
            var items = review.diffItems().map(RemoteSettingsProposalItem.init), skipped = review.skipped
            if review.remoteDetails(boundaryNotes: notes).count > RemoteApproval.detailsLimit {
                // Such a request cannot be approved remotely, and the cloud snapshot has a size limit.
                var room = RemoteApproval.detailsLimit
                func fits(_ length: Int) -> Bool { room -= length; return room >= 0 }
                items = Array(items.prefix { fits($0.label.count + $0.before.count + $0.after.count) })
                skipped = Array(skipped.prefix { fits($0.count) })
            }
            return RemoteSettingsProposalPayload(handle: handle, digest: digest, risk: review.risk.rawValue, directRequired: review.risk == .boundary,
                                                 reason: review.reason, items: items, skipped: skipped.isEmpty ? nil : skipped)
        }
        /// An app-wide request names no project, so the project of its chat must be shared too.
        func isShared(_ shared: Set<String>) -> Bool {
            shared.contains(chatProjectID.uuidString) && projects.allSatisfy { shared.contains($0.id.uuidString) }
        }
    }
    private var entries: [Entry] = []
    public init() {}

    public mutating func refresh(_ reviews: [SettingsProposalReview], state: SavedState, turnProgressAutoSummary: Bool = TurnProgress.isAutoSummaryEnabled,
                                 boundaryNotes: (SettingsProposalReview) -> [SettingsProposalBoundaryNote] = { _ in [] }) {
        let app = SettingsProposalAppSnapshot(state: state, turnProgressAutoSummary: turnProgressAutoSummary)
        entries = reviews.compactMap { review in
            guard let label = review.chat,
                  let chat = state.chats.first(where: { $0.id == label || $0.nativeSession?.nativeID == label }),
                  !chat.isArchived, !chat.isScheduledRecord,
                  chat.isCoordinator || review.projects.contains(where: { $0.projectID == chat.projectID })
                    || (review.projects.isEmpty && !review.changesNothing) else { return nil }
            let projects = review.projects.compactMap { diff in state.projects.first { $0.id == diff.projectID } }
            guard projects.count == review.projects.count else { return nil }
            let notes = boundaryNotes(review)
            let entry = Entry(review: review, chat: chat.id, chatProjectID: chat.projectID, projects: projects, app: app, notes: notes)
            return entries.first { $0.hasSameContent(as: entry) } ?? entry
        }
    }

    /// Only explicitly shared projects may cross the cloud boundary, including every target of a multi-project request.
    public mutating func approvals(chat: String, sharedProjects: Set<String>) -> [RemoteApproval] {
        var result: [RemoteApproval] = []
        for index in entries.indices where entries[index].chat == chat {
            guard entries[index].isShared(sharedProjects) else { continue }
            let details = entries[index].review.remoteDetails(boundaryNotes: entries[index].notes)
            entries[index].published = true
            var approval = RemoteApproval(id: entries[index].handle, details: String(details.prefix(RemoteApproval.detailsLimit)),
                canAllow: entries[index].canAllow, projectSettings: true)
            approval.settingsProposal = entries[index].payload
            result.append(approval)
        }
        return result
    }

    private func index(handle: String, chat: String, sharedProjects: Set<String>) -> Int? {
        guard let identifier = UUID(uuidString: handle) else { return nil }
        return entries.firstIndex { UUID(uuidString: $0.handle) == identifier && $0.chat == chat && $0.published && $0.isShared(sharedProjects) }
    }

    /// A published request, without deciding it.
    public func entry(handle: String, chat: String, sharedProjects: Set<String>)
        -> (review: SettingsProposalReview, notes: [SettingsProposalBoundaryNote], digest: String, canAllow: Bool)? {
        index(handle: handle, chat: chat, sharedProjects: sharedProjects).map {
            let entry = entries[$0]
            return (entry.review, entry.notes, entry.digest, entry.canAllow)
        }
    }

    /// Single-use, exact reviewed content. A missing/stale handle cannot become an ordinary tool approval.
    /// `allowBoundary` is only for an approval that `DirectConfirmationGate` confirmed: without it a request that may widen access stays
    /// undecided. Declining needs no confirmation.
    public mutating func take(handle: String, chat: String, allow: Bool, sharedProjects: Set<String>, allowBoundary: Bool = false,
                              expectedDigest: String? = nil) -> SettingsProposalReview? {
        guard let index = index(handle: handle, chat: chat, sharedProjects: sharedProjects) else { return nil }
        let entry = entries[index]
        if let expectedDigest, entry.digest.caseInsensitiveCompare(expectedDigest) != .orderedSame { return nil }
        guard !allow || (entry.canAllow && (allowBoundary || entry.review.risk == .safe)) else { return nil }
        return entries.remove(at: index).review
    }
}

extension SettingsProposalReview {
    /// Settings whose lines below carry their own warnings; the others read "before → after".
    private static let fieldsWithOwnLines: Set<String> = ["semanticMemory", "sandbox", "memoryScope", "presets", "folders", "commands", "keychainItems", "sshTargets"]
    fileprivate var allowsRemoteApproval: Bool { projects.allSatisfy { SSHTargetRule.allowsRemoteProposalApproval(adding: $0.addSSHTargets) } }

    /// States the persistent scope of the change.
    public func remoteEffect(language: AppLanguage = L10n.language) -> String {
        projects.isEmpty
            ? L10n.text("Это постоянное изменение настроек приложения для всех проектов, а не разрешение одной команды. Чат получит твоё решение и продолжит работу.",
                        "This permanently changes app settings for all projects, rather than approving one command. The chat receives your decision and continues.", language: language)
            : L10n.text("Это постоянное изменение настроек проекта для всех его чатов, а не разрешение одной команды. Новые права применяются при следующем запуске агента. Чат получит твоё решение и продолжит работу.",
                        "This permanently changes project settings for all its chats, rather than approving one command. New permissions apply at the next agent launch. The chat receives your decision and continues.", language: language)
    }

    /// The lines of the confirmation on the direct connection: every change as "before → after" with the warnings of `remoteDetails`.
    public func confirmationDetails(language: AppLanguage = L10n.language, boundaryNotes: [SettingsProposalBoundaryNote] = []) -> [String] {
        func text(_ ru: String, _ en: String) -> String { L10n.text(ru, en, language: language) }
        func lines(_ items: [SettingsProposalDiffItem]) -> [String] { items.map { "\($0.label): \($0.before) → \($0.after)" } }
        let items = diffItems(language: language)
        var result = reason.map { [text("Причина: ", "Reason: ") + $0] } ?? []
        if changesApp, !projects.isEmpty { result.append(text("Настройки приложения, для всех проектов", "App settings, for all projects")) }
        result += lines(items.filter { $0.scope == .app })
        for diff in projects {
            result.append(text("Проект: ", "Project: ") + diff.name)
            result += lines(items.filter { $0.projectID == diff.projectID })
            result += boundaryNotes.filter { $0.projectID == diff.projectID }.map { $0.text(language: language) }
        }
        if projects.contains(where: { !$0.addSSHTargets.isEmpty }) { result.append(SSHTargetRule.remoteExecutionWarning(language: language)) }
        if !missingFolders.isEmpty { result.append(Self.missingFolderWarning(language: language)) }
        return result
    }

    /// Full effective diff, with persistent scope stated explicitly. Text supplied by an agent remains literal data.
    public func remoteDetails(language: AppLanguage = L10n.language, boundaryNotes: [SettingsProposalBoundaryNote] = []) -> String {
        func text(_ ru: String, _ en: String) -> String { L10n.text(ru, en, language: language) }
        func line(_ item: SettingsProposalDiffItem) -> String { "\(item.risk == .boundary ? "!" : "+") \(item.label): \(item.before) → \(item.after)" }
        let items = diffItems(language: language).filter { !Self.fieldsWithOwnLines.contains($0.field) }
        var lines = projects.isEmpty
            ? [text("Изменение настроек приложения", "App settings change")]
            : [text("Изменение доступа к проекту", "Project access change")]
        lines.append(remoteEffect(language: language))
        if let reason { lines += [text("Причина: ", "Reason: ") + reason] }
        if changesApp { lines += ["", text("Настройки приложения, для всех проектов", "App settings, for all projects")] }
        if let semanticMemory { lines += [(semanticMemory ? "+ " : "− ") + Self.semanticMemoryLine(semanticMemory, language: language)] }
        lines += items.filter { $0.scope == .app }.map(line)
        if addSharedRoots.contains(where: { missingFolders.contains($0.path) }) { lines += ["! " + Self.missingFolderWarning(language: language)] }
        for diff in projects {
            lines += ["", text("Проект: ", "Project: ") + diff.name]
            if let sandbox = diff.sandbox {
                lines += [sandbox ? text("+ Включить песочницу команд", "+ Enable command sandbox")
                                  : text("! Выключить песочницу команд: доступ ко всему Mac", "! Disable command sandbox: access to the whole Mac")]
            }
            if let scope = diff.memoryScope { lines += ["+ " + Self.memoryScopeLine(scope, language: language)] }
            for id in diff.addPresets { lines += [text("+ Набор доступа: ", "+ Access set: ") + id] }
            for id in diff.removePresets { lines += [text("− Набор доступа: ", "− Access set: ") + id] }
            for root in diff.addFolders {
                lines += [text("+ Папка: ", "+ Folder: ") + root.path + (root.writable ? text(" (чтение и запись)", " (read and write)") : text(" (только чтение)", " (read only)"))]
                if missingFolders.contains(root.path) { lines += ["! " + Self.missingFolderWarning(language: language)] }
            }
            for path in diff.removeFolders { lines += [text("− Папка: ", "− Folder: ") + path] }
            for command in diff.addCommands { lines += [text("! Доверенная команда: ", "! Trusted command: ") + command] }
            for note in boundaryNotes where note.projectID == diff.projectID { lines += [note.text(language: language)] }
            for item in diff.addKeychainItems { lines += [KeychainItemRule.addLine(item, language: language)] }
            for item in diff.removeKeychainItems { lines += [KeychainItemRule.removeLine(item, language: language)] }
            // The key file name never leaves the Mac.
            for target in diff.addSSHTargets { lines += [text("! SSH-цель: ", "! SSH target: ") + SSHTargetRule.label(target)] }
            if !diff.addSSHTargets.isEmpty { lines += ["! " + SSHTargetRule.remoteExecutionWarning(language: language)] }
            for target in diff.removeSSHTargets { lines += ["− " + SSHTargetRule.removeLine(target, language: language)] }
            for command in diff.removeCommands { lines += [text("− Команда вне песочницы: ", "− Command outside the sandbox: ") + command] }
            lines += items.filter { $0.projectID == diff.projectID }.map(line)
        }
        if !skipped.isEmpty { lines += ["", text("Пропущено; проверь запрос на Mac:", "Skipped; review the request on Mac:")] + skipped }
        return lines.joined(separator: "\n")
    }
}
