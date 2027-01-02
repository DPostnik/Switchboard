import AppKit
import Foundation
import Observation
import UserNotifications
import AppCore

/// Parked tabs on the Overview page, and the limits of browser tabs that no turn uses any more.
/// The app owns the clock; `chrome_host.py` closes a tab under the runtime's operation lock, so never during a tool call.
@MainActor @Observable final class BrowserAssistCenter {
    struct Item: Identifiable, Equatable {
        var tab: ParkedTab
        var chatID: String?
        var pid: Int32?
        var deadline: Date
        var done: Bool
        var id: String { tab.session }
    }
    private(set) var items: [Item] = []

    @ObservationIgnored private weak var model: WorkspaceModel?
    @ObservationIgnored private let store: ParkedTabStore
    @ObservationIgnored private let profiles: BrowserProfileStore
    @ObservationIgnored private let runtime: URL?
    /// Authoritative while the app runs: a refresh that read older files must not undo Done.
    @ObservationIgnored private var clocks: [String: ParkedTabClock] = [:]
    /// Session -> whether the helper was asked to close the tab (true) or only to check that it still exists.
    @ObservationIgnored private var requests: [String: Bool] = [:]
    @ObservationIgnored private var watcher: DispatchSourceFileSystemObject?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var refreshing = false
    @ObservationIgnored private var refreshAgain = false
    @ObservationIgnored private var ticks = 0
    private static let interval: TimeInterval = 5

    private struct IdleBrowser {
        var works: Bool
        /// The latest of the start or end of the chat's work and its last browser call.
        var since: Date
        var lastActivity: Date?
        var askedBlank = false, asked = false
    }
    /// By session key.
    @ObservationIgnored private var idleBrowsers: [String: IdleBrowser] = [:]
    /// Makes the browser monitor look once although the app is in the background: at launch and after every turn.
    @ObservationIgnored var checkDue = true
    /// Seconds since keyboard or mouse input while this Chrome is the front app; covers CAPTCHA frames that page scripts cannot see.
    @ObservationIgnored var inputAge: (Int32) -> TimeInterval? = { pid in
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, let any = CGEventType(rawValue: ~0) else { return nil }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any)
    }

    init(root: URL = BrowserEnvironmentStore.directory, runtime: URL? = Bundle.main.resourceURL?.appendingPathComponent("BrowserRuntime")) {
        store = ParkedTabStore(root: root); profiles = BrowserProfileStore(root: root); self.runtime = runtime
    }

    func start(model: WorkspaceModel) {
        self.model = model
        try? FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let descriptor = open(store.directory.path, O_EVTONLY)
        if descriptor >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: .write, queue: .main)
            source.setEventHandler { [weak self] in Task { @MainActor in await self?.refresh() } }
            source.setCancelHandler { close(descriptor) }
            watcher = source
            source.resume()
        }
        Task { await refresh() }
    }

    // MARK: Parked tabs

    /// `sampling` also reads user activity; only the timer does, because each saved clock triggers the folder watcher.
    func refresh(sampling: Bool = false) async {
        guard !refreshing else { refreshAgain = true; return }
        refreshing = true
        defer { refreshing = false }
        repeat {
            refreshAgain = false
            let store = store, profiles = profiles
            let (loaded, owners, running) = await Task.detached(priority: .utility) {
                let loaded = store.load()
                guard !loaded.isEmpty else { return (loaded, [UUID: String](), [String: Int32]()) }
                return (loaded, profiles.owners(of: loaded.map(\.tab.environment)), profiles.runningBrowsers())
            }.value
            apply(loaded, owners: owners, running: running, sampling: sampling)
        } while refreshAgain
        if items.isEmpty {
            timer?.cancel(); timer = nil; ticks = 0
        } else if timer == nil {
            timer = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(Self.interval)) } catch { return }
                    await self?.refresh(sampling: true)
                }
            }
        }
    }

    private func apply(_ loaded: [(tab: ParkedTab, clock: ParkedTabClock?)], owners: [UUID: String], running: [String: Int32], sampling: Bool) {
        guard let model else { return }
        if sampling { ticks += 1 }
        let chats = loaded.isEmpty ? [:] : Dictionary(model.state.chats.compactMap { chat in chat.nativeSession.map { (BrowserProfileStore.key($0), chat.id) } },
                                                      uniquingKeysWith: { first, _ in first })
        let now = Date()
        var next: [Item] = []
        for (tab, saved) in loaded {
            // A profile without an owner was released or deleted, which requires its Chrome to be closed.
            guard let owner = owners[tab.environment] else { continue }
            let pid = running[owner], chatID = chats[owner]
            // An unconfirmed close needs the user only while that Chrome still runs.
            if tab.state == ParkedTab.closeUncertain, pid == nil { continue }
            // The same tab parked again starts over: Done, activity and the deadline of an earlier parking do not count.
            let known = [clocks[tab.session], saved].compactMap { $0 }.first { $0.belongs(to: tab) }
            var clock = known ?? ParkedTabClock(tab: tab)
            clock.refresh(tab: tab, activity: sampling ? pid.flatMap { activityAge(of: $0, maxAge: 2 * Self.interval) }.map { now.addingTimeInterval(-$0) } : nil)
            var continues = tab.state == ParkedTab.waiting && clock.doneAt != nil && clock.continuationQueuedAt == nil
                && chatID.map { model.canContinueParkedTab(in: $0) } == true
            if continues { clock.continuationQueuedAt = now }
            clocks[tab.session] = clock
            if clock != known || saved == nil {
                do { try store.save(clock, session: tab.session) }
                catch {
                    AppLog.browser.error("Parked tab state was not saved: \(error.localizedDescription, privacy: .public)")
                    if continues { clocks[tab.session]?.continuationQueuedAt = nil; continues = false }
                }
            }
            if continues, let chatID { model.queueContinuation(chatID, text: Self.continuation(tab)) }
            next.append(Item(tab: tab, chatID: chatID, pid: pid, deadline: clock.deadlineAt, done: clock.doneAt != nil))
            if known == nil { notify(tab, chat: chatID.flatMap { model.chat($0)?.title }) }
            guard tab.state == ParkedTab.waiting else { continue }
            if now >= clock.deadlineAt { request(tab, close: true) }
            // Every 30 s: the user may have closed the tab or Chrome.
            else if pid == nil || (sampling && ticks % 6 == 0) { request(tab, close: false) }
        }
        let ended = Set(items.map(\.id)).subtracting(next.map(\.id))
        for session in ended { clocks[session] = nil }
        withdrawNotifications(ended)
        if items != next { items = next; model.refreshDockBadge(); model.publishCoordinatorState() }
    }

    /// The helper rechecks the entry under the operation lock and records a close before sending it, so asking again never closes twice.
    private func request(_ tab: ParkedTab, close: Bool) {
        guard requests[tab.session] == nil, let runtime else { return }
        requests[tab.session] = close
        let profiles = profiles
        Task { [weak self] in
            let outcome = await Task.detached(priority: .utility) {
                Result { try BrowserProfileControl.parkedTab(close ? .close : .check, session: tab.session, environment: tab.environment,
                                                             profiles: profiles, runtime: runtime) }
            }.value
            guard let self else { return }
            requests[tab.session] = nil
            switch outcome {
            case .success(let result) where result.code == "busy": break  // The next tick asks again; nothing was sent.
            case .success(let result):
                if result.state != ParkedTab.waiting {
                    AppLog.browser.notice("Parked tab ended: \(result.state ?? "unknown", privacy: .public), Chrome running: \(result.running == true, privacy: .public)")
                }
                await refresh()
            case .failure(let error):
                AppLog.browser.error("Parked tab request failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Done is app state that the runtime reads; it reaches read-only runs too.
    func finish(_ session: String) async {
        guard var clock = clocks[session], clock.doneAt == nil, let item = items.first(where: { $0.id == session }) else { return }
        guard requests[session] != true else { model?.error = Self.closingText; return }
        clock.doneAt = Date(); clock.refresh(tab: item.tab)
        do { try store.save(clock, session: session) } catch { model?.error = error.localizedDescription; return }
        clocks[session] = clock
        await refresh()
    }

    /// For a tab nobody will take back: its run has ended.
    func closeNow(_ session: String) {
        guard let item = items.first(where: { $0.id == session }) else { return }
        request(item.tab, close: true)
    }

    func show(_ session: String) async {
        guard let item = items.first(where: { $0.id == session }), let runtime else { return }
        let profiles = profiles
        do {
            let result = try await Task.detached {
                try BrowserProfileControl.parkedTab(.show, session: session, environment: item.tab.environment, profiles: profiles, runtime: runtime)
            }.value
            guard let pid = result.pid, let app = NSRunningApplication(processIdentifier: pid),
                  app.bundleIdentifier == "com.google.chrome.for.testing" else { throw BrowserProfileError.closeFirst }
            app.unhide()
            app.activate(options: [])
        } catch {
            model?.error = L10n.text("Не удалось показать вкладку: ", "Could not show the tab: ") + error.localizedDescription
            request(item.tab, close: false)
        }
    }

    private static var closingText: String {
        L10n.text("Время вышло: вкладка уже закрывается.", "Time is up: the tab is already closing.")
    }
    static func continuation(_ tab: ParkedTab) -> String {
        L10n.text("Пользователь закончил с припаркованной вкладкой. Верни её через `browser_assist` (action=resume, session=\(tab.session)) и продолжи с того места, где остановился.",
                  "The user finished with the parked tab. Take it back with `browser_assist` (action=resume, session=\(tab.session)) and continue where you stopped.")
    }

    // MARK: Browsers nobody uses

    /// Called by the browser monitor with the session key and Chrome of every running agent browser, the chats by key and
    /// the last browser call by key. It also covers a Chrome whose executor died before the quit it had scheduled.
    func limitIdle(_ running: [String: Int32], chats: [String: String], lastCalls: [String: Date], now: Date = Date()) {
        guard let model else { return }
        idleBrowsers = idleBrowsers.filter { running[$0.key] != nil }
        for (key, pid) in running {
            let chatID = chats[key], works = chatID.map(model.canStillUseBrowser) == true
            // The page may be the subject of a request that waits for the user's answer.
            guard !model.pending.contains(where: { $0.threadID == chatID }) else { idleBrowsers[key] = nil; continue }
            var idle = idleBrowsers[key] ?? IdleBrowser(works: works, since: now)
            if idle.works != works { idle = IdleBrowser(works: works, since: now, lastActivity: idle.lastActivity) }
            // Also while idle: a turn that ran between two looks shows only through its call.
            if let call = lastCalls[key], call > idle.since { idle = IdleBrowser(works: idle.works, since: call, lastActivity: idle.lastActivity) }
            if let age = activityAge(of: pid, maxAge: 30) { idle.lastActivity = now.addingTimeInterval(-age) }
            if !idle.asked, now >= BrowserWaitLimit.chatDeadline(since: idle.since, lastActivity: idle.lastActivity, limit: BrowserWaitLimit.grace) {
                idle.asked = true
                closeIdle(owner: key, chatID: chatID, blankOnly: false)
            } else if !idle.asked, !idle.askedBlank, !works, chatID != nil,
                      now >= BrowserWaitLimit.blankDeadline(since: idle.since, lastActivity: idle.lastActivity) {
                idle.askedBlank = true
                closeIdle(owner: key, chatID: chatID, blankOnly: true)
            }
            idleBrowsers[key] = idle
        }
    }

    private func closeIdle(owner key: String, chatID: String?, blankOnly: Bool) {
        guard let runtime else { return }
        let profiles = profiles
        Task { [weak self] in
            let outcome = await Task.detached(priority: .utility) {
                Result { try BrowserProfileControl.closeIdle(owner: key, blankOnly: blankOnly, profiles: profiles, runtime: runtime) }
            }.value
            let chat = chatID ?? "none"
            switch outcome {
            case .success(let result):
                if result.code == "busy" {  // Nothing was sent.
                    if blankOnly { self?.idleBrowsers[key]?.askedBlank = false } else { self?.idleBrowsers[key]?.asked = false }
                }
                AppLog.browser.notice("Idle browser of chat \(chat, privacy: .public): \(result.code ?? (result.running == true ? "kept" : "closed"), privacy: .public)")
            case .failure(let error):
                // Asked again: a blank quit at the monitor's next look, a close after another grace period.
                if blankOnly { self?.idleBrowsers[key]?.askedBlank = false }
                else { self?.idleBrowsers[key]?.asked = false; self?.idleBrowsers[key]?.since = Date() }
                AppLog.browser.error("Idle browser of chat \(chat, privacy: .public) was not closed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// `maxAge` must exceed the caller's period (5 s for parked tabs, 10 s for the browser monitor), or input between two looks is lost.
    func activityAge(of pid: Int32, maxAge: TimeInterval) -> TimeInterval? {
        inputAge(pid).flatMap { $0 <= maxAge ? $0 : nil }
    }

    // MARK: Notifications

    private func notify(_ tab: ParkedTab, chat: String?) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let content = UNMutableNotificationContent()
        content.title = L10n.text("Нужна помощь в браузере: \(tab.site)", "Browser needs you: \(tab.site)")
        content.subtitle = chat ?? ""
        content.body = tab.reason
        content.sound = .default
        content.userInfo = ["attentionID": tab.session]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: Self.notificationID(tab.session), content: content, trigger: nil), withCompletionHandler: nil)
    }
    private func withdrawNotifications(_ sessions: Set<String>) {
        guard !sessions.isEmpty, Bundle.main.bundleURL.pathExtension == "app" else { return }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: sessions.map(Self.notificationID))
    }
    private static func notificationID(_ session: String) -> String { "browser-assist:" + session }
}

@MainActor extension WorkspaceModel {
    /// A chat nobody watches: a scheduled run's or a project's handler chat. Chats of older builds carry no job ID and are
    /// found through the run history.
    func isRoutineChat(_ id: String) -> Bool {
        chat(id)?.scheduledJobID != nil || chat(id)?.isOverviewHandler == true || chat(id)?.isUnattendedIntegrator == true || isScheduledRecord(id) || jobLedger.runs.contains { $0.threadID == id }
    }
    func isRoutineRunning(_ id: String) -> Bool {
        isBusy(threadID: id) || jobLedger.runs.contains { $0.threadID == id && $0.status.active }
    }
    /// A turn, sub-agent, background task or helper run of this chat can still call the browser or wake the agent.
    func canStillUseBrowser(_ id: String) -> Bool {
        isRoutineRunning(id) || isSending(threadID: id) || backgroundWorkChatIDs.contains(id) || isCrossReviewActive(chatID: id)
            || isCodingWorkerActive(chatID: id)
    }
    /// An idle chat that can receive the continuation; a running turn sees Done by itself.
    func canContinueParkedTab(in id: String) -> Bool {
        guard let chat = chat(id) else { return false }
        return !chat.isArchived && !chat.isScheduledRecord && !isRoutineRunning(id) && chatIsAvailable(id)
            && chatConnected(id) && chatAuthenticated(id)
    }
    /// The chat would continue the tab, but its agent is not connected or not signed in, so Done waits for that.
    func parkedTabAgentIsOffline(_ item: BrowserAssistCenter.Item) -> Bool {
        guard let id = item.chatID, parkedTabHasAgent(item), !isRoutineRunning(id) else { return false }
        return !chatConnected(id) || !chatAuthenticated(id)
    }
    /// False when the run that parked the tab ended and its chat is read-only or archived.
    func parkedTabHasAgent(_ item: BrowserAssistCenter.Item) -> Bool {
        guard let id = item.chatID, let chat = chat(id) else { return false }
        return isRoutineRunning(id) || (!chat.isArchived && !chat.isScheduledRecord)
    }
}
