import SwiftUI
import ContextTranscript
import ContextCore
import AgentContract

struct JobsView: View {
    @ObservedObject var model: DeskModel
    private var selection: String? { model.selectedScheduledJobID }
    @State private var editing: ManagedJob?
    @State private var deleting: ManagedJob?
    @State private var showingRoutines = false
    @State private var search = ""
    @State private var refreshing = false
    @State private var projectFilter: UUID?
    @State private var showEnabled = true
    @State private var showingSources = false
    @State private var showingHistory = false
    /// History entries rendered so far; "Show more" adds a page, switching tasks resets it.
    @State private var historyLimit = JobsView.historyPage
    static let historyPage = 40
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var visibleJobs: [ManagedJob] {
        model.jobLedger.jobs.filter {
            (projectFilter == nil || $0.projectID == projectFilter) &&
            $0.enabled == showEnabled &&
            (search.isEmpty || $0.name.localizedCaseInsensitiveContains(search))
        }
    }
    private var routineProjects: [Project] {
        let ids = Set(model.jobLedger.jobs.compactMap(\.projectID))
        return model.state.projects.filter { ids.contains($0.id) }
    }
    private var visibleIDs: [String] {
        showingSources
            ? model.jobs.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }.map { "source:" + $0.id }
            : visibleJobs.map { $0.id.uuidString }
    }
    private func reconcileSelection() {
        if !visibleIDs.contains(selection ?? "") { model.selectedScheduledJobID = visibleIDs.first }
    }
    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 20) { pageTitle.fixedSize(); Spacer(); pageActions.fixedSize() }
                VStack(alignment: .leading, spacing: 16) { pageTitle; pageActions }.frame(maxWidth: .infinity, alignment: .leading)
            }.buttonStyle(DeskButtonStyle()).padding(24)
            Text(model.schedulerReady
                 ? L10n.text("Запуски работают, пока Switchboard открыт и Mac не спит. После простоя выполняется одно пропущенное задание. До трёх запусков одновременно.", "Tasks run while Switchboard is open and your Mac is awake. After downtime, each due task runs once. Up to three runs at a time.")
                 : L10n.text("Планировщик недоступен. Проверь сообщение об ошибке и перезапусти приложение.", "The scheduler is unavailable. Check the error and restart the app."))
                .font(.ui(.caption)).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal).padding(.bottom)
            Divider()
            HSplitView {
                VStack(spacing: 0) {
                DeskSearchField(prompt: L10n.text("Найти задание", "Find a task"), text: $search).padding(12)
                VStack(alignment: .leading, spacing: 4) {
                    Menu {
                        menuChoice(L10n.text("Рутины", "Routines"), selection: $showingSources, value: false)
                        menuChoice(L10n.text("Старые расписания", "Old schedules"), selection: $showingSources, value: true)
                    } label: {
                        filterLabel(showingSources ? L10n.text("Старые расписания", "Old schedules") : L10n.text("Рутины", "Routines"), icon: showingSources ? "archivebox" : "repeat")
                    }
                    if !showingSources {
                        Menu {
                            menuChoice(L10n.text("Все проекты", "All projects"), selection: $projectFilter, value: nil)
                            ForEach(routineProjects) { project in
                                menuChoice(project.name, selection: $projectFilter, value: Optional(project.id))
                            }
                        } label: {
                            filterLabel(model.state.projects.first { $0.id == projectFilter }?.name ?? L10n.text("Все проекты", "All projects"), icon: "folder")
                        }
                        HStack(spacing: 8) {
                            Text(L10n.text("На паузе", "Paused"))
                                .foregroundStyle(showEnabled ? Color.secondary : Color.primary)
                            Toggle(L10n.text("Показать включённые рутины", "Show enabled routines"), isOn: $showEnabled)
                                .labelsHidden().toggleStyle(.switch).controlSize(.small)
                            Text(L10n.text("Включены", "Enabled"))
                                .foregroundStyle(showEnabled ? Color.primary : Color.secondary)
                        }.font(.ui(.caption)).padding(.horizontal, 9).padding(.vertical, 4)

                    }
                }
                .menuStyle(.button).menuIndicator(.hidden).buttonStyle(ChipButtonStyle())
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.bottom, 8)
                List(selection: $model.selectedScheduledJobID) {
                    if !showingSources {
                    Section("Switchboard") {
                        ForEach(visibleJobs) { job in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 5) {
                                    Text(job.name).font(.ui(.callout).weight(.medium))
                                    if job.keepsChatsFromAutoArchive {
                                        Image(systemName: "lock.fill").font(.ui(.caption2)).foregroundStyle(.secondary)
                                            .help(L10n.text("Новые чаты защищены от автоархивации", "New chats are protected from auto-archiving"))
                                            .accessibilityLabel(L10n.text("Не архивировать чаты автоматически", "Keep run chats from auto-archiving"))
                                    }
                                }
                                Text(job.engine.title + " · " + (job.enabled ? L10n.text("Включено", "Enabled") : L10n.text("Пауза", "Paused"))).font(.ui(.caption)).foregroundStyle(.secondary)
                                Text(model.state.projects.first { $0.id == job.projectID }?.name ?? L10n.text("Проект недоступен", "Project unavailable"))
                                    .font(.ui(.caption)).foregroundStyle(.secondary)
                                if job.enabled, let next = job.nextRun {
                                    Text(jobDate(next, zone: job.schedule.timeZone)).font(.ui(.caption)).foregroundStyle(.secondary)
                                }
                            }.padding(.vertical, 6).tag(job.id.uuidString)
                        }
                    }
                    }
                    if showingSources {
                    Section(L10n.text("Доступны для импорта", "Available to import")) {
                        ForEach(model.jobs.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }) { job in
                            VStack(alignment: .leading) { Text(job.name); Text(job.engine.title).font(.ui(.caption)).foregroundStyle(.secondary) }.tag("source:" + job.id)
                        }
                    }
                    }
                }.listStyle(.sidebar).scrollContentBackground(.hidden)
                    .overlay {
                        if visibleIDs.isEmpty {
                            Text(L10n.text("Ничего не найдено", "No results")).font(.ui(.callout)).foregroundStyle(.secondary)
                        }
                    }
                }.background(DeskPalette.sidebar).frame(minWidth: 220, idealWidth: 260, maxWidth: 340)
                if let job = model.jobLedger.jobs.first(where: { $0.id.uuidString == selection }) {
                    managedDetail(job)
                } else if let source = model.jobs.first(where: { "source:" + $0.id == selection }) {
                    VStack(alignment: .leading) {
                        HStack {
                            Text(L10n.text("Импорт создаёт отдельное задание. Исходное расписание останется без изменений.", "Import creates a separate task. The original schedule stays unchanged.")).font(.ui(.caption))
                            Spacer()
                            Button(L10n.text("Импортировать…", "Import…")) { editing = model.importedJob(source) }.disabled(!model.schedulerReady || source.prompt.isEmpty)
                        }.padding()
                        JobDetail(job: source)
                    }
                } else {
                    EmptyState(icon: "calendar", title: L10n.text("Расписание", "Schedule"), text: L10n.text("Создай задание или выбери существующее для импорта.", "Create a task or select an existing one to import."))
                }
            }
        }
        .onAppear { reconcileSelection() }
        .onChange(of: visibleIDs) { _, _ in reconcileSelection() }
        .onChange(of: routineProjects.map(\.id)) { _, ids in
            if let projectFilter, !ids.contains(projectFilter) { self.projectFilter = nil }
        }
        .background(DeskPalette.canvas)
        .buttonStyle(DeskButtonStyle())
        .sheet(item: $editing) { job in JobEditor(model: model, job: job) }
        .sheet(isPresented: $showingRoutines) { RoutineLibrary(model: model) }
        .confirmationDialog(L10n.text("Удалить задание и историю его запусков?", "Delete this task and its run history?"), isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button(L10n.text("Удалить", "Delete"), role: .destructive) { if let job = deleting { Task { await model.deleteJob(job.id) } }; deleting = nil }
        }
    }
    private func filterLabel(_ title: String, icon: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 14)
            Text(title).lineLimit(1).truncationMode(.middle)
            Image(systemName: "chevron.down").font(.ui(.caption2)).foregroundStyle(.tertiary)
        }.help(title)
    }
    /// Direct menu items avoid the nested submenu produced by a menu-style Picker.
    private func menuChoice<Value: Equatable>(_ title: String, selection: Binding<Value>, value: Value) -> some View {
        Toggle(title, isOn: Binding(get: { selection.wrappedValue == value }, set: { selected in
            if selected { selection.wrappedValue = value }
        }))
    }
    private func detailTab(_ title: String, icon: String, history: Bool) -> some View {
        let selected = showingHistory == history
        return Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { showingHistory = history }
        } label: {
            VStack(spacing: 8) {
                Label(title, systemImage: icon)
                    .font(.ui(.callout).weight(selected ? .semibold : .regular))
                    .foregroundStyle(selected ? DeskPalette.accentDeep : Color.secondary)
                    .padding(.horizontal, 12)
                Rectangle().fill(selected ? DeskPalette.accentDeep : .clear).frame(height: 2)
            }.padding(.top, 8).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .fixedSize().pointingHandCursor()
    }
    private var pageTitle: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L10n.text("Рутины и расписание", "Routines and schedules")).font(.ui(.title2).bold())
            Text(L10n.text("Задания, результаты и библиотека повторяемой работы", "Tasks, results and a library of repeatable work")).font(.ui(.callout)).foregroundStyle(.secondary)
        }
    }
    private var pageActions: some View {
        HStack {
            Button { showingRoutines = true } label: { Label(L10n.text("Библиотека", "Library"), systemImage: "books.vertical") }.buttonStyle(ChipButtonStyle()).fixedSize()
            if refreshing { ProgressView().uiSmallSpinner() }
            Button {
                Task { refreshing = true; await model.refreshJobs(); refreshing = false }
            } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(ChipButtonStyle()).fixedSize()
                .help(L10n.text("Обновить", "Refresh")).accessibilityLabel(L10n.text("Обновить", "Refresh")).disabled(refreshing)
            Button(L10n.text("Создать", "New task"), systemImage: "plus") {
                var job = ManagedJob(); job.projectID = model.projectID; let current = model.profile(model.currentAgent)?.engine == job.engine; job.model = current ? model.currentModel : model.state.model; job.effort = current ? model.effort : ""; job.route = model.defaultRoute; editing = job
            }.disabled(!model.schedulerReady)
        }
    }
    private func jobDate(_ date: Date, zone: String) -> String {
        let formatter = DateFormatter(); formatter.locale = L10n.locale
        formatter.dateStyle = .medium; formatter.timeStyle = .short; formatter.timeZone = TimeZone(identifier: zone)
        return formatter.string(from: date)
    }
    @ViewBuilder private func taskActions(_ job: ManagedJob, active: Bool) -> some View {
                    let blocker = runBlocker(job, active: active)
                    Button(L10n.text("Запустить сейчас", "Run now")) { Task { await model.launchJob(job.id) } }.disabled(blocker != nil)
                        .help(blocker ?? L10n.text("Запустить задание сейчас, не дожидаясь расписания", "Run the task now without waiting for its schedule"))
                    Button(job.enabled ? L10n.text("Пауза", "Pause") : L10n.text("Включить", "Enable")) { Task { await model.toggleJob(job) } }.disabled(active || !model.schedulerReady || (job.schedule.rule.isEmpty && job.schedule.once == nil))
                    Button(L10n.text("Изменить", "Edit")) { editing = job }.disabled(active || !model.schedulerReady)
                    Button(role: .destructive) { deleting = job } label: { Image(systemName: "trash") }.accessibilityLabel(L10n.text("Удалить задание", "Delete task")).disabled(active || !model.schedulerReady)
    }
    /// Why "Run now" is unavailable, or nil when the task can start.
    private func runBlocker(_ job: ManagedJob, active: Bool) -> String? {
        if active { return L10n.text("Задание уже выполняется", "The task is already running") }
        if model.jobLedger.runs.contains(where: { $0.jobID == job.id && $0.status.blocksDuplicate }) {
            return L10n.text("Задание ожидает восстановления лимита. Проверь лимит или отмени ожидание.",
                             "The task is waiting for quota. Check quota or cancel the wait.")
        }
        if !model.schedulerReady { return L10n.text("Планировщик недоступен", "The scheduler is unavailable") }
        if let issue = model.routineIssue(job) { return issue }
        if model.jobLedger.runs.filter({ $0.status.active }).count >= 3 {
            return L10n.text("Уже выполняются три задания. Дождись, пока одно закончится.", "Three tasks are already running. Wait for one to finish.")
        }
        return nil
    }
    @ViewBuilder private func quotaWaitDetails(_ run: JobRun, wait: JobQuotaWait, zone: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let reset = wait.resetAt {
                LabeledContent(L10n.text("Восстановление лимита", "Quota reset"), value: jobDate(reset, zone: zone))
            } else {
                Text(L10n.text("Время восстановления лимита неизвестно", "Quota reset time is unknown"))
                    .foregroundStyle(.secondary)
            }
            LabeledContent(L10n.text("Следующая проверка", "Next check"), value: jobDate(wait.nextCheckAt, zone: zone))
            if let count = wait.coalescedOccurrences, count > 0 {
                Text(L10n.text("Объединено следующих запусков: \(count)", "Later occurrences coalesced: \(count)"))
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button(L10n.text("Проверить лимит", "Check quota")) {
                    Task { await model.checkScheduledQuotaWait(run.id, manual: true) }
                }.disabled(!model.schedulerReady || model.scheduledQuota.checking.contains(run.id) || model.scheduledQuota.cleanup.contains(run.id))
                Button(L10n.text("Отменить ожидание", "Cancel wait")) {
                    Task { await model.stopJob(run) }
                }.disabled(!model.schedulerReady)
            }
        }.font(.ui(.caption))
    }
    private func managedDetail(_ job: ManagedJob) -> some View {
        let active = model.jobLedger.runs.first { $0.jobID == job.id && $0.status.active }
        return ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text(job.name).font(.ui(.title2).bold())
                ViewThatFits(in: .horizontal) {
                    HStack { taskActions(job, active: active != nil) }
                    VStack(alignment: .leading) { taskActions(job, active: active != nil) }
                }
                HStack(spacing: 4) {
                    detailTab(L10n.text("Настройки", "Settings"), icon: "slider.horizontal.3", history: false)
                    detailTab(L10n.text("История запусков", "Run history"), icon: "clock.arrow.circlepath", history: true)
                    Spacer()
                }
                Divider()
                ZStack(alignment: .topLeading) {
                if !showingHistory {
                VStack(alignment: .leading, spacing: 18) {
                RoutineCard {
                LabeledContent(L10n.text("Исполнитель", "Agent"), value: job.engine.title)
                if let routine = job.routine {
                    Text(L10n.text("Рутина", "Routine") + ": \(routine.definition.name) · \(routine.definition.revision.uuidString)").font(.ui(.caption)).textSelection(.enabled)
                    if let issue = model.routineIssue(job) { Text(issue).font(.ui(.caption)).foregroundStyle(DeskPalette.attention) }
                }
                LabeledContent(L10n.text("Проект", "Project"), value: model.state.projects.first { $0.id == job.projectID }?.path ?? L10n.text("Недоступен", "Unavailable"))
                LabeledContent(L10n.text("Часовой пояс", "Time zone"), value: job.schedule.timeZone)
                if let next = job.nextRun, job.enabled { LabeledContent(L10n.text("Следующий запуск", "Next run")) { Text(jobDate(next, zone: job.schedule.timeZone)).textSelection(.enabled) } }
                Text(job.schedule.once != nil ? L10n.text("Однократно", "Once") : job.schedule.rule.isEmpty ? L10n.text("Только вручную", "Manual only") : ScheduledJobs.readableSchedule(job.schedule.rule)).font(.ui(.callout)).textSelection(.enabled)
                if let project = model.state.projects.first(where: { $0.id == job.projectID }) {
                    let role = job.role(project: project, catalog: model.roleCatalog)
                    LabeledContent(L10n.text("Роль запусков", "Run role")) {
                        Text(role.title + (model.runningProfile(role.profile, agent: model.connection(for: job.engine)).audit ? " · " + L10n.text("аудит", "audit") : "")).textSelection(.enabled)
                    }
                }
                LabeledContent(L10n.text("Автоархивация чатов", "Chat auto-archiving"),
                               value: job.keepsChatsFromAutoArchive
                                   ? L10n.text("Не архивировать автоматически", "Keep from auto-archiving")
                                   : L10n.text("По общим настройкам", "Follow global setting"))
                if !model.traits(model.connection(for: job.engine)).contains(.catalogModels) {
                    Text(L10n.text("Каждый запуск создаёт новый чат с ролью задания (не выше роли проекта для заданий).", "Each run creates a new chat with the job's role (never above the project's job role).")).font(.ui(.caption)).foregroundStyle(.secondary)
                } else {
                    Text(L10n.text("Claude Code использует существующий вход и правила разрешений CLI. Новые запросы разрешений отклоняются; результат сохраняется здесь. Проверенная версия \(AgentIntegrationFactory.claudeVersion); другие версии \(AgentIntegrationFactory.claudeBranch).x запускаются как непроверенные.", "Claude Code uses existing CLI sign-in and permission rules. New permission requests are denied; results are saved here. Verified version \(AgentIntegrationFactory.claudeVersion); other \(AgentIntegrationFactory.claudeBranch).x versions run as unverified.")).font(.ui(.caption)).foregroundStyle(.secondary)
                }
                }
                RoutineCard {
                    Text(L10n.text("Инструкции", "Instructions")).font(.ui(.headline))
                    Text(job.prompt).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                }.transition(.opacity)
                } else {
                VStack(alignment: .leading, spacing: 18) {
                Text(L10n.text("История запусков", "Run history")).font(.ui(.headline))
                if !model.jobLedger.runs.contains(where: { $0.jobID == job.id }) {
                    RoutineNotice(icon: "clock", text: L10n.text("Запусков пока нет. Здесь появятся результаты и ссылки на чаты.", "No runs yet. Results and conversation links will appear here."))
                }
                let entries = RunHistoryEntry.group(model.jobLedger.runs.filter { $0.jobID == job.id }.sorted { $0.started > $1.started })
                LazyVStack(alignment: .leading, spacing: 18) {
                ForEach(entries.prefix(historyLimit)) { entry in
                    switch entry {
                    case .skipped(let runs): skippedSummary(runs, zone: job.schedule.timeZone)
                    case .run(let run): runCard(run, job: job)
                    }
                }
                if entries.count > historyLimit {
                    Button(L10n.text("Показать ещё (\(entries.count - historyLimit))", "Show more (\(entries.count - historyLimit))")) { historyLimit += Self.historyPage }
                }
                }
                }.transition(.opacity)
                }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
        }
        .onChange(of: job.id) { _, _ in historyLimit = Self.historyPage }
    }
    /// One card for consecutive checks whose pre-run command found nothing new: no agent ran, so there is nothing to open.
    private func skippedSummary(_ runs: [JobRun], zone: String) -> some View {
        RoutineCard {
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: "checkmark.circle").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.text("Нового нет · последняя проверка \(jobDate(runs[0].started, zone: zone))",
                                   "Nothing new · last check \(jobDate(runs[0].started, zone: zone))")).font(.ui(.callout))
                    Text(runs.count == 1
                         ? L10n.text("Проверка перед запуском не нашла нового; агент не запускался.", "The pre-run check found nothing new; the agent did not run.")
                         : L10n.text("Проверок: \(runs.count), с \(jobDate(runs[runs.count - 1].started, zone: zone)). Агент не запускался, лимиты не тратились.",
                                     "\(runs.count) checks since \(jobDate(runs[runs.count - 1].started, zone: zone)). The agent did not run and used no limits."))
                        .font(.ui(.caption)).foregroundStyle(.secondary)
                }
                Spacer()
            }
        }
    }
    private func runCard(_ run: JobRun, job: ManagedJob) -> some View {
                    RoutineCard {
                        HStack {
                            Text(jobDate(run.started, zone: job.schedule.timeZone)).font(.ui(.callout))
                            Text(run.status.title).font(.ui(.caption)).foregroundStyle(.secondary)
                            Spacer()
                            if run.status.active { Button(L10n.text("Остановить", "Stop")) { Task { await model.stopJob(run) } } }
                            if let id = run.threadID, let chat = model.state.chats.first(where: { $0.id == id }) {
                                Button(L10n.text("Открыть чат", "Open chat")) { Task { await model.openChat(chat) } }
                            }
                        }
                        if run.status == .waitingForQuota, let wait = run.quotaWait {
                            quotaWaitDetails(run, wait: wait, zone: job.schedule.timeZone)
                        }
                        if run.threadID == nil && [.blocked, .failed].contains(run.status) {
                            Text(L10n.text("Запуск остановился до создания чата. Подробности доступны в результате запуска; повторить можно кнопкой «Запустить сейчас».", "This run stopped before a chat was created. See the run output for details; use Run now to try again."))
                                .font(.ui(.caption)).foregroundStyle(.secondary)
                        }
                        if !run.output.isEmpty {
                            DisclosureGroup(L10n.text("Результат запуска", "Run output")) {
                                Text(run.output).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
                            }
                        }
                        if let routine = run.routine {
                            DisclosureGroup(L10n.text("Рутина этого запуска", "Routine used for this run")) {
                                Text((try? routine.prompt()) ?? L10n.text("Сохранённая рутина недоступна", "Saved routine unavailable")).font(.ui(.caption)).textSelection(.enabled)
                            }
                        }
                        if run.status == .uncertain { Text(L10n.text("Результат этого запуска не подтверждён. Автоматического повтора не было; настройки расписания не изменились. Перед ручным повтором проверь результат.", "This run's outcome is unconfirmed. No automatic retry was made; schedule settings are unchanged. Check the outcome before retrying manually.")).font(.ui(.caption)).foregroundStyle(DeskPalette.attention) }
                    }
    }
}

/// Run history row: a real run, or consecutive "nothing new" skips collapsed into one entry (newest first).
enum RunHistoryEntry: Identifiable {
    case run(JobRun)
    case skipped([JobRun])
    var id: UUID {
        switch self {
        case .run(let run): return run.id
        case .skipped(let runs): return runs[0].id
        }
    }
    static func group(_ runs: [JobRun]) -> [RunHistoryEntry] {
        var result: [RunHistoryEntry] = []
        var pending: [JobRun] = []
        for run in runs {
            if run.status == .skipped && run.threadID == nil && run.output.isEmpty { pending.append(run); continue }
            if !pending.isEmpty { result.append(.skipped(pending)); pending = [] }
            result.append(.run(run))
        }
        if !pending.isEmpty { result.append(.skipped(pending)) }
        return result
    }
}

struct JobEditor: View {
    @ObservedObject var model: DeskModel
    @State var job: ManagedJob
    @Environment(\.dismiss) private var dismiss
    @State private var saving = false
    @State private var validation: String?
    @State private var mode: String
    init(model: DeskModel, job: ManagedJob) {
        self.model = model; self._job = State(initialValue: job)
        self._mode = State(initialValue: job.schedule.once != nil ? "once" : job.schedule.rule.isEmpty ? "manual" : "rule")
    }
    /// Model and effort choices come from the selected agent's catalog or discovered model list.
    private var catalog: AgentModelCatalog? { model.modelCatalog(model.connection(for: job.engine)) }
    private var catalogModels: Bool { catalog != nil }
    private var listedModels: [AgentModelInfo] { model.agentState(model.connection(for: job.engine)).models }
    private var effortLevels: [AgentModelCatalog.Level] {
        if let catalog { return catalog.efforts }
        let selected = job.model.isEmpty
            ? listedModels.first(where: \.isDefault)
            : listedModels.first { $0.id == job.model }
        return (selected?.efforts ?? []).map { .init(id: $0, title: $0) }
    }
    private var optimizerPlugins: Bool { model.traits(model.connection(for: job.engine)).contains(.optimizerPlugins) }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.text("Настройка задания", "Task setup")).font(.ui(.title2).bold())
            Text(L10n.text("Выбери исполнителя, инструкции и время запуска.", "Choose an agent, instructions and run time.")).font(.ui(.callout)).foregroundStyle(.secondary)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: .ui(14)) {
                    DeskSettingsCard(L10n.text("Основное", "Basics")) {
                        TextField(L10n.text("Название", "Name"), text: $job.name)
                            .textFieldStyle(.roundedBorder)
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
                        DeskLabeledSelect(
                            title: L10n.text("Проект", "Project"),
                            selection: $job.projectID,
                            options: [DeskSelectOption(value: nil as UUID?, title: L10n.text("Выбери проект", "Choose a project"))]
                                + model.state.projects.map { DeskSelectOption(value: Optional($0.id), title: $0.name) }
                        )
                        DeskLabeledSelect(
                            title: L10n.text("Роль", "Role"),
                            selection: $job.roleID,
                            options: [DeskSelectOption(value: nil as String?, title: L10n.text("Как у проекта", "Project default"))]
                                + model.roleCatalog.scheduled.map { DeskSelectOption(value: Optional($0.id), title: $0.title) }
                        )
                        if let project = model.state.projects.first(where: { $0.id == job.projectID }) {
                            let role = job.role(project: project, catalog: model.roleCatalog)
                            Text(L10n.text("Запуски пойдут с ролью «\(role.title)»: \(role.summary) Роль не поднимается выше роли проекта для заданий.", "Runs use the \(role.title) role: \(role.summary) Never above the project's job role.")).font(.ui(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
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
                            HStack {
                                TextField(L10n.text("Модель", "Model"), text: $job.model, prompt: Text(L10n.text("По умолчанию", "Default")))
                                    .textFieldStyle(.roundedBorder)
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
                    }
                    DeskSettingsCard(L10n.text("Инструкции и исполнитель", "Instructions and agent")) {
                        Menu {
                            ForEach(model.routines) { routine in
                                Button(routine.name) {
                                    do {
                                        let invocation = RoutineInvocation(definition: routine)
                                        job.prompt = try invocation.prompt(); job.routine = invocation
                                    } catch { validation = error.localizedDescription }
                                }
                            }
                        } label: {
                            HStack(spacing: .ui(5)) {
                                Text(L10n.text("Использовать рутину", "Use routine"))
                                Image(systemName: "chevron.up.chevron.down").font(.ui(size: 9.5, weight: .semibold)).foregroundStyle(DeskPalette.muted)
                            }
                            .font(.ui(.callout)).foregroundStyle(DeskPalette.ink)
                            .padding(.horizontal, .ui(10)).frame(minHeight: .ui(28))
                            .background(DeskPalette.subtle, in: RoundedRectangle(cornerRadius: .ui(8), style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: .ui(8), style: .continuous).strokeBorder(DeskPalette.border, lineWidth: 1))
                        }
                        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().pointingHandCursor()
                        if let routine = job.routine {
                            Text(L10n.text("Сохранённая версия рутины", "Frozen routine revision") + ": \(routine.definition.name) · \(routine.definition.revision.uuidString)").font(.ui(.caption)).textSelection(.enabled)
                            TextField(L10n.text("Входные данные этого задания", "Input for this task"), text: Binding(get: { job.routine?.input ?? "" }, set: { value in
                                job.routine?.input = value
                                do { job.prompt = try job.routine?.prompt() ?? ""; validation = nil }
                                catch { job.prompt = ""; validation = error.localizedDescription }
                            }), axis: .vertical)
                                .textFieldStyle(.roundedBorder)
                            if let issue = model.routineIssue(job) { Text(issue).foregroundStyle(DeskPalette.attention).font(.ui(.caption)) }
                            Button(L10n.text("Преобразовать в обычные инструкции", "Convert to plain instructions")) { job.routine = nil }
                                .buttonStyle(DeskButtonStyle(compact: true))
                        }
                        if optimizerPlugins {
                            DeskLabeledSelect(
                                title: L10n.text("Маршрут", "Route"),
                                selection: $job.route,
                                options: model.availableRoutes.map { route in
                                    DeskSelectOption(value: route, title: model.routeTitle(route), disabled: model.routeCompatibilityIssue(route) != nil)
                                }
                            )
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
                        Divider()
                        ScheduledBrowserImportEditor(policy: $job.browserSessionImport)
                        if catalogModels {
                            if job.route != .direct {
                                Text(model.routeCompatibilityIssue(job.route, agent: job.engine.agentID) ?? "").foregroundStyle(DeskPalette.attention).font(.ui(.caption))
                                Button(L10n.text("Работать напрямую", "Work directly")) { job.route = .direct }
                                    .buttonStyle(DeskButtonStyle(compact: true))
                            }
                            Text(L10n.text("Claude работает в профиле Claude приложения, как обычный чат: каждый запуск появляется чатом, который можно продолжить. Разрешения задаёт режим доступа проекта; при полном доступе действия коннекторов claude.ai (Gmail, Calendar…) выполняются без подтверждения. Нужен вход по подписке Claude в настройках.", "Claude runs in the app's Claude profile like a regular chat: each run appears as a chat you can continue. The project's access mode sets permissions; with full access, claude.ai connector actions (Gmail, Calendar…) run without approval. Requires signing in with your Claude subscription in settings.")).font(.ui(.caption)).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    DeskSettingsCard(L10n.text("Проверка перед запуском", "Pre-run check")) {
                        TextField(L10n.text("Команда", "Command"), text: Binding(get: { job.precondition?.command ?? "" }, set: { value in
                            job.precondition = value.isEmpty ? nil : JobPrecondition(command: value, timeout: job.precondition?.timeout ?? 60)
                        }), prompt: Text(verbatim: "python3 scripts/new-mail.py"), axis: .vertical)
                            .font(.system(.body, design: .monospaced))
                            .textFieldStyle(.roundedBorder)
                        if job.precondition != nil {
                            Stepper(value: Binding(get: { job.precondition?.timeout ?? 60 }, set: { job.precondition?.timeout = $0 }),
                                    in: 5...JobPrecondition.maximumTimeout, step: 5) {
                                Text(L10n.text("Лимит времени: \(Int(job.precondition?.timeout ?? 60)) с", "Time limit: \(Int(job.precondition?.timeout ?? 60)) s"))
                            }
                        }
                        Text(L10n.text("Необязательно. Команда выполняется в папке проекта перед каждым запуском, без модели и без подтверждения. Код 0: агент запускается, а вывод команды добавляется к заданию. Код 1: запуск пропускается («нового нет»), лимиты не тратятся. Другой код или превышение лимита времени: запуск помечается как требующий внимания. Агенты не могут задать или изменить эту команду.", "Optional. The command runs in the project folder before each run, without a model and without approval. Exit 0: the agent starts and the command's output is added to the instructions. Exit 1: the run is skipped (\"nothing new\") and uses no limits. Any other exit or the time limit: the run is marked as needing attention. Agents cannot set or change this command."))
                            .font(.ui(.caption)).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                    }
                    DeskSettingsCard(L10n.text("Расписание", "Schedule")) {
                        DeskLabeledSelect(
                            title: L10n.text("Расписание", "Schedule"),
                            selection: $mode,
                            options: [
                                DeskSelectOption(value: "rule", title: L10n.text("Повторять", "Repeat")),
                                DeskSelectOption(value: "once", title: L10n.text("Однократно", "Once")),
                                DeskSelectOption(value: "manual", title: L10n.text("Вручную", "Manual"))
                            ]
                        )
                        .onChange(of: mode) { _, value in
                            if value == "once" { job.schedule.once = Date().addingTimeInterval(3600) }
                            else { job.schedule.once = nil }
                            if value == "manual" { job.schedule.rule = ""; job.enabled = false }
                            if value == "rule" && job.schedule.rule.isEmpty { job.schedule.rule = "FREQ=DAILY;BYHOUR=9;BYMINUTE=0" }
                        }
                        if mode == "once" {
                            DatePicker(L10n.text("Дата и время", "Date and time"), selection: Binding(get: { job.schedule.once ?? Date() }, set: { job.schedule.once = $0 })).environment(\.timeZone, TimeZone(identifier: job.schedule.timeZone) ?? .current)
                        } else if mode == "rule" {
                            HStack(spacing: .ui(8)) {
                                Button(L10n.text("Каждый час", "Hourly")) { job.schedule.rule = "FREQ=HOURLY;INTERVAL=1" }
                                Button(L10n.text("Ежедневно", "Daily")) { job.schedule.rule = "FREQ=DAILY;BYHOUR=9;BYMINUTE=0" }
                                Button(L10n.text("Будни", "Weekdays")) { job.schedule.rule = "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR;BYHOUR=9;BYMINUTE=0" }
                            }
                            .buttonStyle(DeskButtonStyle(compact: true))
                            if simpleDailyTime {
                                DatePicker(L10n.text("Время запуска", "Run at"), selection: scheduleTime, displayedComponents: .hourAndMinute)
                                    .environment(\.timeZone, TimeZone(identifier: job.schedule.timeZone) ?? .current)
                            }
                            if intervalFrequency != nil {
                                Stepper(value: scheduleInterval, in: 1...1440) {
                                    Text(intervalFrequency == "HOURLY"
                                         ? L10n.text("Каждые \(scheduleInterval.wrappedValue) ч.", "Every \(scheduleInterval.wrappedValue) hr")
                                         : L10n.text("Каждые \(scheduleInterval.wrappedValue) мин.", "Every \(scheduleInterval.wrappedValue) min"))
                                }
                            }
                            DisclosureGroup(L10n.text("Точное правило расписания", "Exact schedule rule")) {
                                VStack(alignment: .leading, spacing: 6) {
                                    TextField("RRULE", text: $job.schedule.rule).textFieldStyle(.roundedBorder)
                                    Text(L10n.text("Минуты: FREQ=MINUTELY;INTERVAL=15. Дни недели: MO,TU,WE,TH,FR,SA,SU. Можно указать несколько часов через запятую.", "Minutes: FREQ=MINUTELY;INTERVAL=15. Weekdays: MO,TU,WE,TH,FR,SA,SU. Multiple hours can be separated by commas.")).font(.ui(.caption)).foregroundStyle(.secondary)
                                }.padding(.top, 6)
                            }
                        }
                        TextField(L10n.text("Часовой пояс", "Time zone"), text: $job.schedule.timeZone)
                            .textFieldStyle(.roundedBorder)
                        if job.source != nil {
                            Text(L10n.text("Импорт переносит только инструкции. История исходного чата, рабочие деревья и разрешения не переносятся. Проверь проект, модель, время и часовой пояс. Перед включением отключи исходное расписание.", "Import transfers instructions only. Source chat history, worktrees and permissions are not transferred. Review the project, model, time and time zone. Disable the original schedule before enabling this one.")).font(.ui(.caption))
                            Toggle(L10n.text("Исходное расписание отключено", "I disabled the original schedule"), isOn: $job.sourceDisabled)
                                .toggleStyle(.switch)
                        }
                        Toggle(L10n.text("Включить расписание", "Enable schedule"), isOn: $job.enabled)
                            .toggleStyle(.switch)
                            .disabled(mode == "manual")
                        Toggle(L10n.text("Не архивировать чаты автоматически", "Keep run chats from auto-archiving"),
                               isOn: Binding(get: { job.keepsChatsFromAutoArchive }, set: { job.keepChatsActive = $0 ? true : nil }))
                            .toggleStyle(.switch)
                        Text(L10n.text("Новые чаты этого задания останутся активными при автоархивации. Чаты с открытыми важными сообщениями (BLOCKER и ошибки запуска) не архивируются автоматически в любом случае.",
                                       "New chats created by this task stay active during auto-archiving. Chats with open important messages (BLOCKER and run problems) are never auto-archived either way."))
                            .font(.ui(.caption)).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                    }
                    DeskSettingsCard {
                        RoutineTextField(label: L10n.text("Инструкции", "Instructions"), text: $job.prompt).disabled(job.routine != nil)
                    }
                }
                .padding(.vertical, 2)
            }
            .disabled(saving)
            if let validation { Text(validation).foregroundStyle(DeskPalette.problem).font(.ui(.caption)) }
            Divider()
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
        }.padding(24).frame(width: 720, height: 740).deskSheetSurface()
            .interactiveDismissDisabled(saving).task { await model.loadRoutines() }

    }
    private var ruleFields: [String: String] {
        let rule = job.schedule.rule.replacingOccurrences(of: "RRULE:", with: "")
        return rule.split(separator: ";").reduce(into: [:]) { result, part in
            let pair = part.split(separator: "=", maxSplits: 1)
            if pair.count == 2 { result[String(pair[0])] = String(pair[1]) }
        }
    }
    private var simpleDailyTime: Bool {
        ["DAILY", "WEEKLY"].contains(ruleFields["FREQ"] ?? "") && Int(ruleFields["BYHOUR"] ?? "") != nil && Int(ruleFields["BYMINUTE"] ?? "") != nil
    }
    private var intervalFrequency: String? {
        let fields = ruleFields
        return Set(fields.keys).isSubset(of: ["FREQ", "INTERVAL"]) && ["HOURLY", "MINUTELY"].contains(fields["FREQ"] ?? "") ? fields["FREQ"] : nil
    }
    private var scheduleInterval: Binding<Int> {
        Binding(get: { Int(ruleFields["INTERVAL"] ?? "1") ?? 1 }, set: { job.schedule.rule = "FREQ=" + (intervalFrequency ?? "HOURLY") + ";INTERVAL=\($0)" })
    }
    private var scheduleTime: Binding<Date> {
        Binding(get: {
            var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: job.schedule.timeZone) ?? .current
            return calendar.date(bySettingHour: Int(ruleFields["BYHOUR"] ?? "9") ?? 9, minute: Int(ruleFields["BYMINUTE"] ?? "0") ?? 0, second: 0, of: Date()) ?? Date()
        }, set: { date in
            var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: job.schedule.timeZone) ?? .current
            var fields = ruleFields; fields["BYHOUR"] = String(calendar.component(.hour, from: date)); fields["BYMINUTE"] = String(calendar.component(.minute, from: date))
            job.schedule.rule = fields.keys.sorted().map { $0 + "=" + fields[$0]! }.joined(separator: ";")
        })
    }

}
