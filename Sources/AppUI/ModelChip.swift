import AgentContract
import SwiftUI
import AppCore
import AppTranscript

/// One composer trigger for the model and reasoning effort; clicking opens the unified popover with
/// provider switching (for new chats), model list, reasoning effort, chat role, subagents and defaults.
///
/// Claude: the CLI performs no model discovery, so the model list is a catalog of suggestions over
/// the same configured model string; an identifier outside the catalog can still be entered and is
/// preserved verbatim. A model the pinned Claude Code build does not describe is listed but not
/// selectable: the CLI rejects it before any turn runs.
///
/// Codex: current and previous models from the server, plus "Auto"; efforts come from the selected model.
///
/// Gemini (session models): the models its sessions report (the last list is remembered for new chats), plus "Auto"
/// for the agent's own default; a reasoning level only when the model lists one.
///
/// With `coordinator` it chooses for the Overview coordinator instead of the open chat: only provider, model and level.
struct ModelChip: View {
    @ObservedObject var model: WorkspaceModel
    var coordinator: OverviewCoordinator? = nil
    var locked = false
    /// The provider the user chose for the coordinator, waiting for consent to a new conversation.
    @State private var proposedAgent: AgentConnectionID?
    @State private var entering = false
    @FocusState private var fieldFocused: Bool
    @State private var draft = ""
    @State private var showing = false
    @State private var previousExpanded = false
    /// The "Make default" row just used (true: this project, false: all projects), confirmed with a check.
    @State private var savedDefault: Bool?
    @State private var edge = CompactPopoverPlacement.fallback.edge
    @State private var height: CGFloat?
    @State private var maxHeight = CompactPopoverPlacement.fallback.maxHeight
    @State private var anchor = ScreenFrameProbe()

    /// The current agent offers the app's model catalog (Claude) instead of the engine's model list.
    private var catalog: AgentModelCatalog? { model.modelCatalog(agent) }
    private var claude: Bool { catalog != nil }
    private var agent: AgentConnectionID { coordinator?.agent ?? model.currentAgent }
    private var agentName: String { model.agentName(agent) }
    private var profile: AgentProfile? { model.profile(agent) }
    private var newChat: Bool { coordinator.map { $0.chat == nil } ?? (model.chatID == nil) }
    private var forCoordinator: Bool { coordinator != nil || model.selectedChatIsCoordinator }
    private var modelID: String { coordinator?.selection.model ?? model.currentModel }
    private var effort: String { coordinator?.selection.effort ?? (claude ? model.claudeEffort : model.effort) }
    private var models: [AgentModelInfo] { model.agentState(agent).models }
    private var selectableModels: [AgentModelInfo] { model.selectableModels(for: agent) }
    private var supportedEfforts: [String] { models.first { $0.id == modelID }?.efforts ?? [] }
    /// Codex lists its models only once connected; until then the chip has no model to show.
    private var showsModels: Bool { claude || !models.isEmpty }
    private var hasReasoning: Bool { claude || (showsModels && !supportedEfforts.isEmpty) }
    private var showsSubagentChoice: Bool {
        !forCoordinator && model.supportsSubagentChoice && model.selectedProject != nil && model.selectedChat?.isScheduledRecord != true && model.selectedChat?.isWakeupAudit != true
    }

    /// Chip label: "<model> · <effort>", or the model alone when the model has no effort levels.
    static func title(model: String, effort: String?) -> String {
        guard let effort, !effort.isEmpty else { return model }
        return model + " · " + effort
    }

    private var modelTitle: String {
        if let catalog { return catalog.title(modelID) }
        guard showsModels else { return agentName }
        if modelID.isEmpty { return L10n.text("Авто", "Auto") }
        return discoveredModelTitle(modelID, displayName: models.first { $0.id == modelID }?.displayName)
    }

    private var effortTitle: String? {
        if let catalog { return catalog.effortTitle(effort) ?? effort }
        guard showsModels, !supportedEfforts.isEmpty else { return nil }
        return effort.isEmpty ? L10n.text("Авто", "Auto") : effort
    }

    private var currentRoleTitle: String {
        model.roleSelection.flatMap { model.roleCatalog.role($0)?.title } ?? model.projectRoleTitle
    }

    private var help: String {
        if coordinator != nil {
            return L10n.text("Модель координатора. Действует со следующего сообщения и в новых разговорах. Другой провайдер начинает новый разговор.",
                             "The coordinator's model. It applies from the next message and to new conversations. Another provider starts a new conversation.")
        }
        var lines: [String] = []
        if let catalog {
            let fallback = catalog.title(model.resolvedDefaultModel(model.currentAgent, project: model.projectID))
            let fallbackEffort = catalog.effortTitle(model.resolvedDefaultEffort(model.currentAgent, project: model.projectID)) ?? catalog.defaultEffort.title
            lines.append(L10n.text("Модель Claude для новых сообщений. Новый чат этого проекта начинается с \(fallback) · \(fallbackEffort.lowercased()).",
                                   "Claude model for new messages. A new chat in this project starts with \(fallback) · \(fallbackEffort.lowercased())."))
            let configured = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !configured.isEmpty {
                lines.append(L10n.text("Выбрано: ", "Selected: ") + configured)
                if let reasoning = catalog.reasoningTitle(configured) { lines.append(reasoning) }
                if let note = catalog.requirementNote(configured) {
                    lines.append(L10n.text("Недоступно: ", "Unavailable: ") + note)
                }
            }
            lines.append(L10n.text("Усилие рассуждения Claude для новых сообщений. Низкое усилие экономит токены на простых задачах и подагентах.",
                                   "Claude reasoning effort for new messages. Low effort saves tokens on simple tasks and sub-agents."))
            lines.append(L10n.text("Выбор в новом чате действует только на этот чат. Умолчание меняется пунктами «Сделать по умолчанию» или в настройках проекта.",
                                   "A choice in a new chat applies to that chat only. Change the default with Make default or in the project settings."))
        } else {
            let name = agentName
            lines.append(L10n.text("Модель и усилие рассуждения \(name) для новых сообщений.",
                                   "\(name) model and reasoning effort for new messages."))
            if model.traits(model.currentAgent).contains(.sessionModels) && models.isEmpty {
                lines.append(L10n.text("Список моделей появится после первого чата с \(name); до тех пор используется модель агента по умолчанию.",
                                       "The model list appears after the first \(name) chat; until then the agent's default model is used."))
            }
        }
        lines.append(newChat
            ? L10n.text("Провайдер нового чата", "Provider for the new chat") + ": " + agentName
            : L10n.text("Провайдер этого чата", "Provider for this chat") + ": " + agentName)
        return lines.joined(separator: "\n")
    }

    /// The coordinator and a new chat with more than one installed agent choose the provider inside the popover.
    private var showsToggle: Bool { agents.count > 1 }
    private var agents: [AgentConnectionID] { coordinator?.agents ?? (newChat ? model.selectableAgentIDs : []) }

    var body: some View {
        Group {
            if entering {
                TextField(L10n.text("Модель Claude", "Claude model"), text: $draft,
                          prompt: Text(catalog.map { $0.title($0.defaultModel) } ?? ""))
                    .onSubmit { commit() }
                    .onExitCommand { entering = false }
                    // The field replaces the list the user just chose from, so typing can start at once.
                    .focused($fieldFocused)
                    .onAppear { fieldFocused = true }
                    .accessibilityLabel(L10n.text("Модель Claude", "Claude model"))
            } else {
                Button {
                    if !showing {
                        previousExpanded = currentIsPrevious
                        savedDefault = nil
                        proposedAgent = nil
                        // Measured as it opens, without blank room: a popover that changes height after presentation
                        // leaves the screen, so expanding the previous generations later scrolls inside this height.
                        let placement = anchor.compactPlacement
                        edge = placement.edge
                        maxHeight = placement.maxHeight
                        height = FixedHeightPopover<EmptyView>.height(of: panel(previousExpanded: previousExpanded), placement: placement)
                    }
                    showing.toggle()
                } label: {
                    HStack(spacing: .ui(5)) {
                        AgentMark(profile: profile, size: .ui(12), tinted: true)
                        Text(modelTitle).fontWeight(.medium).foregroundStyle(AppPalette.ink).lineLimit(1)
                        if let effortTitle {
                            Text(effortTitle).foregroundStyle(AppPalette.muted).lineLimit(1)
                        }
                    }
                }
                .buttonStyle(ChipButtonStyle()).fixedSize().pointingHandCursor()
                .background(ScreenFrameReader(probe: anchor))
                // A popover rather than a menu: choosing a provider, model or level keeps it open; outside click or Escape closes it.
                .popover(isPresented: $showing, arrowEdge: edge) {
                    FixedHeightPopover(height: height, maxHeight: maxHeight) { panel(previousExpanded: previousExpanded) }
                        .appPopoverSurface()
                }
                .onChange(of: agent) { _, _ in
                    previousExpanded = currentIsPrevious
                    proposedAgent = nil
                    savedDefault = nil
                }
                .accessibilityLabel(coordinator == nil ? L10n.text("Модель, рассуждение и роль", "Model, reasoning and role")
                                                       : L10n.text("Модель и рассуждение координатора", "Coordinator model and reasoning"))
            }
        }
        .frame(maxWidth: entering ? 190 : nil)
        .disabled(coordinator == nil ? model.busy || model.sending : locked)
        .help(help)
    }

    /// Unified popover: provider tabs (new chats), two-column model + reasoning list, chat role, subagents and defaults.
    private func panel(previousExpanded: Bool) -> some View {
        let twoColumns = showsModels && hasReasoning
        return VStack(alignment: .leading, spacing: 0) {
            if showsToggle {
                AgentToggle(model: model, agents: agents, selection: proposedAgent ?? agent, select: choose)
                    .disabled(coordinator == nil ? model.busy || model.sending : locked)
                    .accessibilityLabel(coordinator == nil ? L10n.text("Провайдер нового чата", "Provider for the new chat")
                                                           : L10n.text("Провайдер координатора", "Coordinator provider"))
                    .padding(.horizontal, .ui(4)).padding(.vertical, .ui(4))
                divider
            }
            if let proposedAgent {
                newConversation(proposedAgent)
            } else if twoColumns {
                HStack(alignment: .top, spacing: 0) {
                    VStack(alignment: .leading, spacing: 0) {
                        modelsSection(previousExpanded: previousExpanded)
                    }
                    .frame(width: .ui(220), alignment: .topLeading)
                    Divider().padding(.horizontal, .ui(6)).padding(.vertical, .ui(2))
                    VStack(alignment: .leading, spacing: 0) {
                        reasoningSection
                    }
                    .frame(width: .ui(132), alignment: .topLeading)
                }
            } else if showsModels {
                modelsSection(previousExpanded: previousExpanded)
            } else {
                Text(L10n.text("Список моделей \(agentName) появится после подключения.",
                               "\(agentName) models appear once connected."))
                    .font(.ui(.caption)).foregroundStyle(AppPalette.muted)
                    .padding(.horizontal, .ui(6)).padding(.vertical, .ui(6))
            }
            if showsSubagentChoice {
                divider
                Toggle(L10n.text("Использовать подагентов", "Use subagents"), isOn: Binding(
                    get: { model.currentChatUsesSubagents },
                    set: { model.setCurrentChatUsesSubagents($0) }
                ))
                .toggleStyle(.checkbox).pointingHandCursor()
                .font(.ui(.callout))
                .padding(.horizontal, .ui(6)).padding(.vertical, .ui(4))
                .help(L10n.text("Делегирование реализации для этого чата.", "Delegate implementation in this chat."))
            }
            if !forCoordinator, model.currentProjectSupportsVerifyBuild {
                if !showsSubagentChoice { divider }
                Toggle(L10n.text("Отключить verify build", "Disable verify build"), isOn: Binding(
                    get: { model.currentChatSkipsVerifyBuild },
                    set: { model.setCurrentChatSkipsVerifyBuild($0) }
                ))
                .toggleStyle(.checkbox).pointingHandCursor()
                .font(.ui(.callout))
                .padding(.horizontal, .ui(6)).padding(.vertical, .ui(4))
                .help(L10n.text("Разрешить коммит и пуш без проверки сборки (verify-project.py) в этом чате.",
                                "Allow committing and pushing without verify build (verify-project.py) in this chat."))
            }
            if !forCoordinator {
                divider
                roleFooter
            }
            if !forCoordinator, showsModels, let project = model.selectedProject {
                divider
                section(L10n.text("Для новых чатов", "For new chats")) {
                    ModelMenuRow(title: L10n.text("Сделать по умолчанию в проекте «\(project.name)»", "Make default in project “\(project.name)”"),
                                 confirmed: savedDefault == true) {
                        model.saveCurrentModelAsDefault(projectOnly: true)
                        savedDefault = true
                    }
                    ModelMenuRow(title: L10n.text("Сделать по умолчанию во всех проектах", "Make default in all projects"),
                                 confirmed: savedDefault == false) {
                        model.saveCurrentModelAsDefault(projectOnly: false)
                        savedDefault = false
                    }
                }
            }
        }
        .padding(.ui(8))
        .frame(width: .ui(twoColumns ? 380 : 300))
    }

    private func choose(_ id: AgentConnectionID) {
        guard let coordinator else { model.selectAgent(id); return }
        if id == coordinator.agent { proposedAgent = nil }
        else if coordinator.chat != nil { proposedAgent = id }
        else { Task { await coordinator.select(agent: id) } }
    }

    /// Another provider cannot continue the coordinator's conversation, so the user agrees to a new one first.
    @ViewBuilder private func newConversation(_ id: AgentConnectionID) -> some View {
        let refusal = coordinator?.agentChangeRefusal
        VStack(alignment: .leading, spacing: .ui(10)) {
            Text(refusal ?? L10n.text("\(model.agentName(id)) не может продолжить этот разговор: координатор начнёт новый и не будет знать прежних сообщений. Текущий разговор уйдёт в архив, его можно открыть там.",
                                      "\(model.agentName(id)) cannot continue this conversation: the coordinator starts a new one and does not know the earlier messages. The current conversation goes to the archive, where you can open it."))
                .font(.ui(.callout)).foregroundStyle(AppPalette.ink).fixedSize(horizontal: false, vertical: true)
            if refusal == nil {
                Button(L10n.text("Начать новый разговор с \(model.agentName(id))", "Start a new conversation with \(model.agentName(id))")) {
                    Task { await coordinator?.select(agent: id) }
                }
                .buttonStyle(AppButtonStyle(kind: .primary)).disabled(locked)
            }
        }
        .padding(.horizontal, .ui(6)).padding(.vertical, .ui(6))
    }

    private func pick(model id: String) {
        if let coordinator { coordinator.select(model: id) } else { model.selectCurrentModel(id) }
    }
    private func pick(effort id: String) {
        if let coordinator { coordinator.select(effort: id) }
        else if claude { model.selectClaudeEffort(id) }
        else { model.effort = id }
    }

    @ViewBuilder private func modelsSection(previousExpanded: Bool) -> some View {
        if let catalog {
            section(agentName) {
                ForEach(catalog.current) { entry($0) }
                if !catalog.previous.isEmpty {
                    previousGenerations(expanded: previousExpanded)
                    if previousExpanded { ForEach(catalog.previous) { entry($0, indent: true) } }
                }
                // An unlisted identifier is not known to run, so the coordinator does not take one.
                if !forCoordinator {
                    ModelMenuRow(title: L10n.text("Другая модель…", "Other model…")) {
                        showing = false
                        draft = modelID
                        entering = true
                    }
                }
            }
        } else if showsModels {
            section(agentName) {
                if let featured = profile?.featuredComposerModels, !featured.isEmpty {
                    groupedModelOptions(featured, previousExpanded: previousExpanded)
                } else {
                    let listed = selectableModels
                    modelOption(L10n.text("Авто", "Auto"), id: "")
                    if !modelID.isEmpty && !listed.contains(where: { $0.id == modelID }) {
                        modelOption(modelID, id: modelID)
                    }
                    ForEach(listed, id: \.id) { modelOption($0.displayName, id: $0.id) }
                }
            }
        }
    }

    @ViewBuilder private var reasoningSection: some View {
        if let catalog {
            section(L10n.text("Рассуждение", "Reasoning")) {
                ForEach(claudeEffortOptions(catalog), id: \.id) { level in
                    ModelMenuRow(title: level.title, selected: effort == level.id) {
                        select { pick(effort: level.id) }
                    }
                }
            }
        } else if !supportedEfforts.isEmpty {
            section(L10n.text("Рассуждение", "Reasoning")) {
                effortOption(L10n.text("Авто", "Auto"), id: "")
                if !effort.isEmpty && !supportedEfforts.contains(effort)
                    && showsEffortOption(effort) {
                    effortOption(effort, id: effort)
                }
                ForEach(supportedEfforts.filter(showsEffortOption), id: \.self) { effortOption($0, id: $0) }
            }
        }
    }

    private var roleFooter: some View {
        Menu {
            ChatRoleMenuContent(model: model)
        } label: {
            HStack(spacing: .ui(5)) {
                Image(systemName: model.accessMode == .fullAccess ? "lock.open" : "lock")
                    .font(.ui(size: 10.5, weight: .medium)).foregroundStyle(AppPalette.muted)
                Text(L10n.text("Роль чата:", "Chat role:")).foregroundStyle(AppPalette.muted)
                Text(currentRoleTitle).fontWeight(.medium).foregroundStyle(AppPalette.ink).lineLimit(1)
                if model.roleSelection == nil {
                    Text(L10n.text("(по умолчанию)", "(default)")).foregroundStyle(AppPalette.muted).lineLimit(1)
                }
                ForEach(RoleAddOn.allCases.filter(model.currentAddOns.contains), id: \.self) { addOn in
                    Image(systemName: addOn.symbol).font(.ui(size: 10, weight: .medium)).foregroundStyle(AppPalette.muted)
                }
                Spacer(minLength: .ui(4))
                Image(systemName: "chevron.up.chevron.down").font(.ui(size: 9, weight: .medium)).foregroundStyle(AppPalette.muted)
            }
            .font(.ui(.caption))
            .padding(.horizontal, .ui(6)).padding(.vertical, .ui(5))
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(AppPalette.subtle.opacity(0.65), in: RoundedRectangle(cornerRadius: .ui(6)))
            .contentShape(RoundedRectangle(cornerRadius: .ui(6)))
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .pointingHandCursor()
        .help(ChatRoleHelp.text(for: model,
                                suffix: L10n.text("Роль этого чата; применяется со следующего сообщения.",
                                                  "This chat’s role; applies from the next message.")))
    }

    private func section(_ title: String, @ViewBuilder rows: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.ui(.caption)).foregroundStyle(AppPalette.muted).lineLimit(1)
                .padding(.horizontal, .ui(6)).padding(.top, .ui(3)).padding(.bottom, .ui(2))
            rows()
        }
    }

    private var divider: some View { Divider().padding(.vertical, .ui(5)) }

    /// The inline group of superseded models, in place of a submenu.
    private func previousGenerations(expanded: Bool) -> some View {
        ModelMenuRow(title: L10n.text("Предыдущие поколения", "Previous generations"), expanded: expanded) {
            previousExpanded.toggle()
        }
        .accessibilityValue(expanded ? L10n.text("Развёрнуто", "Expanded") : L10n.text("Свёрнуто", "Collapsed"))
    }

    /// The current model belongs to the previous generations, so the list opens with them expanded.
    private var currentIsPrevious: Bool {
        let id = modelID
        if let catalog { return catalog.previous.contains { $0.id == id } }
        guard let featured = profile?.featuredComposerModels, !featured.isEmpty else { return false }
        return !featured.contains(id) && selectableModels.contains { $0.id == id }
    }

    /// A new model or level invalidates the "Make default" confirmation.
    private func select(_ change: () -> Void) {
        change()
        savedDefault = nil
    }

    @ViewBuilder private func groupedModelOptions(_ featuredIDs: [String], previousExpanded: Bool) -> some View {
        let listed = selectableModels
        let featured = featuredIDs.compactMap { id in listed.first { $0.id == id } }
        let previous = listed.filter { !featuredIDs.contains($0.id) }
        modelOption(L10n.text("Авто", "Auto"), id: "")
        if !modelID.isEmpty && !listed.contains(where: { $0.id == modelID }) {
            modelOption(discoveredModelTitle(modelID), id: modelID)
        }
        ForEach(featured, id: \.id) { modelOption(discoveredModelTitle($0.id, displayName: $0.displayName), id: $0.id) }
        if !previous.isEmpty {
            previousGenerations(expanded: previousExpanded)
            if previousExpanded {
                ForEach(previous, id: \.id) { modelOption($0.displayName, id: $0.id, indent: true) }
            }
        }
    }

    private func discoveredModelTitle(_ id: String, displayName: String? = nil) -> String {
        profile?.composerModelTitles[id] ?? displayName ?? id
    }

    private func modelOption(_ title: String, id: String, indent: Bool = false) -> some View {
        ModelMenuRow(title: title, selected: modelID == id, indent: indent) {
            select { if modelID != id { pick(model: id) } }
        }
    }

    private func effortOption(_ title: String, id: String) -> some View {
        ModelMenuRow(title: title, selected: effort == id) {
            select { pick(effort: id) }
        }
    }

    private func showsEffortOption(_ effort: String) -> Bool {
        profile?.hiddenComposerEfforts.contains(effort) != true
    }

    /// Maximum is hidden for every Claude model (user decision 2026-11-24); the CLI still accepts it.
    private func claudeEffortOptions(_ catalog: AgentModelCatalog) -> [AgentModelCatalog.Level] {
        catalog.efforts.filter { $0.id != "max" }
    }

    private func entry(_ item: AgentModelCatalog.Entry, indent: Bool = false) -> some View {
        let note = item.requirementNote
        return ModelMenuRow(title: note.map { item.menuTitle + " · " + $0 } ?? item.menuTitle,
                            selected: modelID == item.id, indent: indent) {
            select { pick(model: item.id) }
        }
        .disabled(note != nil)
    }

    private func commit() {
        model.selectCurrentModel(draft.trimmingCharacters(in: .whitespacesAndNewlines))
        entering = false
    }
}

/// One menu-like row of the model list: a check column for the chosen item, the title, and a trailing
/// confirmation check or a group's disclosure chevron.
private struct ModelMenuRow: View {
    let title: String
    var selected = false
    var indent = false
    var confirmed = false
    /// Expansion of a group row; nil for an ordinary item.
    var expanded: Bool? = nil
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: .ui(6)) {
                Image(systemName: "checkmark").font(.ui(size: 10, weight: .semibold))
                    .foregroundStyle(AppPalette.accentDeep)
                    .frame(width: .ui(12)).opacity(selected ? 1 : 0)
                Text(title).lineLimit(2).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, indent ? CGFloat.ui(12) : 0)
                Spacer(minLength: .ui(4))
                if confirmed {
                    Image(systemName: "checkmark").font(.ui(size: 10, weight: .semibold)).foregroundStyle(AppPalette.positive)
                }
                if let expanded {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.ui(size: 9, weight: .bold)).foregroundStyle(.tertiary)
                }
            }
            .font(.ui(.callout)).foregroundStyle(isEnabled ? AppPalette.ink : AppPalette.muted)
            .padding(.horizontal, .ui(6)).padding(.vertical, .ui(4))
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? AppPalette.subtle.opacity(0.7) : (hovering && isEnabled ? AppPalette.subtle : .clear),
                        in: RoundedRectangle(cornerRadius: .ui(5)))
            .contentShape(Rectangle())
        }
        .buttonStyle(PointerButtonStyle(base: .plain))
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
