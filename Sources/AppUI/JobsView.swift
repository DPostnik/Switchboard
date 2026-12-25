import SwiftUI
import AppTranscript
import AppCore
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

    @ObservedObject var model: WorkspaceModel
    private var selection: String? { model.selectedScheduledJobID }
    @State private var editing: ManagedJob?
    @State private var deleting: ManagedJob?
    @State private var search = ""
    @State private var projectFilter: UUID?
    static let defaultStatusFilter: StatusFilter = .active
    @State private var statusFilter: StatusFilter = JobsView.defaultStatusFilter
    @State private var activeSectionExpanded = true
    @State private var pausedSectionExpanded = true
    @State private var promptExpanded = false
    @State private var sidebarHover = SidebarHover()
    /// History entries rendered so far; "Show more" adds a page, switching tasks resets it.
    @State private var historyLimit = JobsView.historyInitialPage
    static let historyInitialPage = 15
    static let historyPage = 25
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

    private var routineProjects: [Project] {
        let ids = Set(model.jobLedger.jobs.compactMap(\.projectID))
        return model.state.projects.filter { ids.contains($0.id) }
    }

    private func orderedVisibleIDs(visible: [ManagedJob], enabled: [ManagedJob], paused: [ManagedJob]) -> [String] {
        if statusFilter == .all {
            return (enabled + paused).map { $0.id.uuidString }
        }
        return visible.map { $0.id.uuidString }
    }

    private func reconcileSelection(visibleIDs: [String]) {
        if !visibleIDs.contains(selection ?? "") { model.selectedScheduledJobID = visibleIDs.first }
    }

    var body: some View {
        let visible = visibleJobs
        let enabled = statusFilter == .all ? visible.filter(\.enabled) : []
        let paused = statusFilter == .all ? visible.filter { !$0.enabled } : []
        let ids = orderedVisibleIDs(visible: visible, enabled: enabled, paused: paused)
        let projectsByID = Dictionary(uniqueKeysWithValues: model.state.projects.map { ($0.id, $0) })
        let effectiveSelection = selection.flatMap { ids.contains($0) ? $0 : nil } ?? ids.first
        let selectedJob = model.jobLedger.jobs.first { $0.id.uuidString == effectiveSelection }
        let runIndex = RoutineRunIndexCache.index(runs: model.jobLedger.runs, selectedJobID: selectedJob?.id)

        VStack(spacing: 0) {
            topBar
            AppPalette.border.frame(height: 1)
            HSplitView {
                SplitColumn {
                    sidebar(visible: visible, enabled: enabled, paused: paused, isEmpty: ids.isEmpty,
                            effectiveSelection: effectiveSelection, projectsByID: projectsByID, runIndex: runIndex)
                }
                    .background(AppPalette.sidebar)
                    .frame(minWidth: 230, idealWidth: 270, maxWidth: 340)
                SplitColumn {
                    detailArea(selectedJob: selectedJob, effectiveSelection: effectiveSelection, projectsByID: projectsByID, runIndex: runIndex)
                }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear { reconcileSelection(visibleIDs: ids) }
        .onChange(of: ids) { _, newIDs in reconcileSelection(visibleIDs: newIDs) }
        .onChange(of: routineProjects.map(\.id)) { _, ids in
            if let projectFilter, !ids.contains(projectFilter) { self.projectFilter = nil }
        }
        .background(AppPalette.canvas)
        .disclosureGroupStyle(PointerDisclosureStyle())
        .sheet(item: $editing) { job in JobEditor(model: model, job: job) }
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
                    .foregroundStyle(AppPalette.ink)
                if !model.schedulerReady {
                    Label(L10n.text("Планировщик недоступен", "Scheduler unavailable"), systemImage: "exclamationmark.triangle.fill")
                        .font(.ui(.caption).weight(.medium))
                        .foregroundStyle(AppPalette.problem)
                        .padding(.horizontal, .ui(8)).padding(.vertical, .ui(3))
                        .background(AppPalette.problemWash, in: Capsule())
                        .help(L10n.text("Проверь сообщение об ошибке и перезапусти приложение.", "Check the error message and restart the app."))
                } else {
                    Image(systemName: "info.circle")
                        .font(.ui(.callout))
                        .foregroundStyle(AppPalette.muted)
                        .help(L10n.text("Запуски работают, пока Switchboard открыт и Mac не спит. После простоя выполняется один пропущенный запуск. До трёх одновременно.",
                                        "Tasks run while Switchboard is open and your Mac is awake. After downtime, each due task runs once. Up to three runs at a time."))
                        .accessibilityLabel(L10n.text("О работе планировщика", "About the scheduler"))
                }
            }
            Spacer(minLength: .ui(12))
            Button {
                var job = ManagedJob()
                job.projectID = model.projectID
                let current = model.profile(model.currentAgent)?.engine == job.engine
                job.model = current ? model.currentModel : model.state.model
                job.effort = current ? model.effort : ""
                job.route = .direct
                job.enabled = true
                editing = job
            } label: {
                Label(L10n.text("Новая рутина", "New routine"), systemImage: "plus")
            }
            .buttonStyle(AppButtonStyle(kind: .primary, compact: true))
            .disabled(!model.schedulerReady)
        }
        .padding(.horizontal, .ui(18)).padding(.vertical, .ui(12))
    }

    // MARK: Sidebar

    private func sidebar(visible: [ManagedJob], enabled: [ManagedJob], paused: [ManagedJob], isEmpty: Bool,
                         effectiveSelection: String?, projectsByID: [UUID: Project], runIndex: RoutineRunIndex) -> some View {
        let projects = routineProjects
        return VStack(spacing: 0) {
            VStack(spacing: .ui(8)) {
                AppSearchField(
                    prompt: L10n.text("Найти рутину", "Find a routine"),
                    text: $search,
                    clearable: true
                )
                AppSegmentedControl(
                    title: L10n.text("Статус рутин", "Routine status"),
                    selection: $statusFilter,
                    options: StatusFilter.allCases.map { AppSelectOption(value: $0, title: $0.title) }
                )
                if projects.count > 1 {
                    AppSelect(
                        title: L10n.text("Проект", "Project"),
                        selection: $projectFilter,
                        options: [AppSelectOption(value: nil as UUID?, title: L10n.text("Все проекты", "All projects"))]
                            + projects.map { AppSelectOption(value: Optional($0.id), title: $0.name) },
                        fullWidth: true
                    )
                }
            }
            .padding(.ui(10))

            ScrollView {
                LazyVStack(alignment: .leading, spacing: .ui(6)) {
                    if statusFilter == .all {
                        if !enabled.isEmpty {
                            RoutineSidebarSection(
                                title: L10n.text("Активные (\(enabled.count))", "Active (\(enabled.count))"),
                                expanded: $activeSectionExpanded
                            ) {
                                ForEach(enabled) { job in
                                    routineRowButton(job, selected: effectiveSelection == job.id.uuidString, projectsByID: projectsByID, runIndex: runIndex)
                                }
                            }
                        }
                        if !paused.isEmpty {
                            RoutineSidebarSection(
                                title: L10n.text("На паузе (\(paused.count))", "Paused (\(paused.count))"),
                                expanded: $pausedSectionExpanded
                            ) {
                                ForEach(paused) { job in
                                    routineRowButton(job, selected: effectiveSelection == job.id.uuidString, projectsByID: projectsByID, runIndex: runIndex)
                                }
                            }
                        }
                    } else {
                        ForEach(visible) { job in
                            routineRowButton(job, selected: effectiveSelection == job.id.uuidString, projectsByID: projectsByID, runIndex: runIndex)
                        }
                    }
                }
                .padding(.horizontal, .ui(8)).padding(.vertical, .ui(6))
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .overlay {
                if isEmpty {
                    Text(emptyListText)
                        .font(.ui(.callout))
                        .foregroundStyle(AppPalette.muted)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, .ui(16))
                }
            }
        }
    }

    private func routineRowButton(_ job: ManagedJob, selected: Bool, projectsByID: [UUID: Project], runIndex: RoutineRunIndex) -> some View {
        let rowID = job.id.uuidString
        return RoutineSidebarRowButton(rowID: rowID, selected: selected, hover: sidebarHover) {
            model.selectedScheduledJobID = rowID
        } content: {
            sidebarRow(job, projectsByID: projectsByID, runIndex: runIndex)
        }
    }

    private var emptyListText: String {
        if !search.isEmpty { return L10n.text("Ничего не найдено", "No results") }
        switch statusFilter {
        case .all: return L10n.text("Рутин пока нет", "No routines yet")
        case .active: return L10n.text("Нет активных рутин", "No active routines")
        case .paused: return L10n.text("Нет рутин на паузе", "No paused routines")
        }
    }

    private func sidebarRow(_ job: ManagedJob, projectsByID: [UUID: Project], runIndex: RoutineRunIndex) -> some View {
        let active = runIndex.activeByJob[job.id]
        let waiting = runIndex.waitingByJob[job.id]
        let projectName = job.projectID.flatMap { projectsByID[$0]?.name }
        let subtitleParts = [shortSchedule(job), projectFilter == nil ? projectName : nil].compactMap { $0 }

        return HStack(alignment: .center, spacing: .ui(8)) {
            Circle()
                .fill(runIndex.dotColor(for: job))
                .frame(width: .ui(7), height: .ui(7))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: .ui(4)) {
                    Text(job.name)
                        .font(.ui(.callout).weight(.medium))
                        .foregroundStyle(job.enabled || active != nil ? AppPalette.ink : AppPalette.inkSoft)
                        .lineLimit(1)
                    if job.keepsChatsFromAutoArchive {
                        Image(systemName: "eye")
                            .font(.ui(.caption2))
                            .foregroundStyle(AppPalette.muted)
                            .help(L10n.text("Чаты не архивируются до прочтения", "Run chats stay active until read"))
                            .accessibilityLabel(L10n.text("Не архивировать до прочтения", "Wait until read before auto-archiving"))
                    }
                }
                if active != nil {
                    Text(L10n.text("Выполняется…", "Running…"))
                        .font(.ui(.caption))
                        .foregroundStyle(AppPalette.accentDeep)
                        .lineLimit(1)
                } else if waiting != nil {
                    Text(L10n.text("Ждёт восстановления лимита", "Waiting for quota"))
                        .font(.ui(.caption))
                        .foregroundStyle(AppPalette.attentionInk)
                        .lineLimit(1)
                } else {
                    Text(subtitleParts.joined(separator: " · "))
                        .font(.ui(.caption))
                        .foregroundStyle(AppPalette.muted)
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

    @ViewBuilder private func detailArea(selectedJob: ManagedJob?, effectiveSelection: String?, projectsByID: [UUID: Project], runIndex: RoutineRunIndex) -> some View {
        if let job = selectedJob {
            managedDetail(job, projectsByID: projectsByID, runIndex: runIndex)
        } else {
            EmptyState(
                icon: "repeat",
                title: L10n.text("Рутины", "Routines"),
                text: L10n.text("Создай рутину, чтобы агент выполнял повторяющуюся работу по расписанию или по кнопке.",
                                "Create a routine so an agent runs repeatable work on a schedule or on demand.")
            )
        }
    }

    private func shortSchedule(_ job: ManagedJob) -> String {
        if let once = job.schedule.once { return jobDate(once, zone: job.schedule.timeZone) }
        if job.schedule.rule.isEmpty { return L10n.text("Вручную", "Manual") }
        return RoutineScheduleCache.readable(job.schedule.rule)
    }

    private func jobDate(_ date: Date, zone: String) -> String {
        RoutineDateCache.format(date, zone: zone)
    }

    private func managedDetail(_ job: ManagedJob, projectsByID: [UUID: Project], runIndex: RoutineRunIndex) -> some View {
        let active = runIndex.activeByJob[job.id]
        let waiting = runIndex.waitingByJob[job.id]
        let project = job.projectID.flatMap { projectsByID[$0] }
        let jobRuns = runIndex.selectedRuns
        let entries = runIndex.groupedEntries
        let visibleEntries = Array(entries.prefix(historyLimit))
        let neededThreadIDs = Set(visibleEntries.compactMap { entry -> String? in
            if case .run(let run) = entry { return run.threadID }
            return nil
        })
        let chatsByID: [String: Chat] = neededThreadIDs.isEmpty ? [:] : model.state.chats.reduce(into: [:]) { result, chat in
            if neededThreadIDs.contains(chat.id) { result[chat.id] = chat }
        }
        let isLongPrompt = job.prompt.count > 260 || job.prompt.components(separatedBy: .newlines).count > 5

        return ScrollView {
            VStack(alignment: .leading, spacing: .ui(16)) {
                detailHeader(job, active: active, waiting: waiting, runIndex: runIndex)

                summaryCard(job, project: project)

                AppSettingsCard {
                    HStack {
                        Text(L10n.text("Инструкции", "Instructions"))
                            .font(.ui(.callout).weight(.semibold))
                            .foregroundStyle(AppPalette.ink)
                        Spacer()
                        Button(L10n.text("Изменить", "Edit")) { editing = job }
                            .buttonStyle(AppButtonStyle(kind: .text, compact: true))
                            .disabled(active != nil || !model.schedulerReady)
                    }
                    Text(job.prompt)
                        .font(.ui(.body))
                        .foregroundStyle(AppPalette.ink)
                        .lineLimit(isLongPrompt && !promptExpanded ? 5 : nil)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if isLongPrompt {
                        Button(promptExpanded ? L10n.text("Свернуть", "Show less") : L10n.text("Показать полностью", "Show all")) {
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                                promptExpanded.toggle()
                            }
                        }
                        .buttonStyle(AppButtonStyle(kind: .text, compact: true))
                    }
                }

                VStack(alignment: .leading, spacing: .ui(10)) {
                    HStack(spacing: .ui(8)) {
                        Text(L10n.text("История запусков", "Run history"))
                            .font(.ui(.callout).weight(.semibold))
                            .foregroundStyle(AppPalette.ink)
                        if !jobRuns.isEmpty {
                            Text("\(jobRuns.count)")
                                .font(.ui(.caption).weight(.medium)).monospacedDigit()
                                .foregroundStyle(AppPalette.muted)
                                .padding(.horizontal, .ui(7)).padding(.vertical, .ui(2))
                                .background(AppPalette.subtle, in: Capsule())
                        }
                        Spacer()
                    }
                    if entries.isEmpty {
                        RoutineNotice(icon: "clock", text: L10n.text("Запусков пока нет. Нажми «Запустить», чтобы проверить работу сразу.", "No runs yet. Click Run now to test it right away."))
                    } else {
                        LazyVStack(alignment: .leading, spacing: .ui(10)) {
                            ForEach(visibleEntries) { entry in
                                switch entry {
                                case .skipped(let runs): skippedSummary(runs, zone: job.schedule.timeZone)
                                case .run(let run): runCard(run, job: job, chat: run.threadID.flatMap { chatsByID[$0] })
                                }
                            }
                            if entries.count > historyLimit {
                                Button(L10n.text("Показать ещё (\(entries.count - historyLimit))", "Show more (\(entries.count - historyLimit))")) {
                                    historyLimit += Self.historyPage
                                }
                                .buttonStyle(AppButtonStyle(compact: true))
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
            historyLimit = Self.historyInitialPage
            promptExpanded = false
        }
    }

    private func detailHeader(_ job: ManagedJob, active: JobRun?, waiting: JobRun?, runIndex: RoutineRunIndex) -> some View {
        let blocker = runIndex.runBlocker(job, schedulerReady: model.schedulerReady)?.text
        let manualOnly = job.isManual
        return HStack(alignment: .center, spacing: .ui(10)) {
            HStack(spacing: .ui(8)) {
                Text(job.name)
                    .font(.ui(.title2).weight(.semibold))
                    .foregroundStyle(AppPalette.ink)
                    .lineLimit(2)
                if active != nil {
                    statusPill(L10n.text("Выполняется", "Running"), tint: AppPalette.accentDeep, fill: AppPalette.accentWash)
                } else if waiting != nil {
                    statusPill(L10n.text("Ждёт лимит", "Waiting for quota"), tint: AppPalette.attentionInk, fill: AppPalette.attentionWash)
                }
            }
            Spacer(minLength: .ui(12))
            detailActionBar(job, active: active, blocker: blocker, manualOnly: manualOnly)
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
                        .foregroundStyle(job.enabled ? AppPalette.ink : AppPalette.muted)
                }
                .toggleStyle(.switch).pointingHandCursor().controlSize(.small)
                .disabled(active != nil || !model.schedulerReady)
                .help(job.enabled ? L10n.text("Поставить рутину на паузу", "Pause routine") : L10n.text("Включить расписание", "Enable schedule"))
            }
            Button {
                Task { await model.launchJob(job.id) }
            } label: {
                Label(L10n.text("Запустить", "Run now"), systemImage: "play.fill")
            }
            .buttonStyle(AppButtonStyle(kind: .primary, compact: true))
            .disabled(blocker != nil)
            .help(blocker ?? L10n.text("Запустить сейчас, не дожидаясь расписания", "Run now without waiting for the schedule"))

            Button(L10n.text("Изменить", "Edit")) { editing = job }
                .buttonStyle(AppButtonStyle(compact: true))
                .disabled(active != nil || !model.schedulerReady)

            Menu {
                Button(role: .destructive) { deleting = job } label: {
                    Label(L10n.text("Удалить рутину", "Delete routine"), systemImage: "trash")
                }
                .disabled(active != nil || !model.schedulerReady)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.ui(.callout).weight(.medium))
                    .foregroundStyle(AppPalette.inkSoft)
                    .frame(width: .ui(28), height: .ui(28))
                    .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: .ui(8), style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: .ui(8), style: .continuous).strokeBorder(AppPalette.border, lineWidth: 1))
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().pointingHandCursor()
            .accessibilityLabel(L10n.text("Действия с рутиной", "Routine actions"))
        }
    }

    private func summaryCard(_ job: ManagedJob, project: Project?) -> some View {
        let modelDetail = [job.model, job.effort].filter { !$0.isEmpty }.joined(separator: " · ")
        let flags = summaryFlags(job, project: project)
        return AppSettingsCard {
            HStack(alignment: .top, spacing: .ui(20)) {
                metaColumn(
                    label: L10n.text("Расписание", "Schedule"),
                    value: shortSchedule(job),
                    detail: job.enabled
                        ? job.nextRun.map { L10n.text("Следующий: ", "Next: ") + jobDate($0, zone: job.schedule.timeZone) }
                        : (job.schedule.rule.isEmpty && job.schedule.once == nil ? nil : L10n.text("На паузе", "Paused"))
                )
                .frame(maxWidth: .infinity, alignment: .leading)
                metaColumn(
                    label: L10n.text("Проект", "Project"),
                    value: project?.name ?? L10n.text("Недоступен", "Unavailable"),
                    detail: nil,
                    help: project?.path
                )
                .frame(maxWidth: .infinity, alignment: .leading)
                metaColumn(
                    label: L10n.text("Агент", "Agent"),
                    value: job.engine.title,
                    detail: modelDetail.isEmpty ? nil : modelDetail
                )
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !flags.isEmpty {
                AppPalette.border.frame(height: 1)
                FlowMetaBadges(items: flags)
            }
        }
    }

    private func metaColumn(label: String, value: String, detail: String?, help: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.ui(.caption))
                .foregroundStyle(AppPalette.muted)
            Text(value)
                .font(.ui(.callout).weight(.medium))
                .foregroundStyle(AppPalette.ink)
                .textSelection(.enabled)
            if let detail {
                Text(detail)
                    .font(.ui(.caption))
                    .foregroundStyle(AppPalette.muted)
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
            badges.append(.init(icon: "eye", text: L10n.text("Архив после прочтения", "Archive after reading")))
        }
        if job.allowsRemoteConnectors {
            badges.append(.init(icon: "link", text: L10n.text("Коннекторы", "Connectors"),
                                help: L10n.text("Почта и коннекторы только на чтение", "Read-only mail and connectors")))
        }
        if job.schedule.timeZone != TimeZone.current.identifier {
            badges.append(.init(icon: "clock", text: job.schedule.timeZone))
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
                .buttonStyle(AppButtonStyle(compact: true))
                .disabled(!model.schedulerReady || model.scheduledQuota.checking.contains(run.id) || model.scheduledQuota.cleanup.contains(run.id))
                Button(L10n.text("Отменить ожидание", "Cancel wait")) {
                    Task { await model.stopJob(run) }
                }
                .buttonStyle(AppButtonStyle(compact: true))
                .disabled(!model.schedulerReady)
            }
        }
        .font(.ui(.caption))
    }

    /// One card for consecutive checks whose pre-run command found nothing new: no agent ran, so there is nothing to open.
    private func skippedSummary(_ runs: [JobRun], zone: String) -> some View {
        AppSettingsCard {
            HStack(alignment: .firstTextBaseline, spacing: .ui(8)) {
                Image(systemName: "checkmark.circle").foregroundStyle(AppPalette.muted)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.text("Нового нет · последняя проверка \(jobDate(runs[0].started, zone: zone))",
                                   "Nothing new · last check \(jobDate(runs[0].started, zone: zone))"))
                        .font(.ui(.callout))
                    Text(runs.count == 1
                         ? L10n.text("Проверка перед запуском не нашла нового; агент не запускался.", "The pre-run check found nothing new; the agent did not run.")
                         : L10n.text("Проверок: \(runs.count), с \(jobDate(runs[runs.count - 1].started, zone: zone)). Агент не запускался, лимиты не тратились.",
                                     "\(runs.count) checks since \(jobDate(runs[runs.count - 1].started, zone: zone)). The agent did not run and used no limits."))
                        .font(.ui(.caption)).foregroundStyle(AppPalette.muted)
                }
                Spacer()
            }
        }
    }

    private func runBadgeStyle(_ status: JobRunStatus) -> (Color, Color) {
        switch status {
        case .completed: (AppPalette.positive, AppPalette.diffAddWash)
        case .starting, .running: (AppPalette.accentDeep, AppPalette.accentWash)
        case .waitingForQuota, .uncertain: (AppPalette.attentionInk, AppPalette.attentionWash)
        case .failed, .blocked: (AppPalette.problemInk, AppPalette.problemWash)
        case .interrupted, .skipped: (AppPalette.muted, AppPalette.subtle)
        }
    }

    private func runCard(_ run: JobRun, job: ManagedJob, chat: Chat?) -> some View {
        let style = runBadgeStyle(run.status)
        let elapsed = run.finished.map { ChatJob.duration(max(0, $0.timeIntervalSince(run.started))) }
        return AppSettingsCard {
            HStack(spacing: .ui(8)) {
                Text(jobDate(run.started, zone: job.schedule.timeZone))
                    .font(.ui(.callout).weight(.medium))
                    .foregroundStyle(AppPalette.ink)
                statusPill(run.status.title, tint: style.0, fill: style.1)
                if let elapsed {
                    Text(elapsed)
                        .font(.ui(.caption))
                        .foregroundStyle(AppPalette.muted)
                        .monospacedDigit()
                }
                Spacer()
                if run.status.active {
                    Button(L10n.text("Остановить", "Stop")) { Task { await model.stopJob(run) } }
                        .buttonStyle(AppButtonStyle(compact: true))
                }
                if let chat {
                    Button(L10n.text("Открыть чат", "Open chat")) { Task { await model.openChat(chat) } }
                        .buttonStyle(AppButtonStyle(compact: true))
                }
            }
            if run.status == .waitingForQuota, let wait = run.quotaWait {
                quotaWaitDetails(run, wait: wait, zone: job.schedule.timeZone)
            }
            if run.threadID == nil && [.blocked, .failed].contains(run.status) {
                Text(L10n.text("Запуск остановился до создания чата. Подробности в результате запуска; повторить можно кнопкой «Запустить».",
                               "This run stopped before a chat was created. See the run output for details; use Run now to try again."))
                    .font(.ui(.caption)).foregroundStyle(AppPalette.muted)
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
            if run.status == .uncertain {
                Text(L10n.text("Результат этого запуска не подтверждён. Автоматического повтора не было; настройки расписания не изменились. Перед ручным повтором проверь результат.",
                               "This run's outcome is unconfirmed. No automatic retry was made; schedule settings are unchanged. Check the outcome before retrying manually."))
                    .font(.ui(.caption)).foregroundStyle(AppPalette.attentionInk)
            }
        }
    }
}

/// Single-pass O(runs) index built once per ledger/selection change instead of scanning `jobLedger.runs` per render.
struct RoutineRunIndex {
    var activeByJob: [UUID: JobRun] = [:]
    var waitingByJob: [UUID: JobRun] = [:]
    var latestByJob: [UUID: JobRun] = [:]
    var blockingJobIDs: Set<UUID> = []
    var activeCount = 0
    var selectedRuns: [JobRun] = []
    var groupedEntries: [RunHistoryEntry] = []

    init(runs: [JobRun], selectedJobID: UUID?) {
        for run in runs {
            if run.status.active {
                activeCount += 1
                if activeByJob[run.jobID] == nil { activeByJob[run.jobID] = run }
            }
            if run.status == .waitingForQuota, waitingByJob[run.jobID] == nil {
                waitingByJob[run.jobID] = run
            }
            if run.status.blocksDuplicate {
                blockingJobIDs.insert(run.jobID)
            }
            if let existing = latestByJob[run.jobID] {
                if run.started > existing.started { latestByJob[run.jobID] = run }
            } else {
                latestByJob[run.jobID] = run
            }
            if let selectedJobID, run.jobID == selectedJobID {
                selectedRuns.append(run)
            }
        }
        if selectedRuns.count > 1 {
            selectedRuns.sort { $0.started > $1.started }
        }
        groupedEntries = RunHistoryEntry.group(selectedRuns)
    }

    /// The raw values travel to the web client (`RemoteOverview.Routine.blocker`), which has its own copy for them.
    enum Blocker: String {
        case running, quota, scheduler, limit
        var text: String {
            switch self {
            case .running: L10n.text("Рутина уже выполняется", "The routine is already running")
            case .quota: L10n.text("Рутина ожидает восстановления лимита. Проверь лимит или отмени ожидание.",
                                   "The routine is waiting for quota. Check quota or cancel the wait.")
            case .scheduler: L10n.text("Планировщик недоступен", "The scheduler is unavailable")
            case .limit: L10n.text("Уже выполняются три задания. Дождись, пока одно закончится.", "Three tasks are already running. Wait for one to finish.")
            }
        }
    }

    /// Why "Run now" is unavailable, or nil when the task can start.
    func runBlocker(_ job: ManagedJob, schedulerReady: Bool) -> Blocker? {
        if activeByJob[job.id] != nil { return .running }
        if blockingJobIDs.contains(job.id) { return .quota }
        if !schedulerReady { return .scheduler }
        return activeCount >= 3 ? .limit : nil
    }

    /// The run a routine's row is about: the active one, else the one that waits for quota, else the latest.
    func shownRun(of job: UUID) -> JobRun? { activeByJob[job] ?? waitingByJob[job] ?? latestByJob[job] }

    @MainActor func dotColor(for job: ManagedJob) -> Color {
        if activeByJob[job.id] != nil { return AppPalette.accent }
        if waitingByJob[job.id] != nil { return AppPalette.attention }
        let latest = latestByJob[job.id]
        if let latest, [.failed, .blocked].contains(latest.status) { return AppPalette.problem }
        if latest?.status == .uncertain { return AppPalette.attention }
        return job.enabled ? AppPalette.positive : AppPalette.muted.opacity(0.45)
    }
}

/// Memoizes `RoutineRunIndex` across SwiftUI body re-evaluations when `runs` and `selectedJobID` are unchanged.
@MainActor private enum RoutineRunIndexCache {
    private static var lastRuns: [JobRun] = []
    private static var lastSelectedJobID: UUID?
    private static var cached = RoutineRunIndex(runs: [], selectedJobID: nil)
    private static var hasValue = false

    static func index(runs: [JobRun], selectedJobID: UUID?) -> RoutineRunIndex {
        if hasValue && selectedJobID == lastSelectedJobID && runsMatch(runs, lastRuns) {
            return cached
        }
        let built = RoutineRunIndex(runs: runs, selectedJobID: selectedJobID)
        lastRuns = runs
        lastSelectedJobID = selectedJobID
        cached = built
        hasValue = true
        return built
    }

    private static func runsMatch(_ lhs: [JobRun], _ rhs: [JobRun]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (a, b) in zip(lhs, rhs) {
            if a.id != b.id || a.jobID != b.jobID || a.status != b.status
                || a.started != b.started || a.finished != b.finished
                || a.threadID != b.threadID || a.output != b.output
                || a.quotaWait?.nextCheckAt != b.quotaWait?.nextCheckAt
                || a.quotaWait?.resetAt != b.quotaWait?.resetAt {
                return false
            }
        }
        return true
    }
}

/// Caches localized human-readable RRULE labels for `JobsView` and `JobEditor`.
@MainActor enum RoutineScheduleCache {
    private static var cache: [String: String] = [:]

    static func readable(_ rule: String) -> String {
        let key = L10n.locale.identifier + "|" + rule
        if let hit = cache[key] { return hit }
        if cache.count >= 128 { cache.removeAll(keepingCapacity: true) }
        let formatted = JobSchedule.readable(rule)
        cache[key] = formatted
        return formatted
    }
}

/// Caches `DateFormatter` instances per locale + time zone so scrolling and switching routines allocate zero formatters.
@MainActor private enum RoutineDateCache {
    private static var formatters: [String: DateFormatter] = [:]

    static func format(_ date: Date, zone: String) -> String {
        let locale = L10n.locale
        let key = locale.identifier + "|" + zone
        let formatter: DateFormatter
        if let cached = formatters[key] {
            formatter = cached
        } else {
            let created = DateFormatter()
            created.locale = locale
            created.dateStyle = .medium
            created.timeStyle = .short
            created.timeZone = TimeZone(identifier: zone)
            formatters[key] = created
            formatter = created
        }
        return formatter.string(from: date)
    }
}

private struct RoutineSidebarRowButton<Content: View>: View {
    let rowID: String
    let selected: Bool
    let hover: SidebarHover
    let action: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        Button(action: action) {
            content
                .padding(.horizontal, .ui(9)).padding(.vertical, .ui(6))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(SidebarRowBackground(hover: hover, rowID: rowID, base: .clear, elevated: selected))
                .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hover.set(rowID, inside: $0) }
        .pointingHandCursor()
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct RoutineNotice: View {
    let icon: String
    let text: String
    var body: some View {
        Label(text, systemImage: icon).font(.ui(.callout)).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            .padding(14).background(AppPalette.subtle, in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct RoutineSidebarSection<Content: View>: View {
    let title: String
    @Binding var expanded: Bool
    @ViewBuilder let content: Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: .ui(3)) {
            Button {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                    expanded.toggle()
                }
            } label: {
                HStack(spacing: .ui(5)) {
                    Image(systemName: "chevron.right")
                        .font(.ui(size: 9.5, weight: .semibold))
                        .foregroundStyle(AppPalette.muted)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                    Text(title)
                        .font(.ui(.caption).weight(.semibold))
                        .foregroundStyle(AppPalette.muted)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, .ui(8)).padding(.vertical, .ui(4))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pointingHandCursor()
            .accessibilityValue(expanded ? L10n.text("Развёрнуто", "Expanded") : L10n.text("Свёрнуто", "Collapsed"))

            if expanded {
                VStack(alignment: .leading, spacing: .ui(2)) {
                    content
                }
                .transition(reduceMotion ? .identity : .opacity)
            }
        }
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
        WrapLayout(spacing: .ui(6)) {
            ForEach(items) { item in
                HStack(spacing: .ui(5)) {
                    Image(systemName: item.icon).font(.ui(.caption2)).foregroundStyle(AppPalette.muted)
                    Text(item.text).font(.ui(.caption)).foregroundStyle(AppPalette.inkSoft).lineLimit(1)
                }
                .padding(.horizontal, .ui(8)).padding(.vertical, .ui(4))
                .background(AppPalette.subtle, in: Capsule())
                .help(item.help)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
