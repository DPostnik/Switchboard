import SwiftUI
import AgentContract
import ContextCore
import ContextTranscript

/// Confirmation card shown in the calling chat when an agent calls `prepare_handoff` (channel 3).
/// Nothing is created or launched until the user clicks Launch; the target chat runs under the target project's
/// permissions and receives a `switchboard-chat:<UUID>` reference back to this parent chat.
struct HandoffProposalCard: View {
    @ObservedObject var model: DeskModel
    let proposal: HandoffProposal
    let remainingCount: Int
    /// False on Overview: the new chat appears in its project's tile.
    let opensChat: Bool

    @State private var projectID: UUID
    @State private var agent: AgentConnectionID
    /// nil inherits the target project's default role.
    @State private var roleID: String?
    /// "" inherits the target project's default model.
    @State private var selectedModel: String
    /// "" inherits the target project's default reasoning effort.
    @State private var selectedEffort: String
    /// A manual agent, model or effort choice wins over the suggestion from then on.
    @State private var userEditedSelection = false
    @State private var selectedAddOns: Set<RoleAddOn>
    @State private var hasExplicitAddOns: Bool
    @State private var skipVerifyBuild: Bool
    @State private var title: String
    @State private var prompt: String
    @State private var useWorktree: Bool
    @State private var unmergedWorktreeBranch: String?
    @FocusState private var titleFocused: Bool
    @FocusState private var promptFocused: Bool

    init(model: DeskModel, proposal: HandoffProposal, remainingCount: Int, opensChat: Bool = true) {
        self.model = model
        self.proposal = proposal
        self.remainingCount = remainingCount
        self.opensChat = opensChat
        let targetProject = model.state.projects.first { $0.id == proposal.targetProjectID && !$0.isRemoved }
        let approvedStep: HandoffPlanApprovedStep? = {
            guard let planID = proposal.planID, let stepID = proposal.stepID else { return nil }
            let control = model.handoffPlanControl(for: planID)
            return control.approvedSteps[stepID.lowercased()] ?? control.approvedSteps[stepID]
        }()
        let resolvedStep: ResolvedHandoffStepConfig? = {
            guard let planID = proposal.planID, let stepID = proposal.stepID,
                  let plan = model.handoffPlan(id: planID),
                  let step = plan.step(id: stepID) else { return nil }
            return model.resolvedHandoffStepConfig(for: step, control: model.handoffPlanControl(for: planID))
        }()
        let selection = model.resolvedHandoffProposalSelection(for: proposal)
        let initialAddOns = resolvedStep?.effectiveRoleAddOns ?? targetProject.map(DeskModel.projectAddOns) ?? []
        _projectID = State(initialValue: proposal.targetProjectID)
        _agent = State(initialValue: selection.agent)
        _roleID = State(initialValue: approvedStep?.roleID)
        _selectedModel = State(initialValue: selection.model ?? "")
        _selectedEffort = State(initialValue: selection.effort ?? "")
        _selectedAddOns = State(initialValue: initialAddOns)
        _hasExplicitAddOns = State(initialValue: resolvedStep?.roleAddOns != nil)
        _skipVerifyBuild = State(initialValue: resolvedStep?.skipVerifyBuild ?? false)
        _title = State(initialValue: proposal.title)
        _prompt = State(initialValue: proposal.prompt)
        _useWorktree = State(initialValue: proposal.wantsWorktree)
    }

    private func reconcileModelSelection() {
        let modelOpts = model.handoffModelOptions(for: agent)
        if !selectedModel.isEmpty && !modelOpts.contains(where: { $0.id == selectedModel }) {
            selectedModel = ""
        }
        let effortOpts = model.handoffEffortOptions(
            for: agent,
            model: selectedModel.isEmpty ? nil : selectedModel,
            project: projectID
        )
        if !selectedEffort.isEmpty && !effortOpts.contains(where: { $0.id == selectedEffort }) {
            selectedEffort = ""
        }
    }

    private var resolvedSelection: ResolvedHandoffSelection {
        model.resolvedHandoffProposalSelection(for: proposal, project: projectID)
    }

    private func apply(_ selection: ResolvedHandoffSelection) {
        guard !userEditedSelection else { return }
        agent = selection.agent
        selectedModel = selection.model ?? ""
        selectedEffort = selection.effort ?? ""
    }

    /// Why the current choice cannot launch. A manual choice drops the suggestion's problem and is checked by itself.
    private var selectionIssue: HandoffSuggestedSelectionIssue? {
        guard userEditedSelection else { return resolvedSelection.issue }
        guard !selectedModel.isEmpty || !selectedEffort.isEmpty else { return nil }
        return model.handoffSelectionIssue(agent: agent, model: selectedModel.isEmpty ? nil : selectedModel,
                                           effort: selectedEffort.isEmpty ? nil : selectedEffort, project: projectID,
                                           allowsConnectOnLaunch: true)
    }

    /// Marks the choice as manual, then drops the model or effort that the new choice does not have.
    private func manual<Value>(_ value: Binding<Value>, reconciles: Bool = true) -> Binding<Value> {
        Binding(get: { value.wrappedValue }, set: { next in
            userEditedSelection = true
            value.wrappedValue = next
            if reconciles { reconcileModelSelection() }
        })
    }

    private var launching: Bool { model.launchingHandoffProposalIDs.contains(proposal.id) }

    private var targetProject: Project? {
        model.state.projects.first { $0.id == projectID }
    }

    private var projectOptions: [DeskSelectOption<UUID>] {
        var list = model.state.projects.filter { !$0.isRemoved }
        if let current = targetProject, !list.contains(where: { $0.id == current.id }) {
            list.insert(current, at: 0)
        }
        return list.map { project in
            let title = project.isHidden
                ? project.name + L10n.text(" (скрыт)", " (hidden)")
                : project.name
            return DeskSelectOption(value: project.id, title: title)
        }
    }

    private var roleOptions: [DeskSelectOption<String?>] {
        let defaultName = targetProject?.chatRole(model.roleCatalog).title ?? ""
        let inheritedTitle = defaultName.isEmpty
            ? L10n.text("По умолчанию проекта", "Project default")
            : L10n.text("По умолчанию (\(defaultName))", "Default (\(defaultName))")
        return [DeskSelectOption<String?>(value: nil, title: inheritedTitle)]
            + model.roleCatalog.interactive.map { DeskSelectOption<String?>(value: $0.id, title: $0.title) }
    }

    private var canLaunch: Bool {
        !launching
            && selectionIssue == nil
            && targetProject != nil
            && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: .ui(10)) {
            HStack(alignment: .firstTextBaseline, spacing: .ui(8)) {
                Label {
                    Text(proposal.isPlanStep
                         ? L10n.text("Шаг плана хендоффов", "Handoff plan step")
                         : L10n.text("Хендофф в новый чат", "Handoff to a new chat"))
                        .foregroundStyle(DeskPalette.ink)
                } icon: {
                    Image(systemName: proposal.isPlanStep ? "list.number" : "arrow.up.right.square")
                        .foregroundStyle(DeskPalette.accentDeep)
                }
                .font(.ui(.headline))
                if let pos = proposal.stepPosition, let total = proposal.totalSteps {
                    Text(L10n.text("Шаг \(pos) из \(total)", "Step \(pos) of \(total)"))
                        .font(.ui(.caption).weight(.medium))
                        .foregroundStyle(DeskPalette.accentDeep)
                        .padding(.horizontal, .ui(7))
                        .padding(.vertical, .ui(2))
                        .background(DeskPalette.accentWash, in: Capsule())
                } else if remainingCount > 1 {
                    Text(L10n.text("1 из \(remainingCount)", "1 of \(remainingCount)"))
                        .font(.ui(.caption).weight(.medium))
                        .foregroundStyle(DeskPalette.accentDeep)
                        .padding(.horizontal, .ui(7))
                        .padding(.vertical, .ui(2))
                        .background(DeskPalette.accentWash, in: Capsule())
                }
                Spacer(minLength: 0)
            }

            if let planID = proposal.planID, let plan = model.handoffPlan(id: planID) {
                HStack(spacing: .ui(6)) {
                    Text(plan.title)
                        .font(.ui(.caption).weight(.medium))
                        .foregroundStyle(DeskPalette.inkSoft)
                        .lineLimit(1)
                    if let docPath = plan.documentPath, !docPath.isEmpty {
                        Text("· \(docPath)")
                            .font(.ui(.caption))
                            .foregroundStyle(DeskPalette.muted)
                            .lineLimit(1)
                    }
                }
            }

            if let countdown = model.handoffPlanCountdown(forProposalID: proposal.id) {
                VStack(alignment: .leading, spacing: .ui(6)) {
                    HStack(spacing: .ui(6)) {
                        Image(systemName: "timer")
                            .foregroundStyle(DeskPalette.accentDeep)
                        Text(L10n.text(
                            "Автозапуск шага \(countdown.nextStepPosition) из \(countdown.totalSteps) через \(countdown.remainingSeconds) с",
                            "Auto-launching step \(countdown.nextStepPosition) of \(countdown.totalSteps) in \(countdown.remainingSeconds)s"
                        ))
                        .font(.ui(.callout).weight(.semibold))
                        .foregroundStyle(DeskPalette.ink)
                        Spacer(minLength: 0)
                        Button(L10n.text("Пауза", "Pause")) {
                            model.pauseHandoffPlanAutoAdvance(planID: countdown.planID, reason: .userPaused)
                        }
                        .buttonStyle(DeskButtonStyle())
                        Button(L10n.text("Запустить сейчас", "Launch now")) {
                            let openAfter = countdown.config.openChat || remainingCount <= 1
                            Task {
                                _ = await model.launchHandoffProposal(
                                    proposal.id,
                                    projectID: projectID,
                                    agent: agent,
                                    roleID: roleID,
                                    model: selectedModel.isEmpty ? nil : selectedModel,
                                    effort: selectedEffort.isEmpty ? nil : selectedEffort,
                                    title: title,
                                    prompt: prompt,
                                    useWorktree: useWorktree,
                                    openAfterLaunch: openAfter
                                )
                            }
                        }
                        .buttonStyle(DeskButtonStyle(kind: .primary))
                        .disabled(!canLaunch)
                    }
                    if let summary = countdown.summary, !summary.isEmpty {
                        Text(L10n.text("Итог шага: ", "Step summary: ") + summary)
                            .font(.ui(.caption))
                            .foregroundStyle(DeskPalette.inkSoft)
                            .lineLimit(2)
                    }
                    if let notes = countdown.nextStepNotes, !notes.isEmpty {
                        Text(L10n.text("Заметки: ", "Notes: ") + notes)
                            .font(.ui(.caption))
                            .foregroundStyle(DeskPalette.muted)
                            .lineLimit(2)
                    }
                }
                .padding(.horizontal, .ui(10))
                .padding(.vertical, .ui(8))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(DeskPalette.accentWash, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DeskPalette.accent, lineWidth: 1))
            }

            if !useWorktree, let branch = unmergedWorktreeBranch {
                HStack(spacing: .ui(6)) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(DeskPalette.attention)
                    Text(L10n.text(
                        "Предыдущий шаг работал в worktree-ветке `\(branch)`, и её коммиты ещё не слиты в текущий HEAD.",
                        "The previous step ran in worktree branch `\(branch)`, and its commits are not merged into current HEAD."
                    ))
                    .font(.ui(.caption))
                    .foregroundStyle(DeskPalette.attentionInk)
                }
                .padding(.horizontal, .ui(8))
                .padding(.vertical, .ui(6))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(DeskPalette.attentionWash, in: RoundedRectangle(cornerRadius: 8))
            }

            // Target project, agent, role, model, and reasoning controls in two compact rows.
            VStack(alignment: .leading, spacing: .ui(6)) {
                HStack(spacing: .ui(8)) {
                    DeskSelect(
                        title: L10n.text("Проект", "Project"),
                        selection: $projectID,
                        options: projectOptions
                    )
                    DeskSelect(
                        title: L10n.text("Агент", "Agent"),
                        selection: manual($agent),
                        options: model.handoffAgentSelectOptions(keeping: agent)
                    )
                    DeskSelect(
                        title: L10n.text("Роль", "Role"),
                        selection: $roleID,
                        options: roleOptions
                    )
                    Spacer(minLength: 0)
                }
                let modelOpts = model.handoffOptions(model.handoffModelOptions(for: agent), keeping: selectedModel,
                                                     title: model.handoffModelTitle(selectedModel, for: agent))
                let defaultModelName = model.handoffModelTitle(model.resolvedDefaultModel(agent, project: projectID), for: agent)
                let modelSelectOptions: [DeskSelectOption<String>] = [
                    DeskSelectOption(
                        value: "",
                        title: defaultModelName.isEmpty
                            ? L10n.text("По умолчанию проекта", "Project default")
                            : L10n.text("По умолчанию (\(defaultModelName))", "Default (\(defaultModelName))")
                    )
                ] + modelOpts.map { DeskSelectOption(value: $0.id, title: $0.title) }
                let effortOpts = model.handoffOptions(
                    model.handoffEffortOptions(for: agent, model: selectedModel.isEmpty ? nil : selectedModel, project: projectID),
                    keeping: selectedEffort, title: model.handoffEffortTitle(selectedEffort, for: agent)
                )
                let defaultEffortName = model.handoffEffortTitle(
                    model.resolveValidatedHandoffModelAndEffort(
                        agent: agent,
                        model: selectedModel.isEmpty ? nil : selectedModel,
                        effort: nil,
                        project: projectID
                    ).effort,
                    for: agent
                )
                let effortSelectOptions: [DeskSelectOption<String>] = [
                    DeskSelectOption(
                        value: "",
                        title: defaultEffortName.isEmpty
                            ? L10n.text("По умолчанию", "Default")
                            : L10n.text("По умолчанию (\(defaultEffortName))", "Default (\(defaultEffortName))")
                    )
                ] + effortOpts.map { DeskSelectOption(value: $0.id, title: $0.title) }

                HStack(spacing: .ui(8)) {
                    DeskSelect(
                        title: L10n.text("Модель", "Model"),
                        selection: manual($selectedModel),
                        options: modelSelectOptions
                    )
                    if !effortOpts.isEmpty {
                        DeskSelect(
                            title: L10n.text("Рассуждение", "Reasoning"),
                            selection: manual($selectedEffort, reconciles: false),
                            options: effortSelectOptions
                        )
                    }
                    Spacer(minLength: 0)
                }
            }
            .onChange(of: projectID) { _, _ in if userEditedSelection { reconcileModelSelection() } }
            .onChange(of: resolvedSelection) { _, selection in apply(selection) }

            if let issue = selectionIssue {
                HandoffSelectionWarning(model: model, issue: issue, agent: agent)
            }

            TextField(L10n.text("Заголовок нового чата", "New chat title"), text: $title)
                .textFieldStyle(.plain)
                .font(.ui(.callout).weight(.medium))
                .foregroundStyle(DeskPalette.ink)
                .padding(.horizontal, .ui(8))
                .padding(.vertical, .ui(6))
                .focused($titleFocused)
                .modifier(DeskFieldChrome(focused: titleFocused))

            // Bounded height so the card never inflates the split view's minimum height probe.
            TextEditor(text: $prompt)
                .scrollContentBackground(.hidden)
                .font(.ui(.callout))
                .foregroundStyle(DeskPalette.ink)
                .padding(.ui(6))
                .frame(height: 124)
                .focused($promptFocused)
                .modifier(DeskFieldChrome(focused: promptFocused))

            HStack(alignment: .center, spacing: .ui(12)) {
                Toggle(L10n.text("Отдельная ветка (worktree)", "Separate branch (worktree)"), isOn: $useWorktree)
                    .toggleStyle(.checkbox).pointingHandCursor()
                    .font(.ui(.callout))
                    .foregroundStyle(DeskPalette.ink)
                ForEach(RoleAddOn.allCases) { addOn in
                    Toggle(isOn: Binding(
                        get: { selectedAddOns.contains(addOn) },
                        set: { enabled in
                            if enabled { selectedAddOns.insert(addOn) } else { selectedAddOns.remove(addOn) }
                            hasExplicitAddOns = true
                        }
                    )) {
                        Label(addOn.title, systemImage: addOn.symbol)
                            .font(.ui(.callout))
                            .foregroundStyle(DeskPalette.ink)
                    }
                    .toggleStyle(.checkbox).pointingHandCursor()
                }
                if model.projectSupportsVerifyBuild(projectID) {
                    Toggle(isOn: $skipVerifyBuild) {
                        Label(L10n.text("Без verify build", "Skip verify build"), systemImage: "hammer")
                            .font(.ui(.callout))
                            .foregroundStyle(DeskPalette.ink)
                    }
                    .toggleStyle(.checkbox).pointingHandCursor()
                    .help(L10n.text("Разрешить коммит и пуш без проверки сборки (verify-project.py) в запущенном чате.",
                                    "Allow committing and pushing without verify build (verify-project.py) in the launched chat."))
                }
                Spacer(minLength: 0)
            }

            HStack(spacing: .ui(8)) {
                if launching {
                    ProgressView().controlSize(.small)
                    Text(L10n.text("Запускаю чат…", "Launching chat…"))
                        .font(.ui(.caption))
                        .foregroundStyle(DeskPalette.muted)
                }
                Spacer(minLength: 0)
                Button(L10n.text("Отклонить", "Dismiss")) {
                    model.dismissHandoffProposal(proposal.id)
                }
                .buttonStyle(DeskButtonStyle())
                .disabled(launching)

                Button(remainingCount > 1
                       ? L10n.text("Запустить", "Launch")
                       : L10n.text("Запустить чат", "Launch chat")) {
                    let openAfter = opensChat && remainingCount <= 1
                    Task {
                        _ = await model.launchHandoffProposal(
                            proposal.id,
                            projectID: projectID,
                            agent: agent,
                            roleID: roleID,
                            model: selectedModel.isEmpty ? nil : selectedModel,
                            effort: selectedEffort.isEmpty ? nil : selectedEffort,
                            roleAddOns: hasExplicitAddOns
                                ? RoleAddOn.allCases.filter(selectedAddOns.contains).map(\.rawValue)
                                : nil,
                            skipVerifyBuild: model.projectSupportsVerifyBuild(projectID) ? skipVerifyBuild : false,
                            title: title,
                            prompt: prompt,
                            useWorktree: useWorktree,
                            openAfterLaunch: openAfter
                        )
                    }
                }
                .buttonStyle(DeskButtonStyle(kind: .primary))
                .disabled(!canLaunch)
            }
        }
        .padding(16)
        .background(DeskPalette.surface, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(DeskPalette.borderStrong, lineWidth: 1))
        .task(id: "\(proposal.id):\(projectID.uuidString):\(useWorktree)") {
            guard !useWorktree,
                  let planID = proposal.planID,
                  let stepID = proposal.stepID,
                  let plan = model.handoffPlan(id: planID),
                  let targetProject else {
                unmergedWorktreeBranch = nil
                return
            }
            let info = await model.previousWorktreeInfoForPlanStep(plan: plan, stepID: stepID, targetProject: targetProject)
            unmergedWorktreeBranch = info.unmergedIntoHead ? info.branch : nil
        }
    }
}

/// Says why the selected model or effort cannot run; offers to connect an installed agent.
struct HandoffSelectionWarning: View {
    @ObservedObject var model: DeskModel
    let issue: HandoffSuggestedSelectionIssue
    let agent: AgentConnectionID

    var body: some View {
        HStack(spacing: .ui(6)) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(DeskPalette.attention)
            Text(issue.localizedDescription)
                .font(.ui(.caption))
                .foregroundStyle(DeskPalette.attentionInk)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if case .providerNotConnected = issue {
                Button(L10n.text("Подключить", "Connect")) {
                    Task { await model.connect(agent) }
                }
                .buttonStyle(DeskButtonStyle())
                .disabled(model.agentState(agent).connecting)
            }
        }
        .padding(.horizontal, .ui(8))
        .padding(.vertical, .ui(6))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DeskPalette.attentionWash, in: RoundedRectangle(cornerRadius: 8))
    }
}

extension DeskModel {
    /// Installed agents plus the selected one, so a suggestion for a missing agent stays visible.
    func handoffAgentSelectOptions(keeping selected: AgentConnectionID) -> [DeskSelectOption<AgentConnectionID>] {
        let ids = selectableAgentIDs
        return (ids.contains(selected) ? ids : ids + [selected]).map { DeskSelectOption(value: $0, title: handoffProviderName($0)) }
    }
}

/// Unified single-row handoff navigation bar pinned to the top of the chat pane.
/// Uses identical vertical/horizontal geometry and chip styling for parent and child links
/// so jumping back and forth between a parent chat and a launched handoff keeps the click target in one place.
struct HandoffNavigationBar: View {
    @ObservedObject var model: DeskModel
    let chat: Chat

    var body: some View {
        let parentID = chat.handoffParentChatID
        let children = model.handoffChildChats(for: chat.id)
        if parentID != nil || !children.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: .ui(6)) {
                    Text(L10n.text("Хендофф:", "Handoff:"))
                        .font(.ui(.caption))
                        .foregroundStyle(DeskPalette.muted)

                    if let parentID {
                        let parent = model.handoffParentChat(for: chat)
                        let parentProject = parent.flatMap { model.project($0.projectID)?.name }
                        if let parent {
                            Button {
                                Task { await model.openChat(parent) }
                            } label: {
                                let label = parentProject.map { "\($0): \(parent.title)" } ?? parent.title
                                HStack(spacing: .ui(5)) {
                                    Image(systemName: "arrow.turn.up.left")
                                        .font(.ui(.caption2).weight(.semibold))
                                        .foregroundStyle(DeskPalette.accentDeep)
                                    Text(label)
                                        .font(.ui(.caption).weight(.medium))
                                        .foregroundStyle(DeskPalette.ink)
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, .ui(8))
                                .padding(.vertical, .ui(3))
                                .background(DeskPalette.subtle, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .pointingHandCursor()
                            .help(L10n.text("Открыть родительский чат", "Open parent chat"))
                        } else {
                            HStack(spacing: .ui(5)) {
                                Image(systemName: "arrow.turn.up.left")
                                    .font(.ui(.caption2).weight(.semibold))
                                    .foregroundStyle(DeskPalette.muted)
                                Text("switchboard-chat:\(parentID)")
                                    .font(.ui(.caption))
                                    .foregroundStyle(DeskPalette.muted)
                                    .textSelection(.enabled)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, .ui(8))
                            .padding(.vertical, .ui(3))
                            .background(DeskPalette.subtle, in: Capsule())
                        }
                    }

                    if parentID != nil && !children.isEmpty {
                        Image(systemName: "chevron.right")
                            .font(.ui(.caption2))
                            .foregroundStyle(DeskPalette.muted)
                    }

                    ForEach(children) { child in
                        let projectName = model.project(child.projectID)?.name
                        let busy = model.isBusy(threadID: child.id)
                        Button {
                            Task { await model.openChat(child) }
                        } label: {
                            HStack(spacing: .ui(5)) {
                                Circle()
                                    .fill(busy ? DeskPalette.accent : DeskPalette.positive)
                                    .frame(width: 6, height: 6)
                                Text(projectName.map { "\($0): \(child.title)" } ?? child.title)
                                    .font(.ui(.caption).weight(.medium))
                                    .foregroundStyle(DeskPalette.ink)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, .ui(8))
                            .padding(.vertical, .ui(3))
                            .background(DeskPalette.subtle, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .pointingHandCursor()
                        .help(L10n.text("Открыть чат хендоффа", "Open handoff chat"))
                    }
                }
                .padding(.horizontal, .ui(24))
                .padding(.vertical, .ui(4))
            }
        }
    }
}
