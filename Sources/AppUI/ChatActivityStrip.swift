import AppKit
import SwiftUI
import AgentContract
import AppCore
import AppTranscript

/// One line above the composer with what the chat does right now: the running turn, sub-agents and background work, servers and the
/// queue. Only active parts are there, each opens its panel; an idle chat has no line.
struct ChatActivityStrip: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject private var monitor = AgentServersMonitor.shared
    let chatID: String
    /// The chat's agent session ID, which labels its processes.
    let serverLabel: String?
    let folder: String?
    let columnWidth: CGFloat
    let fileDrop: ChatFileDrop
    var serversOverride: [AgentServer]?
    /// Held here: the part stays while its panel is open, although the work it shows has ended.
    @State private var showingWork = false

    enum Segment: Hashable { case turn, work, servers, queue }

    init(model: WorkspaceModel, chatID: String, serverLabel: String?, folder: String?, columnWidth: CGFloat, fileDrop: ChatFileDrop, serversOverride: [AgentServer]? = nil) {
        self.model = model; self.chatID = chatID; self.serverLabel = serverLabel; self.folder = folder
        self.columnWidth = columnWidth; self.fileDrop = fileDrop; self.serversOverride = serversOverride
    }

    var body: some View {
        let work = ChatWork(model: model, chatID: chatID)
        let servers = serversOverride ?? AgentServers.servers(monitor.servers, chat: serverLabel, folder: folder)
        let queue = model.queue(for: chatID)
        let segments = Self.segments(busy: model.isBusy(threadID: chatID), work: work.isActive || showingWork, servers: servers.count, queued: queue.count)
        VStack(spacing: 0) {
            if !segments.isEmpty {
                HStack(spacing: .ui(9)) {
                    ForEach(segments, id: \.self) { segment in
                        if segment != segments.first { AppPalette.borderStrong.frame(width: 1, height: .ui(12)).accessibilityHidden(true) }
                        switch segment {
                        case .turn: TurnSegment(model: model, chatID: chatID)
                        case .work: WorkSegment(model: model, chatID: chatID, work: work, showing: $showingWork).fixedSize()
                        case .servers: ServersSegment(monitor: monitor, servers: servers).fixedSize()
                        case .queue: QueueSegment(model: model, chatID: chatID, queue: queue, fileDrop: fileDrop).fixedSize()
                        }
                    }
                }
                .font(.ui(.caption)).foregroundStyle(AppPalette.inkSoft)
                .padding(.horizontal, .ui(10)).frame(height: .ui(26))
                .background(AppPalette.subtle, in: RoundedRectangle(cornerRadius: 8))
                .frame(maxWidth: columnWidth, alignment: .leading)
                .padding(.horizontal, .ui(24)).padding(.top, .ui(4))
            }
        }
        .task {
            guard serversOverride == nil else { return }
            await monitor.watch()
        }
    }

    static func segments(busy: Bool, work: Bool, servers: Int, queued: Int) -> [Segment] {
        [(Segment.turn, busy), (.work, work), (.servers, servers > 0), (.queue, queued > 0)].filter(\.1).map(\.0)
    }
}

/// What runs beside the chat's own turn. Finished work does not count.
@MainActor struct ChatWork {
    let agents: Int, workers: Int, tasks: Int
    let stalled: Bool
    /// The chat is idle and continues by itself after its background tasks.
    let notice: String?

    init(model: WorkspaceModel, chatID: String) {
        let list = model.backgroundTasks[chatID] ?? [], all = model.subagents[chatID] ?? []
        let waiting = SubagentsBar.waiting(list), silent = model.stalledSubagents[chatID] ?? []
        agents = all.count { $0.status == .running || waiting.contains($0.id) }
        stalled = all.contains { $0.status == .running && silent.contains($0.id) }
        workers = model.codingWorkersForDisplay(chatID: chatID).count(where: \.isActive)
        tasks = list.count { $0.status == .running }
        notice = model.backgroundWaitNotice(chatID)
    }

    var isActive: Bool { agents + workers + tasks > 0 || notice != nil }
    var text: String {
        let parts = [workers > 0 ? L10n.text("Кодеры: \(workers)", "Coding workers: \(workers)") : nil,
                     agents > 0 ? L10n.text("Подагенты: \(agents)", "Sub-agents: \(agents)") : nil,
                     tasks > 0 ? L10n.text("Фоновые задачи: \(tasks)", "Background tasks: \(tasks)") : nil].compactMap { $0 }
        if !parts.isEmpty { return parts.joined(separator: " · ") }
        return notice == nil ? L10n.text("Работа завершена", "Work finished") : L10n.text("Ждёт фоновые задачи", "Waiting for background tasks")
    }
}

/// A part of the line: a mark, a text and the panel a click opens.
private struct SegmentButton<Mark: View, Label: View>: View {
    let help: String
    let action: () -> Void
    @ViewBuilder var mark: Mark
    @ViewBuilder var label: Label

    var body: some View {
        Button(action: action) {
            HStack(spacing: .ui(5)) { mark; label }.lineLimit(1).frame(maxHeight: .infinity).contentShape(Rectangle())
        }
        .buttonStyle(PointerButtonStyle(base: .plain)).help(help)
    }
}

private struct TurnSegment: View {
    @ObservedObject var model: WorkspaceModel
    let chatID: String
    @State private var showing = false
    @State private var placement = CompactPopoverPlacement.fallback
    @State private var anchor = ScreenFrameProbe()

    var body: some View {
        let progress = model.activity.turnProgress[chatID]
        let since = model.runActivity(threadID: chatID).since ?? progress?.startedAt
        SegmentButton(help: L10n.text("Открыть ход работы", "Open the turn’s progress")) {
            placement = anchor.compactPlacement; showing = true
        } mark: {
            ProgressView().controlSize(.mini).frame(width: 12, height: 12)
        } label: {
            Text(progress?.currentAction ?? L10n.text("Работает", "Working")).truncationMode(.tail)
            if let progress, !progress.steps.isEmpty {
                Text(verbatim: "· \(progress.completedStepCount)/\(progress.steps.count)").monospacedDigit().fixedSize()
            }
            if let since {
                TimelineView(.periodic(from: since, by: 1)) { context in
                    Text(verbatim: "· " + ResponseTiming.duration(max(0, Int(context.date.timeIntervalSince(since))))).monospacedDigit()
                }.fixedSize()
            }
        }
        .background(ScreenFrameReader(probe: anchor))
        .popover(isPresented: $showing, arrowEdge: placement.edge) {
            TurnProgressPanel(model: model, chatID: chatID, height: TurnProgressPanel.height(for: placement)).appPopoverSurface(background: AppPalette.canvas)
        }
    }
}

private struct WorkSegment: View {
    @ObservedObject var model: WorkspaceModel
    let chatID: String
    let work: ChatWork
    @Binding var showing: Bool

    var body: some View {
        SegmentButton(help: L10n.text("Посмотреть, чем заняты кодеры, подагенты и фоновые задачи",
                                      "See what the coding workers, sub-agents and background tasks are doing")) { showing = true } mark: {
            if work.stalled { Image(systemName: "exclamationmark.circle").foregroundStyle(AppPalette.attention) }
            else if work.agents + work.workers > 0 { Image(systemName: "person.2") }
            else if work.tasks > 0 { Image(systemName: "terminal.fill").foregroundStyle(AppPalette.browser) }
            else { Image(systemName: "hourglass") }
        } label: { Text(work.text) }
        .popover(isPresented: $showing, arrowEdge: .top) {
            VStack(spacing: 0) {
                if let notice = work.notice {
                    HStack(spacing: .ui(12)) {
                        Label(notice, systemImage: "hourglass").foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        if model.canStopBackgroundTasks(chatID) {
                            Button { Task { await model.stopBackgroundTasks(threadID: chatID) } } label: {
                                Label(L10n.text("Остановить фоновые задачи", "Stop background tasks"), systemImage: "stop.circle")
                            }
                            .controlSize(.small).fixedSize()
                            .disabled(model.stoppingTasks.contains(WorkspaceModel.stopKey(threadID: chatID, task: nil)))
                            .help(L10n.text("Остановить все фоновые задачи и подагентов этого чата. Чат останется открытым.",
                                            "Stop all background tasks and sub-agents of this chat. The chat stays open."))
                        }
                    }.font(.ui(.callout)).padding(.ui(12)).frame(width: 880)
                    Divider()
                }
                SubagentsPanel(model: model, chatID: chatID)
            }.appPopoverSurface(background: AppPalette.canvas)
        }
    }
}

private struct ServersSegment: View {
    @ObservedObject var monitor: AgentServersMonitor
    let servers: [AgentServer]
    @State private var showing = false

    var body: some View {
        SegmentButton(help: L10n.text("Серверы, которые запустил агент этого чата", "Servers this chat’s agent started")) { showing = true } mark: {
            Circle().fill(AppPalette.positive).frame(width: .ui(6), height: .ui(6))
        } label: {
            if servers.count == 1 { Text(verbatim: "localhost:\(servers[0].port)").monospacedDigit() }
            else { Text(L10n.text("Серверы: \(servers.count)", "Servers: \(servers.count)")) }
        }
        .popover(isPresented: $showing, arrowEdge: .top) {
            BoundedVerticalScroll(maxHeight: 360) {
                ForEach(servers) { server in
                    row(server)
                    if server.id != servers.last?.id { Divider() }
                }
            }.padding(.ui(8)).frame(width: .ui(440)).appPopoverSurface()
        }
    }

    private func row(_ server: AgentServer) -> some View {
        let stopping = monitor.stopping.contains(server.id)
        return HStack(spacing: .ui(4)) {
            VStack(alignment: .leading, spacing: .ui(2)) {
                Text(verbatim: "localhost:\(server.port)").font(.ui(.callout).weight(.medium)).monospacedDigit()
                Text(verbatim: server.name).font(.ui(.caption)).foregroundStyle(.secondary).lineLimit(1)
            }.help(ChatServersBar.details(server))
            Spacer(minLength: .ui(8))
            icon("safari", L10n.text("Открыть в браузере", "Open in the browser")) { NSWorkspace.shared.open(server.url) }
            icon("doc.on.doc", L10n.text("Скопировать адрес", "Copy the address")) {
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(server.url.absoluteString, forType: .string)
            }
            if let directory = server.directory {
                icon("folder", L10n.text("Показать папку в Finder", "Show the folder in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: directory)])
                }
            }
            icon(stopping ? "hourglass" : "stop.fill", L10n.text("Остановить сервер", "Stop the server")) { monitor.stop(server) }.disabled(stopping)
        }.padding(.ui(6))
    }

    private func icon(_ symbol: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol) }
            .buttonStyle(SidebarIconButtonStyle(width: .ui(28), height: .ui(26))).help(title).accessibilityLabel(title)
    }
}

private struct QueueSegment: View {
    @ObservedObject var model: WorkspaceModel
    let chatID: String
    let queue: [QueuedMessage]
    let fileDrop: ChatFileDrop
    @State private var showing = false
    /// Fixed while the panel is open: a popover that grows covers the composer.
    @State private var height: CGFloat = 0

    var body: some View {
        let paused = model.isQueuePaused(threadID: chatID)
        let edited = queue.contains { $0.id == model.queueEdit?.id }
        SegmentButton(help: L10n.text("Открыть очередь сообщений", "Open the message queue"), action: open) {
            Image(systemName: edited ? "pencil" : paused ? "pause.circle" : "tray.full").foregroundStyle(paused ? AppPalette.attention : AppPalette.inkSoft)
        } label: {
            Text((paused ? L10n.text("очередь на паузе \(queue.count)", "queue paused \(queue.count)") : L10n.text("очередь \(queue.count)", "queue \(queue.count)"))
                 + (edited ? L10n.text(" · правка", " · editing") : ""))
        }
        .onChange(of: edited, initial: true) { _, edited in if edited { open() } }
        .popover(isPresented: $showing, arrowEdge: .top) {
            QueuePanel(model: model, columnWidth: .ui(520), fileDrop: fileDrop, threadID: chatID, horizontalPadding: .ui(12)) {
                showing = false
                model.focusComposer()
            }
            .padding(.bottom, .ui(8)).frame(width: .ui(544)).frame(height: height, alignment: .top).appPopoverSurface()
        }
    }

    private func open() {
        if !showing { height = QueuePanel.estimatedHeight(count: queue.count) + .ui(64) }
        showing = true
    }
}
