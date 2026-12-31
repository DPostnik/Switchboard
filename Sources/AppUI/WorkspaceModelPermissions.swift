import Foundation
import AgentContract
import AppCore

/// The role of a plan step or card as it is now in its project, with what an approval of the step signs.
struct HandoffStepRole {
    let role: AgentRole
    /// The project role that `role` narrows; nil unless `role` is `autonomyNoSecrets`.
    let baseRoleID: String?
    /// `role` resolved for the project.
    let profile: AgentPermissionProfile
    var profileDigest: String {
        baseRoleID.map { HandoffPlanAutoAdvance.roleProfileDigest(for: role, baseRoleID: $0, profile: profile) }
            ?? HandoffPlanAutoAdvance.roleProfileDigest(for: role)
    }
    var isUnrestricted: Bool { role.id == AgentRoleID.fullOperator || role.profile.effective.isUnrestricted }
    /// The approved step grants other rights now.
    func drifted(from approved: HandoffPlanApprovedStep) -> Bool {
        approved.effectiveRoleID != role.id || approved.baseRoleID != baseRoleID
            || HandoffPlanAutoAdvance.roleProfileDrifted(approved, current: profileDigest)
    }
}

extension WorkspaceModel {
    /// `roleID` nil is the project's own role; `roleAddOns` nil are the project's own add-ons.
    func handoffStepRole(_ roleID: String?, in project: Project, roleAddOns: [String]? = nil) -> HandoffStepRole {
        let role = roleID.flatMap { roleCatalog.role($0) } ?? project.chatRole(roleCatalog)
        let addOns = roleAddOns.map { Set($0.compactMap(RoleAddOn.init(rawValue:))) } ?? Self.projectAddOns(project)
        return HandoffStepRole(role: role, baseRoleID: role.id == AgentRoleID.autonomyNoSecrets ? project.chatRole(roleCatalog).id : nil,
                               profile: role.profile(for: project, addOns: addOns, sharedRoots: sharedRoots, catalog: roleCatalog))
    }

    /// The role as `agent` runs it: an agent that enforces audit roles (Antigravity) runs Routine operator as written,
    /// so its ledger rows and labels are not audit. Without a descriptor the role stays as written.
    func runningProfile(_ profile: AgentPermissionProfile, agent: AgentConnectionID?) -> AgentPermissionProfile {
        agentState(agent).descriptor?.permissions.running(profile) ?? profile
    }

    /// Observe saved policy without answering a provider request. A matching app grant cannot override
    /// a mandatory provider approval or establish authority for a different working directory.
    func commandAssessment(for action: PendingAction) -> AgentCommandPolicy.Assessment? {
        guard let command = action.interaction.command,
              let cwd = action.interaction.workingDirectory, cwd.hasPrefix("/"),
              let chat = chat(action.threadID),
              let project = state.projects.first(where: { $0.id == chat.projectID }),
              URL(fileURLWithPath: cwd).standardizedFileURL.path == URL(fileURLWithPath: project.path).standardizedFileURL.path,
              let support = agentState(action.interaction.session.connection).descriptor?.permissions else { return nil }
        let profile = chat.permissions(in: project, catalog: roleCatalog, sharedRoots: sharedRoots)
        return AgentCommandPolicy(profile).assessInvocation(command: command, support: support)
    }

    func permissionExplanation(for action: PendingAction, language: AppLanguage = L10n.language) -> String? {
        if let command = action.interaction.command,
           let chat = chat(action.threadID),
           let project = state.projects.first(where: { $0.id == chat.projectID }) {
            let role = chat.resolvedRole(in: project, catalog: roleCatalog)
            let profile = chat.permissions(in: project, catalog: roleCatalog, sharedRoots: sharedRoots)
            let cwd = action.interaction.workingDirectory, temporary = action.interaction.approvalMetadata?.sessionTemporaryRoot
            // An agent that asks about `$TMPDIR` (Antigravity) still reports the folder: without it the rule matches.
            if let hit = AgentCommandPolicy.askListHit(command: command, profile: profile, cwd: cwd, temporaryRoot: temporary)
                ?? AgentCommandPolicy.askListHit(command: command, profile: profile, cwd: cwd) {
                let roleTitle = role.title(language: language)
                if hit.fragment != hit.pattern {
                    return L10n.text(
                        "Команда содержит «\(hit.fragment)»: правило «\(hit.pattern)» из списка подтверждений роли «\(roleTitle)». Полная команда — в «Деталях запроса».",
                        "This command includes “\(hit.fragment)”, which matches “\(hit.pattern)” in the “\(roleTitle)” role's approval list. See Request details for the full command.",
                        language: language
                    )
                }
                return L10n.text(
                    "Команда содержит «\(hit.pattern)» из списка подтверждений роли «\(roleTitle)». Полная команда — в «Деталях запроса».",
                    "This command includes “\(hit.pattern)” from the “\(roleTitle)” role's approval list. See Request details for the full command.",
                    language: language
                )
            }
        }
        if let assessment = commandAssessment(for: action), !assessment.ruleIDs.isEmpty {
            switch assessment.decision {
            case .unsupportedGrant:
                return L10n.text("Запуск содержит команду из разрешений проекта, но этот провайдер не поддерживает такие разрешения для отдельного чата. Требуется подтверждение провайдера.",
                                 "This invocation contains a command from the project's grants, but this provider cannot apply those grants to an individual chat. Provider approval is required.",
                                 language: language)
            case .providerApprovalRequired, .granted:
                return L10n.text("Запуск содержит команду из разрешений проекта. Провайдер запросил отдельное подтверждение выполнения.",
                                 "This invocation contains a command from the project's grants. The provider requested separate execution approval.",
                                 language: language)
            case .notGranted: break
            }
        }
        if action.interaction.origin == .tool {
            return L10n.text("Запрос получен от инструмента. Подключение инструмента не заменяет подтверждение конкретной операции.",
                             "This request came from a tool. Connecting a tool does not replace approval for a specific operation.",
                             language: language)
        }
        return nil
    }

    /// One event per newly queued interaction, shared by all adapters. No prompt text or answers are persisted.
    func recordPresentedInteraction(_ action: PendingAction) {
        guard let chat = chat(action.threadID),
              let project = state.projects.first(where: { $0.id == chat.projectID }) else { return }
        let role = chat.resolvedRole(in: project, catalog: roleCatalog)
        let run = jobLedger.runs.first { $0.threadID == chat.id && $0.status.active }?.id
        let connection = action.interaction.session.connection
        let record = AgentCapabilityRecord(tool: "interaction", capability: .other, decision: .asked,
            turn: action.interaction.turn, requestID: action.interaction.auditRequestID ?? action.id, source: action.interaction.auditSource,
            stage: .presented, ruleID: commandAssessment(for: action)?.ruleIDs.first)
        let decision = CapabilityDecision(chatID: chat.id, runID: run, projectID: project.id, roleID: role.id,
            agent: profile(connection)?.engine.rawValue ?? connection.agent.rawValue, record: record,
            audit: runningProfile(role.profile, agent: connection).audit)
        Task { [capabilityLedger] in await capabilityLedger.record(decision) }
    }
}
