import AppKit
import SwiftUI
import AppCore
import AgentContract
import AppTranscript

/// Compact composer-aligned strip above the composer: what the chat's sub-agents and background commands are doing, with a live preview on click.
struct SubagentsBar: View {
    @ObservedObject var model: WorkspaceModel
    let chatID: String
    let columnWidth: CGFloat
    @State private var showing = false

    var body: some View {
        let agents = model.subagents[chatID] ?? []
        let tasks = model.backgroundTasks[chatID] ?? []
        let stalled = model.stalledSubagents[chatID] ?? []
        let workers = model.codingWorkersForDisplay(chatID: chatID)
        if !agents.isEmpty || !tasks.isEmpty || !workers.isEmpty {
            let summary = Self.summary(agents, stalled: stalled, tasks: tasks, workers: workers)
            let hasRunningWorker = workers.contains(where: \.isActive)
            let hasRunningAgents = agents.contains { $0.status == .running }
            let hasRunningTasks = tasks.contains { $0.status == .running }
            let hasRunning = hasRunningAgents || hasRunningTasks || hasRunningWorker
            let hasStalled = agents.contains { $0.status == .running && stalled.contains($0.id) }
            let hasFailed = agents.contains { $0.status == .failed } || tasks.contains { $0.status == .failed }
                || workers.first?.displayStatus == .failed
            let chatReady = !model.isBusy(threadID: chatID) && !hasRunningAgents && !hasRunningWorker && hasRunningTasks
            HStack(spacing: .ui(8)) {
                Button { showing = true } label: {
                    HStack(spacing: .ui(6)) {
                        leadingIcon(agentsEmpty: agents.isEmpty && workers.isEmpty, runningAgents: hasRunningAgents || hasRunningWorker, runningTasks: hasRunningTasks, stalled: hasStalled, failed: hasFailed)
                        Text(summary)
                            .foregroundStyle(hasRunning ? AppPalette.inkSoft : .secondary)
                            .lineLimit(1).truncationMode(.tail)
                    }.contentShape(Rectangle())
                }
                .buttonStyle(PointerButtonStyle(base: .plain))
                .layoutPriority(1)
                if chatReady {
                    HStack(spacing: 4) {
                        Circle().fill(AppPalette.positive).frame(width: 6, height: 6)
                        Text(L10n.text("Чат готов", "Chat ready"))
                            .font(.ui(.caption).weight(.medium)).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 7).padding(.vertical, 2.5)
                    .background(AppPalette.subtle, in: Capsule())
                    .fixedSize()
                    .help(L10n.text("В фоне работает задача, агент свободен — можно писать новые сообщения.",
                                    "A background task is running while the agent is idle — you can send new messages."))
                }
                Spacer(minLength: .ui(6))
                if hasRunningWorker { CodingWorkerStopButton(model: model, chatID: chatID).fixedSize() }
                Button { showing = true } label: {
                    HStack(spacing: .ui(3)) {
                        Text(L10n.text("Показать", "Show")).fontWeight(.medium)
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                    }
                    .fixedSize()
                    .foregroundStyle(AppPalette.accentDeep)
                }.buttonStyle(PointerButtonStyle(base: .plain))
            }
            .font(.ui(.callout))
            .padding(.horizontal, .ui(10)).padding(.vertical, .ui(6))
            .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(AppPalette.border, lineWidth: 1))
            .help(L10n.text("Посмотреть, чем заняты кодеры, подагенты и фоновые задачи",
                            "See what the coding workers, sub-agents and background tasks are doing"))
            .accessibilityLabel(summary)
            .popover(isPresented: $showing, arrowEdge: .top) {
                SubagentsPanel(model: model, chatID: chatID)
                    .appPopoverSurface(background: AppPalette.canvas)
            }
            .frame(maxWidth: columnWidth, alignment: .leading)
            .padding(.horizontal, .ui(24)).padding(.vertical, .ui(4))
        }
    }

    @ViewBuilder
    private func leadingIcon(agentsEmpty: Bool, runningAgents: Bool, runningTasks: Bool, stalled: Bool, failed: Bool) -> some View {
        if stalled {
            Image(systemName: "exclamationmark.circle").foregroundStyle(AppPalette.attention)
        } else if runningAgents {
            ProgressView().controlSize(.mini).frame(width: 12, height: 12)
        } else if runningTasks {
            Image(systemName: "terminal.fill").font(.system(size: 11, weight: .semibold)).foregroundStyle(AppPalette.browser)
        } else {
            Image(systemName: agentsEmpty ? "terminal" : "person.2")
                .foregroundStyle(failed ? AppPalette.problem : .secondary)
        }
    }

    /// Sub-agents that ended their turn but wait for a background command they started; they resume when it finishes.
    static func waiting(_ tasks: [AgentBackgroundTask]) -> Set<String> {
        Set(tasks.filter { $0.status == .running }.compactMap(\.parentID))
    }

    static func summary(_ agents: [AgentSubagent], stalled: Set<String> = [], tasks: [AgentBackgroundTask] = [],
                        workers: [CodingWorkerState] = []) -> String {
        var groups: [String] = []
        if !workers.isEmpty {
            let running = workers.filter(\.isActive)
            func count(_ status: AgentSubagent.Status) -> Int { workers.filter { $0.displayStatus == status }.count }
            let done = count(.completed), failed = count(.failed), stopped = count(.stopped)
            var parts = [L10n.text("Кодеры", "Coding workers") + ":"]
            if running.count == 1 {
                parts.append(L10n.text("работает 1 (\(running[0].turnLabel))", "1 running (\(running[0].turnLabel))"))
            } else if running.count > 1 {
                parts.append(L10n.text("работают \(running.count)", "\(running.count) running"))
            }
            if done > 0 { parts.append(L10n.text("готово \(done)", "\(done) done")) }
            if failed > 0 { parts.append(L10n.text("не завершено \(failed)", "\(failed) not completed")) }
            if stopped > 0 { parts.append(L10n.text("остановлено \(stopped)", "\(stopped) stopped")) }
            groups.append(parts.joined(separator: " "))
        }
        if !agents.isEmpty {
            let waiting = Self.waiting(tasks)
            let running = agents.filter { $0.status == .running }.count
            let silent = agents.filter { $0.status == .running && stalled.contains($0.id) }.count
            let waits = agents.filter { $0.status != .running && waiting.contains($0.id) }.count
            let done = agents.filter { $0.status == .completed && !waiting.contains($0.id) }.count
            let failed = agents.count - running - waits - done
            var parts = [L10n.text("Подагенты", "Sub-agents") + ":"]
            if running > 0 { parts.append(L10n.text("работают \(running)", "\(running) running")) }
            if silent > 0 { parts.append(L10n.text("без ответа \(silent)", "\(silent) not responding")) }
            if waits > 0 { parts.append(L10n.text("ждут фоновые задачи \(waits)", "\(waits) waiting for background tasks")) }
            if done > 0 { parts.append(L10n.text("готово \(done)", "\(done) done")) }
            if failed > 0 { parts.append(L10n.text("прервано \(failed)", "\(failed) stopped")) }
            groups.append(parts.joined(separator: " "))
        }
        if !tasks.isEmpty {
            let running = tasks.filter { $0.status == .running }.count
            let done = tasks.filter { $0.status == .completed }.count
            let failed = tasks.count - running - done
            var parts = [L10n.text("Фоновые задачи", "Background tasks") + ":"]
            if running > 0 { parts.append(L10n.text("работают \(running)", "\(running) running")) }
            if done > 0 { parts.append(L10n.text("готово \(done)", "\(done) done")) }
            if failed > 0 { parts.append(L10n.text("прервано \(failed)", "\(failed) stopped")) }
            groups.append(parts.joined(separator: " "))
        }
        return groups.joined(separator: " · ")
    }
}

/// One sub-agent or task as a chip: as wide as its title, never stretched by a spacer. A long title is cut to
/// `titleLimit` characters, so the chip keeps a bounded width without a flexible frame.
struct SubagentChip<Icon: View>: View {
    static var titleLimit: Int { 28 }
    let title: String
    let icon: Icon
    var body: some View {
        HStack(spacing: 4) {
            icon
            Text(ActivityDetail.oneLine(title, limit: Self.titleLimit)).lineLimit(1)
        }.padding(.horizontal, 7).padding(.vertical, 3)
            .background(AppPalette.subtle, in: Capsule())
            .fixedSize()
            .help(title)
    }
}

struct SubagentStatusIcon: View {
    let status: AgentSubagent.Status
    var stalled = false
    /// An ended sub-agent that waits for its own background commands.
    var waiting = false
    /// A background command/server rather than an active agent turn.
    var isBackgroundTask = false
    var body: some View {
        switch status {
        case _ where waiting && status != .running: Image(systemName: "hourglass").foregroundStyle(.secondary)
        case .running where stalled: Image(systemName: "exclamationmark.circle").foregroundStyle(AppPalette.attention)
        case .running where isBackgroundTask:
            Image(systemName: "terminal.fill").font(.system(size: 10, weight: .semibold)).foregroundStyle(AppPalette.browser)
        case .running: ProgressView().controlSize(.mini).frame(width: 12, height: 12)
        case .completed: Image(systemName: "checkmark.circle.fill").foregroundStyle(AppPalette.positive)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(AppPalette.problem)
        case .stopped: Image(systemName: "stop.circle").foregroundStyle(.secondary)
        }
    }
    /// Shown for a running sub-agent that has been silent longer than `SubagentWatch` allows.
    static func silentLine(_ agent: AgentSubagent) -> String {
        let time = agent.lastActivityAt.formatted(date: .omitted, time: .shortened)
        return L10n.text("Нет ответа с \(time)", "No response since \(time)")
    }
    static func title(_ status: AgentSubagent.Status, waiting: Bool = false) -> String {
        if waiting && status != .running { return L10n.text("Ждёт фоновые задачи", "Waiting for background tasks") }
        return switch status {
        case .running: L10n.text("Работает", "Running")
        case .completed: L10n.text("Готово", "Done")
        case .failed: L10n.text("Ошибка", "Failed")
        case .stopped: L10n.text("Остановлен", "Stopped")
        }
    }
}

/// Live inspector of coding workers, sub-agents and background commands with a structured ACP-style activity timeline.
/// Everything shown is engine/tool output (data).
struct SubagentsPanel: View {
    @ObservedObject var model: WorkspaceModel
    let chatID: String
    @State private var selection: String?

    var body: some View {
        let agents = model.subagents[chatID] ?? []
        let tasks = model.backgroundTasks[chatID] ?? []
        let stalled = model.stalledSubagents[chatID] ?? []
        let workers = model.codingWorkersForDisplay(chatID: chatID)
        let waiting = SubagentsBar.waiting(tasks)
        let known = selection.flatMap { id in
            agents.contains { $0.id == id } || tasks.contains { $0.id == id } || workers.contains { $0.panelID == id } ? id : nil
        }
        let running = workers.first(where: \.isActive)?.panelID ?? agents.first { $0.status == .running }?.id
            ?? tasks.first { $0.status == .running }?.id
        let selected = known ?? running ?? workers.first?.panelID ?? agents.first?.id ?? tasks.first?.id
        HStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    if !workers.isEmpty {
                        header(L10n.text("Кодеры", "Coding workers"), count: workers.count)
                        ForEach(workers) { worker in row(worker.panelID, selected: selected) { CodingWorkerRow(worker: worker) } }
                    }
                    if !agents.isEmpty {
                        header(L10n.text("Подагенты", "Sub-agents"), count: agents.count)
                        ForEach(agents) { agent in
                            row(agent.id, selected: selected) {
                                SubagentRow(agent: agent, stalled: stalled.contains(agent.id), waiting: waiting.contains(agent.id))
                            }
                        }
                    }
                    if !tasks.isEmpty {
                        header(L10n.text("Фоновые задачи", "Background tasks"), count: tasks.count)
                        ForEach(tasks) { task in row(task.id, selected: selected) { BackgroundTaskRow(task: task) } }
                    }
                }.padding(10)
            }.frame(width: 260).background(AppPalette.sidebar)
            Divider()
            Group {
                if let worker = workers.first(where: { $0.panelID == selected }) {
                    CodingWorkerDetail(worker: worker,
                                       timeline: model.activity.codingWorkerTimelines[chatID]?[worker.id],
                                       onStop: { model.stopCodingWorker(chatID: chatID) }).id(worker.panelID)
                } else if let agent = agents.first(where: { $0.id == selected }) {
                    SubagentDetail(model: model, chatID: chatID, agent: agent, stalled: stalled.contains(agent.id),
                                   waiting: tasks.filter { $0.parentID == agent.id && $0.status == .running }).id(agent.id)
                } else if let task = tasks.first(where: { $0.id == selected }) {
                    BackgroundTaskDetail(model: model, chatID: chatID, task: task,
                                         parent: task.parentID.flatMap { id in agents.first { $0.id == id }?.title }).id(task.id)
                } else {
                    Text(L10n.text("Кодеров, подагентов и фоновых задач нет", "No coding workers, sub-agents or background tasks")).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }.background(AppPalette.canvas)
        }.frame(width: 880, height: 600)
    }

    private func header(_ text: String, count: Int) -> some View {
        HStack(spacing: 6) {
            Text(text).font(.ui(.caption).weight(.semibold)).foregroundStyle(.secondary)
            Text("\(count)").font(.ui(.caption2).weight(.medium)).foregroundStyle(.tertiary)
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(AppPalette.subtle, in: Capsule())
        }.padding(.horizontal, 8).padding(.top, 6).padding(.bottom, 2)
    }

    private func row(_ id: String, selected: String?, @ViewBuilder label: () -> some View) -> some View {
        Button { selection = id } label: { label() }
            .buttonStyle(PointerButtonStyle(base: .plain))
            .background(id == selected ? AppPalette.selection : Color.clear, in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct SubagentRow: View {
    let agent: AgentSubagent
    let stalled: Bool
    let waiting: Bool
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            SubagentStatusIcon(status: agent.status, stalled: stalled, waiting: waiting).padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(agent.title).font(.ui(.callout).weight(.medium)).lineLimit(2)
                    Spacer(minLength: 0)
                }
                if stalled {
                    Text(SubagentStatusIcon.silentLine(agent)).font(.ui(.caption)).foregroundStyle(AppPalette.attention).lineLimit(2)
                } else {
                    Text(agent.activity ?? SubagentStatusIcon.title(agent.status, waiting: waiting))
                        .font(.ui(.caption)).foregroundStyle(.secondary).lineLimit(2)
                }
                HStack(spacing: 5) {
                    if let type = agent.type, !type.isEmpty {
                        Text(ActivityDetail.oneLine(type, limit: 22))
                            .font(.ui(.caption2).weight(.medium)).foregroundStyle(.secondary)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(AppPalette.subtle, in: Capsule())
                            .lineLimit(1)
                    }
                    SubagentElapsed(agent: agent, compact: true).font(.ui(.caption2)).foregroundStyle(.tertiary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }.padding(8).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
    }
}

private struct SubagentElapsed: View {
    let agent: AgentSubagent
    var compact = false
    var body: some View {
        var extra: [String] = []
        if let tools = agent.toolUses {
            extra.append(compact ? L10n.text("\(tools) инстр.", "\(tools) tools") : L10n.text("инструментов: \(tools)", "tools: \(tools)"))
        }
        if !compact, let tokens = agent.tokens {
            extra.append(L10n.text("токенов: \(tokens.formatted())", "tokens: \(tokens.formatted())"))
        }
        if !compact, agent.background {
            extra.append(L10n.text("в фоне", "background"))
        }
        return ElapsedLine(start: agent.startedAt, end: agent.endedAt, extra: extra)
    }
}

/// Run time, ticking while there is no end, followed by `extra`.
private struct ElapsedLine: View {
    let start: Date
    let end: Date?
    var extra: [String] = []
    var body: some View {
        // A finished run's time is fixed, so only a running one needs the clock.
        if let end {
            Text(line(until: end))
        } else {
            TimelineView(.periodic(from: .now, by: 1)) { context in Text(line(until: context.date)) }
        }
    }
    private func line(until end: Date) -> String {
        let seconds = Int(max(0, end.timeIntervalSince(start)))
        let time = seconds >= 3600 ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            : String(format: "%d:%02d", seconds / 60, seconds % 60)
        return ([time] + extra).joined(separator: " · ")
    }
}

private struct BackgroundTaskRow: View {
    let task: AgentBackgroundTask
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            SubagentStatusIcon(status: task.status, isBackgroundTask: true).padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text(task.title).font(.ui(.callout).weight(.medium)).lineLimit(2)
                if let command = task.command, command != task.title {
                    Text(command).font(.ui(.caption, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                } else {
                    Text(task.activity ?? SubagentStatusIcon.title(task.status)).font(.ui(.caption)).foregroundStyle(.secondary).lineLimit(2)
                }
                ElapsedLine(start: task.startedAt, end: task.endedAt).font(.ui(.caption2)).foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
        }.padding(8).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
    }
}

/// One background command: its command line, state and the end of its output, read again every few seconds while it runs.
private struct BackgroundTaskDetail: View {
    @ObservedObject var model: WorkspaceModel
    let chatID: String
    let task: AgentBackgroundTask
    /// Title of the sub-agent that started it.
    let parent: String?
    @State private var output: AgentTaskOutput?
    @State private var outputProblem: String?
    static let pollInterval: Duration = .seconds(2)

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                SubagentStatusIcon(status: task.status, isBackgroundTask: true)
                Text(task.title).font(.ui(.headline)).lineLimit(2).textSelection(.enabled)
                Spacer(minLength: 0)
                SubagentStatusPill(status: task.status, stalled: false, waiting: false, isBackgroundTask: true)
                if task.status == .running && model.canStopBackgroundTasks(chatID) {
                    let stopping = model.stoppingTasks.contains(WorkspaceModel.stopKey(threadID: chatID, task: task.id))
                    SubagentStopButton(
                        stopping: stopping,
                        helpText: L10n.text("Остановить только эту задачу. Агент продолжит работу и узнает об остановке.",
                                            "Stop only this task. The agent keeps working and learns that it was stopped.")
                    ) {
                        Task { await model.stopBackgroundTasks(threadID: chatID, task: task.id) }
                    }
                }
            }
            HStack(spacing: 6) {
                Text(Self.kindTitle(task.kind))
                ElapsedLine(start: task.startedAt, end: task.endedAt)
                if let parent { Text(L10n.text("запустил подагент «\(parent)»", "started by sub-agent \"\(parent)\"")).lineLimit(1) }
            }.font(.ui(.caption)).foregroundStyle(.secondary)
            if let command = task.command {
                BoundedVerticalScroll(maxHeight: 70) {
                    Text(command).font(.ui(.caption, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }.padding(8).background(AppPalette.subtle, in: RoundedRectangle(cornerRadius: 8))
            }
            if let activity = task.activity { Label(activity, systemImage: "ellipsis.circle").font(.ui(.callout)).lineLimit(2) }
            if let report = task.report, task.status != .running {
                Text(report).font(.ui(.callout)).textSelection(.enabled).lineLimit(4).padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading).background(AppPalette.accentWash, in: RoundedRectangle(cornerRadius: 8))
            }
            Divider()
            if task.hasOutput { outputView } else {
                Text(L10n.text("Вывод этой задачи недоступен.", "Output is unavailable for this task."))
                    .font(.ui(.callout)).foregroundStyle(.secondary)
            }
        }
        .padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // Restarts when the task ends, for one last read.
        .task(id: task.status) { await poll() }
    }

    @ViewBuilder private var outputView: some View {
        HStack(spacing: 6) {
            Text(L10n.text("Вывод", "Output")).font(.ui(.caption).weight(.semibold)).foregroundStyle(.secondary)
            if let output, output.truncated {
                let size = ByteCountFormatter.string(fromByteCount: Int64(output.totalBytes), countStyle: .file)
                Text(L10n.text("последние 8 КБ из \(size)", "last 8 KB of \(size)")).font(.ui(.caption)).foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
            if task.status == .running { Text(L10n.text("обновляется", "updating")).font(.ui(.caption2)).foregroundStyle(.tertiary) }
        }
        if let outputProblem { Text(outputProblem).font(.ui(.caption)).foregroundStyle(.secondary).lineLimit(3) }
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let output {
                        Text(output.text.isEmpty ? L10n.text("(команда пока ничего не вывела)", "(the command has printed nothing yet)") : output.text)
                            .font(.ui(.caption, design: .monospaced)).foregroundStyle(output.text.isEmpty ? .secondary : .primary)
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    } else if outputProblem == nil {
                        ProgressView().controlSize(.small)
                    }
                    Color.clear.frame(height: 1).id("end")
                }.padding(10)
            }
            .background(AppPalette.subtle, in: RoundedRectangle(cornerRadius: 8))
            .onChange(of: output?.text) { _, _ in proxy.scrollTo("end", anchor: .bottom) }
        }
    }

    private func poll() async {
        guard task.hasOutput else { return }
        while !Task.isCancelled {
            do {
                let next = try await model.taskOutput(threadID: chatID, task: task.id)
                if output != next { output = next }
                outputProblem = nil
            } catch {
                guard !Task.isCancelled else { return }
                // Once the CLI is gone its output went with it; what was read before stays on screen.
                outputProblem = task.status == .running ? error.localizedDescription
                    : L10n.text("Вывод больше недоступен: процесс Claude завершён.", "The output is no longer available: the Claude process has ended.")
            }
            guard task.status == .running else { return }
            try? await Task.sleep(for: Self.pollInterval)
        }
    }

    static func kindTitle(_ kind: AgentBackgroundTask.Kind) -> String {
        switch kind {
        case .shell: L10n.text("Команда", "Command")
        case .monitor: L10n.text("Наблюдение", "Monitor")
        case .workflow: L10n.text("Сценарий", "Workflow")
        case .mcp: L10n.text("Задача MCP", "MCP task")
        case .other: L10n.text("Задача", "Task")
        }
    }
}

private struct SubagentStatusPill: View {
    let status: AgentSubagent.Status
    let stalled: Bool
    let waiting: Bool
    var isBackgroundTask = false
    /// Replaces the general status name.
    var title: String?

    var body: some View {
        HStack(spacing: 5) {
            SubagentStatusIcon(status: status, stalled: stalled, waiting: waiting, isBackgroundTask: isBackgroundTask)
            Text(title ?? (stalled && status == .running ? L10n.text("Нет ответа", "Not responding") : SubagentStatusIcon.title(status, waiting: waiting)))
                .font(.ui(.caption).weight(.medium))
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(background, in: Capsule())
    }

    private var foreground: Color {
        if stalled && status == .running { return AppPalette.attentionInk }
        if waiting && status != .running { return .secondary }
        return switch status {
        case .running: isBackgroundTask ? AppPalette.browser : AppPalette.accentDeep
        case .completed: AppPalette.positive
        case .failed: AppPalette.problemInk
        case .stopped: .secondary
        }
    }

    private var background: Color {
        if stalled && status == .running { return AppPalette.attentionWash }
        if waiting && status != .running { return AppPalette.subtle }
        return switch status {
        case .running: isBackgroundTask ? AppPalette.subtle : AppPalette.accentWash
        case .completed: AppPalette.diffAddWash
        case .failed: AppPalette.problemWash
        case .stopped: AppPalette.subtle
        }
    }
}

private struct SubagentDetail: View {
    @ObservedObject var model: WorkspaceModel
    let chatID: String
    let agent: AgentSubagent
    let stalled: Bool
    /// Its own background commands that still run; it resumes when they finish.
    var waiting: [AgentBackgroundTask] = []

    var body: some View {
        let blocks = SubagentBlockCache.timeline(for: agent)
        VStack(alignment: .leading, spacing: 10) {
            headerSection
            statusBanners
            if !agent.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                SubagentPromptCard(prompt: agent.prompt)
            }
            Divider()
            let report = agent.status == .running ? nil : agent.report
            SubagentTimelineView(blocks: blocks, droppedSteps: agent.droppedSteps, stepCount: agent.steps.count, status: agent.status,
                                 hasOutcome: report != nil,
                                 startingText: L10n.text("Подагент запускается…", "Sub-agent is starting…"),
                                 emptyText: L10n.text("Шагов нет.", "No steps recorded.")) {
                if let report { SubagentReportCard(title: L10n.text("Итоговый отчёт", "Final report"), report: report) }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                Text(agent.title).font(.ui(.headline)).lineLimit(2).textSelection(.enabled)
                Spacer(minLength: 0)
                SubagentStatusPill(status: agent.status, stalled: stalled, waiting: !waiting.isEmpty)
                if agent.status == .running && model.canStopBackgroundTasks(chatID) {
                    let stopping = model.stoppingTasks.contains(WorkspaceModel.stopKey(threadID: chatID, task: agent.id))
                    SubagentStopButton(
                        stopping: stopping,
                        helpText: L10n.text("Остановить только этого подагента. Основной агент продолжит работу.",
                                            "Stop only this sub-agent. The main agent keeps working.")
                    ) {
                        Task { await model.stopBackgroundTasks(threadID: chatID, task: agent.id) }
                    }
                }
            }
            HStack(spacing: 8) {
                if let type = agent.type, !type.isEmpty {
                    Text(type)
                        .font(.ui(.caption2).weight(.medium)).foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(AppPalette.subtle, in: Capsule())
                }
                SubagentElapsed(agent: agent).font(.ui(.caption)).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
        }
    }

    @ViewBuilder private var statusBanners: some View {
        if stalled {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.circle").foregroundStyle(AppPalette.attention).padding(.top, 1)
                Text(SubagentStatusIcon.silentLine(agent) + ". " + L10n.text(
                    "Подагент мог зависнуть. Основной агент получит сообщение об этом, когда освободится.",
                    "The sub-agent may be stuck. The main agent gets a message about it once it is free."))
                    .font(.ui(.caption)).foregroundStyle(AppPalette.attentionInk)
            }
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(AppPalette.attentionWash, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(AppPalette.attentionBorder, lineWidth: 1))
        } else if agent.status == .running, let liveLine = liveActivityLine {
            HStack(spacing: 8) {
                ProgressView().controlSize(.mini).frame(width: 12, height: 12)
                Text(liveLine).font(.ui(.caption)).foregroundStyle(AppPalette.inkSoft).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(AppPalette.border, lineWidth: 1))
        }
        if agent.status != .running, !waiting.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "hourglass").foregroundStyle(.secondary)
                Text(L10n.text("Ждёт свои фоновые задачи (\(waiting.count)) и продолжит работу, когда они закончатся. Они в списке слева.",
                               "Waits for its background tasks (\(waiting.count)) and resumes when they finish. They are in the list on the left."))
                    .font(.ui(.caption)).foregroundStyle(.secondary)
            }
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(AppPalette.subtle, in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private var liveActivityLine: String? {
        if !agent.pendingTools.isEmpty {
            let names = agent.pendingTools.map(\.name).joined(separator: ", ")
            return L10n.text("Выполняется: \(names)", "Running: \(names)")
        }
        if let activity = agent.activity, !activity.isEmpty { return activity }
        return nil
    }
}

/// The task text given to a sub-agent or coding worker, folded to one line until opened.
private struct SubagentPromptCard: View {
    let prompt: String
    @State private var showingPrompt = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) { showingPrompt.toggle() } } label: {
                HStack(spacing: 6) {
                    Image(systemName: showingPrompt ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary).frame(width: 12)
                    Text(L10n.text("Задание", "Task")).font(.ui(.caption).weight(.semibold)).foregroundStyle(.secondary)
                    if !showingPrompt {
                        Text(ActivityDetail.oneLine(prompt, limit: 120))
                            .font(.ui(.caption)).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.tail)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10).padding(.vertical, 7).contentShape(Rectangle())
            }.buttonStyle(PointerButtonStyle(base: .plain))
            if showingPrompt {
                Divider()
                BoundedVerticalScroll(maxHeight: 140) {
                    Text(prompt).font(.ui(.caption)).foregroundStyle(AppPalette.inkSoft)
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(10)
                }
            }
        }
        .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(AppPalette.border, lineWidth: 1))
    }
}

/// Steps of a sub-agent or coding worker, then its outcome; follows new steps while the user stays at the end.
private struct SubagentTimelineView<Outcome: View>: View {
    let blocks: [SubagentTimeline.Block]
    let droppedSteps: Int
    let stepCount: Int
    let status: AgentSubagent.Status
    let hasOutcome: Bool
    let startingText: String
    /// Shown when an ended run has neither steps nor an outcome; nil shows nothing.
    let emptyText: String?
    @ViewBuilder let outcome: Outcome
    /// Tool entry IDs whose expanded state the user explicitly toggled.
    @State private var expandedTools: [String: Bool] = [:]
    /// The list follows new steps only while the user is at (or near) its end.
    @State private var followsEnd = true
    @State private var viewportHeight: CGFloat = 0
    /// Content already measured; a geometry change from newer content is not a user scroll.
    @State private var seenStepVersion = 0
    @State private var seenStatus: AgentSubagent.Status?
    private let stepsSpace = "subagentSteps"

    /// Monotonic across `stepLimit` eviction so `onChange` and `followsEnd` still track new steps after 150 steps.
    private var stepVersion: Int { stepCount + droppedSteps }

    var body: some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .bottomTrailing) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if droppedSteps > 0 {
                            HStack(spacing: 6) {
                                Image(systemName: "clock.arrow.circlepath").font(.system(size: 11))
                                Text(L10n.text("Ранние шаги скрыты: \(droppedSteps)", "Earlier steps hidden: \(droppedSteps)"))
                            }
                            .font(.ui(.caption)).foregroundStyle(.secondary)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(AppPalette.subtle, in: Capsule())
                        }
                        if blocks.isEmpty && !hasOutcome {
                            VStack(spacing: 6) {
                                if status == .running {
                                    ProgressView().controlSize(.small)
                                    Text(startingText)
                                        .font(.ui(.callout)).foregroundStyle(.secondary)
                                } else if let emptyText {
                                    Text(emptyText)
                                        .font(.ui(.callout)).foregroundStyle(.secondary)
                                }
                            }.frame(maxWidth: .infinity).padding(.vertical, 32)
                        }
                        ForEach(blocks) { block in
                            switch block {
                            case .message(_, let text):
                                SubagentMessageBlock(text: text).id(block.id)
                            case .toolGroup(_, let calls):
                                SubagentToolGroupCard(calls: calls, expandedTools: $expandedTools).id(block.id)
                            case .orphanResult(_, let text, let isError):
                                SubagentOrphanResultCard(text: text, isError: isError).id(block.id)
                            }
                        }
                        outcome
                        Color.clear.frame(height: 1).id("end")
                            .background(GeometryReader { end in
                                Color.clear.onChange(of: end.frame(in: .named(stepsSpace)).minY) { _, y in
                                    guard stepVersion == seenStepVersion, status == seenStatus else { return }
                                    let next = y - viewportHeight < 80
                                    if followsEnd != next { followsEnd = next }
                                }
                            })
                    }.padding(.vertical, 4).padding(.trailing, 2)
                }
                .coordinateSpace(.named(stepsSpace))
                .background(GeometryReader { box in
                    Color.clear.onAppear { viewportHeight = box.size.height }
                        .onChange(of: box.size.height) { _, height in viewportHeight = height }
                })
                .onAppear {
                    seenStepVersion = stepVersion; seenStatus = status
                    proxy.scrollTo("end", anchor: .bottom)
                }
                .onChange(of: stepVersion) { _, version in
                    if followsEnd { scrollToEnd(proxy) }
                    seenStepVersion = version
                }
                .onChange(of: status) { _, status in
                    if followsEnd { scrollToEnd(proxy) }
                    seenStatus = status
                }

                if !followsEnd && (!blocks.isEmpty || hasOutcome) {
                    Button {
                        followsEnd = true
                        scrollToEnd(proxy)
                    } label: {
                        Label(L10n.text("Вниз", "Latest"), systemImage: "arrow.down")
                            .font(.ui(.caption).weight(.medium))
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(AppPalette.surface, in: Capsule())
                            .overlay(Capsule().stroke(AppPalette.borderStrong, lineWidth: 1))
                            .shadow(color: AppPalette.shadow, radius: 4, y: 2)
                    }
                    .buttonStyle(PointerButtonStyle(base: .plain))
                    .padding(10)
                }
            }
        }
    }

    private func scrollToEnd(_ proxy: ScrollViewProxy) {
        proxy.scrollTo("end", anchor: .bottom)
    }
}

/// Final Markdown report with a copy button.
private struct SubagentReportCard: View {
    let title: String
    let report: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "doc.text.fill").font(.system(size: 11)).foregroundStyle(AppPalette.accentDeep)
                Text(title).font(.ui(.caption).weight(.semibold)).foregroundStyle(AppPalette.accentDeep)
                Spacer(minLength: 0)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(report, forType: .string)
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copied = false
                    }
                } label: {
                    Label(copied ? L10n.text("Скопировано", "Copied") : L10n.text("Копировать", "Copy"),
                          systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.ui(.caption2).weight(.medium)).foregroundStyle(.secondary)
                }.buttonStyle(PointerButtonStyle(base: .plain))
            }
            SubagentMarkdownText(text: report)
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(AppPalette.accentWash, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(AppPalette.border, lineWidth: 1))
    }
}

// MARK: - Coding workers

extension CodingWorkerState {
    /// Selection key in `SubagentsPanel`; the prefix keeps it apart from sub-agent and task IDs.
    var panelID: String { "worker:" + id }
    var turnLabel: String {
        let turn = min(currentTurn, maxTurns)
        return L10n.text("шаг \(turn)/\(maxTurns)", "turn \(turn)/\(maxTurns)")
    }
    var displayStatus: AgentSubagent.Status {
        switch status {
        case .running: .running
        case .completed: .completed
        case .cancelled: .stopped
        case .blocked, .maxTurns, .timedOut, .rateLimited, .authError, .failed: .failed
        }
    }
    var statusTitle: String {
        switch status {
        case .running, .completed, .cancelled, .failed: SubagentStatusIcon.title(displayStatus)
        case .blocked: L10n.text("Есть блокер", "Blocked")
        case .maxTurns: L10n.text("Лимит шагов", "Turn limit reached")
        case .timedOut: L10n.text("Время вышло", "Timed out")
        case .rateLimited: L10n.text("Лимит подписки", "Usage limit reached")
        case .authError: L10n.text("Ошибка входа", "Sign-in error")
        }
    }
    fileprivate var modelLabel: String { effort.isEmpty ? model : "\(model) (\(effort))" }
    fileprivate var displayEnd: Date? { finishedAt ?? (isActive ? nil : updatedAt) }
}

private struct CodingWorkerStopButton: View {
    let model: WorkspaceModel
    let chatID: String
    var body: some View {
        SubagentStopButton(
            stopping: false,
            helpText: L10n.text("Остановить кодера. Уже сделанные правки останутся в рабочей папке.",
                                "Stop the coding worker. Edits it already made stay in the workspace.")
        ) { model.stopCodingWorker(chatID: chatID) }
    }
}

private struct CodingWorkerModelPill: View {
    let worker: CodingWorkerState
    var body: some View {
        Text(worker.modelLabel)
            .font(.ui(.caption2).weight(.medium)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(AppPalette.subtle, in: Capsule())
    }
}

private struct CodingWorkerRow: View {
    let worker: CodingWorkerState
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            SubagentStatusIcon(status: worker.displayStatus).padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                Text(worker.goal).font(.ui(.callout).weight(.medium)).lineLimit(2)
                Text((worker.isActive ? worker.activity : worker.error) ?? worker.statusTitle)
                    .font(.ui(.caption)).foregroundStyle(.secondary).lineLimit(2)
                CodingWorkerModelPill(worker: worker)
                ElapsedLine(start: worker.startedAt, end: worker.displayEnd, extra: [worker.turnLabel])
                    .font(.ui(.caption2)).foregroundStyle(.tertiary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }.padding(8).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
    }
}

/// Read-only view of one coding worker. Without `timeline` (after an app restart) it shows what the chat stored.
private struct CodingWorkerDetail: View {
    let worker: CodingWorkerState
    let timeline: CodingWorkerTimeline?
    let onStop: () -> Void

    var body: some View {
        let steps = timeline?.steps ?? []
        let blocks = SubagentBlockCache.codingWorkerTimeline(id: worker.id, timeline: timeline, isActive: worker.isActive)
        let report = worker.isActive ? nil : worker.summary.flatMap { $0.isEmpty ? nil : $0 }
        let hasChanges = worker.changedFiles?.isEmpty == false || worker.diffStat?.isEmpty == false
        VStack(alignment: .leading, spacing: 10) {
            header
            banner
            SubagentPromptCard(prompt: worker.goal)
            Divider()
            SubagentTimelineView(blocks: blocks, droppedSteps: timeline?.droppedSteps ?? 0, stepCount: steps.count,
                                 status: worker.displayStatus, hasOutcome: report != nil || hasChanges,
                                 startingText: L10n.text("Кодер запускается…", "Coding worker is starting…"), emptyText: nil) {
                if hasChanges { changesCard }
                if let report { SubagentReportCard(title: L10n.text("Результат", "Result"), report: report) }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                Text(worker.goal).font(.ui(.headline)).lineLimit(2).textSelection(.enabled)
                Spacer(minLength: 0)
                SubagentStatusPill(status: worker.displayStatus, stalled: false, waiting: false, title: worker.statusTitle).fixedSize()
                if worker.isActive {
                    SubagentStopButton(
                        stopping: false,
                        helpText: L10n.text("Остановить кодера. Уже сделанные правки останутся в рабочей папке.",
                                            "Stop the coding worker. Edits it already made stay in the workspace."),
                        action: onStop
                    ).fixedSize()
                }
            }
            HStack(spacing: 8) {
                CodingWorkerModelPill(worker: worker)
                ElapsedLine(start: worker.startedAt, end: worker.displayEnd, extra: [worker.turnLabel])
                    .font(.ui(.caption)).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
        }
    }

    @ViewBuilder private var banner: some View {
        if worker.isActive {
            if let activity = worker.activity, !activity.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.mini).frame(width: 12, height: 12)
                    Text(activity).font(.ui(.caption)).foregroundStyle(AppPalette.inkSoft).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(AppPalette.border, lineWidth: 1))
            }
        } else if let error = worker.error, !error.isEmpty {
            let failed = worker.displayStatus == .failed
            HStack(alignment: .top, spacing: 8) {
                SubagentStatusIcon(status: worker.displayStatus).padding(.top, 1)
                Text(error).font(.ui(.caption)).foregroundStyle(failed ? AppPalette.problemInk : .secondary).textSelection(.enabled)
            }
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(failed ? AppPalette.problemWash : AppPalette.subtle, in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private var changesCard: some View {
        let files = worker.changedFiles ?? []
        return VStack(alignment: .leading, spacing: 6) {
            Text(L10n.text("Изменённые файлы", "Changed files") + (files.isEmpty ? "" : " · \(files.count)"))
                .font(.ui(.caption).weight(.semibold)).foregroundStyle(.secondary)
                .help(L10n.text("Все незакоммиченные изменения рабочей папки после работы кодера.",
                                "All uncommitted changes in the workspace after the coding worker ended."))
            ForEach(Array(files.enumerated()), id: \.offset) { _, file in
                Text(file).lineLimit(1).truncationMode(.middle).help(file)
            }
            if let stat = worker.diffStat, !stat.isEmpty {
                if !files.isEmpty { Divider() }
                Text(stat).foregroundStyle(.secondary)
            }
        }
        .font(.ui(.caption, design: .monospaced)).foregroundStyle(AppPalette.inkSoft).textSelection(.enabled)
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(AppPalette.border, lineWidth: 1))
    }
}

/// Compact pill button for stopping a running sub-agent or background task, matching `SubagentStatusPill` geometry.
private struct SubagentStopButton: View {
    let stopping: Bool
    let helpText: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if stopping {
                    ProgressView().controlSize(.mini).frame(width: 10, height: 10)
                } else {
                    Image(systemName: "stop.fill").font(.system(size: 8.5, weight: .semibold))
                }
                Text(stopping ? L10n.text("Остановка…", "Stopping…") : L10n.text("Остановить", "Stop"))
                    .font(.ui(.caption).weight(.medium))
            }
            .foregroundStyle(stopping ? Color.secondary : AppPalette.problemInk)
            .padding(.horizontal, 9).padding(.vertical, 3.5)
            .background(
                Capsule().fill(stopping ? AppPalette.subtle : (hovering ? AppPalette.problemWash : AppPalette.surface))
            )
            .overlay(
                Capsule().stroke(stopping ? AppPalette.border : (hovering ? AppPalette.problem.opacity(0.45) : AppPalette.borderStrong), lineWidth: 1)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(stopping)
        .onHover { hovering = $0 }
        .pointingHandCursor()
        .help(helpText)
    }
}

/// Bounded `@MainActor` cache for sub-agent and coding worker timeline blocks and parsed Markdown blocks so
/// unrelated `WorkspaceModel` ticks and hover/expand state toggles do not re-parse unchanged content.
@MainActor enum SubagentBlockCache {
    private static var timelines: [String: (agent: AgentSubagent, blocks: [SubagentTimeline.Block])] = [:]
    private static var timelineOrder: [String] = []
    private static var workerTimelines: [String: (timeline: CodingWorkerTimeline?, isActive: Bool, blocks: [SubagentTimeline.Block])] = [:]
    private static var workerTimelineOrder: [String] = []
    private static let maxTimelines = 24

    private static var markdown: [String: [MarkdownBlock]] = [:]
    private static var markdownOrder: [String] = []
    private static let maxMarkdownEntries = 256
    private static let maxMarkdownBytes = 64 * 1024

    static func timeline(for agent: AgentSubagent) -> [SubagentTimeline.Block] {
        if let cached = timelines[agent.id], cached.agent == agent {
            return cached.blocks
        }
        let blocks = SubagentTimeline.blocks(for: agent)
        if timelines[agent.id] == nil {
            if timelineOrder.count >= maxTimelines, let evicted = timelineOrder.first {
                timelineOrder.removeFirst()
                timelines.removeValue(forKey: evicted)
            }
            timelineOrder.append(agent.id)
        }
        timelines[agent.id] = (agent, blocks)
        return blocks
    }

    static func codingWorkerTimeline(id: String, timeline: CodingWorkerTimeline?, isActive: Bool) -> [SubagentTimeline.Block] {
        if let cached = workerTimelines[id], cached.timeline == timeline, cached.isActive == isActive {
            return cached.blocks
        }
        let steps = timeline?.steps ?? []
        let blocks = SubagentTimeline.blocks(
            steps: steps,
            isRunning: isActive,
            pendingToolIDs: Set((timeline?.pendingTools ?? []).map(\.id))
        )
        if workerTimelines[id] == nil {
            if workerTimelineOrder.count >= maxTimelines, let evicted = workerTimelineOrder.first {
                workerTimelineOrder.removeFirst()
                workerTimelines.removeValue(forKey: evicted)
            }
            workerTimelineOrder.append(id)
        }
        workerTimelines[id] = (timeline, isActive, blocks)
        return blocks
    }

    static func clearForTesting() {
        timelines.removeAll()
        timelineOrder.removeAll()
        workerTimelines.removeAll()
        workerTimelineOrder.removeAll()
        markdown.removeAll()
        markdownOrder.removeAll()
    }

    static func markdownBlocks(for text: String) -> [MarkdownBlock] {
        guard text.utf8.count <= maxMarkdownBytes else { return MarkdownBlocks.parse(text) }
        if let cached = markdown[text] { return cached }
        let parsed = MarkdownBlocks.parse(text)
        if markdownOrder.count >= maxMarkdownEntries, let evicted = markdownOrder.first {
            markdownOrder.removeFirst()
            markdown.removeValue(forKey: evicted)
        }
        markdownOrder.append(text)
        markdown[text] = parsed
        return parsed
    }
}

/// Block-level + inline Markdown renderer for sub-agent messages and final reports using `MarkdownBlocks`.
private struct SubagentMarkdownText: View, Equatable {
    let text: String

    var body: some View {
        let blocks = SubagentBlockCache.markdownBlocks(for: text)
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                blockView(block, isFirst: index == 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(\.openURL, OpenURLAction { url in
            guard ["https", "http"].contains(url.scheme?.lowercased() ?? "") else { return .discarded }
            return .systemAction
        })
    }

    @ViewBuilder private func blockView(_ block: MarkdownBlock, isFirst: Bool) -> some View {
        switch block {
        case .heading(let level, let headingText):
            inlineText(headingText)
                .font(level <= 2 ? .ui(.callout).weight(.semibold) : .ui(.callout).weight(.medium))
                .foregroundStyle(AppPalette.ink)
                .padding(.top, isFirst ? 0 : 4)
        case .paragraph(let bodyText):
            inlineText(bodyText)
                .font(.ui(.callout))
                .foregroundStyle(AppPalette.ink)
                .lineSpacing(3)
        case .listItem(let item):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(listMarker(item))
                    .font(.ui(.callout))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 12, alignment: .trailing)
                inlineText(item.text)
                    .font(.ui(.callout))
                    .foregroundStyle(AppPalette.ink)
                    .lineSpacing(3)
            }
            .padding(.leading, CGFloat(max(0, item.depth)) * 14)
        case .code(let code):
            Text(code.text)
                .font(.ui(.caption, design: .monospaced))
                .foregroundStyle(AppPalette.inkSoft)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AppPalette.subtle, in: RoundedRectangle(cornerRadius: 6))
        case .quote(let quoteText):
            HStack(alignment: .top, spacing: 8) {
                RoundedRectangle(cornerRadius: 1.5).fill(AppPalette.borderStrong).frame(width: 3)
                inlineText(quoteText)
                    .font(.ui(.callout))
                    .foregroundStyle(AppPalette.inkSoft)
                    .lineSpacing(3)
            }
            .padding(.vertical, 2)
        case .rule:
            Divider().padding(.vertical, 2)
        case .callout(let callout):
            VStack(alignment: .leading, spacing: 4) {
                if let title = callout.title, !title.isEmpty {
                    Text(title).font(.ui(.caption).weight(.semibold)).foregroundStyle(AppPalette.accentDeep)
                }
                inlineText(callout.body).font(.ui(.callout)).foregroundStyle(AppPalette.inkSoft)
            }
            .padding(8).frame(maxWidth: .infinity, alignment: .leading)
            .background(AppPalette.subtle, in: RoundedRectangle(cornerRadius: 6))
        case .details(let summary, let body):
            VStack(alignment: .leading, spacing: 4) {
                inlineText(summary).font(.ui(.callout).weight(.medium))
                inlineText(body).font(.ui(.caption)).foregroundStyle(AppPalette.inkSoft)
            }
        case .footnote(let label, let body):
            inlineText("[\(label)] \(body)").font(.ui(.caption)).foregroundStyle(.secondary)
        case .image(let alt, let source):
            Text(alt.isEmpty ? source : alt).font(.ui(.caption)).foregroundStyle(.secondary)
        case .table(let table):
            Text(table.rows.map { $0.joined(separator: " | ") }.joined(separator: "\n"))
                .font(.ui(.caption, design: .monospaced)).foregroundStyle(AppPalette.inkSoft).textSelection(.enabled)
        case .properties(let props):
            Text(props.map { "\($0.name): \($0.values.joined(separator: ", "))" }.joined(separator: "\n"))
                .font(.ui(.caption, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }

    private func listMarker(_ item: MarkdownListItem) -> String {
        if let checked = item.checked { return checked ? "☑" : "☐" }
        switch item.marker {
        case .bullet: return "•"
        case .ordered(let n): return "\(n)."
        }
    }

    private func inlineText(_ source: String) -> some View {
        let attributed = (try? AttributedString(markdown: source, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(source)
        return Text(attributed).textSelection(.enabled)
    }
}

/// Assistant message block rendered with Markdown inside the sub-agent timeline.
private struct SubagentMessageBlock: View {
    let text: String
    var body: some View {
        SubagentMarkdownText(text: text)
            .padding(.horizontal, 4).padding(.vertical, 2)
    }
}

/// Consecutive tool calls grouped into one scannable ACP-style activity card.
private struct SubagentToolGroupCard: View {
    let calls: [SubagentTimeline.ToolEntry]
    @Binding var expandedTools: [String: Bool]

    private var runningCount: Int { calls.filter { $0.status == .running }.count }
    private var failedCount: Int { calls.filter { $0.status == .failed }.count }
    private var expandableIDs: [String] { calls.filter(\.hasDetails).map(\.id) }
    private var allExpanded: Bool {
        !expandableIDs.isEmpty && expandableIDs.allSatisfy { isExpanded(for: $0) }
    }

    private func isExpanded(for id: String) -> Bool {
        if let explicit = expandedTools[id] { return explicit }
        // Failed calls open by default so errors are immediately visible.
        return calls.first(where: { $0.id == id })?.status == .failed
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if calls.count > 1 {
                groupHeader
                Divider()
            }
            ForEach(Array(calls.enumerated()), id: \.element.id) { index, entry in
                if index > 0 { Divider().padding(.leading, 32) }
                SubagentToolRow(
                    entry: entry,
                    isExpanded: Binding(
                        get: { isExpanded(for: entry.id) },
                        set: { expandedTools[entry.id] = $0 }
                    )
                )
            }
        }
        .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(AppPalette.border, lineWidth: 1))
    }

    private var groupHeader: some View {
        HStack(spacing: 8) {
            Image(systemName: "bolt.horizontal.circle").font(.system(size: 11)).foregroundStyle(.secondary)
            Text(groupSummary).font(.ui(.caption).weight(.medium)).foregroundStyle(.secondary)
            if failedCount > 0 {
                Text(L10n.text("ошибок: \(failedCount)", "\(failedCount) failed"))
                    .font(.ui(.caption2).weight(.semibold)).foregroundStyle(AppPalette.problemInk)
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(AppPalette.problemWash, in: Capsule())
            }
            Spacer(minLength: 0)
            if !expandableIDs.isEmpty {
                Button {
                    let target = !allExpanded
                    for id in expandableIDs { expandedTools[id] = target }
                } label: {
                    Text(allExpanded ? L10n.text("Свернуть все", "Collapse all") : L10n.text("Развернуть все", "Expand all"))
                        .font(.ui(.caption2).weight(.medium)).foregroundStyle(AppPalette.accentDeep)
                }.buttonStyle(PointerButtonStyle(base: .plain))
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(AppPalette.subtle.opacity(0.45))
    }

    private var groupSummary: String {
        let total = L10n.text("\(calls.count) действий", "\(calls.count) actions")
        if runningCount > 0 {
            return total + " · " + L10n.text("выполняется \(runningCount)", "\(runningCount) running")
        }
        return total
    }
}

/// One paired tool call + result row inside a tool group card.
struct SubagentToolRow: View {
    let entry: SubagentTimeline.ToolEntry
    @Binding var isExpanded: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            rowHeader
            if isExpanded && entry.hasDetails {
                expandedBody
            }
        }
    }

    @ViewBuilder private var rowHeader: some View {
        let content = HStack(alignment: .center, spacing: 8) {
            Image(systemName: Self.kindSymbol(entry.kind))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(entry.status == .failed ? AppPalette.problem : .secondary)
                .frame(width: 14)
            Text(ActivityDetail.oneLine(entry.title, limit: 160))
                .font(entry.kind == .execute ? .ui(.caption, design: .monospaced) : .ui(.callout))
                .foregroundStyle(entry.status == .failed ? AppPalette.problem : AppPalette.ink)
                .lineLimit(1).truncationMode(.tail)
            if !entry.locations.isEmpty {
                ForEach(entry.locations.prefix(2), id: \.self) { loc in
                    let name = ToolCallText.name(loc.path) + (loc.line.map { ":\($0)" } ?? "")
                    if !entry.title.contains(name) {
                        Text(name)
                            .font(.ui(.caption2, design: .monospaced)).foregroundStyle(AppPalette.accentDeep)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(AppPalette.accentWash, in: RoundedRectangle(cornerRadius: 4))
                            .lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 4)
            statusIndicator
            if entry.hasDetails {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary).frame(width: 10)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .contentShape(Rectangle())

        if entry.hasDetails {
            Button { isExpanded.toggle() } label: { content }
                .buttonStyle(PointerButtonStyle(base: .plain))
        } else {
            content
        }
    }

    @ViewBuilder private var statusIndicator: some View {
        switch entry.status {
        case .running:
            ProgressView().controlSize(.mini).frame(width: 12, height: 12)
        case .completed:
            Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(AppPalette.positive)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(AppPalette.problem)
        }
    }

    private var expandedBody: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let summary = entry.summary, !summary.isEmpty {
                Text(summary).font(.ui(.caption)).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if let command = entry.command, !command.isEmpty, command != entry.title {
                Text(command)
                    .font(.ui(.caption, design: .monospaced)).foregroundStyle(AppPalette.inkSoft)
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8).background(AppPalette.subtle, in: RoundedRectangle(cornerRadius: 6))
            }
            if !entry.diffs.isEmpty {
                SubagentDiffView(diffs: entry.diffs)
            }
            if let result = entry.resultText {
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.status == .failed ? L10n.text("Ошибка", "Error") : L10n.text("Результат", "Output"))
                        .font(.ui(.caption2).weight(.semibold))
                        .foregroundStyle(entry.status == .failed ? AppPalette.problem : .secondary)
                    BoundedVerticalScroll(maxHeight: 200) {
                        Text(result.isEmpty ? L10n.text("(пустой результат)", "(empty result)") : result)
                            .font(.ui(.caption2, design: .monospaced))
                            .foregroundStyle(entry.status == .failed ? AppPalette.problemInk : AppPalette.inkSoft)
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(8)
                    .background(entry.status == .failed ? AppPalette.problemWash : AppPalette.subtle, in: RoundedRectangle(cornerRadius: 6))
                }
            }
        }
        .padding(.leading, 32).padding(.trailing, 10).padding(.bottom, 10)
    }

    static func kindSymbol(_ kind: AgentToolCall.Kind) -> String {
        switch kind {
        case .read: "doc.text"
        case .edit: "pencil"
        case .delete: "trash"
        case .move: "arrow.right.doc.on.clipboard"
        case .search: "magnifyingglass"
        case .execute: "terminal"
        case .think: "lightbulb"
        case .fetch: "globe"
        case .switchMode: "arrow.triangle.swap"
        case .other: "wrench.and.screwdriver"
        }
    }
}

/// Compact inline diff preview for edit/write tool calls inside a sub-agent.
private struct SubagentDiffView: View {
    let diffs: [AgentToolCall.Diff]
    private static let lineLimit = 80

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(diffs.enumerated()), id: \.offset) { _, diff in
                let lines = ToolCallDiffLines.lines(old: diff.oldText, new: diff.newText)
                if !lines.isEmpty {
                    BoundedVerticalScroll(maxHeight: 240) {
                        VStack(alignment: .leading, spacing: 1) {
                            ForEach(Array(lines.prefix(Self.lineLimit).enumerated()), id: \.offset) { _, line in
                                let prefix = line.sign == .added ? "+ " : line.sign == .removed ? "- " : "  "
                                let fg: Color = line.sign == .added ? AppPalette.diffAddText
                                    : line.sign == .removed ? AppPalette.diffDelText : AppPalette.inkSoft
                                let bg: Color = line.sign == .added ? AppPalette.diffAddWash
                                    : line.sign == .removed ? AppPalette.diffDelWash : .clear
                                Text(prefix + line.text)
                                    .font(.ui(.caption2, design: .monospaced)).foregroundStyle(fg)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 6).padding(.vertical, 1)
                                    .background(bg)
                            }
                            if lines.count > Self.lineLimit {
                                Text(L10n.text("Ещё \(lines.count - Self.lineLimit) строк скрыто", "\(lines.count - Self.lineLimit) more lines hidden"))
                                    .font(.ui(.caption2)).foregroundStyle(.secondary).padding(.horizontal, 6).padding(.top, 2)
                            }
                        }.padding(.vertical, 4)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(AppPalette.subtle, in: RoundedRectangle(cornerRadius: 6))
                }
            }
        }
    }
}

private struct SubagentOrphanResultCard: View {
    let text: String
    let isError: Bool
    @State private var expanded: Bool

    init(text: String, isError: Bool) {
        self.text = text
        self.isError = isError
        self._expanded = State(initialValue: isError)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { expanded.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: isError ? "exclamationmark.triangle.fill" : "arrow.turn.down.right")
                        .font(.system(size: 11)).foregroundStyle(isError ? AppPalette.problem : .secondary)
                    Text(isError ? L10n.text("Ошибка инструмента", "Tool error") : L10n.text("Результат", "Tool output"))
                        .font(.ui(.caption).weight(.medium)).foregroundStyle(isError ? AppPalette.problem : .secondary)
                    if !expanded {
                        Text(ActivityDetail.oneLine(text, limit: 100)).font(.ui(.caption2, design: .monospaced))
                            .foregroundStyle(.tertiary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
                }.padding(.horizontal, 10).padding(.vertical, 6).contentShape(Rectangle())
            }.buttonStyle(PointerButtonStyle(base: .plain))
            if expanded {
                BoundedVerticalScroll(maxHeight: 160) {
                    Text(text.isEmpty ? L10n.text("(пустой результат)", "(empty result)") : text)
                        .font(.ui(.caption2, design: .monospaced))
                        .foregroundStyle(isError ? AppPalette.problemInk : AppPalette.inkSoft)
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }.padding(.horizontal, 10).padding(.bottom, 8)
            }
        }
        .background(isError ? AppPalette.problemWash : AppPalette.surface, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(AppPalette.border, lineWidth: 1))
    }
}
