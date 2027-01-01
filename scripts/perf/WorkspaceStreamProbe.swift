import AppKit
import Combine
import QuartzCore
import SwiftUI
import Darwin
import AppCore
import AgentContract
@testable import AppUI

/// Whole-window cost of one streaming chat: the real `WorkspaceView` (sidebar with four projects of 25 chats, the open
/// chat with its composer) while `WorkspaceModel.receive` gets a Claude-like event mix. Synthetic data only; no agents,
/// network, credentials or app state. Run through `scripts/perf/profile-workspace-stream.py`. Environment:
///   SWITCHBOARD_WORKSPACE_STREAM_REPORT   output JSON path (required)
///   SWITCHBOARD_WORKSPACE_STREAM_SECONDS  streaming time after the warm-up (default 16)
///   SWITCHBOARD_WORKSPACE_STREAM_MODE     "publish": no stream; five bare model publications per second (`objectWillChange`),
///                                    to measure what one publication costs the window (sidebar, chat, composer)
///
///                                    "modes": no stream; switches between Overview, a chat in it and Chats, and reports
///                                    for each step the longest main run loop turn and the main thread's CPU time
///
///                                    "state": no window; milliseconds of single model operations (see `measureState`)
///   SWITCHBOARD_WORKSPACE_STREAM_ARCHIVED archived chats added to the list (default 0)
///
/// Event mix per 8 s (one tool call every 1.6 s): 200 text deltas (40 ms apart), 10 tool items (start and finish),
/// 5 status lines, 10 usage reports and 2-3 sub-agent updates.
@main struct WorkspaceStreamProbe {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do { try await run(); exit(0) }
            catch { fputs("workspace stream probe failed: \(error)\n", stderr); exit(1) }
        }
        app.run()
    }

    @MainActor static func mainThreadCPU() -> Double {
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<natural_t>.size)
        let thread = mach_thread_self()
        defer { mach_port_deallocate(mach_task_self_, thread) }
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count) }
        }
        guard result == KERN_SUCCESS else { return -1 }
        return Double(info.user_time.seconds + info.system_time.seconds)
            + Double(info.user_time.microseconds + info.system_time.microseconds) / 1_000_000
    }

    @MainActor static func run() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["SWITCHBOARD_WORKSPACE_STREAM_REPORT"] else { throw NSError(domain: "probe", code: 1) }
        let seconds = Double(env["SWITCHBOARD_WORKSPACE_STREAM_SECONDS"] ?? "16") ?? 16
        let publishOnly = env["SWITCHBOARD_WORKSPACE_STREAM_MODE"] == "publish"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("workspace-stream-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("state.sqlite")),
                              summaryResources: nil,
                              jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
        var projects: [Project] = []
        for index in 0..<4 {
            let folder = root.appendingPathComponent("project-\(index)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            projects.append(Project(path: folder.path))
        }
        var chats: [Chat] = []
        for (p, project) in projects.enumerated() {
            for c in 0..<25 {
                var chat = Chat(id: "p\(p)-c\(c)", projectID: project.id, title: "Probe chat \(p).\(c) with a longer title", model: "fixture")
                chat.updated = Date(timeIntervalSince1970: 1_700_000_000 - Double(p * 100 + c))
                if p == 0 && c < 3 { chat.pinned = true }
                chats.append(chat)
            }
        }
        for index in 0..<(Int(env["SWITCHBOARD_WORKSPACE_STREAM_ARCHIVED"] ?? "0") ?? 0) {
            var chat = Chat(id: UUID().uuidString, projectID: projects[index % 4].id, title: "Archived probe chat \(index)", model: "fixture")
            chat.updated = Date(timeIntervalSince1970: 1_690_000_000 - Double(index)); chat.archived = true
            chat.recap = "A finished chat with a one-line summary."
            chats.append(chat)
        }
        model.state.projects = projects
        model.state.chats = chats
        // Recorded items check the chat's identity against the stored state, as in the app.
        try await model.store.save(model.state)
        model.projectID = projects[0].id
        let chat = chats[0]
        model.chatID = chat.id
        model.items = (0..<60).map { index in
            var item = TranscriptItem(id: "history-\(index)", kind: index.isMultiple(of: 2) ? "user" : "assistant",
                                      text: String(repeating: "History line with `code` and **bold** text. ", count: index.isMultiple(of: 2) ? 2 : 12))
            item.turnID = "old-\(index / 2)"
            return item
        }
        let session = try require(chat.nativeSession)
        if env["SWITCHBOARD_WORKSPACE_STREAM_MODE"] == "state" {
            // The newest chats come last in the app's list, after the archive.
            model.state.chats = Array(chats.dropFirst(100)) + chats.prefix(100)
            var report = measureState(model, chat: chat)
            report.merge(try await measureRemoteSnapshot(model, chat: chat, root: root)) { _, new in new }
            try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: path))
            return
        }
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 1200, height: 800), styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        let host = NSHostingView(rootView: WorkspaceView(model: model).frame(minWidth: 900, minHeight: 620))
        host.sceneBridgingOptions = .all // Without the bridged toolbar and split view the sidebar never collapses or opens.
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        // Each selected project expands (WorkspaceView keeps the expansion in its own state).
        for project in projects { model.projectID = project.id; try await Task.sleep(for: .milliseconds(150)) }
        model.projectID = projects[0].id
        model.chatID = chat.id
        try await Task.sleep(for: .seconds(2))

        if env["SWITCHBOARD_WORKSPACE_STREAM_MODE"] == "modes" {
            let report = try await measureModes(model, chat: chat, window: window)
            try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: path))
            return
        }

        var willChange = 0, transcriptChanges = 0
        var byName: [String: Int] = [:]
        var observers: [AnyCancellable] = [model.objectWillChange.sink { willChange += 1 },
                                           model.transcript.objectWillChange.sink { transcriptChanges += 1 }]
        observers += model.observePublications { byName[$0, default: 0] += 1 }
        defer { observers.forEach { $0.cancel() } }

        let turn = "probe-turn"
        func send(_ payload: AgentEvent.Payload) async { await model.receive(.init(session: session, payload: payload), from: session.connection) }
        await send(.started(turn: turn))
        await send(.item({ var user = TranscriptItem(id: "user:" + turn, kind: "user", text: "Stream please"); user.turnID = turn; return user }()))
        try await Task.sleep(for: .milliseconds(500))

        let tick = 0.04
        let ticks = Int(seconds / tick)
        let start = CACurrentMediaTime(), cpu0 = cpuSeconds(), main0 = mainThreadCPU()
        let changes0 = willChange, transcript0 = transcriptChanges
        var output = 100, late: [Double] = []
        for index in 0..<ticks {
            let due = start + Double(index) * tick
            let wait = due - CACurrentMediaTime()
            if wait > 0 { try await Task.sleep(for: .milliseconds(Int(wait * 1000))) } else { late.append(-wait) }
            if publishOnly {
                // A model publication no view depends on, five times a second: the cost every observing view pays.
                if index % 5 == 0 { model.objectWillChange.send() }
                continue
            }
            await send(.delta(turn: turn, item: "answer:\(index / 40)", text: "word\(index) "))
            let cycle = index / 40, phase = index % 40
            if phase == 0 {
                var tool = TranscriptItem(id: "tool-\(cycle)", kind: "activity", text: "Running `ls -la Sources/\(cycle)`")
                tool.turnID = turn
                await send(.item(tool))
                await send(.status(turn: turn, text: "Running ls \(cycle)"))
            }
            if phase == 0 || phase == 20 {
                output += 37
                let total = TokenCounters(input: 10_000 + cycle * 500, cached: 8_000, output: output)
                await send(.usage(turn: turn, total: total, snapshot: UsageSnapshot(last: 10_000 + cycle * 500 + output, window: 200_000,
                    input: total.input, cached: total.cached, output: output, measuredAt: Date(), lastRequestAt: Date(), cacheTTL: 300)))
            }
            if phase == 20 {
                var tool = TranscriptItem(id: "tool-\(cycle)", kind: "activity", text: "Ran `ls -la Sources/\(cycle)`\n\nfile-a\nfile-b")
                tool.turnID = turn
                await send(.item(tool))
            }
            if index % 80 == 10 {
                let agent = AgentSubagent(id: "sub", title: "Explore", type: nil, prompt: "Find the files", background: false, depth: 1,
                                          activity: "Reading file \(index)", startedAt: Date(timeIntervalSince1970: 1_700_000_000))
                await send(.subagents([agent]))
            }
        }
        let elapsed = CACurrentMediaTime() - start
        let scale = 8 / elapsed
        let report: [String: Any] = [
            "seconds": elapsed, "ticks": ticks, "mode": publishOnly ? "publish" : "stream",
            "per_8s": [
                "model_publications": Double(willChange - changes0) * scale,
                "transcript_publications": Double(transcriptChanges - transcript0) * scale,
                "main_thread_cpu_ms": (mainThreadCPU() - main0) * 1000 * scale,
                "process_cpu_ms": (cpuSeconds() - cpu0) * 1000 * scale,
            ],
            "publications_by_name": byName,
            "model_error": model.error ?? "",
            "late_ticks": late.count, "late_max_ms": (late.max() ?? 0) * 1000,
            "date": Date().description,
            "scope": "Synthetic WorkspaceView 1200x800, 4 projects x 25 chats, one streaming chat; release build; no agents or app state",
        ]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: path))
    }

    /// Medians of 30 runs, in milliseconds.
    @MainActor static func measureState(_ model: WorkspaceModel, chat: Chat) -> [String: Any] {
        var recap = 0
        func change() { recap += 1; if let index = model.state.chats.firstIndex(where: { $0.id == chat.id }) { model.state.chats[index].recap = "Recap \(recap)" } }
        func median(_ prepare: () -> Void = {}, _ body: () -> Void) -> Double {
            let values = (0..<30).map { _ in
                prepare()
                let start = CACurrentMediaTime(); body()
                return (CACurrentMediaTime() - start) * 1000
            }
            return (values.sorted()[15] * 1000).rounded() / 1000
        }
        let index = model.state.chats.firstIndex { $0.id == chat.id } ?? 0
        let listing = SidebarListing(expanded: Set(model.state.projects.map(\.id)))
        return ["chats": model.state.chats.count,
                "find_session": median { _ = try? model.sessionForChat(chat.id) },
                "find_session_after_change": median(change) { _ = try? model.sessionForChat(chat.id) },
                "chat_by_id_after_change": median(change) { _ = model.chat(chat.id) },
                "change_one_field": median { recap += 1; model.state.chats[index].recap = "Recap \(recap)" },
                "sidebar_after_change": median(change) { _ = model.sidebarSnapshot(listing) },
                "overview_after_change": median(change) { _ = model.overviewChats },
                "attention_after_change": median(change) { _ = model.attentionChats }]
    }

    /// The web snapshot of 25 projects with 12 routines, and its parts that repeat per project. Medians of 15 runs, in
    /// milliseconds. No agent is connected, so role profiles and the model catalog are measured on their own.
    @MainActor static func measureRemoteSnapshot(_ model: WorkspaceModel, chat: Chat, root: URL) async throws -> [String: Any] {
        for index in 4..<25 {
            let folder = root.appendingPathComponent("project-\(index)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            model.state.projects.append(Project(path: folder.path))
        }
        for index in model.state.projects.indices { model.state.projects[index].accessPresets = ["github", "node", "swift"] }
        let projects = model.state.projects
        model.jobLedger.jobs = (0..<12).map { index in
            var job = ManagedJob(); job.name = "Routine \(index)"; job.prompt = "Probe"; job.projectID = projects[index].id
            return job
        }
        let jobs = model.jobLedger.jobs.map(\.id), ids = Set(projects.map(\.id.uuidString))
        var runs: [String: [Double]] = [:]
        func timed(_ name: String, _ body: () async -> Void) async {
            let start = CACurrentMediaTime(); await body()
            runs[name, default: []].append((CACurrentMediaTime() - start) * 1000)
        }
        for run in 0..<15 {
            if let index = model.chatIndex(chat.id) { model.state.chats[index].recap = "Snapshot \(run)" }
            await timed("routine_chats_after_change") { for job in jobs { _ = model.latestRunChat(of: job) } }
            if let index = model.chatIndex(chat.id) { model.state.chats[index].recap = "Snapshot again \(run)" }
            await timed("remote_snapshot_after_change") { _ = await model.remoteSnapshot(projects: ids, profile: .direct) }
            await timed("claude_catalog_x100") { for _ in 0..<100 { _ = AgentIntegrationFactory.claudeCatalog } }
            await timed("role_profiles_of_all_projects") {
                for project in projects { for role in model.roleCatalog.interactive { _ = role.profile(for: project, addOns: [], catalog: model.roleCatalog) } }
            }
        }
        return runs.mapValues { (($0.sorted()[$0.count / 2]) * 1000).rounded() / 1000 }
    }

    /// Every step three times; the numbers are medians. The switch of the toolbar changes the mode inside an animation.
    @MainActor static func measureModes(_ model: WorkspaceModel, chat: Chat, window: NSWindow) async throws -> [String: Any] {
        // A long conversation, as in daily use.
        let history = (0..<240).map { index in
            var item = TranscriptItem(id: "long-\(index)", kind: index.isMultiple(of: 2) ? "user" : "assistant",
                                      text: (0..<(index.isMultiple(of: 2) ? 1 : 8)).map { "Paragraph \($0) with `code`, **bold** text and enough words to wrap over several lines of the conversation column. " }.joined(separator: "\n\n"))
            item.turnID = "turn-\(index / 2)"
            return item
        }
        model.items = history
        try await Task.sleep(for: .seconds(2))
        var turnStart = CACurrentMediaTime(), longest = 0.0, slow = 0
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue, true, 0) { _, activity in
            if activity == .afterWaiting { turnStart = CACurrentMediaTime(); return }
            let turn = CACurrentMediaTime() - turnStart
            longest = max(longest, turn); if turn > 0.016 { slow += 1 }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        // What the user sees move: the chat column's width and place, the switch, and scroll bars, once per frame.
        var frames: [String] = [], traced: [String: [String]] = [:]
        func trace() {
            guard let root = window.contentView?.superview else { return }
            var parts: [String] = []
            func walk(_ view: NSView) {
                if view.isHidden { return }
                if let scroll = view as? NSScrollView, scroll.frame.width > 250 {
                    let frame = scroll.convert(scroll.bounds, to: nil)
                    let bar = scroll.verticalScroller.map { $0.isHidden ? "" : " bar\(scroll.scrollerStyle == .overlay ? "O" : "L")\(String(format: "%.1f", $0.alphaValue))" } ?? ""
                    parts.append("\(String(describing: type(of: scroll)).prefix(6))[\(Int(frame.minX))+\(Int(frame.width))\(bar)]")
                }
                view.subviews.forEach(walk)
            }
            walk(root)
            let line = parts.joined(separator: " ")
            if frames.last != line { frames.append(line) }
        }
        let ticker = Timer(timeInterval: 1.0 / 120, repeats: true) { _ in MainActor.assumeIsolated { trace() } }
        RunLoop.main.add(ticker, forMode: .common); defer { ticker.invalidate() }
        defer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        var results: [String: [(Double, Double, Int)]] = [:]
        func step(_ name: String, _ change: @escaping @MainActor () -> Void) async throws {
            longest = 0; slow = 0; frames = []; trace()
            let cpu = mainThreadCPU()
            DispatchQueue.main.async { change() }
            try await Task.sleep(for: .milliseconds(1100))
            traced[name] = frames
            results[name, default: []].append((longest * 1000, (mainThreadCPU() - cpu) * 1000, slow))
        }
        func click(_ mode: WorkspaceMode) { withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) { model.showMode(mode) } }
        model.openAttention()
        try await Task.sleep(for: .seconds(1))
        for _ in 0..<3 {
            try await step("1 tiles to chat") { Task { await model.openChat(chat); model.items = history } } // The probe has no engine to load it.
            try await step("2 chat, Overview to Chats") { click(.chats) }
            try await step("3 chat, Chats to Overview") { click(.overview) }
            try await step("4 chat to tiles") { model.goBackInOverview() }
            try await step("5 tiles to Chats") { click(.chats) }
            // The same animated change as the sidebar button.
            try await step("6 sidebar closes") { model.documentExpanded = true }
            try await step("7 sidebar opens") { model.documentExpanded = false }
            model.showMode(.overview); model.openAttention()
            try await Task.sleep(for: .milliseconds(800))
        }
        if ProcessInfo.processInfo.environment["SWITCHBOARD_WORKSPACE_STREAM_TRACE"] != nil {
            for (name, lines) in traced.sorted(by: { $0.key < $1.key }) { print("==", name); lines.forEach { print("  ", $0) } }
        }
        return results.mapValues { runs in
            func median(_ values: [Double]) -> Double { (values.sorted()[values.count / 2] * 10).rounded() / 10 }
            return ["longest_turn_ms": median(runs.map(\.0)), "main_cpu_ms": median(runs.map(\.1)), "turns_over_16ms": median(runs.map { Double($0.2) })]
        }
    }

    static func cpuSeconds() -> Double {
        var usage = rusage(); getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
    }
}

private func require<T>(_ value: T?) throws -> T {
    guard let value else { throw NSError(domain: "probe", code: 2) }
    return value
}
