import SwiftUI
import ContextTranscript
import ContextCore
import AgentContract

// MARK: - Routine Editor

struct JobEditor: View {
    private enum ScheduleMode: String, CaseIterable, Hashable {
        case rule, once, manual
        var title: String {
            switch self {
            case .rule: L10n.text("Повтор", "Repeat")
            case .once: L10n.text("Один раз", "Once")
            case .manual: L10n.text("Вручную", "Manual")
            }
        }
    }

    private struct WeekdayOption: Identifiable {
        let code: String
        let ru: String
        let en: String
        var id: String { code }
        var shortTitle: String { L10n.text(ru, en) }
    }

    private static let weekdays: [WeekdayOption] = [
        .init(code: "MO", ru: "Пн", en: "Mo"),
        .init(code: "TU", ru: "Вт", en: "Tu"),
        .init(code: "WE", ru: "Ср", en: "We"),
        .init(code: "TH", ru: "Чт", en: "Th"),
        .init(code: "FR", ru: "Пт", en: "Fr"),
        .init(code: "SA", ru: "Сб", en: "Sa"),
        .init(code: "SU", ru: "Вс", en: "Su")
    ]

    @ObservedObject var model: DeskModel
    @State var job: ManagedJob
    @Environment(\.dismiss) private var dismiss
    @State private var saving = false
    @State private var validation: String?
    @State private var mode: ScheduleMode
    @State private var advancedExpanded: Bool
    @State private var browserImportExpanded = false
    @FocusState private var promptFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let isExisting: Bool

    init(model: DeskModel, job: ManagedJob) {
        self.model = model
        self._job = State(initialValue: job)
        self._mode = State(initialValue: job.schedule.once != nil ? .once : job.schedule.rule.isEmpty ? .manual : .rule)
        self.isExisting = model.jobLedger.jobs.contains { $0.id == job.id }
        self._advancedExpanded = State(initialValue: false)
    }

    /// Model and effort choices come from the selected agent's catalog or discovered model list.
    private var catalog: AgentModelCatalog? { model.modelCatalog(model.connection(for: job.engine)) }
    private var catalogModels: Bool { catalog != nil }
    private var listedModels: [AgentModelInfo] { model.selectableModels(for: model.connection(for: job.engine)) }
    private var effortLevels: [AgentModelCatalog.Level] {
        if let catalog { return catalog.efforts }
        let selected = job.model.isEmpty
            ? listedModels.first(where: \.isDefault)
            : listedModels.first { $0.id == job.model }
        return (selected?.efforts ?? []).map { .init(id: $0, title: $0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(isExisting ? L10n.text("Настройка рутины", "Edit routine") : L10n.text("Новая рутина", "New routine"))
                    .font(.ui(.title3).weight(.semibold))
                    .foregroundStyle(DeskPalette.ink)
                Spacer()
            }
            .padding(.horizontal, .ui(20)).padding(.vertical, .ui(14))
            DeskPalette.border.frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: .ui(14)) {
                    taskCard
                    contextCard
                    scheduleCard
                    advancedCard
                }
                .padding(.ui(20))
            }
            .disabled(saving)

            if let validation {
                Text(validation)
                    .foregroundStyle(DeskPalette.problem)
                    .font(.ui(.caption))
                    .padding(.horizontal, .ui(20)).padding(.bottom, .ui(8))
            }
            DeskPalette.border.frame(height: 1)
            HStack(spacing: .ui(8)) {
                if saving { ProgressView().uiSmallSpinner() }
                Spacer()
                Button(L10n.text("Отмена", "Cancel")) { dismiss() }
                    .buttonStyle(DeskButtonStyle(kind: .secondary))
                    .disabled(saving).keyboardShortcut(.cancelAction)
                Button(L10n.text("Сохранить", "Save")) {
                    do {
                        try job.validate()
                        if job.enabled, let once = job.schedule.once, once <= Date() { throw JobSchedule.invalid }
                        saving = true
                        Task { if await model.saveJob(job) { dismiss() } else { validation = model.error }; saving = false }
                    } catch { validation = error.localizedDescription }
                }
                .buttonStyle(DeskButtonStyle(kind: .primary))
                .keyboardShortcut(.defaultAction).disabled(saving)
            }
            .padding(.horizontal, .ui(20)).padding(.vertical, .ui(12))
        }
        .frame(width: 580, height: 640)
        .deskSheetSurface()
        .disclosureGroupStyle(PointerDisclosureStyle())
        .interactiveDismissDisabled(saving)
    }

    // MARK: Primary cards

    private var taskCard: some View {
        DeskSettingsCard {
            VStack(alignment: .leading, spacing: .ui(6)) {
                Text(L10n.text("Название", "Name"))
                    .font(.ui(.callout).weight(.medium))
                    .foregroundStyle(DeskPalette.ink)
                TextField(
                    L10n.text("Например: Утренняя сводка по проекту", "For example: Morning project digest"),
                    text: $job.name
                )
                .textFieldStyle(.roundedBorder)
            }
            VStack(alignment: .leading, spacing: .ui(6)) {
                Text(L10n.text("Что делать", "Instructions"))
                    .font(.ui(.callout).weight(.medium))
                    .foregroundStyle(DeskPalette.ink)
                TextEditor(text: $job.prompt)
                    .font(.ui(.body))
                    .scrollContentBackground(.hidden)
                    .padding(.ui(8))
                    .frame(minHeight: 110, maxHeight: 200)
                    .focused($promptFocused)
                    .accessibilityLabel(L10n.text("Что делать", "Instructions"))
                    .overlay(alignment: .topLeading) {
                        if job.prompt.isEmpty {
                            Text(L10n.text("Опиши задачу так, чтобы агент мог выполнить её без уточнений.", "Describe the task so the agent can complete it without follow-up questions."))
                                .font(.ui(.body)).foregroundStyle(.tertiary)
                                .padding(.horizontal, .ui(13)).padding(.vertical, .ui(8))
                                .allowsHitTesting(false)
                        }
                    }
                    .modifier(DeskFieldChrome(focused: promptFocused))
            }
        }
    }

    private var contextCard: some View {
        DeskSettingsCard {
            DeskLabeledSelect(
                title: L10n.text("Проект", "Project"),
                selection: $job.projectID,
                options: [DeskSelectOption(value: nil as UUID?, title: L10n.text("Выбери проект", "Choose a project"))]
                    + model.state.projects.map { DeskSelectOption(value: Optional($0.id), title: $0.name) }
            )
            DeskLabeledSelect(
                title: L10n.text("Исполнитель", "Agent"),
                selection: $job.engine,
                options: model.agentIDs.compactMap { model.profile($0) }
                    .filter { $0.scheduledJobs || $0.engine == job.engine }
                    .map { DeskSelectOption(value: $0.engine, title: $0.productName) }
            )
            .onChange(of: job.engine) { _, engine in
                let agent = model.connection(for: engine)
                let catalog = model.modelCatalog(agent)
                // A session-models agent starts from its built-in default once a session listed that model.
                let session = agent.flatMap { model.traits($0).contains(.sessionModels) ? $0 : nil }
                job.model = catalog?.defaultModel ?? session.map { model.defaultModelSetting($0) } ?? ""
                job.effort = catalog?.defaultEffort.id ?? session.flatMap { model.profile($0)?.sessionDefault?.effort } ?? ""
                job.route = .direct; job.acceptsExternalPolicy = nil; job.browserSessionImport = nil
            }
        }
    }

    private var scheduleCard: some View {
        DeskSettingsCard(L10n.text("Когда запускать", "Schedule")) {
            DeskSegmentedControl(
                title: L10n.text("Режим расписания", "Schedule mode"),
                selection: $mode,
                options: ScheduleMode.allCases.map { DeskSelectOption(value: $0, title: $0.title) }
            )
            .onChange(of: mode) { _, value in
                if value == .once { job.schedule.once = Date().addingTimeInterval(3600) }
                else { job.schedule.once = nil }
                if value == .manual { job.schedule.rule = ""; job.enabled = false }
                if value == .rule && job.schedule.rule.isEmpty { job.schedule.rule = "FREQ=DAILY;BYHOUR=9;BYMINUTE=0" }
            }

            if mode == .once {
                DatePicker(
                    L10n.text("Дата и время", "Date and time"),
                    selection: Binding(get: { job.schedule.once ?? Date() }, set: { job.schedule.once = $0 })
                )
                .environment(\.timeZone, TimeZone(identifier: job.schedule.timeZone) ?? .current)
            } else if mode == .rule {
                let fields = ruleFields
                let intervalFreq = intervalFrequency(in: fields)
                let simpleDaily = simpleDailyTime(in: fields)
                let weekdays = activeWeekdays(in: fields)
                HStack(spacing: .ui(6)) {
                    presetButton(L10n.text("Каждый час", "Hourly"), active: intervalFreq == "HOURLY") {
                        job.schedule.rule = "FREQ=HOURLY;INTERVAL=1"
                    }
                    presetButton(L10n.text("Ежедневно", "Daily"), active: simpleDaily && weekdays.count == 7) {
                        applyDailyOrWeekly(days: nil)
                    }
                    presetButton(L10n.text("По будням", "Weekdays"), active: simpleDaily && weekdays == ["MO", "TU", "WE", "TH", "FR"]) {
                        applyDailyOrWeekly(days: ["MO", "TU", "WE", "TH", "FR"])
                    }
                    Spacer(minLength: 0)
                }

                if simpleDaily {
                    HStack(spacing: .ui(4)) {
                        ForEach(Self.weekdays) { day in
                            let selected = weekdays.contains(day.code)
                            Button(day.shortTitle) {
                                withAnimation(reduceMotion ? nil : .snappy(duration: 0.2, extraBounce: 0)) {
                                    toggleWeekday(day.code)
                                }
                            }
                                .font(.ui(.caption).weight(selected ? .semibold : .regular))
                                .foregroundStyle(selected ? DeskPalette.accentDeep : DeskPalette.muted)
                                .frame(maxWidth: .infinity, minHeight: .ui(26))
                                .background(selected ? DeskPalette.accentWash : DeskPalette.subtle,
                                            in: RoundedRectangle(cornerRadius: .ui(6), style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: .ui(6), style: .continuous)
                                    .strokeBorder(selected ? DeskPalette.accent : DeskPalette.border, lineWidth: 1))
                                .buttonStyle(.plain)
                                .pointingHandCursor()
                                .accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    }
                    DatePicker(
                        L10n.text("Время запуска", "Run at"),
                        selection: scheduleTime,
                        displayedComponents: .hourAndMinute
                    )
                    .environment(\.timeZone, TimeZone(identifier: job.schedule.timeZone) ?? .current)
                }

                if let intervalFreq {
                    Stepper(value: scheduleInterval, in: 1...1440) {
                        Text(intervalFreq == "HOURLY"
                             ? L10n.text("Каждые \(scheduleInterval.wrappedValue) ч.", "Every \(scheduleInterval.wrappedValue) hr")
                             : L10n.text("Каждые \(scheduleInterval.wrappedValue) мин.", "Every \(scheduleInterval.wrappedValue) min"))
                    }.pointingHandCursor()
                }

                Text(RoutineScheduleCache.readable(job.schedule.rule))
                    .font(.ui(.caption))
                    .foregroundStyle(DeskPalette.muted)
            }

            if job.source != nil {
                DeskPalette.border.frame(height: 1)
                Text(L10n.text("Импорт переносит только инструкции. Перед включением отключи исходное расписание.",
                               "Import transfers instructions only. Disable the original schedule before enabling this one."))
                    .font(.ui(.caption)).foregroundStyle(DeskPalette.muted)
                Toggle(L10n.text("Исходное расписание отключено", "I disabled the original schedule"), isOn: $job.sourceDisabled)
                    .toggleStyle(.switch).pointingHandCursor()
            }

            if mode != .manual {
                DeskPalette.border.frame(height: 1)
                Toggle(L10n.text("Включить расписание", "Enable schedule"), isOn: $job.enabled)
                    .toggleStyle(.switch).pointingHandCursor()
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.24, extraBounce: 0), value: mode)
        .animation(reduceMotion ? nil : .snappy(duration: 0.2, extraBounce: 0), value: job.schedule.rule)
    }

    private func presetButton(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.2, extraBounce: 0)) {
                action()
            }
        } label: {
            Text(title)
                .font(.ui(.callout).weight(active ? .semibold : .regular))
                .foregroundStyle(active ? DeskPalette.accentDeep : DeskPalette.inkSoft)
                .padding(.horizontal, .ui(10)).padding(.vertical, .ui(5))
                .background(active ? DeskPalette.accentWash : DeskPalette.subtle,
                            in: RoundedRectangle(cornerRadius: .ui(8), style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: .ui(8), style: .continuous)
                    .strokeBorder(active ? DeskPalette.accent : DeskPalette.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .pointingHandCursor()
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    // MARK: Advanced disclosure

    private var advancedSummary: String {
        var tags: [String] = []
        if !job.model.isEmpty || !job.effort.isEmpty { tags.append(L10n.text("модель", "model")) }
        if job.roleID != nil { tags.append(L10n.text("роль", "role")) }
        if job.precondition != nil { tags.append(L10n.text("проверка", "pre-run check")) }
        if job.browserSessionImport != nil { tags.append(L10n.text("авто-вход", "sign-in")) }
        if job.keepsChatsFromAutoArchive { tags.append(L10n.text("до прочтения", "until read")) }
        if job.allowsRemoteConnectors { tags.append(L10n.text("коннекторы", "connectors")) }
        if job.schedule.timeZone != TimeZone.current.identifier { tags.append(job.schedule.timeZone) }
        if job.route != .direct { tags.append(L10n.text("маршрут", "route")) }
        if tags.isEmpty {
            return L10n.text("Модель, роль, проверки, авто-вход, часовой пояс", "Model, role, checks, sign-in, time zone")
        }
        return tags.joined(separator: " · ")
    }

    private var advancedCard: some View {
        DeskSettingsCard {
            DisclosureGroup(isExpanded: $advancedExpanded) {
                VStack(alignment: .leading, spacing: .ui(14)) {
                    modelAndEffortSection
                    DeskPalette.border.frame(height: 1)
                    roleAndArchiveSection
                    DeskPalette.border.frame(height: 1)
                    timeZoneAndRuleSection
                    DeskPalette.border.frame(height: 1)
                    preconditionSection
                    DeskPalette.border.frame(height: 1)
                    browserImportSection
                }
                .padding(.top, .ui(8))
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.text("Дополнительно", "Advanced"))
                        .font(.ui(.callout).weight(.semibold))
                        .foregroundStyle(DeskPalette.ink)
                    Text(advancedSummary)
                        .font(.ui(.caption))
                        .foregroundStyle(DeskPalette.muted)
                        .lineLimit(1)
                }
            }
        }
    }

    @ViewBuilder private var modelAndEffortSection: some View {
        if !catalogModels {
            let extra = (!job.model.isEmpty && !listedModels.contains(where: { $0.id == job.model }))
                ? [DeskSelectOption(value: job.model, title: job.model)] : []
            DeskLabeledSelect(
                title: L10n.text("Модель", "Model"),
                selection: $job.model,
                options: [DeskSelectOption(value: "", title: L10n.text("По умолчанию", "Default"))]
                    + listedModels.map { DeskSelectOption(value: $0.id, title: $0.displayName) }
                    + extra
            )
        } else {
            HStack(spacing: .ui(8)) {
                Text(L10n.text("Модель", "Model"))
                    .font(.ui(.callout)).foregroundStyle(DeskPalette.ink)
                Spacer(minLength: .ui(8))
                TextField(L10n.text("По умолчанию", "Default"), text: $job.model)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 200)
                Menu {
                    Button(L10n.text("Как в CLI", "CLI default")) { job.model = "" }
                    Divider()
                    ForEach(catalog?.current ?? []) { entry in
                        Button(entry.menuTitle) { job.model = entry.id }
                    }
                    Menu(L10n.text("Предыдущие поколения", "Previous generations")) {
                        ForEach(catalog?.previous ?? []) { entry in
                            Button(entry.menuTitle) { job.model = entry.id }
                        }
                    }
                } label: {
                    HStack(spacing: .ui(5)) {
                        Text(L10n.text("Выбрать", "Choose"))
                        Image(systemName: "chevron.up.chevron.down").font(.ui(size: 9.5, weight: .semibold)).foregroundStyle(DeskPalette.muted)
                    }
                    .font(.ui(.callout)).foregroundStyle(DeskPalette.ink)
                    .padding(.horizontal, .ui(10)).frame(minHeight: .ui(28))
                    .background(DeskPalette.subtle, in: RoundedRectangle(cornerRadius: .ui(8), style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: .ui(8), style: .continuous).strokeBorder(DeskPalette.border, lineWidth: 1))
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().pointingHandCursor()
            }
        }
        let extraEffort = (!job.effort.isEmpty && !effortLevels.contains(where: { $0.id == job.effort }))
            ? [DeskSelectOption(value: job.effort, title: job.effort)] : []
        DeskLabeledSelect(
            title: L10n.text("Рассуждение", "Reasoning effort"),
            selection: $job.effort,
            options: [DeskSelectOption(value: "", title: L10n.text("По умолчанию", "Default"))]
                + effortLevels.map { DeskSelectOption(value: $0.id, title: $0.title) }
                + extraEffort
        )
    }

    @ViewBuilder private var roleAndArchiveSection: some View {
        DeskLabeledSelect(
            title: L10n.text("Роль запусков", "Run role"),
            selection: $job.roleID,
            options: [DeskSelectOption(value: nil as String?, title: L10n.text("Как у проекта", "Project default"))]
                + model.roleCatalog.scheduled.map { DeskSelectOption(value: Optional($0.id), title: $0.title) }
        )
        if let project = model.state.projects.first(where: { $0.id == job.projectID }) {
            let role = job.role(project: project, catalog: model.roleCatalog)
            Text(L10n.text("Эффективная роль: «\(role.title)» (не выше роли проекта для заданий).",
                           "Effective role: \(role.title) (never above the project's job role)."))
                .font(.ui(.caption)).foregroundStyle(DeskPalette.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        Toggle(
            L10n.text("Не архивировать до прочтения", "Wait until read before auto-archiving"),
            isOn: Binding(get: { job.keepsChatsFromAutoArchive }, set: { job.keepChatsActive = $0 ? true : nil })
        )
        .toggleStyle(.switch).pointingHandCursor()
        Text(L10n.text("Чаты этого задания не архивируются, пока ты их не прочитаешь. После прочтения они архивируются, если от тебя ничего не нужно. Чаты с BLOCKER и ошибками не архивируются в любом случае.",
                       "Run chats stay active until you read them. Once read, they auto-archive if nothing is needed from you. Chats with BLOCKER items or run errors are never auto-archived anyway."))
            .font(.ui(.caption)).foregroundStyle(DeskPalette.muted)
            .fixedSize(horizontal: false, vertical: true)
        Toggle(
            L10n.text("Почта и коннекторы (только чтение)", "Mail and connectors (read-only)"),
            isOn: Binding(get: { job.allowsRemoteConnectors }, set: { job.allowRemoteConnectors = $0 ? true : nil })
        )
        .toggleStyle(.switch).pointingHandCursor()
        Text(L10n.text("Открывает запускам чтение Gmail, Календаря и других коннекторов, если у роли есть сеть. Включай, только если они нужны заданию: у Claude они добавляют в контекст запуска около 95 тыс. токенов.",
                       "Lets runs read Gmail, Calendar and other connectors if the role has network access. Turn on only if the task needs them: with Claude they add about 95k tokens to the run's context."))
            .font(.ui(.caption)).foregroundStyle(DeskPalette.muted)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var timeZoneAndRuleSection: some View {
        HStack(spacing: .ui(10)) {
            Text(L10n.text("Часовой пояс", "Time zone"))
                .font(.ui(.callout)).foregroundStyle(DeskPalette.ink)
            Spacer()
            TextField(TimeZone.current.identifier, text: $job.schedule.timeZone)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 220)
        }
        if mode == .rule {
            VStack(alignment: .leading, spacing: .ui(4)) {
                Text(L10n.text("Точное правило (RRULE)", "Exact rule (RRULE)"))
                    .font(.ui(.caption).weight(.medium)).foregroundStyle(DeskPalette.inkSoft)
                TextField("FREQ=DAILY;BYHOUR=9;BYMINUTE=0", text: $job.schedule.rule)
                    .font(.system(.callout, design: .monospaced))
                    .textFieldStyle(.roundedBorder)
                Text(L10n.text("Минуты: FREQ=MINUTELY;INTERVAL=15. Несколько часов через запятую: BYHOUR=9,18.",
                               "Minutes: FREQ=MINUTELY;INTERVAL=15. Multiple hours: BYHOUR=9,18."))
                    .font(.ui(.caption)).foregroundStyle(DeskPalette.muted)
            }
        }
    }

    @ViewBuilder private var preconditionSection: some View {
        VStack(alignment: .leading, spacing: .ui(6)) {
            Text(L10n.text("Проверка перед запуском", "Pre-run check"))
                .font(.ui(.callout).weight(.medium)).foregroundStyle(DeskPalette.ink)
            TextField(
                L10n.text("Команда в папке проекта (необязательно)", "Command in project folder (optional)"),
                text: Binding(
                    get: { job.precondition?.command ?? "" },
                    set: { value in
                        job.precondition = value.isEmpty ? nil : JobPrecondition(command: value, timeout: job.precondition?.timeout ?? 60)
                    }
                ),
                prompt: Text(verbatim: "python3 scripts/new-mail.py"),
                axis: .vertical
            )
            .font(.system(.callout, design: .monospaced))
            .textFieldStyle(.roundedBorder)
            if job.precondition != nil {
                Stepper(
                    value: Binding(get: { job.precondition?.timeout ?? 60 }, set: { job.precondition?.timeout = $0 }),
                    in: 5...JobPrecondition.maximumTimeout,
                    step: 5
                ) {
                    Text(L10n.text("Лимит времени: \(Int(job.precondition?.timeout ?? 60)) с", "Time limit: \(Int(job.precondition?.timeout ?? 60)) s"))
                }.pointingHandCursor()
            }
            Text(L10n.text("Выполняется без модели: код 0 запускает агента с выводом команды, код 1 пропускает запуск без траты лимитов, другой код требует внимания. Агенты не могут менять это поле.",
                           "Runs without a model: exit 0 starts the agent with the output, exit 1 skips without using limits, any other exit flags attention. Agents cannot edit this field."))
                .font(.ui(.caption)).foregroundStyle(DeskPalette.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var browserImportSection: some View {
        DisclosureGroup(isExpanded: $browserImportExpanded) {
            ScheduledBrowserImportEditor(policy: $job.browserSessionImport)
                .padding(.top, .ui(6))
        } label: {
            HStack {
                Text(L10n.text("Авто-вход в браузере", "Browser sign-in recovery"))
                    .font(.ui(.callout).weight(.medium)).foregroundStyle(DeskPalette.ink)
                Spacer()
                Text(job.browserSessionImport.map { $0.coversAnySite ? L10n.text("Любой сайт", "Any site") : $0.site } ?? L10n.text("Выкл", "Off"))
                    .font(.ui(.caption)).foregroundStyle(DeskPalette.muted)
            }
        }
    }

    // MARK: Schedule rule helpers

    private var ruleFields: [String: String] {
        let rule = job.schedule.rule.replacingOccurrences(of: "RRULE:", with: "")
        return rule.split(separator: ";").reduce(into: [:]) { result, part in
            let pair = part.split(separator: "=", maxSplits: 1)
            if pair.count == 2 { result[String(pair[0])] = String(pair[1]) }
        }
    }

    private func simpleDailyTime(in fields: [String: String]) -> Bool {
        ["DAILY", "WEEKLY"].contains(fields["FREQ"] ?? "")
            && Int(fields["BYHOUR"] ?? "") != nil
            && Int(fields["BYMINUTE"] ?? "") != nil
    }

    private func activeWeekdays(in fields: [String: String]) -> Set<String> {
        let all = Set(Self.weekdays.map(\.code))
        guard let byDay = fields["BYDAY"], !byDay.isEmpty else { return all }
        return Set(byDay.split(separator: ",").map(String.init)).intersection(all)
    }

    private var activeWeekdays: Set<String> { activeWeekdays(in: ruleFields) }

    private func intervalFrequency(in fields: [String: String]) -> String? {
        let freq = fields["FREQ"] ?? ""
        return (freq == "HOURLY" || freq == "MINUTELY") ? freq : nil
    }

    private func applyDailyOrWeekly(days: [String]?) {
        let hour = Int(ruleFields["BYHOUR"] ?? "") ?? 9
        let minute = Int(ruleFields["BYMINUTE"] ?? "") ?? 0
        if let days, !days.isEmpty, days.count < 7 {
            job.schedule.rule = "FREQ=WEEKLY;BYDAY=\(days.joined(separator: ","));BYHOUR=\(hour);BYMINUTE=\(minute)"
        } else {
            job.schedule.rule = "FREQ=DAILY;BYHOUR=\(hour);BYMINUTE=\(minute)"
        }
    }

    private func toggleWeekday(_ code: String) {
        var next = activeWeekdays
        if next.contains(code) {
            guard next.count > 1 else { return }
            next.remove(code)
        } else {
            next.insert(code)
        }
        let ordered = Self.weekdays.map(\.code).filter { next.contains($0) }
        applyDailyOrWeekly(days: ordered.count == 7 ? nil : ordered)
    }

    private var intervalFrequency: String? {
        let fields = ruleFields
        return Set(fields.keys).isSubset(of: ["FREQ", "INTERVAL"]) && ["HOURLY", "MINUTELY"].contains(fields["FREQ"] ?? "") ? fields["FREQ"] : nil
    }

    private var scheduleInterval: Binding<Int> {
        Binding(
            get: { Int(ruleFields["INTERVAL"] ?? "1") ?? 1 },
            set: { job.schedule.rule = "FREQ=" + (intervalFrequency ?? "HOURLY") + ";INTERVAL=\($0)" }
        )
    }

    private var scheduleTime: Binding<Date> {
        Binding(get: {
            var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: job.schedule.timeZone) ?? .current
            return calendar.date(bySettingHour: Int(ruleFields["BYHOUR"] ?? "9") ?? 9, minute: Int(ruleFields["BYMINUTE"] ?? "0") ?? 0, second: 0, of: Date()) ?? Date()
        }, set: { date in
            var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: job.schedule.timeZone) ?? .current
            var fields = ruleFields
            fields["BYHOUR"] = String(calendar.component(.hour, from: date))
            fields["BYMINUTE"] = String(calendar.component(.minute, from: date))
            job.schedule.rule = fields.keys.sorted().map { $0 + "=" + fields[$0]! }.joined(separator: ";")
        })
    }
}
