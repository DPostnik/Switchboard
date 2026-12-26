// Overview & Archive scroll probe: hosts Switchboard's real OverviewView (project page) and ArchiveView
// in standalone windows, scrolls them frame by frame via CADisplayLink, and records frame pacing,
// main-thread busy time, CPU time, and micro-benchmarks on realistic workspace scale.
// Built and run by scripts/perf/profile-overview-archive-scroll.py; never touches the running app or user data.
import AppKit
import QuartzCore
import SwiftUI
import Darwin
import AgentContract
@testable import AppCore
@testable import AppTranscript
@testable import AppUI

// MARK: Measurement

@MainActor final class RunLoopMeter {
    private var observer: CFRunLoopObserver?
    private var wake: CFTimeInterval = 0
    private(set) var busy: [Double] = []
    var recording = false

    init() {
        let activities = CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue
        observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0) { [weak self] _, activity in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = CACurrentMediaTime()
                if activity == .afterWaiting { self.wake = now }
                else if self.recording, self.wake > 0 { self.busy.append((now - self.wake) * 1000) }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }
    func reset() { busy = []; wake = 0 }
}

@MainActor final class ScrollDriver: NSObject {
    enum Mode: String { case clip, wheel }
    let scrollView: NSScrollView
    let mode: Mode
    let speed: CGFloat
    let frames: Int
    private var link: CADisplayLink?
    private var direction: CGFloat = 1
    private(set) var intervals: [Double] = []
    private(set) var stepTimes: [Double] = []
    private(set) var period: Double = 0
    private var last: CFTimeInterval = 0
    private var lastVsync: CFTimeInterval = 0
    private(set) var vsyncIntervals: [Double] = []
    private var done: CheckedContinuation<Void, Never>?
    private(set) var travelled: CGFloat = 0

    init(scrollView: NSScrollView, mode: Mode, speed: CGFloat, frames: Int) {
        self.scrollView = scrollView; self.mode = mode; self.speed = speed; self.frames = frames
    }

    func run() async {
        await withCheckedContinuation { continuation in
            done = continuation
            let link = scrollView.displayLink(target: self, selector: #selector(tick(_:)))
            link.add(to: .main, forMode: .common)
            self.link = link
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        if last > 0 { intervals.append((now - last) * 1000); vsyncIntervals.append((link.timestamp - lastVsync) * 1000) }
        last = now; lastVsync = link.timestamp
        period = link.duration > 0 ? link.duration : period
        let frameSeconds = period > 0 ? period : 1.0 / 60
        let dy = speed * CGFloat(frameSeconds) * direction
        let clip = scrollView.contentView
        let docHeight = scrollView.documentView?.frame.height ?? 0
        let maxY = max(0, docHeight - clip.bounds.height)
        let start = CACurrentMediaTime()
        switch mode {
        case .clip:
            var y = clip.bounds.origin.y + dy
            if y >= maxY { y = maxY; direction = -1 } else if y <= 0 { y = 0; direction = 1 }
            clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: y))
            scrollView.reflectScrolledClipView(clip)
        case .wheel:
            let y = clip.bounds.origin.y
            if y >= maxY - 1, direction > 0 { direction = -1 } else if y <= 1, direction < 0 { direction = 1 }
            if let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(-dy.rounded()), wheel2: 0, wheel3: 0),
               let event = NSEvent(cgEvent: cg) {
                scrollView.scrollWheel(with: event)
            }
        }
        stepTimes.append((CACurrentMediaTime() - start) * 1000)
        travelled += abs(dy)
        if intervals.count >= frames {
            link.invalidate(); self.link = nil
            done?.resume(); done = nil
        }
    }
}

func secondsSinceLaunch() -> Double {
    var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
    var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
    guard sysctl(&name, 4, &info, &size, nil, 0) == 0 else { return 0 }
    let start = info.kp_proc.p_un.__p_starttime
    return Date().timeIntervalSince1970 - (Double(start.tv_sec) + Double(start.tv_usec) / 1e6)
}

func cpuSeconds() -> Double {
    var usage = rusage(); getrusage(RUSAGE_SELF, &usage)
    return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
}

func percentile(_ values: [Double], _ p: Double) -> Double {
    guard !values.isEmpty else { return 0 }
    let sorted = values.sorted()
    return sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded()))]
}

// MARK: Synthetic Workspace (realistic Switchboard scale)

@MainActor enum ProbeFixture {
    struct Setup {
        let model: WorkspaceModel
        let switchboard: Project
        let plans: [HandoffPlan]
        let controls: [String: HandoffPlanControl]
        let firstArchivedChat: Chat
    }

    static func make(dataRoot: URL, archivedCount: Int = 2834, switchboardArchived: Int = 752,
                     switchboardActive: Int = 45, planCount: Int = 30) throws -> Setup {
        try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
        let model = WorkspaceModel(
            store: AppStore(file: dataRoot.appendingPathComponent("state.sqlite")),
            capabilityLedger: CapabilityLedger(file: dataRoot.appendingPathComponent("ledger.sqlite")),
            summaryResources: nil,
            summaryHome: dataRoot,
            claudeHome: dataRoot,
            jobStore: JobStore(file: dataRoot.appendingPathComponent("jobs.json"))
        )
        model.state.browserEnabled = false

        var projects: [Project] = []
        var sb = Project(path: dataRoot.appendingPathComponent("switchboard").path)
        sb.name = "switchboard"
        projects.append(sb)
        for idx in 1..<21 {
            var p = Project(path: dataRoot.appendingPathComponent("project-\(idx)").path)
            p.name = idx == 1 ? "super-wiki" : "project-\(idx)"
            p.hidden = idx >= 6 ? true : nil
            projects.append(p)
        }
        model.state.projects = projects

        let now = Date()
        var chats: [Chat] = []
        var summaries: [String: ArchiveSummaryRecord] = [:]

        // Active chats in Switchboard: 15 non-done (waiting/running/queued) + remaining done.
        for i in 0..<switchboardActive {
            let id = "sb-active-\(i)"
            var chat = Chat(session: .init(connection: .appClaude, nativeID: id), projectID: sb.id,
                            title: "Switchboard task #\(i): investigate scroll performance and layout", model: "claude-opus-5-6")
            chat.id = id
            chat.updated = now.addingTimeInterval(Double(-i * 300))
            if i < 6 {
                chat.unreadCompletionID = "turn:\(id):t1"
                chat.turnCheck = TurnCheck(checkedUpdatedAt: chat.updated, waits: true,
                                           summary: "Waiting for your confirmation on the approach for task #\(i)",
                                           question: AgentTurnQuestion(text: "Which option do you prefer?", context: "Context for task #\(i)", options: ["Option A", "Option B"]))
            } else if i < 15 {
                chat.recap = "Investigated the scroll frame pacing issue and prepared notes for step \(i)."
            } else {
                chat.recap = "Completed implementation and verified tests for item \(i)."
            }
            chats.append(chat)
        }

        // Active chats in other projects.
        let codexConnection = AgentIntegrationFactory.codexProfile.connection
        for i in 0..<25 {
            let p = projects[(i % 5) + 1]
            let id = "other-active-\(i)"
            var chat = Chat(session: .init(connection: codexConnection, nativeID: id), projectID: p.id,
                            title: "Project \(p.name) active work #\(i)", model: "gpt-6.2")
            chat.id = id
            chat.updated = now.addingTimeInterval(Double(-i * 600))
            chats.append(chat)
        }

        // Archived chats: switchboardArchived in Switchboard, rest across other 20 projects.
        var firstArchived: Chat?
        for i in 0..<archivedCount {
            let p = i < switchboardArchived ? sb : projects[1 + (i % (projects.count - 1))]
            let id = "arch-\(i)"
            var chat = Chat(session: .init(connection: i % 2 == 0 ? .appClaude : codexConnection, nativeID: id),
                            projectID: p.id,
                            title: "Archived chat #\(i) in \(p.name): refactor & verification notes", model: "claude")
            chat.id = id
            chat.archived = true
            chat.updated = now.addingTimeInterval(Double(-3600 - i * 900))
            if i % 4 == 0 { chat.autoArchivedAt = chat.updated.addingTimeInterval(1800) }
            chats.append(chat)
            if firstArchived == nil { firstArchived = chat }
            if i % 3 == 0 {
                var rec = ArchiveSummaryRecord(threadID: id, projectID: p.id)
                rec.status = .ready
                summaries[id] = rec
            }
        }
        model.state.chats = chats
        model.archiveSummaries = summaries

        // Handoff plans for Switchboard: 3 active unfinished, 15 completed, 12 old/closed.
        var plans: [HandoffPlan] = []
        var controls: [String: HandoffPlanControl] = [:]
        for pIdx in 0..<planCount {
            let planID = UUID().uuidString.lowercased()
            let stepCount = 8 + (pIdx % 7) // 8..14 steps
            let isActive = pIdx < 3
            let isCompleted = pIdx >= 3 && pIdx < 18
            let isClosed = pIdx >= 18 && pIdx < 24
            var steps: [HandoffPlanStep] = []
            var control = HandoffPlanControl()
            let baseDate = now.addingTimeInterval(Double(isActive ? -3600 : isCompleted ? -86400 * (pIdx - 2) : -86400 * (10 + pIdx)))
            for sIdx in 0..<stepCount {
                let stepID = UUID().uuidString.lowercased()
                let done = isCompleted || (isActive && sIdx < 3)
                let chatID = done ? "arch-\((pIdx * 10 + sIdx) % switchboardArchived)" : (isActive && sIdx == 3 ? "sb-active-\(pIdx)" : nil)
                if let chatID { control.stepChatIDs[stepID] = chatID }
                steps.append(HandoffPlanStep(
                    id: stepID,
                    title: "Step \(sIdx + 1)/\(stepCount): implement module \(sIdx) and verify behavior",
                    targetProjectID: sb.id,
                    targetProjectName: sb.name,
                    prompt: "Execute step \(sIdx + 1)",
                    status: done ? .completed : (sIdx == 3 && isActive ? .staged : .pending),
                    result: done ? .done : nil,
                    summary: done ? "Completed step \(sIdx + 1) successfully." : nil,
                    completedAt: done ? baseDate.addingTimeInterval(Double(sIdx * 1800)) : nil,
                    completedByChatID: done ? chatID : nil
                ))
            }
            if isCompleted { control.finishedAt = baseDate.addingTimeInterval(Double(stepCount * 1800)) }
            if isClosed { control.closedAt = baseDate.addingTimeInterval(3600) }
            let plan = HandoffPlan(
                id: planID,
                sourceChatID: isActive ? "sb-active-0" : "arch-\(pIdx)",
                title: "Switchboard plan #\(pIdx + 1): architecture, UI & performance wave (\(stepCount) steps)",
                steps: steps,
                createdAt: baseDate,
                updatedAt: baseDate.addingTimeInterval(3600)
            )
            plans.append(plan)
            controls[planID] = control
        }

        // Routines for Switchboard (similar to live app).
        model.projectID = sb.id
        model.attentionState.overviewProjectID = sb.id

        return Setup(model: model, switchboard: sb, plans: plans, controls: controls, firstArchivedChat: firstArchived!)
    }
}

// MARK: Probe

@main struct OverviewArchiveScrollProbe {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do { try await measure(); exit(0) }
            catch { fputs("Probe failed: \(error)\n", stderr); exit(1) }
        }
        app.run()
    }

    static func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    @MainActor static func primaryScrollView(in window: NSWindow) -> NSScrollView? {
        guard let content = window.contentView else { return nil }
        return descendants(content).compactMap { $0 as? NSScrollView }
            .max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }
    }

    @MainActor static func waitForScrollView(_ window: NSWindow, minimum: CGFloat = 500, timeout: Double = 10) async -> NSScrollView? {
        let deadline = Date().addingTimeInterval(timeout)
        var lastHeight: CGFloat = -1, stable = 0
        while Date() < deadline {
            try? await Task.sleep(for: .milliseconds(50))
            guard let scroll = primaryScrollView(in: window) else { continue }
            let height = scroll.documentView?.frame.height ?? 0
            if height >= minimum, abs(height - lastHeight) < 1 { stable += 1 } else { stable = 0 }
            lastHeight = height
            if stable >= 3 { return scroll }
        }
        return primaryScrollView(in: window)
    }

    struct Scenario {
        let name: String
        let note: String
        let streamHz: Double
        let make: () async throws -> (NSWindow, NSScrollView?, Double)
    }

    @MainActor static func measure() async throws {
        guard let path = ProcessInfo.processInfo.environment["OA_PROBE_REPORT"] else {
            fputs("OA_PROBE_REPORT not set\n", stderr); return
        }
        let only = ProcessInfo.processInfo.environment["OA_PROBE_ONLY"].map { Set($0.split(separator: ",").map(String.init)) }
        let frames = Int(ProcessInfo.processInfo.environment["OA_PROBE_FRAMES"] ?? "") ?? 240
        let speeds = (ProcessInfo.processInfo.environment["OA_PROBE_SPEEDS"] ?? "2400").split(separator: ",").compactMap { Double($0) }
        let modes = (ProcessInfo.processInfo.environment["OA_PROBE_MODES"] ?? "wheel,clip").split(separator: ",").compactMap { ScrollDriver.Mode(rawValue: String($0)) }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("oa-scroll-probe-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let setup = try ProbeFixture.make(dataRoot: root)
        let model = setup.model
        let meter = RunLoopMeter()

        // Micro-benchmarks on the real scale before scroll runs.
        model.handoffPlans = setup.plans
        model.state.handoffPlanControls = setup.controls

        func timeMs(_ iterations: Int, _ body: () -> Void) -> Double {
            let t0 = CACurrentMediaTime()
            for _ in 0..<iterations { body() }
            return (CACurrentMediaTime() - t0) * 1000 / Double(iterations)
        }
        var micro: [String: Any] = [:]
        micro["archive_listing_unfiltered_ms"] = timeMs(10) { _ = ArchiveView.listing(model.state, project: nil, search: "") }
        micro["archive_listing_search_ms"] = timeMs(10) { _ = ArchiveView.listing(model.state, project: nil, search: "refactor") }
        micro["archive_fingerprint_ms"] = timeMs(50) { _ = model.state.listingFingerprint }
        micro["overview_unfinished_plans_ms"] = timeMs(20) { _ = model.overviewUnfinishedPlans() }
        micro["overview_completed_plans_ms"] = timeMs(20) { _ = model.overviewCompletedPlans }
        micro["overview_project_chats_ms"] = timeMs(20) { _ = OverviewChat.ordered(model.overviewChats(for: setup.switchboard)) }
        let sbChats = model.overviewChats(for: setup.switchboard)
        micro["overview_archivable_done_ms"] = timeMs(20) { _ = model.archivableDoneChats(sbChats.map(\.id)) }
        print("Micro-benchmarks (avg ms):", micro)
        fflush(stdout)

        func hosted<V: View>(_ view: V, minHeight: CGFloat = 600) async -> (NSWindow, NSScrollView?, Double) {
            let t0 = CACurrentMediaTime()
            let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 1180, height: 760),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view.preferredColorScheme(.light))
            window.orderFront(nil)
            window.contentView?.layoutSubtreeIfNeeded()
            let firstLayoutMs = (CACurrentMediaTime() - t0) * 1000
            let scroll = await waitForScrollView(window, minimum: minHeight)
            return (window, scroll, firstLayoutMs)
        }

        let scenarios: [Scenario] = [
            Scenario(name: "overview-project/no-plans", note: "Overview Switchboard project page, 0 plans, 45 active chats", streamHz: 0) {
                model.handoffPlans = []
                model.state.handoffPlanControls = nil
                model.attentionState.overviewProjectID = setup.switchboard.id
                model.attentionState.expandedOverviewPlanIDs = []
                model.showingAttention = true
                return await hosted(OverviewView(model: model), minHeight: 700)
            },
            Scenario(name: "overview-project/no-plans-streaming", note: "Overview Switchboard project page, 0 plans, 15 Hz model publishes during scroll", streamHz: 15) {
                model.handoffPlans = []
                model.state.handoffPlanControls = nil
                model.attentionState.overviewProjectID = setup.switchboard.id
                model.attentionState.expandedOverviewPlanIDs = []
                model.showingAttention = true
                return await hosted(OverviewView(model: model), minHeight: 700)
            },
            Scenario(name: "overview-project/with-plans", note: "Overview Switchboard project page, 30 plans (3 active, 15 completed, 12 old), 45 active chats", streamHz: 0) {
                model.handoffPlans = setup.plans
                model.state.handoffPlanControls = setup.controls
                model.attentionState.overviewProjectID = setup.switchboard.id
                model.attentionState.expandedOverviewPlanIDs = []
                model.showingAttention = true
                return await hosted(OverviewView(model: model), minHeight: 700)
            },
            Scenario(name: "overview-project/with-plans-expanded", note: "Overview Switchboard project page, 30 plans (4 expanded), 45 active chats", streamHz: 0) {
                model.handoffPlans = setup.plans
                model.state.handoffPlanControls = setup.controls
                model.attentionState.overviewProjectID = setup.switchboard.id
                model.attentionState.expandedOverviewPlanIDs = Set(setup.plans.prefix(4).map(\.id))
                model.showingAttention = true
                return await hosted(OverviewView(model: model), minHeight: 700)
            },
            Scenario(name: "overview-project/with-plans-streaming", note: "Overview Switchboard project page, 30 plans, 15 Hz model publishes during scroll", streamHz: 15) {
                model.handoffPlans = setup.plans
                model.state.handoffPlanControls = setup.controls
                model.attentionState.overviewProjectID = setup.switchboard.id
                model.attentionState.expandedOverviewPlanIDs = []
                model.showingAttention = true
                return await hosted(OverviewView(model: model), minHeight: 700)
            },
            Scenario(name: "archive/scroll", note: "ArchiveView with 2834 archived chats (752 Switchboard), 240 frames", streamHz: 0) {
                model.showingAttention = false
                model.showingArchive = true
                model.archiveViewingChat = false
                return await hosted(ArchiveView(model: model), minHeight: 700)
            },
            Scenario(name: "archive/scroll-streaming", note: "ArchiveView with 2834 archived chats, 15 Hz model publishes during scroll", streamHz: 15) {
                model.showingAttention = false
                model.showingArchive = true
                model.archiveViewingChat = false
                return await hosted(ArchiveView(model: model), minHeight: 700)
            },
        ]

        var results: [[String: Any]] = []
        for scenario in scenarios {
            if let only, !only.contains(where: { scenario.name.hasPrefix($0) }) { continue }
            let setupStart = CACurrentMediaTime()
            let (window, found, firstLayoutMs) = try await scenario.make()
            let setupMs = (CACurrentMediaTime() - setupStart) * 1000
            guard let scroll = found else {
                window.close()
                results.append(["scenario": scenario.name, "error": "no scroll view"])
                continue
            }
            for mode in modes {
                for speed in speeds {
                    scroll.contentView.scroll(to: .zero); scroll.reflectScrolledClipView(scroll.contentView)
                    try await Task.sleep(for: .milliseconds(350))
                    var streamer: Task<Void, Never>?
                    if scenario.streamHz > 0 {
                        let intervalNs = UInt64(1_000_000_000 / scenario.streamHz)
                        streamer = Task { @MainActor in
                            while !Task.isCancelled {
                                model.objectWillChange.send()
                                try? await Task.sleep(nanoseconds: intervalNs)
                            }
                        }
                    }
                    let driver = ScrollDriver(scrollView: scroll, mode: mode, speed: CGFloat(speed), frames: frames)
                    meter.reset(); meter.recording = true
                    let cpu0 = cpuSeconds(), t0 = CACurrentMediaTime(), launch0 = secondsSinceLaunch()
                    await driver.run()
                    let wall = CACurrentMediaTime() - t0, cpu = cpuSeconds() - cpu0
                    meter.recording = false
                    streamer?.cancel()
                    let period = driver.period * 1000
                    let intervals = driver.intervals
                    let dropped = intervals.reduce(0) { $0 + max(0, Int(($1 / period).rounded()) - 1) }
                    let row: [String: Any] = [
                        "scenario": scenario.name, "note": scenario.note, "mode": mode.rawValue,
                        "speed_pt_s": speed, "stream_hz": scenario.streamHz, "frames": intervals.count,
                        "display_period_ms": period, "first_layout_ms": firstLayoutMs, "setup_ms": setupMs,
                        "document_height": scroll.documentView?.frame.height ?? 0,
                        "travelled_pt": Double(driver.travelled),
                        "interval_p50_ms": percentile(intervals, 0.5), "interval_p95_ms": percentile(intervals, 0.95),
                        "interval_p99_ms": percentile(intervals, 0.99), "interval_max_ms": intervals.max() ?? 0,
                        "hitches_over_16_7ms": intervals.filter { $0 > 16.7 }.count,
                        "hitches_over_33ms": intervals.filter { $0 > 33.4 }.count,
                        "dropped_frames": dropped,
                        "dropped_percent": 100 * Double(dropped) / Double(max(1, dropped + intervals.count)),
                        "step_p50_ms": percentile(driver.stepTimes, 0.5), "step_max_ms": driver.stepTimes.max() ?? 0,
                        "busy_p50_ms": percentile(meter.busy, 0.5), "busy_p95_ms": percentile(meter.busy, 0.95),
                        "busy_max_ms": meter.busy.max() ?? 0,
                        "main_busy_percent": 100 * meter.busy.reduce(0, +) / (wall * 1000),
                        "cpu_percent_one_core": 100 * cpu / wall, "seconds": wall,
                        "since_launch_s": [launch0, secondsSinceLaunch()],
                    ]
                    results.append(row)
                    print(String(format: "%-38@ %-5@ %4.0f pt/s  open %5.1f ms  p50 %5.1f  p95 %5.1f  max %6.1f ms  drop %5.1f%%  busy p95 %5.1f ms  main %5.1f%%",
                                 scenario.name as NSString, mode.rawValue as NSString, speed, firstLayoutMs,
                                 percentile(intervals, 0.5), percentile(intervals, 0.95), intervals.max() ?? 0,
                                 row["dropped_percent"] as! Double, percentile(meter.busy, 0.95),
                                 row["main_busy_percent"] as! Double))
                    fflush(stdout)
                }
            }
            window.close()
            try await Task.sleep(for: .milliseconds(250))
        }

        // Scroll-preservation check in ArchiveView: scroll down, view archived chat, return to archive list.
        var scrollPreservation: [String: Any] = [:]
        if only == nil || only!.contains(where: { "archive/scroll-preserve".hasPrefix($0) }) {
            model.showingAttention = false
            model.showingArchive = true
            model.archiveViewingChat = false
            let (window, found, _) = await hosted(ArchiveView(model: model), minHeight: 700)
            if let scroll = found {
                let targetY: CGFloat = 1200
                scroll.contentView.scroll(to: NSPoint(x: 0, y: targetY))
                scroll.reflectScrolledClipView(scroll.contentView)
                try await Task.sleep(for: .milliseconds(250))
                let beforeY = scroll.contentView.bounds.origin.y
                model.chatID = setup.firstArchivedChat.id
                model.archiveViewingChat = true
                try await Task.sleep(for: .milliseconds(250))
                model.archiveViewingChat = false
                try await Task.sleep(for: .milliseconds(350))
                let afterScroll = primaryScrollView(in: window)
                let afterY = afterScroll?.contentView.bounds.origin.y ?? -1
                scrollPreservation = ["target_y": Double(targetY), "before_y": Double(beforeY), "after_y": Double(afterY), "preserved": abs(afterY - beforeY) < 40]
                print("Archive scroll preservation:", scrollPreservation)
                fflush(stdout)
            }
            window.close()
        }

        let screen = NSScreen.main
        let report: [String: Any] = [
            "date": Date().description,
            "micro": micro,
            "archive_scroll_preservation": scrollPreservation,
            "scenarios": results,
            "screen": ["max_fps": screen?.maximumFramesPerSecond ?? 0, "scale": screen?.backingScaleFactor ?? 0],
        ]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: path))
    }
}
