import AppKit
import Foundation
import UserNotifications
import AppCore
import AgentContract

@MainActor extension WorkspaceModel {
    /// Polls the proposal folder off `@MainActor`: every 2 s while any chat is working or proposals are open,
    /// every 10 s while idle and active, and paused while the app is inactive with no running chats.
    func watchSettingsProposals() {
        Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let hasActiveAutoAdvance = (self.state.handoffPlanControls ?? [:]).values.contains {
                    $0.autoAdvanceEnabled && $0.pausedReason == nil && !$0.isWithdrawn && $0.finishedAt == nil
                }
                let activeWork = self.anyBusy || !self.settingsProposals.isEmpty || !self.handoffProposals.isEmpty || hasActiveAutoAdvance
                if activeWork || NSApplication.shared.isActive || !self.settingsProposalsLoaded || !self.handoffProposalsLoaded || !self.handoffPlansLoaded {
                    await self.refreshSettingsProposalsAsync()
                    // Plans first: a plan step's card reads its model and approvals from the plan.
                    await self.refreshHandoffPlansAsync()
                    await self.refreshHandoffProposalsAsync()
                    await self.recoverStalledHandoffPlanAutoAdvance()
                    await self.processCrossReviewRequestsAsync()
                    await self.processCodingWorkerRequestsAsync()
                    guard !Task.isCancelled else { return }
                }
                let delay: Duration = (self.anyBusy || !self.settingsProposals.isEmpty || !self.handoffProposals.isEmpty || hasActiveAutoAdvance) ? .seconds(2) : .seconds(10)
                try? await Task.sleep(for: delay)
            }
        }
    }
    /// Off-main-actor inbox scan used by both the background watcher and `remoteSnapshot`.
    func refreshSettingsProposalsAsync() async {
        let snapshot = state
        let directory = settingsProposalDirectory
        let autoSummary = turnProgressAutoSummaryEnabled()
        let (current, unusableAuthors) = await Task.detached(priority: .utility) { () -> ([SettingsProposalReview], [(author: String, outcome: SettingsProposalOutcome)]) in
            var unusable: [(author: String, outcome: SettingsProposalOutcome)] = []
            let loaded = SettingsProposalInbox.load(state: snapshot, directory: directory, turnProgressAutoSummary: autoSummary) { unusable.append(($0, $1)) }
            return (loaded, unusable)
        }.value
        applySettingsProposals(current, unusableAuthors: unusableAuthors)
    }
    /// Re-derives the pending proposals from the inbox files. Cards and markers come only from the files, so a restart shows
    /// the same requests again and sends nothing by itself; a request that appears while the app runs is announced once.
    func refreshSettingsProposals() {
        Perf.recordMainThreadIO("WorkspaceModel.refreshSettingsProposals")
        var unusableAuthors: [(author: String, outcome: SettingsProposalOutcome)] = []
        let current = SettingsProposalInbox.load(state: state, directory: settingsProposalDirectory,
                                                 turnProgressAutoSummary: turnProgressAutoSummaryEnabled()) { unusableAuthors.append(($0, $1)) }
        applySettingsProposals(current, unusableAuthors: unusableAuthors)
    }
    private func applySettingsProposals(_ current: [SettingsProposalReview], unusableAuthors: [(author: String, outcome: SettingsProposalOutcome)]) {
        for item in unusableAuthors { reportUnusableSettingsProposal(author: item.author, outcome: item.outcome) }
        let announce = settingsProposalsLoaded
        settingsProposalsLoaded = true
        guard current != settingsProposals else { return }
        let boundaryNotesByID = Dictionary(uniqueKeysWithValues: current.map { ($0.id, proposalBoundaryNotes($0)) })
        remoteSettingsProposals.refresh(current, state: state, turnProgressAutoSummary: turnProgressAutoSummaryEnabled()) { boundaryNotesByID[$0.id] ?? [] }
        let known = Set(settingsProposals.map(\.id))
        settingsProposals = current
        settingsProposalBoundaryNotes = boundaryNotesByID.filter { !$0.value.isEmpty }
        mobileRemote.requestPublication(immediate: true)
        publishCoordinatorState()
        if announce {
            for review in current where !known.contains(review.id) {
                guard let chat = review.requestingChat(in: state.chats) else { continue }
                postNotice(threadID: chat.id, title: L10n.text("Агент просит доступ", "The agent asks for access"),
                           identifier: Self.settingsProposalNoticeID(review.id), actionID: Self.settingsProposalNoticeID(review.id))
                mobileRemote.postPush(thread: chat.id, id: Self.settingsProposalNoticeID(review.id), subject: .accessRequest)
            }
        }
        let open = Set(current.map { Self.settingsProposalNoticeID($0.id) })
        let decided = Set(notices.compactMap(\.actionID).filter { $0.hasPrefix(Self.settingsProposalNoticePrefix) && !open.contains($0) })
            .union(known.subtracting(Set(current.map(\.id))).map(Self.settingsProposalNoticeID))
        if !decided.isEmpty {
            mobileRemote.push.withdraw(events: decided)
            notices.removeAll { notice in notice.actionID.map { decided.contains($0) } == true }
            if Bundle.main.bundleURL.pathExtension == "app" { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: Array(decided)) }
        }
        refreshDockBadge()
    }
    /// Applies a proposal as it reads against the current settings, then removes its file and continues the chat that
    /// asked. Only the user's click gets here (channel 4); the next send replaces that chat's provider process.
    func applySettingsProposal(_ id: String) {
        refreshSettingsProposals()
        guard let review = settingsProposals.first(where: { $0.id == id }) else {
            SettingsProposalInbox.remove(id, directory: settingsProposalDirectory); refreshSettingsProposals(); return
        }
        let chat = review.requestingChat(in: state.chats)?.id
        recordUIAction(elementID: UIElementID.settingsProposalAllow, action: .click, category: .approval,
                       projectID: review.projects.first?.projectID, chatID: chat, targetID: id)
        // Decided before the change, for the requesting chat's kind only: app-side facts, never the proposal's text.
        let outcome = SettingsProposalOutcome.afterApply(review, notes: chat == nil ? [] : proposalBoundaryNotes(review))
        if applyReviewedSettingsProposal(review) {
            AppLog.lifecycle.notice("Applied settings proposal \(id, privacy: .public) for \(review.projects.count, privacy: .public) projects")
        }
        finishSettingsProposal(id, chat: chat, outcome: outcome)
    }
    /// Applies what the user approved, on the Mac or the web, with everything the same change in the settings would start or
    /// stop. Returns whether anything changed.
    func applyReviewedSettingsProposal(_ review: SettingsProposalReview) -> Bool {
        let autonomy = state.isCoordinatorAutonomyEnabled, selfHealing = state.autonomySelfHealingMode ?? .off
        let modes = Dictionary(uniqueKeysWithValues: state.projects.map { ($0.id, $0.resolvedAutonomyMode) })
        var changed = state.apply(review)
        if let enabled = review.turnProgressAutoSummary, enabled != turnProgressAutoSummaryEnabled() {
            objectWillChange.send()
            UserDefaults.standard.set(enabled, forKey: TurnProgress.autoSummaryPreferenceKey)
            changed = true
        }
        guard changed else { return false }
        if review.codingWorker != nil || !review.addSharedRoots.isEmpty || !review.removeSharedRoots.isEmpty {
            stopAllCodingWorkers(reason: .permissionRevoked)
        }
        for diff in review.projects {
            if diff.changesAccess {
                resetSSHAddOns(in: diff.projectID)
                for chat in state.chats where chat.projectID == diff.projectID { revokeUserChromeIfNeeded(chat) }
            }
            if diff.changesAccess || diff.codingWorker != nil || diff.clearCodingWorker {
                stopCodingWorkers(forProject: diff.projectID, reason: .permissionRevoked)
            }
        }
        persist()
        if review.semanticMemory != nil || review.projects.contains(where: { $0.memoryScope != nil }) { semanticMemorySettingsChanged() }
        if state.isCoordinatorAutonomyEnabled != autonomy { applyCoordinatorAutonomyTransition(enabled: !autonomy) }
        let healing = state.autonomySelfHealingMode ?? .off
        if healing != selfHealing { applyAutonomySelfHealingTransition(healing) }
        for project in state.projects where modes[project.id] != project.resolvedAutonomyMode {
            applyProjectAutonomyTransition(project.id, project.resolvedAutonomyMode)
        }
        return true
    }
    func rejectSettingsProposal(_ id: String) {
        refreshSettingsProposals()
        let review = settingsProposals.first { $0.id == id }
        let chat = review?.requestingChat(in: state.chats)?.id
        recordUIAction(elementID: UIElementID.settingsProposalDeny, action: .dismiss, category: .approval,
                       frictionSignal: .proposalDenied, projectID: review?.projects.first?.projectID, chatID: chat, targetID: id)
        finishSettingsProposal(id, chat: chat, outcome: .rejected)
    }
    /// Exactly once: the file goes first, and only a proposal whose file is gone continues its chat, so a second click,
    /// a second window or a restart never sends again. The fixed message waits in the chat's queue for the turn boundary;
    /// a running turn is never interrupted. Delivery failures follow the queue's rules (no retry after an uncertain send).
    private func finishSettingsProposal(_ id: String, chat: String?, outcome: SettingsProposalOutcome) {
        let removed = SettingsProposalInbox.remove(id, directory: settingsProposalDirectory)
        refreshSettingsProposals()
        guard removed else {
            error = L10n.text("Не удалось удалить файл предложения настроек; чату ничего не отправлено.",
                              "Could not remove the settings proposal file; nothing was sent to the chat.")
            return
        }
        guard let chat else { return }
        if queueContinuation(chat, text: outcome.message()) {
            AppLog.lifecycle.notice("Settings proposal \(id, privacy: .public) decided; continuation queued for chat \(chat, privacy: .public)")
        } else {
            AppLog.lifecycle.notice("Settings proposal \(id, privacy: .public) decided; chat \(chat, privacy: .public) is unavailable, nothing sent")
        }
    }
    /// A file in a chat's own folder that did not decode or changed nothing was removed unseen: tell that chat once, with the
    /// format, instead of letting it believe the request waits. At most one message per chat in ten minutes, so a chat that
    /// keeps writing broken files cannot loop. The text is fixed (`SettingsProposalOutcome.unusable` or `.alreadyGranted`
    /// for a request the project already satisfies), never the file's.
    private func reportUnusableSettingsProposal(author: String, outcome: SettingsProposalOutcome) {
        guard let chat = SettingsProposalReview.chat(labeled: author, in: state.chats)?.id else { return }
        let now = Date()
        if let last = unusableSettingsProposalReported[chat], now.timeIntervalSince(last) < 600 {
            AppLog.lifecycle.notice("Unusable settings proposal from chat \(chat, privacy: .public) removed; already reported recently")
            return
        }
        unusableSettingsProposalReported[chat] = now
        let queued = queueContinuation(chat, text: outcome.message())
        AppLog.lifecycle.notice("Unusable settings proposal from chat \(chat, privacy: .public) removed (\(String(describing: outcome), privacy: .public)); report queued: \(queued, privacy: .public)")
    }
    static let settingsProposalNoticePrefix = "settings-proposal:"
    static func settingsProposalNoticeID(_ id: String) -> String { settingsProposalNoticePrefix + id }
    /// Pending proposals that have a card in their chat, by chat ID; the others stay global reviews (`globalSettingsProposals`).
    var settingsProposalsByChat: [String: [SettingsProposalReview]] {
        SettingsProposalReview.proposalsByChat(settingsProposals, in: state.chats)
    }
    /// Whether the chat has a card in `settingsProposalsByChat`; only a proposal with this chat's label searches the chats.
    func hasSettingsProposal(for chatID: String) -> Bool {
        guard !settingsProposals.isEmpty, let chat = chat(chatID) else { return false }
        return settingsProposals.contains { review in
            guard let label = review.chat, label == chat.id || label == chat.nativeSession?.nativeID else { return false }
            return review.requestingChat(in: state.chats)?.id == chatID
        }
    }
    /// Proposals without a valid chat: reviewed in the global sheet, as before.
    var globalSettingsProposals: [SettingsProposalReview] { settingsProposals.filter { $0.requestingChat(in: state.chats) == nil } }
    /// The open chat's oldest request card.
    var currentSettingsProposal: SettingsProposalReview? {
        guard let chatID else { return nil }
        return settingsProposals.first { $0.requestingChat(in: state.chats)?.id == chatID }
    }
    /// What each added trusted command does under the external boundary, for the requesting chat's provider and role (or,
    /// without a known author, for every provider with the project's default role). Decided by the adapters' planner input
    /// for the project as it would be after the proposal (`SettingsProposalBoundary`).
    func proposalBoundaryNotes(_ review: SettingsProposalReview) -> [SettingsProposalBoundaryNote] {
        guard review.projects.contains(where: { !$0.addCommands.isEmpty }) else { return [] }
        let chat = review.requestingChat(in: state.chats)
        let connections = chat.map { [$0.nativeSession?.connection].compactMap { $0 } } ?? agentIDs
        let catalog = roleCatalog, shared = sharedRoots
        let permissions: (Project) -> AgentPermissionProfile = { project in
            if let chat, chat.projectID == project.id {
                return chat.permissions(in: project, catalog: catalog, sharedRoots: shared)
            }
            let addOns = Set((project.chatRoleAddOns ?? []).compactMap(RoleAddOn.init(rawValue:)))  // `projectAddOns`, outside the main actor
            return project.chatRole(catalog).profile(for: project, addOns: addOns, sharedRoots: shared, catalog: catalog)
        }
        let kinds = connections.compactMap { connection -> SettingsProposalBoundary.Kind? in
            guard let registration = registration(connection) else { return nil }
            return AgentIntegrationFactory.proposalBoundaryKind(registration.profile, home: registration.home, executable: registration.generationExecutable,
                                                                resources: proposalBoundaryResources, permissions: permissions)
        }
        return SettingsProposalBoundary.notes(review, state: state, kinds: kinds, helper: proposalBoundaryHelper())
    }
    /// The chat a proposal names, when it is one of this app's chats.
    func proposalChatTitle(_ label: String?) -> String? {
        guard let label, !label.isEmpty else { return nil }
        return state.chats.first { $0.nativeSession?.nativeID == label || $0.id == label }?.title
    }
    /// Project defaults for chats and jobs plus the declared extra roots; the agent never changes these.
    func updateProjectRoles(_ id: UUID, chatRole: String?, jobRole: String?, extraRoots: [AgentPermissionProfile.Root]?, cookieSites: [String]?,
                            mcpServers: [String: String]? = nil, chatAddOns: Set<RoleAddOn>? = nil,
                            sandbox: (enabled: Bool, presets: [String], commands: [String])? = nil,
                            keychainItems: [AgentPermissionProfile.KeychainItem]? = nil, developmentEnvFiles: Bool? = nil,
                            allowedDomains: [String]? = nil, proxyCredentials: [AgentPermissionProfile.ProxyCredential]? = nil,
                            sshTargets: [AgentPermissionProfile.SSHTarget]? = nil) {
        guard let index = state.projects.firstIndex(where: { $0.id == id }) else { return }
        let previous = state.projects[index]
        if let developmentEnvFiles { state.projects[index].developmentEnvFiles = developmentEnvFiles ? nil : false }
        if let allowedDomains {
            let domains = AllowedDomainRule.usable(allowedDomains)
            state.projects[index].allowedDomains = domains.isEmpty ? nil : domains
        }
        if let proxyCredentials {
            let creds = ProxyCredentialRule.usable(proxyCredentials)
            state.projects[index].proxyCredentials = creds.isEmpty ? nil : creds
        }
        if let sshTargets {
            let targets = SSHTargetRule.usable(sshTargets)
            state.projects[index].sshTargets = targets.isEmpty ? nil : targets
        }
        if let keychainItems {
            let items = KeychainItemRule.usable(keychainItems)
            state.projects[index].keychainItems = items.isEmpty ? nil : items
        }
        if let sandbox {
            state.projects[index].commandSandbox = sandbox.enabled ? nil : false
            state.projects[index].accessPresets = AccessPresetCatalog.all.map(\.id).filter(sandbox.presets.contains)
            let commands = sandbox.commands.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            state.projects[index].sandboxCommands = commands.isEmpty ? nil : commands
        }
        if let chatAddOns {
            let defaults = RoleAddOn.projectDefaultCases.filter(chatAddOns.contains).map(\.rawValue)
            state.projects[index].chatRoleAddOns = defaults.isEmpty ? nil : defaults
        }
        if let chatRole, let role = roleCatalog.role(chatRole) {
            state.projects[index].chatRoleID = chatRole; state.projects[index].defaultChatAccessMode = role.legacyAccessMode
        }
        if let jobRole, let role = roleCatalog.role(jobRole), role.id != AgentRoleID.fullOperator {
            state.projects[index].jobRoleID = jobRole; state.projects[index].accessMode = role.legacyAccessMode
        }
        if let extraRoots { state.projects[index].extraRoots = extraRoots.filter { $0.path.hasPrefix("/") } }
        if let cookieSites { state.projects[index].cookieSites = cookieSites.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty } }
        if let mcpServers { state.projects[index].mcpServers = mcpServers.isEmpty ? nil : mcpServers }
        state.projects[index].reconcileGrantOrigins(previous: previous, source: "settings")
        resetSSHAddOns(in: id)
        for chat in state.chats where chat.projectID == id { revokeUserChromeIfNeeded(chat) }
        // A worker keeps the permissions it started with, so any change here ends it.
        stopCodingWorkers(forProject: id, reason: .permissionRevoked)
        persist()
    }
    /// Folders for every project that may be applied (`SharedRoots.usable`); empty until the user adds one.
    var sharedRoots: [AgentPermissionProfile.Root] { SharedRoots.usable(state.sharedRoots ?? []) }
    /// Replaces the folders for every project. A refused folder is not stored; the first refusal comes back for the user.
    @discardableResult func updateSharedRoots(_ roots: [AgentPermissionProfile.Root]) -> String? {
        let refused = roots.lazy.compactMap { root in SharedRoots.refusal(root.path).map { $0.message(SharedRoots.canonical(root.path)) } }.first
        let kept = SharedRoots.usable(roots)
        if kept != state.sharedRoots ?? [] {
            state.sharedRoots = kept.isEmpty ? nil : kept
            stopAllCodingWorkers(reason: .permissionRevoked)
            persist()
        }
        return refused
    }
    /// User-configured central backlog hub (`BacklogHub.usable`); nil until configured in Settings → Advanced → Backlog.
    var backlogHub: BacklogHubConfig? { BacklogHub.usable(state.backlogHub) }
    /// Updates or clears the central backlog hub. Returns a localized refusal message without saving when invalid.
    @discardableResult func updateBacklogHub(_ config: BacklogHubConfig?) -> String? {
        guard let config else {
            if state.backlogHub != nil {
                state.backlogHub = nil
                persist()
            }
            return nil
        }
        switch BacklogHub.validate(config) {
        case .success(let valid):
            if state.backlogHub != valid {
                state.backlogHub = valid
                persist()
            }
            return nil
        case .failure(let refusal):
            return refusal.message(SharedRoots.canonical(config.hubPath))
        }
    }
    /// The project's own model and effort for new chats, by agent ID; empty choices follow the app default.
    func updateProjectChatModels(_ id: UUID, _ choices: [String: ModelChoice]) {
        guard let index = state.projects.firstIndex(where: { $0.id == id }) else { return }
        let kept = choices.filter { !$0.value.isEmpty }
        let clearedDefaultAgent = state.projects[index].defaultChatAgent.map { kept[$0] == nil } ?? false
        guard state.projects[index].chatModels ?? [:] != kept || clearedDefaultAgent else { return }
        state.projects[index].chatModels = kept.isEmpty ? nil : kept
        if clearedDefaultAgent { state.projects[index].defaultChatAgent = nil }
        persist()
    }

    var codingWorkerSettings: CodingWorkerSettings {
        state.resolvedCodingWorker
    }

    func resolvedCodingWorker(for project: Project?) -> CodingWorkerSettings {
        guard let override = project?.codingWorker else { return state.resolvedCodingWorker }
        return override.resolved(against: state.resolvedCodingWorker)
    }

    func updateCodingWorkerSettings(_ settings: CodingWorkerSettings) {
        let clamped = settings.clamped
        guard state.resolvedCodingWorker != clamped else { return }
        state.codingWorker = clamped
        stopAllCodingWorkers(reason: .permissionRevoked)
        persist()
    }

    func updateProjectCodingWorker(_ id: UUID, _ override: CodingWorkerOverride?) {
        guard let index = state.projects.firstIndex(where: { $0.id == id }) else { return }
        let normalized = override.flatMap { $0.isEmpty ? nil : $0 }
        guard state.projects[index].codingWorker != normalized else { return }
        state.projects[index].codingWorker = normalized
        stopCodingWorkers(forProject: id, reason: .permissionRevoked)
        persist()
    }

    var visualTaskRoutingSettings: VisualTaskRoutingSettings {
        state.resolvedVisualTaskRouting
    }

    func updateVisualTaskRoutingSettings(_ settings: VisualTaskRoutingSettings) {
        let clamped = settings.clamped
        guard state.resolvedVisualTaskRouting != clamped else { return }
        state.visualTaskRouting = clamped
        persist()
    }
}
