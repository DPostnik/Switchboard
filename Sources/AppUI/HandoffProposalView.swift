import SwiftUI
import AgentContract
import AppCore
import AppTranscript

/// Confirmation card shown in the calling chat when an agent calls `prepare_handoff` (channel 3).
/// Nothing is created or launched until the user clicks Launch; the target chat runs under the target project's
/// permissions and receives a `switchboard-chat:<UUID>` reference back to this parent chat.
struct HandoffProposalCard: View {
    @ObservedObject var model: WorkspaceModel
    let proposal: HandoffProposal
    let remainingCount: Int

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

    init(model: WorkspaceModel, proposal: HandoffProposal, remainingCount: Int) {
        self.model = model
        self.proposal = proposal
        self.remainingCount = remainingCount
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
        let initialAddOns = resolvedStep?.effectiveRoleAddOns ?? targetProject.map(WorkspaceModel.projectAddOns) ?? []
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

    /// Opens the new chat on the last card or when a countdown was configured to follow it;
    /// with more cards queued behind this one, stays so the user can launch the rest in sequence.
    static func shouldOpenChatAfterLaunch(remainingCount: Int, countdownOpensChat: Bool = false) -> Bool {
        countdownOpensChat || remainingCount <= 1
    }

    /// Both Launch buttons start the chat with exactly what the card shows.
    func launch(countdown: HandoffPlanAutoAdvanceCountdown? = nil) async {
        _ = await model.launchHandoffProposal(
            proposal.id,
            projectID: projectID,
            agent: agent,
            roleID: roleID,
            model: selectedModel.isEmpty ? nil : selectedModel,
            effort: selectedEffort.isEmpty ? nil : selectedEffort,
            roleAddOns: hasExplicitAddOns
                ? RoleAddOn.projectDefaultCases.filter(selectedAddOns.contains).map(\.rawValue)
                : nil,
            skipVerifyBuild: model.projectSupportsVerifyBuild(projectID) ? skipVerifyBuild : false,
            title: title,
            prompt: prompt,
            useWorktree: useWorktree,
            openAfterLaunch: Self.shouldOpenChatAfterLaunch(
                remainingCount: remainingCount,
                countdownOpensChat: countdown?.config.openChat == true
            )
        )
    }

    private var launching: Bool { model.launchingHandoffProposalIDs.contains(proposal.id) }

    private var targetProject: Project? {
        model.state.projects.first { $0.id == projectID }
    }

    private var projectOptions: [AppSelectOption<UUID>] {
        var list = model.state.projects.filter { !$0.isRemoved }
        if let current = targetProject, !list.contains(where: { $0.id == current.id }) {
            list.insert(current, at: 0)
        }
        return list.map { project in
            let title = project.isHidden
                ? project.name + L10n.text(" (скрыт)", " (hidden)")
                : project.name
            return AppSelectOption(value: project.id, title: title)
        }
    }

    private var roleOptions: [AppSelectOption<String?>] {
        let defaultName = targetProject?.chatRole(model.roleCatalog).title ?? ""
        let inheritedTitle = defaultName.isEmpty
            ? L10n.text("По умолчанию проекта", "Project default")
            : L10n.text("По умолчанию (\(defaultName))", "Default (\(defaultName))")
        return [AppSelectOption<String?>(value: nil, title: inheritedTitle)]
            + model.roleCatalog.interactive.map { AppSelectOption<String?>(value: $0.id, title: $0.title) }
    }

    private var canLaunch: Bool {
        !launching
            && selectionIssue == nil
            && targetProject != nil
            && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func headerBadge(_ text: String) -> some View {
        Text(text)
            .font(.ui(.caption).weight(.medium))
            .foregroundStyle(AppPalette.accentDeep)
            .padding(.horizontal, .ui(7))
            .padding(.vertical, .ui(2))
            .background(AppPalette.accentWash, in: Capsule())
    }

    private var isHidden: Bool { model.isHandoffProposalHidden(proposal.id) }

    private var compactMetaText: String {
        var parts: [String] = []
        if let projectName = targetProject?.name, !projectName.isEmpty { parts.append(projectName) }
        parts.append(model.handoffProviderName(agent))
        if let pos = proposal.stepPosition, let total = proposal.totalSteps {
            parts.append(L10n.text("Шаг \(pos)/\(total)", "Step \(pos)/\(total)"))
        }
        return parts.joined(separator: " · ")
    }

    private var collapsedCard: some View {
        HStack(spacing: .ui(10)) {
            Image(systemName: proposal.isPlanStep ? "list.number" : "arrow.up.right.square")
                .font(.ui(.callout).weight(.semibold))
                .foregroundStyle(AppPalette.accentDeep)
                .frame(width: .ui(26), height: .ui(26))
                .background(AppPalette.accentWash, in: RoundedRectangle(cornerRadius: 7))

            VStack(alignment: .leading, spacing: .ui(2)) {
                Text(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                     ? L10n.text("Хендофф в новый чат", "Handoff to a new chat")
                     : title)
                    .font(.ui(.callout).weight(.medium))
                    .foregroundStyle(AppPalette.ink)
                    .lineLimit(1)
                HStack(spacing: .ui(6)) {
                    if let countdown = model.handoffPlanCountdown(forProposalID: proposal.id) {
                        Button {
                            model.pauseHandoffPlanAutoAdvance(planID: countdown.planID, reason: .userPaused)
                        } label: {
                            HStack(spacing: .ui(4)) {
                                Image(systemName: "pause.fill").font(.system(size: .ui(8)))
                                Text(L10n.text("\(countdown.remainingSeconds) с", "\(countdown.remainingSeconds)s"))
                                    .font(.ui(.caption).weight(.semibold))
                            }
                            .foregroundStyle(AppPalette.accentDeep)
                            .padding(.horizontal, .ui(7))
                            .padding(.vertical, .ui(1))
                            .background(AppPalette.accentWash, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .pointingHandCursor()
                        .help(L10n.text("Пауза автозапуска", "Pause auto-launch"))
                    }
                    if launching {
                        ProgressView().controlSize(.mini)
                        Text(L10n.text("Запускаю чат…", "Launching chat…"))
                            .font(.ui(.caption))
                            .foregroundStyle(AppPalette.muted)
                            .lineLimit(1)
                    } else {
                        Text(compactMetaText)
                            .font(.ui(.caption))
                            .foregroundStyle(AppPalette.muted)
                            .lineLimit(1)
                    }
                    if proposal.stepPosition == nil && remainingCount > 1 {
                        headerBadge(L10n.text("1 из \(remainingCount)", "1 of \(remainingCount)"))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: .ui(6)) {
                Button {
                    model.setHandoffProposalHidden(proposal.id, hidden: false)
                } label: {
                    HStack(spacing: .ui(4)) {
                        Text(L10n.text("Показать", "Show"))
                        Image(systemName: "chevron.up").font(.ui(.caption2).weight(.semibold))
                    }
                }
                .buttonStyle(AppButtonStyle(compact: true))
                .help(L10n.text("Показать карточку хендоффа", "Show the handoff card"))

                Button(L10n.text("Запустить", "Launch")) {
                    Task { await launch() }
                }
                .buttonStyle(AppButtonStyle(kind: .primary, compact: true))
                .disabled(!canLaunch)
            }
        }
        .padding(.horizontal, .ui(12))
        .padding(.vertical, .ui(8))
        .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(AppPalette.borderStrong, lineWidth: 1))
    }

    var body: some View {
        Group {
            if isHidden {
                collapsedCard
            } else {
                expandedCard
            }
        }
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

    private var expandedCard: some View {
        VStack(alignment: .leading, spacing: .ui(10)) {
            HStack(alignment: .firstTextBaseline, spacing: .ui(8)) {
                Label {
                    Text(proposal.isPlanStep
                         ? L10n.text("Шаг плана хендоффов", "Handoff plan step")
                         : L10n.text("Хендофф в новый чат", "Handoff to a new chat"))
                        .foregroundStyle(AppPalette.ink)
                } icon: {
                    Image(systemName: proposal.isPlanStep ? "list.number" : "arrow.up.right.square")
                        .foregroundStyle(AppPalette.accentDeep)
                }
                .font(.ui(.headline))
                if let pos = proposal.stepPosition, let total = proposal.totalSteps {
                    headerBadge(L10n.text("Шаг \(pos) из \(total)", "Step \(pos) of \(total)"))
                } else if remainingCount > 1 {
                    headerBadge(L10n.text("1 из \(remainingCount)", "1 of \(remainingCount)"))
                }
                headerBadge(model.handoffProviderName(agent))
                    .accessibilityLabel(L10n.text("Агент: ", "Agent: ") + model.handoffProviderName(agent))
                Spacer(minLength: 0)
                Button {
                    model.setHandoffProposalHidden(proposal.id, hidden: true)
                } label: {
                    HStack(spacing: .ui(4)) {
                        Text(L10n.text("Скрыть", "Hide"))
                        Image(systemName: "chevron.down").font(.ui(.caption2).weight(.semibold))
                    }
                }
                .buttonStyle(AppButtonStyle(compact: true))
                .help(L10n.text("Свернуть карточку с экрана — хендофф останется открытым",
                                "Hide the card for now — the handoff stays open"))
            }

            if let planID = proposal.planID, let plan = model.handoffPlan(id: planID) {
                HStack(spacing: .ui(6)) {
                    Text(plan.title)
                        .font(.ui(.caption).weight(.medium))
                        .foregroundStyle(AppPalette.inkSoft)
                        .lineLimit(1)
                    if let docPath = plan.documentPath, !docPath.isEmpty {
                        Text("· \(docPath)")
                            .font(.ui(.caption))
                            .foregroundStyle(AppPalette.muted)
                            .lineLimit(1)
                    }
                }
            }

            if let replacement = proposal.replacementCaption() {
                Text(replacement)
                    .font(.ui(.caption))
                    .foregroundStyle(AppPalette.muted)
                    .lineLimit(1)
                    .help(replacement)
            }

            if let countdown = model.handoffPlanCountdown(forProposalID: proposal.id) {
                VStack(alignment: .leading, spacing: .ui(6)) {
                    HStack(spacing: .ui(6)) {
                        Image(systemName: "timer")
                            .foregroundStyle(AppPalette.accentDeep)
                        Text(L10n.text(
                            "Автозапуск шага \(countdown.nextStepPosition) из \(countdown.totalSteps) через \(countdown.remainingSeconds) с",
                            "Auto-launching step \(countdown.nextStepPosition) of \(countdown.totalSteps) in \(countdown.remainingSeconds)s"
                        ))
                        .font(.ui(.callout).weight(.semibold))
                        .foregroundStyle(AppPalette.ink)
                        Spacer(minLength: 0)
                        Button(L10n.text("Пауза", "Pause")) {
                            model.pauseHandoffPlanAutoAdvance(planID: countdown.planID, reason: .userPaused)
                        }
                        .buttonStyle(AppButtonStyle())
                        Button(L10n.text("Запустить сейчас", "Launch now")) {
                            Task { await launch(countdown: countdown) }
                        }
                        .buttonStyle(AppButtonStyle(kind: .primary))
                        .disabled(!canLaunch)
                    }
                    if let summary = countdown.summary, !summary.isEmpty {
                        Text(L10n.text("Итог шага: ", "Step summary: ") + summary)
                            .font(.ui(.caption))
                            .foregroundStyle(AppPalette.inkSoft)
                            .lineLimit(2)
                    }
                    if let notes = countdown.nextStepNotes, !notes.isEmpty {
                        Text(L10n.text("Заметки: ", "Notes: ") + notes)
                            .font(.ui(.caption))
                            .foregroundStyle(AppPalette.muted)
                            .lineLimit(2)
                    }
                }
                .padding(.horizontal, .ui(10))
                .padding(.vertical, .ui(8))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AppPalette.accentWash, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(AppPalette.accent, lineWidth: 1))
            }

            if !useWorktree, let branch = unmergedWorktreeBranch {
                HStack(spacing: .ui(6)) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(AppPalette.attention)
                    Text(L10n.text(
                        "Предыдущий шаг работал в worktree-ветке `\(branch)`, и её коммиты ещё не слиты в текущий HEAD.",
                        "The previous step ran in worktree branch `\(branch)`, and its commits are not merged into current HEAD."
                    ))
                    .font(.ui(.caption))
                    .foregroundStyle(AppPalette.attentionInk)
                }
                .padding(.horizontal, .ui(8))
                .padding(.vertical, .ui(6))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AppPalette.attentionWash, in: RoundedRectangle(cornerRadius: 8))
            }

            HandoffParallelEditWarning(model: model, observer: model.verificationObserver, projectID: projectID,
                                       sourceChatID: proposal.sourceChatID, useWorktree: $useWorktree)

            // Target project, agent, role, model, and reasoning controls in two compact rows.
            VStack(alignment: .leading, spacing: .ui(6)) {
                HStack(spacing: .ui(8)) {
                    AppSelect(
                        title: L10n.text("Проект", "Project"),
                        selection: $projectID,
                        options: projectOptions
                    )
                    AppSelect(
                        title: L10n.text("Агент", "Agent"),
                        selection: manual($agent),
                        options: model.handoffAgentSelectOptions(keeping: agent)
                    )
                    AppSelect(
                        title: L10n.text("Роль", "Role"),
                        selection: $roleID,
                        options: roleOptions
                    )
                    Spacer(minLength: 0)
                }
                let modelOpts = model.handoffOptions(model.handoffModelOptions(for: agent), keeping: selectedModel,
                                                     title: model.handoffModelTitle(selectedModel, for: agent))
                let defaultModelName = model.handoffModelTitle(model.resolvedDefaultModel(agent, project: projectID), for: agent)
                let modelSelectOptions: [AppSelectOption<String>] = [
                    AppSelectOption(
                        value: "",
                        title: defaultModelName.isEmpty
                            ? L10n.text("По умолчанию проекта", "Project default")
                            : L10n.text("По умолчанию (\(defaultModelName))", "Default (\(defaultModelName))")
                    )
                ] + modelOpts.map { AppSelectOption(value: $0.id, title: $0.title) }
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
                let effortSelectOptions: [AppSelectOption<String>] = [
                    AppSelectOption(
                        value: "",
                        title: defaultEffortName.isEmpty
                            ? L10n.text("По умолчанию", "Default")
                            : L10n.text("По умолчанию (\(defaultEffortName))", "Default (\(defaultEffortName))")
                    )
                ] + effortOpts.map { AppSelectOption(value: $0.id, title: $0.title) }

                HStack(spacing: .ui(8)) {
                    AppSelect(
                        title: L10n.text("Модель", "Model"),
                        selection: manual($selectedModel),
                        options: modelSelectOptions
                    )
                    if !effortOpts.isEmpty {
                        AppSelect(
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
                .foregroundStyle(AppPalette.ink)
                .padding(.horizontal, .ui(8))
                .padding(.vertical, .ui(6))
                .focused($titleFocused)
                .modifier(AppFieldChrome(focused: titleFocused))

            // Bounded height so the card never inflates the split view's minimum height probe.
            TextEditor(text: $prompt)
                .scrollContentBackground(.hidden)
                .font(.ui(.callout))
                .foregroundStyle(AppPalette.ink)
                .padding(.ui(6))
                .frame(height: 124)
                .focused($promptFocused)
                .modifier(AppFieldChrome(focused: promptFocused))

            HStack(alignment: .center, spacing: .ui(12)) {
                Toggle(L10n.text("Отдельная ветка (worktree)", "Separate branch (worktree)"), isOn: $useWorktree)
                    .toggleStyle(.checkbox).pointingHandCursor()
                    .font(.ui(.callout))
                    .foregroundStyle(AppPalette.ink)
                ForEach(RoleAddOn.projectDefaultCases) { addOn in
                    Toggle(isOn: Binding(
                        get: { selectedAddOns.contains(addOn) },
                        set: { enabled in
                            if enabled { selectedAddOns.insert(addOn) } else { selectedAddOns.remove(addOn) }
                            hasExplicitAddOns = true
                        }
                    )) {
                        Label(addOn.title, systemImage: addOn.symbol)
                            .font(.ui(.callout))
                            .foregroundStyle(AppPalette.ink)
                    }
                    .toggleStyle(.checkbox).pointingHandCursor()
                }
                if model.projectSupportsVerifyBuild(projectID) {
                    Toggle(isOn: $skipVerifyBuild) {
                        Label(L10n.text("Без verify build", "Skip verify build"), systemImage: "hammer")
                            .font(.ui(.callout))
                            .foregroundStyle(AppPalette.ink)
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
                        .foregroundStyle(AppPalette.muted)
                }
                Spacer(minLength: 0)
                Button(L10n.text("Отклонить", "Dismiss")) {
                    model.dismissHandoffProposal(proposal.id)
                }
                .buttonStyle(AppButtonStyle())
                .disabled(launching)
                .help(L10n.text("Отклонить и удалить предложение хендоффа",
                                "Decline and remove this handoff proposal"))

                Button(remainingCount > 1
                       ? L10n.text("Запустить", "Launch")
                       : L10n.text("Запустить чат", "Launch chat")) {
                    Task { await launch() }
                }
                .buttonStyle(AppButtonStyle(kind: .primary))
                .disabled(!canLaunch)
            }
        }
        .padding(16)
        .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(AppPalette.borderStrong, lineWidth: 1))
    }
}

/// Warns that other chats already work in the folder this handoff would edit; one click moves it to a worktree.
struct HandoffParallelEditWarning: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var observer: VerificationQueueObserver
    let projectID: UUID
    let sourceChatID: String
    @Binding var useWorktree: Bool

    var body: some View {
        if let conflict = model.handoffParallelEditConflict(projectID: projectID, sourceChatID: sourceChatID, useWorktree: useWorktree) {
            HStack(spacing: .ui(6)) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(AppPalette.attention)
                Text(conflict.localizedWarning())
                    .font(.ui(.caption))
                    .foregroundStyle(AppPalette.attentionInk)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button(L10n.text("Использовать worktree", "Use worktree")) { useWorktree = true }
                    .buttonStyle(AppButtonStyle())
            }
            .padding(.horizontal, .ui(8))
            .padding(.vertical, .ui(6))
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(AppPalette.attentionWash, in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

/// Says why the selected model or effort cannot run; offers to connect an installed agent.
struct HandoffSelectionWarning: View {
    @ObservedObject var model: WorkspaceModel
    let issue: HandoffSuggestedSelectionIssue
    let agent: AgentConnectionID

    var body: some View {
        HStack(spacing: .ui(6)) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(AppPalette.attention)
            Text(issue.localizedDescription)
                .font(.ui(.caption))
                .foregroundStyle(AppPalette.attentionInk)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if case .providerNotConnected = issue {
                Button(L10n.text("Подключить", "Connect")) {
                    Task { await model.connect(agent) }
                }
                .buttonStyle(AppButtonStyle())
                .disabled(model.agentState(agent).connecting)
            }
        }
        .padding(.horizontal, .ui(8))
        .padding(.vertical, .ui(6))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppPalette.attentionWash, in: RoundedRectangle(cornerRadius: 8))
    }
}

extension WorkspaceModel {
    /// Installed agents plus the selected one, so a suggestion for a missing agent stays visible.
    func handoffAgentSelectOptions(keeping selected: AgentConnectionID) -> [AppSelectOption<AgentConnectionID>] {
        let ids = selectableAgentIDs
        return (ids.contains(selected) ? ids : ids + [selected]).map { AppSelectOption(value: $0, title: handoffProviderName($0)) }
    }
}

/// Marks a chat that the Overview coordinator started under the launch mandate.
struct CoordinatorOriginBadge: View {
    /// Only the symbol, for narrow rows.
    var compact = false

    private static var title: String { L10n.text("Координатор", "Coordinator") }
    private static var hint: String { L10n.text("Запущено координатором", "Launched by coordinator") }

    var body: some View {
        Group {
            if compact {
                Image(systemName: "person.2.wave.2").font(.ui(.caption2)).foregroundStyle(.secondary)
            } else {
                Text(Self.title).font(.ui(.caption2).weight(.medium)).foregroundStyle(AppPalette.accentDeep).lineLimit(1).fixedSize()
                    .padding(.horizontal, .ui(5)).padding(.vertical, .ui(1)).background(AppPalette.accentWash, in: Capsule())
            }
        }
        .help(Self.hint).accessibilityLabel(Self.hint)
    }
}

/// Single-row links between a handoff chat and its parent, pinned to the top of the chat pane.
/// A chat with a plan strip links to its parent and steps from `HandoffPlanPopover` instead.
struct HandoffNavigationBar: View {
    @ObservedObject var model: WorkspaceModel
    let chat: Chat

    var body: some View {
        let (parentID, children) = Self.links(model: model, chat: chat)
        if parentID != nil || !children.isEmpty {
            HStack(spacing: .ui(6)) {
                Text(L10n.text("Хендофф:", "Handoff:"))
                    .font(.ui(.caption))
                    .foregroundStyle(AppPalette.muted)
                    .fixedSize()
                // A plan's strip shows it otherwise.
                if chat.isLaunchedByCoordinator, model.handoffPlans(forChat: chat).isEmpty { CoordinatorOriginBadge() }

                if let parentID {
                    if let parent = model.handoffParentChat(for: chat) {
                        chatButton(parent, help: L10n.text("Открыть родительский чат", "Open parent chat")) {
                            Image(systemName: "arrow.turn.up.left")
                                .font(.ui(.caption2).weight(.semibold))
                                .foregroundStyle(AppPalette.accentDeep)
                        }
                    } else {
                        HStack(spacing: .ui(5)) {
                            Image(systemName: "arrow.turn.up.left")
                                .font(.ui(.caption2).weight(.semibold))
                                .foregroundStyle(AppPalette.muted)
                            Text("switchboard-chat:\(parentID)")
                                .font(.ui(.caption))
                                .foregroundStyle(AppPalette.muted)
                                .textSelection(.enabled)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .padding(.horizontal, .ui(8))
                        .padding(.vertical, .ui(3))
                        .background(AppPalette.subtle, in: Capsule())
                        .help("switchboard-chat:\(parentID)")
                    }
                }

                if parentID != nil && !children.isEmpty {
                    Image(systemName: "chevron.right")
                        .font(.ui(.caption2))
                        .foregroundStyle(AppPalette.muted)
                }

                if children.count == 1, let child = children.first {
                    chatButton(child, help: L10n.text("Открыть чат хендоффа", "Open handoff chat")) {
                        Circle()
                            .fill(model.isBusy(threadID: child.id) ? AppPalette.accent : AppPalette.positive)
                            .frame(width: 6, height: 6)
                    }
                } else if !children.isEmpty {
                    childrenMenu(children)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, .ui(24))
            .padding(.vertical, .ui(4))
        }
    }

    /// The links not already in the popover of a plan shown in `chat`.
    static func links(model: WorkspaceModel, chat: Chat) -> (parentID: String?, children: [Chat]) {
        let planIDs = Set(model.handoffPlans(forChat: chat).map { $0.id.lowercased() })
        let children = model.handoffChildChats(for: chat.id).filter { child in
            child.handoffPlanRef.map { !planIDs.contains($0.planID.lowercased()) } ?? true
        }
        return (planIDs.isEmpty ? chat.handoffParentChatID : nil, children)
    }

    private func chatButton(_ target: Chat, help: String, @ViewBuilder icon: () -> some View) -> some View {
        let label = model.handoffChatLabel(target)
        return Button {
            Task { await model.openChat(target) }
        } label: {
            HStack(spacing: .ui(5)) {
                icon()
                Text(label)
                    .font(.ui(.caption).weight(.medium))
                    .foregroundStyle(AppPalette.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, .ui(8))
            .padding(.vertical, .ui(3))
            .background(AppPalette.subtle, in: Capsule())
        }
        .buttonStyle(.plain)
        .pointingHandCursor()
        .help("\(help): \(label)")
    }

    private func childrenMenu(_ children: [Chat]) -> some View {
        Menu {
            ForEach(children) { child in
                Button {
                    Task { await model.openChat(child) }
                } label: {
                    Label(model.handoffChatLabel(child),
                          systemImage: model.isBusy(threadID: child.id) ? "play.circle.fill" : "bubble.left")
                }
            }
        } label: {
            HStack(spacing: .ui(5)) {
                Text(L10n.text("Хендоффы (\(children.count))", "Handoffs (\(children.count))"))
                    .font(.ui(.caption).weight(.medium))
                    .foregroundStyle(AppPalette.ink)
                Image(systemName: "chevron.down")
                    .font(.ui(.caption2))
                    .foregroundStyle(AppPalette.muted)
            }
            .padding(.horizontal, .ui(8))
            .padding(.vertical, .ui(3))
            .background(AppPalette.subtle, in: Capsule())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().pointingHandCursor()
        .help(L10n.text("Открыть чат хендоффа", "Open handoff chat"))
    }
}

extension WorkspaceModel {
    /// `project: title`, or the title alone when the project is gone.
    func handoffChatLabel(_ chat: Chat) -> String {
        project(chat.projectID).map { "\($0.name): \(chat.title)" } ?? chat.title
    }
}
