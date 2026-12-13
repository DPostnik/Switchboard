import SwiftUI
import ContextTranscript
import ContextCore
import AgentContract

struct JobsView: View {
    enum StatusFilter: String, CaseIterable, Hashable {
        case all, active, paused
        var title: String {
            switch self {
            case .all: L10n.text("Все", "All")
            case .active: L10n.text("Активные", "Active")
            case .paused: L10n.text("Пауза", "Paused")
            }
        }
    }

    @ObservedObject var model: DeskModel
    private var selection: String? { model.selectedScheduledJobID }
    @State private var editing: ManagedJob?
    @State private var deleting: ManagedJob?
    @State private var showingRoutines = false
    @State private var search = ""
    @State private var refreshing = false
    @State private var projectFilter: UUID?
    @State private var statusFilter: StatusFilter = .all
    @State private var showingSources = false
    @State private var activeSectionExpanded = true
    @State private var pausedSectionExpanded = true
    @State private var promptExpanded = false
    /// History entries rendered so far; "Show more" adds a page, switching tasks resets it.
    @State private var historyLimit = JobsView.historyPage
    static let historyPage = 40
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var visibleJobs: [ManagedJob] {
        model.jobLedger.jobs.filter { job in
            let matchesProject = projectFilter == nil || job.projectID == projectFilter
            let matchesStatus: Bool = switch statusFilter {
            case .all: true
            case .active: job.enabled
            case .paused: !job.enabled
            }
            let matchesSearch = search.isEmpty
                || job.name.localizedCaseInsensitiveContains(search)
                || job.prompt.localizedCaseInsensitiveContains(search)
            return matchesProject && matchesStatus && matchesSearch
        }
    }

    private var enabledVisibleJobs: [ManagedJob] { visibleJobs.filter(\.enabled) }
    private var pausedVisibleJobs: [ManagedJob] { visibleJobs.filter { !$0.enabled } }

    private var routineProjects: [Project] {
        let ids = Set(model.jobLedger.jobs.compactMap(\.projectID))
        return model.state.projects.filter { ids.contains($0.id) }
    }

    private var filteredSources: [ScheduledJob] {
        model.jobs.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }
    }

    private var visibleIDs: [String] {
        if showingSources { return filteredSources.map { "source:" + $0.id } }
        if statusFilter == .all {
            return (enabledVisibleJobs + pausedVisibleJobs).map { $0.id.uuidString }
        }
        return visibleJobs.map { $0.id.uuidString }
    }

    private func reconcileSelection() {
        if !visibleIDs.contains(selection ?? "") { model.selectedScheduledJobID = visibleIDs.first }
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            DeskPalette.border.frame(height: 1)
            HSplitView {
                sidebar
                    .background(DeskPalette.sidebar)
                    .frame(minWidth: 230, idealWidth: 270, maxWidth: 340)
                detailArea
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear { reconcileSelection() }
        .onChange(of: visibleIDs) { _, _ in reconcileSelection() }
        .onChange(of: routineProjects.map(\.id)) { _, ids in
            if let projectFilter, !ids.contains(projectFilter) { self.projectFilter = nil }
        }
        .background(DeskPalette.canvas)
        .disclosureGroupStyle(PointerDisclosureStyle())
        .sheet(item: $editing) { job in JobEditor(model: model, job: job) }
        .sheet(isPresented: $showingRoutines) { RoutineLibrary(model: model) }
        .confirmationDialog(
            L10n.text("Удалить рутину и историю её запусков?", "Delete this routine and its run history?"),
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })
        ) {
            Button(L10n.text("Удалить", "Delete"), role: .destructive) {
                if let job = deleting { Task { await model.deleteJob(job.id) } }
                deleting = nil
            }
        }
    }

    // MARK: Top bar

    private var topBar: some View {
        HStack(spacing: .ui(10)) {
            HStack(spacing: .ui(6)) {
                Text(L10n.text("Рутины", "Routines"))
                    .font(.ui(.title3).weight(.semibold))
                    .foregroundStyle(DeskPalette.ink)
                if !model.schedulerReady {
                    Label(L10n.text("Планировщик недоступен", "Scheduler unavailable"), systemImage: "exclamationmark.triangle.fill")
                        .font(.ui(.caption).weight(.medium))
                        .foregroundStyle(DeskPalette.problem)
                        .padding(.horizontal, .ui(8)).padding(.vertical, .ui(3))
                        .background(DeskPalette.problemWash, in: Capsule())
                        .help(L10n.text("Проверь сообщение об ошибке и перезапусти приложение.", "Check the error message and restart the app."))
                } else {
                    Image(systemName: "info.circle")
                        .font(.ui(.callout))
                        .foregroundStyle(DeskPalette.muted)
                        .help(L10n.text("Запуски работают, пока Switchboard открыт и Mac не спит. После простоя выполняется один пропущенный запуск. До трёх одновременно.",
                                        "Tasks run while Switchboard is open and your Mac is awake. After downtime, each due task runs once. Up to three runs at a time."))
                        .accessibilityLabel(L10n.text("О работе планировщика", "About the scheduler"))
                }
            }
            Spacer(minLength: .ui(12))
            if refreshing { ProgressView().uiSmallSpinner() }
            Button {
                Task { refreshing = true; await model.refreshJobs(); refreshing = false }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(DeskButtonStyle(compact: true))
            .help(L10n.text("Обновить", "Refresh"))
            .accessibilityLabel(L10n.text("Обновить", "Refresh"))
            .disabled(refreshing)
            Menu {
                Button { showingRoutines = true } label: {
                    Label(L10n.text("Библиотека шаблонов…", "Template library…"), systemImage: "books.vertical")
                }
                Button {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.24, extraBounce: 0)) {
                        showingSources.toggle()
                    }
                } label: {
                    if showingSources {
                        Label(L10n.text("Вернуться к рутинам", "Back to routines"), systemImage: "repeat")
                    } else {
                        let countSuffix = model.jobs.isEmpty ? "" : " (\(model.jobs.count))"
                        Label(L10n.text("Старые расписания", "Old schedules") + countSuffix, systemImage: "archivebox")
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.ui(.callout).weight(.medium))
                    .foregroundStyle(DeskPalette.inkSoft)
                    .frame(width: .ui(28), height: .ui(28))
                    .background(DeskPalette.surface, in: RoundedRectangle(cornerRadius: .ui(8), style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: .ui(8), style: .continuous).strokeBorder(DeskPalette.border, lineWidth: 1))
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().pointingHandCursor()
            .help(L10n.text("Ещё", "More"))
            .accessibilityLabel(L10n.text("Дополнительные действия", "More actions"))
            Button {
                var job = ManagedJob()
                job.projectID = model.projectID
                let current = model.profile(model.currentAgent)?.engine == job.engine
                job.model = current ? model.currentModel : model.state.model
                job.effort = current ? model.effort : ""
                job.route = model.defaultRoute
                job.enabled = true
                editing = job
            } label: {
                Label(L10n.text("Новая рутина", "New routine"), systemImage: "plus")
            }
            .buttonStyle(DeskButtonStyle(kind: .primary, compact: true))
            .disabled(!model.schedulerReady)
        }
        .padding(.horizontal, .ui(18)).padding(.vertical, .ui(12))
    }

    // MARK: Sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            VStack(spacing: .ui(8)) {
                DeskSearchField(
                    prompt: showingSources ? L10n.text("Найти расписание", "Find a schedule") : L10n.text("Найти рутину", "Find a routine"),
                    text: $search,
                    clearable: true
                )
                if showingSources {
                    HStack(spacing: .ui(6)) {
                        Button {
                            withAnimation(reduceMotion ? nil : .snappy(duration: 0.24, extraBounce: 0)) {
                                showingSources = false
                            }
                        } label: {
                            Label(L10n.text("К рутинам", "Routines"), systemImage: "chevron.left")
                        }
                        .buttonStyle(DeskButtonStyle(kind: .text, compact: true))
                        Spacer(minLength: 0)
                        Text(L10n.text("Старые расписания", "Old schedules"))
                            .font(.ui(.caption).weight(.medium))
                            .foregroundStyle(DeskPalette.muted)
                    }
                    .transition(reduceMotion ? .identity : .opacity.combined(with: .move(edge: .top)))
                } else {
                    DeskSegmentedControl(
                        title: L10n.text("Статус рутин", "Routine status"),
                        selection: $statusFilter,
                        options: StatusFilter.allCases.map { DeskSelectOption(value: $0, title: $0.title) }
                    )
                    if routineProjects.count > 1 {
                        DeskSelect(
                            title: L10n.text("Проект", "Project"),
                            selection: $projectFilter,
                            options: [DeskSelectOption(value: nil as UUID?, title: L10n.text("Все проекты", "All projects"))]
                                + routineProjects.map { DeskSelectOption(value: Optional($0.id), title: $0.name) },
                            fullWidth: true
                        )
                    }
                }
            }
            .padding(.ui(10))
            .animation(reduceMotion ? nil : .snappy(duration: 0.24, extraBounce: 0), value: showingSources)

            ScrollView {
                VStack(alignment: .leading, spacing: .ui(8)) {
                    if showingSources {
                        if !filteredSources.isEmpty {
                            Text(L10n.text("Доступны для импорта", "Available to import"))
                                .font(.ui(.caption).weight(.semibold))
                                .foregroundStyle(DeskPalette.muted)
                                .padding(.horizontal, .ui(8)).padding(.top, .ui(2))
                            VStack(alignment: .leading, spacing: .ui(2)) {
                                ForEach(filteredSources) { source in
                                    let rowID = "source:" + source.id
                                    RoutineSidebarRowButton(selected: selection == rowID) {
                                        selectRow(rowID)
                                    } content: {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(source.name)
                                                .font(.ui(.callout).weight(.medium))
                                                .foregroundStyle(DeskPalette.ink)
                                                .lineLimit(1)
                                            Text(source.engine.title)
                                                .font(.ui(.caption))
                                                .foregroundStyle(DeskPalette.muted)
                                        }
                                    }
                                }
                            }
                        }
                    } else if statusFilter == .all {
                        if !enabledVisibleJobs.isEmpty {
                            RoutineSidebarSection(
                                title: L10n.text("Активные (\(enabledVisibleJobs.count))", "Active (\(enabledVisibleJobs.count))"),
                                expanded: $activeSectionExpanded
                            ) {
                                ForEach(enabledVisibleJobs) { job in routineRowButton(job) }
                            }
                        }
                        if !pausedVisibleJobs.isEmpty {
                            RoutineSidebarSection(
                                title: L10n.text("На паузе (\(pausedVisibleJobs.count))", "Paused (\(pausedVisibleJobs.count))"),
                                expanded: $pausedSectionExpanded
                            ) {
                                ForEach(pausedVisibleJobs) { job in routineRowButton(job) }
                            }
                        }
                    } else {
                        VStack(alignment: .leading, spacing: .ui(2)) {
                            ForEach(visibleJobs) { job in routineRowButton(job) }
                        }
                    }
                }
                .padding(.horizontal, .ui(8)).padding(.vertical, .ui(6))
                .frame(maxWidth: .infinity, alignment: .leading)
                .animation(reduceMotion ? nil : .snappy(duration: 0.24, extraBounce: 0), value: statusFilter)
                .animation(reduceMotion ? nil : .snappy(duration: 0.24, extraBounce: 0), value: showingSources)
                .animation(reduceMotion ? nil : .snappy(duration: 0.22, extraBounce: 0), value: projectFilter)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: search)
            }
            .overlay {
                if visibleIDs.isEmpty {
                    Text(emptyListText)
                        .font(.ui(.callout))
                        .foregroundStyle(DeskPalette.muted)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, .ui(16))
                        .transition(reduceMotion ? .identity : .opacity)
                }
            }
        }
    }

    private func selectRow(_ id: String) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
            model.selectedScheduledJobID = id
        }
    }

    private func routineRowButton(_ job: ManagedJob) -> some View {
        let active = activeRun(for: job)
        let blocker = runBlocker(job, active: active != nil)
        let manualOnly = job.schedule.rule.isEmpty && job.schedule.once == nil
        return RoutineSidebarRowButton(selected: selection == job.id.uuidString) {
            selectRow(job.id.uuidString)
        } content: {
            sidebarRow(job)
        }
        .contextMenu {
            Button(L10n.text("Запустить сейчас", "Run now")) {
                Task { await model.launchJob(job.id) }
            }
            .disabled(blocker != nil)
            if !manualOnly {
                Button(job.enabled ? L10n.text("Поставить на паузу", "Pause") : L10n.text("Включить", "Enable")) {
                    Task { await model.toggleJob(job) }
                }
                .disabled(active != nil || !model.schedulerReady)
            }
            Button(L10n.text("Изменить", "Edit")) { editing = job }
                .disabled(active != nil || !model.schedulerReady)
            Divider()
            Button(L10n.text("Удалить рутину", "Delete routine"), role: .destructive) { deleting = job }
                .disabled(active != nil || !model.schedulerReady)
        }
    }

    private var emptyListText: String {
        if !search.isEmpty { return L10n.text("Ничего не найдено", "No results") }
        if showingSources { return L10n.text("Старых расписаний нет", "No old schedules") }
        switch statusFilter {
        case .all: return L10n.text("Рутин пока нет", "No routines yet")
        case .active: return L10n.text("Нет активных рутин", "No active routines")
        case .paused: return L10n.text("Нет рутин на паузе", "No paused routines")
        }
    }

    private func latestRun(for job: ManagedJob) -> JobRun? {
        model.jobLedger.runs.filter { $0.jobID == job.id }.max { $0.started < $1.started }
    }

    private func activeRun(for job: ManagedJob) -> JobRun? {
        model.jobLedger.runs.first { $0.jobID == job.id && $0.status.active }
    }

    private func waitingRun(for job: ManagedJob) -> JobRun? {
        model.jobLedger.runs.first { $0.jobID == job.id && $0.status == .waitingForQuota }
    }

    private func statusDotColor(for job: ManagedJob, active: JobRun?, waiting: JobRun?, latest: JobRun?) -> Color {
        if active != nil { return DeskPalette.accent }
        if waiting != nil { return DeskPalette.attention }
        if let latest, [.failed, .blocked].contains(latest.status) { return DeskPalette.problem }
        if latest?.status == .uncertain { return DeskPalette.attention }
        return job.enabled ? DeskPalette.positive : DeskPalette.muted.opacity(0.45)
    }

    private func sidebarRow(_ job: ManagedJob) -> some View {
        let active = activeRun(for: job)
        let waiting = waitingRun(for: job)
        let latest = latestRun(for: job)
        let projectName = model.state.projects.first { $0.id == job.projectID }?.name
        let subtitleParts = [shortSchedule(job), projectFilter == nil ? projectName : nil].compactMap { $0 }

        return HStack(alignment: .center, spacing: .ui(8)) {
            Circle()
                .fill(statusDotColor(for: job, active: active, waiting: waiting, latest: latest))
                .frame(width: .ui(7), height: .ui(7))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: .ui(4)) {
                    Text(job.name)
                        .font(.ui(.callout).weight(.medium))
                        .foregroundStyle(job.enabled || active != nil ? DeskPalette.ink : DeskPalette.inkSoft)
                        .lineLimit(1)
                    if job.keepsChatsFromAutoArchive {
                        Image(systemName: "lock.fill")
                            .font(.ui(.caption2))
                            .foregroundStyle(DeskPalette.muted)
                            .help(L10n.text("Новые чаты защищены от автоархивации", "New chats are protected from auto-archiving"))
                            .accessibilityLabel(L10n.text("Не архивировать чаты автоматически", "Keep run chats from auto-archiving"))
                    }
                }
                if active != nil {
                    Text(L10n.text("Выполняется…", "Running…"))
                        .font(.ui(.caption))
                        .foregroundStyle(DeskPalette.accentDeep)
                        .lineLimit(1)
                } else if waiting != nil {
                    Text(L10n.text("Ждёт восстановления лимита", "Waiting for quota"))
                        .font(.ui(.caption))
                        .foregroundStyle(DeskPalette.attentionInk)
                        .lineLimit(1)
                } else {
                    Text(subtitleParts.joined(separator: " · "))
                        .font(.ui(.caption))
                        .foregroundStyle(DeskPalette.muted)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if active != nil {
                ProgressView().uiSmallSpinner()
            }
        }
    }

    // MARK: Detail area

    @ViewBuilder private var detailArea: some View {
        ZStack(alignment: .topLeading) {
            if let job = model.jobLedger.jobs.first(where: { $0.id.uuidString == selection }) {
                managedDetail(job)
                    .id(job.id)
                    .transition(reduceMotion ? .identity : .opacity)
            } else if let source = model.jobs.first(where: { "source:" + $0.id == selection }) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: .ui(12)) {
                        Text(L10n.text("Импорт создаёт отдельную рутину. Исходное расписание останется без изменений.",
                                       "Import creates a separate routine. The original schedule stays unchanged."))
                            .font(.ui(.caption)).foregroundStyle(.secondary)
                        Spacer()
                        Button(L10n.text("Импортировать…", "Import…")) { editing = model.importedJob(source) }
                            .buttonStyle(DeskButtonStyle(kind: .primary, compact: true))
                            .disabled(!model.schedulerReady || source.prompt.isEmpty)
                    }
                    .padding(.ui(16))
                    DeskPalette.border.frame(height: 1)
                    JobDetail(job: source)
                }
                .id("source:" + source.id)
                .transition(reduceMotion ? .identity : .opacity)
            } else {
                EmptyState(
                    icon: "repeat",
                    title: L10n.text("Рутины", "Routines"),
                    text: L10n.text("Создай рутину, чтобы агент выполнял повторяющуюся работу по расписанию или по кнопке.",
                                    "Create a routine so an agent runs repeatable work on a schedule or on demand.")
                )
                .transition(reduceMotion ? .identity : .opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: selection)
    }

    private func shortSchedule(_ job: ManagedJob) -> String {
        if let once = job.schedule.once { return jobDate(once, zone: job.schedule.timeZone) }
        if job.schedule.rule.isEmpty { return L10n.text("Вручную", "Manual") }
        return ScheduledJobs.readableSchedule(job.schedule.rule)
    }

    private func jobDate(_ date: Date, zone: String) -> String {
        let formatter = DateFormatter(); formatter.locale = L10n.locale
        formatter.dateStyle = .medium; formatter.timeStyle = .short; formatter.timeZone = TimeZone(identifier: zone)
        return formatter.string(from: date)
    }

    /// Why "Run now" is unavailable, or nil when the task can start.
    private func runBlocker(_ job: ManagedJob, active: Bool) -> String? {
        if active { return L10n.text("Рутина уже выполняется", "The routine is already running") }
        if model.jobLedger.runs.contains(where: { $0.jobID == job.id && $0.status.blocksDuplicate }) {
            return L10n.text("Рутина ожидает восстановления лимита. Проверь лимит или отмени ожидание.",
                             "The routine is waiting for quota. Check quota or cancel the wait.")
        }
        if !model.schedulerReady { return L10n.text("Планировщик недоступен", "The scheduler is unavailable") }
        if let issue = model.routineIssue(job) { return issue }
        if model.jobLedger.runs.filter({ $0.status.active }).count >= 3 {
            return L10n.text("Уже выполняются три задания. Дождись, пока одно закончится.", "Three tasks are already running. Wait for one to finish.")
        }
        return nil
    }

    private func managedDetail(_ job: ManagedJob) -> some View {
        let active = activeRun(for: job)
        let project = model.state.projects.first { $0.id == job.projectID }
        let jobRuns = model.jobLedger.runs.filter { $0.jobID == job.id }.sorted { $0.started > $1.started }
        let entries = RunHistoryEntry.group(jobRuns)
        let isLongPrompt = job.prompt.count > 260 || job.prompt.components(separatedBy: .newlines).count > 5

        return ScrollView {
            VStack(alignment: .leading, spacing: .ui(16)) {
                detailHeader(job, active: active)

                if let issue = model.routineIssue(job) {
                    RoutineNotice(icon: "exclamationmark.triangle", text: issue)
                        .foregroundStyle(DeskPalette.attentionInk)
                }

                summaryCard(job, project: project)

                DeskSettingsCard {
                    HStack {
                        Text(L10n.text("Инструкции", "Instructions"))
                            .font(.ui(.callout).weight(.semibold))
                            .foregroundStyle(DeskPalette.ink)
                        Spacer()
                        Button(L10n.text("Изменить", "Edit")) { editing = job }
                            .buttonStyle(DeskButtonStyle(kind: .text, compact: true))
                            .disabled(active != nil || !model.schedulerReady)
                    }
                    Text(job.prompt)
                        .font(.ui(.body))
                        .foregroundStyle(DeskPalette.ink)
                        .lineLimit(isLongPrompt && !promptExpanded ? 5 : nil)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if isLongPrompt {
                        Button(promptExpanded ? L10n.text("Свернуть", "Show less") : L10n.text("Показать полностью", "Show all")) {
                            withAnimation(reduceMotion ? nil : .snappy(duration: 0.24, extraBounce: 0)) {
                                promptExpanded.toggle()
                            }
                        }
                        .buttonStyle(DeskButtonStyle(kind: .text, compact: true))
                    }
                }

                VStack(alignment: .leading, spacing: .ui(10)) {
                    HStack(spacing: .ui(8)) {
                        Text(L10n.text("История запусков", "Run history"))
                            .font(.ui(.callout).weight(.semibold))
                            .foregroundStyle(DeskPalette.ink)
                        if !jobRuns.isEmpty {
                            Text("\(jobRuns.count)")
                                .font(.ui(.caption).weight(.medium)).monospacedDigit()
                                .foregroundStyle(DeskPalette.muted)
                                .padding(.horizontal, .ui(7)).padding(.vertical, .ui(2))
                                .background(DeskPalette.subtle, in: Capsule())
                        }
                        Spacer()
                    }
                    if entries.isEmpty {
                        RoutineNotice(icon: "clock", text: L10n.text("Запусков пока нет. Нажми «Запустить», чтобы проверить работу сразу.", "No runs yet. Click Run now to test it right away."))
                    } else {
                        LazyVStack(alignment: .leading, spacing: .ui(10)) {
                            ForEach(entries.prefix(historyLimit)) { entry in
                                switch entry {
                                case .skipped(let runs): skippedSummary(runs, zone: job.schedule.timeZone)
                                case .run(let run): runCard(run, job: job)
                                }
                            }
                            if entries.count > historyLimit {
                                Button(L10n.text("Показать ещё (\(entries.count - historyLimit))", "Show more (\(entries.count - historyLimit))")) {
                                    historyLimit += Self.historyPage
                                }
                                .buttonStyle(DeskButtonStyle(compact: true))
                            }
                        }
                    }
                }
            }
            .padding(.ui(24))
            .frame(maxWidth: 780, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onChange(of: job.id) { _, _ in
            historyLimit = Self.historyPage
            promptExpanded = false
        }
    }

    private func detailHeader(_ job: ManagedJob, active: JobRun?) -> some View {
        let blocker = runBlocker(job, active: active != nil)
        let manualOnly = job.schedule.rule.isEmpty && job.schedule.once == nil
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: .ui(10)) {
                detailTitle(job, active: active)
                Spacer(minLength: .ui(12))
                detailActionBar(job, active: active, blocker: blocker, manualOnly: manualOnly)
            }
            VStack(alignment: .leading, spacing: .ui(10)) {
                detailTitle(job, active: active)
                detailActionBar(job, active: active, blocker: blocker, manualOnly: manualOnly)
            }
        }
    }

    private func detailTitle(_ job: ManagedJob, active: JobRun?) -> some View {
        HStack(spacing: .ui(8)) {
            Text(job.name)
                .font(.ui(.title2).weight(.semibold))
                .foregroundStyle(DeskPalette.ink)
                .lineLimit(2)
            if active != nil {
                statusPill(L10n.text("Выполняется", "Running"), tint: DeskPalette.accentDeep, fill: DeskPalette.accentWash)
            } else if waitingRun(for: job) != nil {
                statusPill(L10n.text("Ждёт лимит", "Waiting for quota"), tint: DeskPalette.attentionInk, fill: DeskPalette.attentionWash)
            }
        }
    }

    private func detailActionBar(_ job: ManagedJob, active: JobRun?, blocker: String?, manualOnly: Bool) -> some View {
        HStack(spacing: .ui(8)) {
            if !manualOnly {
                Toggle(isOn: Binding(
                    get: { job.enabled },
                    set: { value in
                        guard value != job.enabled else { return }
                        Task { await model.toggleJob(job) }
                    }
                )) {
                    Text(job.enabled ? L10n.text("Вкл", "On") : L10n.text("Пауза", "Paused"))
                        .font(.ui(.caption).weight(.medium))
                        .foregroundStyle(job.enabled ? DeskPalette.ink : DeskPalette.muted)
                }
                .toggleStyle(.switch).controlSize(.small)
                .disabled(active != nil || !model.schedulerReady)
                .help(job.enabled ? L10n.text("Поставить рутину на паузу", "Pause routine") : L10n.text("Включить расписание", "Enable schedule"))
            }
            Button {
                Task { await model.launchJob(job.id) }
            } label: {
                Label(L10n.text("Запустить", "Run now"), systemImage: "play.fill")
            }
            .buttonStyle(DeskButtonStyle(kind: .primary, compact: true))
            .disabled(blocker != nil)
            .help(blocker ?? L10n.text("Запустить сейчас, не дожидаясь расписания", "Run now without waiting for the schedule"))

            Button(L10n.text("Изменить", "Edit")) { editing = job }
                .buttonStyle(DeskButtonStyle(compact: true))
                .disabled(active != nil || !model.schedulerReady)

            Menu {
                Button(role: .destructive) { deleting = job } label: {
                    Label(L10n.text("Удалить рутину", "Delete routine"), systemImage: "trash")
                }
                .disabled(active != nil || !model.schedulerReady)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.ui(.callout).weight(.medium))
                    .foregroundStyle(DeskPalette.inkSoft)
                    .frame(width: .ui(28), height: .ui(28))
                    .background(DeskPalette.surface, in: RoundedRectangle(cornerRadius: .ui(8), style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: .ui(8), style: .continuous).strokeBorder(DeskPalette.border, lineWidth: 1))
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().pointingHandCursor()
            .accessibilityLabel(L10n.text("Действия с рутиной", "Routine actions"))
        }
    }

    private func summaryCard(_ job: ManagedJob, project: Project?) -> some View {
        let modelDetail = [job.model, job.effort].filter { !$0.isEmpty }.joined(separator: " · ")
        let flags = summaryFlags(job, project: project)
        return DeskSettingsCard {
            LazyVGrid(
                columns: [
                    GridItem(.flexible(minimum: 150), alignment: .topLeading),
                    GridItem(.flexible(minimum: 130), alignment: .topLeading),
                    GridItem(.flexible(minimum: 120), alignment: .topLeading)
                ],
                alignment: .leading,
                spacing: .ui(12)
            ) {
                metaColumn(
                    label: L10n.text("Расписание", "Schedule"),
                    value: shortSchedule(job),
                    detail: job.enabled
                        ? job.nextRun.map { L10n.text("Следующий: ", "Next: ") + jobDate($0, zone: job.schedule.timeZone) }
                        : (job.schedule.rule.isEmpty && job.schedule.once == nil ? nil : L10n.text("На паузе", "Paused"))
                )
                metaColumn(
                    label: L10n.text("Проект", "Project"),
                    value: project?.name ?? L10n.text("Недоступен", "Unavailable"),
                    detail: nil,
                    help: project?.path
                )
                metaColumn(
                    label: L10n.text("Агент", "Agent"),
                    value: job.engine.title,
                    detail: modelDetail.isEmpty ? nil : modelDetail
                )
            }
            if !flags.isEmpty {
                DeskPalette.border.frame(height: 1)
                FlowMetaBadges(items: flags)
            }
        }
    }

    private func metaColumn(label: String, value: String, detail: String?, help: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.ui(.caption))
                .foregroundStyle(DeskPalette.muted)
            Text(value)
                .font(.ui(.callout).weight(.medium))
                .foregroundStyle(DeskPalette.ink)
                .textSelection(.enabled)
            if let detail {
                Text(detail)
                    .font(.ui(.caption))
                    .foregroundStyle(DeskPalette.muted)
            }
        }
        .help(help ?? "")
    }

    private func summaryFlags(_ job: ManagedJob, project: Project?) -> [RoutineMetaBadge] {
        var badges: [RoutineMetaBadge] = []
        if let project {
            let role = job.role(project: project, catalog: model.roleCatalog)
            let audit = model.runningProfile(role.profile, agent: model.connection(for: job.engine)).audit
            let title = role.title + (audit ? " · " + L10n.text("аудит", "audit") : "")
            badges.append(.init(icon: "lock.shield", text: title))
        }
        if let precondition = job.precondition {
            badges.append(.init(icon: "terminal", text: L10n.text("Проверка перед запуском", "Pre-run check"), help: precondition.command))
        }
        if let importPolicy = job.browserSessionImport {
            let target = importPolicy.coversAnySite ? L10n.text("любой сайт", "any site") : importPolicy.site
            badges.append(.init(icon: "globe", text: L10n.text("Авто-вход: \(target)", "Sign-in: \(target)")))
        }
        if job.keepsChatsFromAutoArchive {
            badges.append(.init(icon: "lock.fill", text: L10n.text("Без автоархивации", "Keep chats active")))
        }
        if job.schedule.timeZone != TimeZone.current.identifier {
            badges.append(.init(icon: "clock", text: job.schedule.timeZone))
        }
        if let routine = job.routine {
            badges.append(.init(icon: "square.stack", text: L10n.text("Шаблон: \(routine.definition.name)", "Template: \(routine.definition.name)")))
        }
        return badges
    }

    private func statusPill(_ text: String, tint: Color, fill: Color) -> some View {
        Text(text)
            .font(.ui(.caption).weight(.medium))
            .foregroundStyle(tint)
            .padding(.horizontal, .ui(8)).padding(.vertical, .ui(2))
            .background(fill, in: Capsule())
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
            HStack(spacing: .ui(8)) {
                Button(L10n.text("Проверить лимит", "Check quota")) {
                    Task { await model.checkScheduledQuotaWait(run.id, manual: true) }
                }
                .buttonStyle(DeskButtonStyle(compact: true))
                .disabled(!model.schedulerReady || model.scheduledQuota.checking.contains(run.id) || model.scheduledQuota.cleanup.contains(run.id))
                Button(L10n.text("Отменить ожидание", "Cancel wait")) {
                    Task { await model.stopJob(run) }
                }
                .buttonStyle(DeskButtonStyle(compact: true))
                .disabled(!model.schedulerReady)
            }
        }
        .font(.ui(.caption))
    }

    /// One card for consecutive checks whose pre-run command found nothing new: no agent ran, so there is nothing to open.
    private func skippedSummary(_ runs: [JobRun], zone: String) -> some View {
        DeskSettingsCard {
            HStack(alignment: .firstTextBaseline, spacing: .ui(8)) {
                Image(systemName: "checkmark.circle").foregroundStyle(DeskPalette.muted)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.text("Нового нет · последняя проверка \(jobDate(runs[0].started, zone: zone))",
                                   "Nothing new · last check \(jobDate(runs[0].started, zone: zone))"))
                        .font(.ui(.callout))
                    Text(runs.count == 1
                         ? L10n.text("Проверка перед запуском не нашла нового; агент не запускался.", "The pre-run check found nothing new; the agent did not run.")
                         : L10n.text("Проверок: \(runs.count), с \(jobDate(runs[runs.count - 1].started, zone: zone)). Агент не запускался, лимиты не тратились.",
                                     "\(runs.count) checks since \(jobDate(runs[runs.count - 1].started, zone: zone)). The agent did not run and used no limits."))
                        .font(.ui(.caption)).foregroundStyle(DeskPalette.muted)
                }
                Spacer()
            }
        }
    }

    private func runBadgeStyle(_ status: JobRunStatus) -> (Color, Color) {
        switch status {
        case .completed: (DeskPalette.positive, DeskPalette.diffAddWash)
        case .starting, .running: (DeskPalette.accentDeep, DeskPalette.accentWash)
        case .waitingForQuota, .uncertain: (DeskPalette.attentionInk, DeskPalette.attentionWash)
        case .failed, .blocked: (DeskPalette.problemInk, DeskPalette.problemWash)
        case .interrupted, .skipped: (DeskPalette.muted, DeskPalette.subtle)
        }
    }

    private func runCard(_ run: JobRun, job: ManagedJob) -> some View {
        let style = runBadgeStyle(run.status)
        let elapsed = run.finished.map { ChatJob.duration(max(0, $0.timeIntervalSince(run.started))) }
        return DeskSettingsCard {
            HStack(spacing: .ui(8)) {
                Text(jobDate(run.started, zone: job.schedule.timeZone))
                    .font(.ui(.callout).weight(.medium))
                    .foregroundStyle(DeskPalette.ink)
                statusPill(run.status.title, tint: style.0, fill: style.1)
                if let elapsed {
                    Text(elapsed)
                        .font(.ui(.caption))
                        .foregroundStyle(DeskPalette.muted)
                        .monospacedDigit()
                }
                Spacer()
                if run.status.active {
                    Button(L10n.text("Остановить", "Stop")) { Task { await model.stopJob(run) } }
                        .buttonStyle(DeskButtonStyle(compact: true))
                }
                if let id = run.threadID, let chat = model.state.chats.first(where: { $0.id == id }) {
                    Button(L10n.text("Открыть чат", "Open chat")) { Task { await model.openChat(chat) } }
                        .buttonStyle(DeskButtonStyle(compact: true))
                }
            }
            if run.status == .waitingForQuota, let wait = run.quotaWait {
                quotaWaitDetails(run, wait: wait, zone: job.schedule.timeZone)
            }
            if run.threadID == nil && [.blocked, .failed].contains(run.status) {
                Text(L10n.text("Запуск остановился до создания чата. Подробности в результате запуска; повторить можно кнопкой «Запустить».",
                               "This run stopped before a chat was created. See the run output for details; use Run now to try again."))
                    .font(.ui(.caption)).foregroundStyle(DeskPalette.muted)
            }
            if !run.output.isEmpty {
                DisclosureGroup(L10n.text("Результат запуска", "Run output")) {
                    Text(run.output)
                        .font(.ui(.callout))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 6)
                }
            }
            if let routine = run.routine {
                DisclosureGroup(L10n.text("Шаблон этого запуска", "Template used for this run")) {
                    Text((try? routine.prompt()) ?? L10n.text("Сохранённый шаблон недоступен", "Saved template unavailable"))
                        .font(.ui(.caption))
                        .textSelection(.enabled)
                        .padding(.top, 6)
                }
            }
            if run.status == .uncertain {
                Text(L10n.text("Результат этого запуска не подтверждён. Автоматического повтора не было; настройки расписания не изменились. Перед ручным повтором проверь результат.",
                               "This run's outcome is unconfirmed. No automatic retry was made; schedule settings are unchanged. Check the outcome before retrying manually."))
                    .font(.ui(.caption)).foregroundStyle(DeskPalette.attentionInk)
            }
        }
    }
}

private struct RoutineSidebarRowButton<Content: View>: View {
    let selected: Bool
    let action: () -> Void
    @ViewBuilder let content: Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            content
                .padding(.horizontal, .ui(9)).padding(.vertical, .ui(5))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    selected ? DeskPalette.selection : hovering ? DeskPalette.rowHover : .clear,
                    in: RoundedRectangle(cornerRadius: .ui(8), style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: .ui(8), style: .continuous)
                        .strokeBorder(selected ? DeskPalette.border : .clear, lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: .ui(8), style: .continuous))
                .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovering)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: selected)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .pointingHandCursor()
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct RoutineSidebarSection<Content: View>: View {
    let title: String
    @Binding var expanded: Bool
    @ViewBuilder let content: Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: .ui(3)) {
            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.24, extraBounce: 0)) {
                    expanded.toggle()
                }
            } label: {
                HStack(spacing: .ui(5)) {
                    Image(systemName: "chevron.right")
                        .font(.ui(size: 9.5, weight: .semibold))
                        .foregroundStyle(DeskPalette.muted)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .animation(reduceMotion ? nil : .snappy(duration: 0.24, extraBounce: 0), value: expanded)
                    Text(title)
                        .font(.ui(.caption).weight(.semibold))
                        .foregroundStyle(hovering ? DeskPalette.ink : DeskPalette.muted)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, .ui(8)).padding(.vertical, .ui(4))
                .background(hovering ? DeskPalette.rowHover : .clear, in: RoundedRectangle(cornerRadius: .ui(6), style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: .ui(6), style: .continuous))
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .pointingHandCursor()
            .accessibilityValue(expanded ? L10n.text("Развёрнуто", "Expanded") : L10n.text("Свёрнуто", "Collapsed"))

            if expanded {
                VStack(alignment: .leading, spacing: .ui(2)) {
                    content
                }
                .transition(reduceMotion ? .identity : .opacity.combined(with: .move(edge: .top)))
            }
        }
        .clipped()
    }
}

private struct RoutineMetaBadge: Identifiable {
    let icon: String
    let text: String
    var help: String = ""
    var id: String { icon + ":" + text }
}

private struct FlowMetaBadges: View {
    let items: [RoutineMetaBadge]
    var body: some View {
        // Horizontal wrap via flexible adaptive grid keeps badges aligned and theme-safe.
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: .ui(6), alignment: .leading)], alignment: .leading, spacing: .ui(6)) {
            ForEach(items) { item in
                HStack(spacing: .ui(5)) {
                    Image(systemName: item.icon).font(.ui(.caption2)).foregroundStyle(DeskPalette.muted)
                    Text(item.text).font(.ui(.caption)).foregroundStyle(DeskPalette.inkSoft).lineLimit(1)
                }
                .padding(.horizontal, .ui(8)).padding(.vertical, .ui(4))
                .background(DeskPalette.subtle, in: Capsule())
                .help(item.help)
            }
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
        let needsAttention = model.routineIssue(job) != nil
            || (job.route != .direct && model.routeCompatibilityIssue(job.route, agent: job.engine.agentID) != nil)
        self._advancedExpanded = State(initialValue: needsAttention)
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
        .task { await model.loadRoutines() }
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
                if let routine = job.routine {
                    HStack(spacing: .ui(8)) {
                        Label(L10n.text("Шаблон «\(routine.definition.name)»", "Template \"\(routine.definition.name)\""), systemImage: "square.stack")
                            .font(.ui(.caption).weight(.medium))
                            .foregroundStyle(DeskPalette.inkSoft)
                        Spacer()
                        Button(L10n.text("Редактировать как текст", "Edit as plain text")) { job.routine = nil }
                            .buttonStyle(DeskButtonStyle(kind: .text, compact: true))
                    }
                    TextField(
                        L10n.text("Входные данные этого запуска", "Input for this routine"),
                        text: Binding(
                            get: { job.routine?.input ?? "" },
                            set: { value in
                                job.routine?.input = value
                                do { job.prompt = try job.routine?.prompt() ?? ""; validation = nil }
                                catch { job.prompt = ""; validation = error.localizedDescription }
                            }
                        ),
                        axis: .vertical
                    )
                    .textFieldStyle(.roundedBorder)
                    if let issue = model.routineIssue(job) {
                        Text(issue).foregroundStyle(DeskPalette.attentionInk).font(.ui(.caption))
                    }
                }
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
                    .disabled(job.routine != nil)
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
                HStack(spacing: .ui(6)) {
                    presetButton(L10n.text("Каждый час", "Hourly"), active: isHourlyPreset) {
                        job.schedule.rule = "FREQ=HOURLY;INTERVAL=1"
                    }
                    presetButton(L10n.text("Ежедневно", "Daily"), active: isDailyPreset) {
                        applyDailyOrWeekly(days: nil)
                    }
                    presetButton(L10n.text("По будням", "Weekdays"), active: isWeekdaysPreset) {
                        applyDailyOrWeekly(days: ["MO", "TU", "WE", "TH", "FR"])
                    }
                    Spacer(minLength: 0)
                }

                if simpleDailyTime {
                    HStack(spacing: .ui(4)) {
                        ForEach(Self.weekdays) { day in
                            let selected = activeWeekdays.contains(day.code)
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

                if intervalFrequency != nil {
                    Stepper(value: scheduleInterval, in: 1...1440) {
                        Text(intervalFrequency == "HOURLY"
                             ? L10n.text("Каждые \(scheduleInterval.wrappedValue) ч.", "Every \(scheduleInterval.wrappedValue) hr")
                             : L10n.text("Каждые \(scheduleInterval.wrappedValue) мин.", "Every \(scheduleInterval.wrappedValue) min"))
                    }
                }

                Text(ScheduledJobs.readableSchedule(job.schedule.rule))
                    .font(.ui(.caption))
                    .foregroundStyle(DeskPalette.muted)
            }

            if job.source != nil {
                DeskPalette.border.frame(height: 1)
                Text(L10n.text("Импорт переносит только инструкции. Перед включением отключи исходное расписание.",
                               "Import transfers instructions only. Disable the original schedule before enabling this one."))
                    .font(.ui(.caption)).foregroundStyle(DeskPalette.muted)
                Toggle(L10n.text("Исходное расписание отключено", "I disabled the original schedule"), isOn: $job.sourceDisabled)
                    .toggleStyle(.switch)
            }

            if mode != .manual {
                DeskPalette.border.frame(height: 1)
                Toggle(L10n.text("Включить расписание", "Enable schedule"), isOn: $job.enabled)
                    .toggleStyle(.switch)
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
        if job.keepsChatsFromAutoArchive { tags.append(L10n.text("архив", "archive")) }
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
                    if !model.routines.isEmpty || job.routine != nil {
                        DeskPalette.border.frame(height: 1)
                        templateSection
                    }
                    if (optimizerPlugins && model.availableRoutes.count > 1) || job.route != .direct {
                        DeskPalette.border.frame(height: 1)
                        routeSection
                    }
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
            L10n.text("Не архивировать чаты автоматически", "Keep run chats from auto-archiving"),
            isOn: Binding(get: { job.keepsChatsFromAutoArchive }, set: { job.keepChatsActive = $0 ? true : nil })
        )
        .toggleStyle(.switch)
        Text(L10n.text("Новые чаты останутся активными при автоархивации. Чаты с BLOCKER и ошибками запуска не архивируются в любом случае.",
                       "New chats stay active during auto-archiving. Chats with BLOCKER items or run errors are never auto-archived anyway."))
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
                }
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

    @ViewBuilder private var templateSection: some View {
        HStack {
            Text(L10n.text("Шаблон из библиотеки", "Library template"))
                .font(.ui(.callout)).foregroundStyle(DeskPalette.ink)
            Spacer()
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
                    Text(job.routine?.definition.name ?? L10n.text("Выбрать шаблон", "Choose template"))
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

    @ViewBuilder private var routeSection: some View {
        if optimizerPlugins {
            DeskLabeledSelect(
                title: L10n.text("Маршрут", "Route"),
                selection: $job.route,
                options: model.availableRoutes.map { route in
                    DeskSelectOption(value: route, title: model.routeTitle(route), disabled: model.routeCompatibilityIssue(route) != nil)
                }
            )
        }
        if catalogModels && job.route != .direct {
            Text(model.routeCompatibilityIssue(job.route, agent: job.engine.agentID) ?? "")
                .foregroundStyle(DeskPalette.attentionInk).font(.ui(.caption))
            Button(L10n.text("Работать напрямую", "Work directly")) { job.route = .direct }
                .buttonStyle(DeskButtonStyle(compact: true))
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

    private var simpleDailyTime: Bool {
        ["DAILY", "WEEKLY"].contains(ruleFields["FREQ"] ?? "")
            && Int(ruleFields["BYHOUR"] ?? "") != nil
            && Int(ruleFields["BYMINUTE"] ?? "") != nil
    }

    private var activeWeekdays: Set<String> {
        let all = Set(Self.weekdays.map(\.code))
        guard let byDay = ruleFields["BYDAY"], !byDay.isEmpty else { return all }
        return Set(byDay.split(separator: ",").map(String.init)).intersection(all)
    }

    private var isHourlyPreset: Bool {
        intervalFrequency == "HOURLY"
    }

    private var isDailyPreset: Bool {
        simpleDailyTime && activeWeekdays.count == 7
    }

    private var isWeekdaysPreset: Bool {
        simpleDailyTime && activeWeekdays == ["MO", "TU", "WE", "TH", "FR"]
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
