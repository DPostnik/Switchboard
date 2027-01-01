import AppKit
import AgentContract
import AppCore

enum RestartFailure: LocalizedError {
    case unavailable, busy
    var errorDescription: String? {
        switch self {
        case .unavailable: L10n.text("Перезапуск доступен только из собранного приложения.", "Restart is available only from the built app bundle.")
        case .busy: L10n.text("Появилась новая работа.", "New work arrived.")
        }
    }
}

/// A restart into a self-made build in `watchdog/pending/<bootNonce>/`. A manual restart uses only `build/.pending`.
struct AutonomousRestart: Equatable, Sendable {
    let bootNonce: String
    let incidentID: UUID?
    let batchID: String
    let treeSHA: String
    let bundleSHA256: String
    /// The backlog item whose change the build holds; nil for a repair and for the way back to an earlier build.
    var backlogItemKey: String?
}
enum RestartKind: Equatable, Sendable { case manual, autonomousWatchdog(AutonomousRestart) }

/// The chat whose agent requested a restart gets one fixed continuation message once the app is back.
/// Only IDs travel: agent session IDs from a CLI request, or the Switchboard chat ID the app gave the chat directory
/// server (`request_app_restart`). The app maps them to its own chats and never accepts text from the request.
struct RestartContinuation: Codable, Equatable {
    static let claudeSessionKey = "claudeSession", codexThreadKey = "codexThread", antigravityConversationKey = "antigravityConversation"
    /// A Switchboard chat ID; sent by the app-owned `request_app_restart` tool (ChatDirectoryRuntime/server.py).
    static let chatKey = "chat"
    static let maximumAge: TimeInterval = 600
    static var file: URL { Locations.root.appendingPathComponent("restart-continuation.json") }
    /// Names the build that is running now, so the chat shows whether the new build loaded.
    static var message: String {
        let version = AppVersion.current.summary()
        return L10n.text("\(AppIdentity.displayName) перезапущен по твоему запросу. Текущая версия: \(version). Продолжай задачу с того места, где остановился.",
                  "\(AppIdentity.displayName) restarted at your request. Current version: \(version). Continue the task from where you left off.")
    }
    var chatIDs: [String]
    var requestedAt: Date

    private static let keyOfAgentKind = ["claude": claudeSessionKey, "codex": codexThreadKey, "antigravity": antigravityConversationKey]
    /// Session IDs the agents export to their commands; read by the requesting CLI process. A named agent is the only one asked,
    /// because the other IDs may be inherited from the chat that started the app.
    static func requesterInfo(environment: [String: String]) -> [String: String] {
        var info: [String: String] = [:]
        let ownKey = environment[ProcessLabels.agentKindKey].flatMap { keyOfAgentKind[$0] }
        for profile in requesterOrder {
            if let requester = profile.restartRequester, ownKey == nil || requester.key == ownKey, let id = environment[requester.environment], valid(id) { info[requester.key] = id }
        }
        return info
    }
    /// Agents in the order their sessions are matched: the agent registered last first (Claude before Codex), as when
    /// the order was written out for the two agents.
    private static var requesterOrder: [AgentProfile] { AgentIntegrationFactory.profiles.reversed() }
    /// The requester must be an existing, unarchived chat of the matching agent.
    static func chatID(requestedBy info: [AnyHashable: Any]?, in chats: [Chat]) -> String? {
        if let id = info?[chatKey] as? String, valid(id), let chat = chats.first(where: { $0.id == id && !$0.isArchived }) { return chat.id }
        for profile in requesterOrder {
            guard let key = profile.restartRequester?.key, let id = info?[key] as? String, valid(id) else { continue }
            let session = AgentSessionReference(connection: profile.connection, nativeID: id)
            if let chat = chats.first(where: { $0.nativeSession == session && !$0.isArchived }) { return chat.id }
        }
        return nil
    }
    private static func valid(_ id: String) -> Bool { !id.isEmpty && id.count <= 128 }

    func save(to url: URL = file) throws {
        let data = try JSONEncoder().encode(self)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    /// Consumed once: if the file cannot be removed nothing is returned, so a continuation is never sent twice.
    static func take(from url: URL = file, now: Date = Date()) -> [String] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        guard (try? FileManager.default.removeItem(at: url)) != nil,
              let value = try? JSONDecoder().decode(Self.self, from: data),
              now.timeIntervalSince(value.requestedAt) <= maximumAge, value.requestedAt <= now.addingTimeInterval(60) else { return [] }
        return value.chatIDs
    }
}

/// Written when the app is about to end on purpose, so the next launch can tell a planned restart and a clean quit from a crash.
struct PlannedRestartIntent: Codable, Equatable {
    enum Kind: String, Codable, Equatable { case plannedRestart, cleanQuit }
    static let maximumAge: TimeInterval = 600
    static var file: URL { Locations.root.appendingPathComponent("planned-restart-intent.json") }
    var kind: Kind
    var recordedAt: Date
    /// Plans whose auto-advance was active and not paused when the restart began.
    var activeAutoAdvancePlanIDs: [String]

    func save(to url: URL = file) throws {
        let data = try JSONEncoder().encode(self)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    /// Consumed once: if the file cannot be removed nothing is returned. A clean quit stays valid however long the app was closed.
    static func take(from url: URL = file, now: Date = Date()) -> PlannedRestartIntent? {
        guard let data = try? Data(contentsOf: url),
              (try? FileManager.default.removeItem(at: url)) != nil,
              let value = try? JSONDecoder().decode(Self.self, from: data),
              value.recordedAt <= now.addingTimeInterval(60),
              value.kind == .cleanQuit || now.timeIntervalSince(value.recordedAt) <= maximumAge else { return nil }
        return value
    }
}

/// A same-login-session request channel. It accepts no commands, paths or approval overrides.
@MainActor enum RestartCommand {
    static let notification = Notification.Name(AppIdentity.restartNotification)
    /// The pre-rename id, still observed because every current sender posts it. Step 3 drops this observer after the senders
    /// switched to `notification`.
    static let legacyNotification = Notification.Name(AppIdentity.legacyRestartNotification)
    static let observedNotifications = [notification, legacyNotification]
    /// Step 2 keeps posting the legacy id so a running app from before Step 2 wakes; Step 3 switches the senders (this one
    /// and `ChatDirectoryRuntime/host_tools.py`) to `notification` and later drops the legacy observer.
    static let outgoingNotification = legacyNotification

    static func run(arguments: [String]) -> Bool {
        guard arguments.dropFirst().first == "--request-restart" else { return false }
        guard arguments.count == 2, Bundle.main.bundleURL.pathExtension == "app",
              NSWorkspace.shared.runningApplications.contains(where: {
                  $0.processIdentifier != ProcessInfo.processInfo.processIdentifier &&
                  $0.bundleURL?.standardizedFileURL == Bundle.main.bundleURL.standardizedFileURL
              }) else {
            fputs(L10n.text("Работающий экземпляр этого приложения не найден.\n", "No running instance of this app bundle was found.\n"), stderr)
            exit(1)
        }
        let requester = RestartContinuation.requesterInfo(environment: ProcessInfo.processInfo.environment)
        DistributedNotificationCenter.default().postNotificationName(outgoingNotification,
            object: Bundle.main.bundleURL.standardizedFileURL.path, userInfo: requester.isEmpty ? nil : requester, deliverImmediately: true)
        print(L10n.text("Запрос отправлен. Приложение перезапустится после завершения задач. Доставка не подтверждена; не повторяйте запрос автоматически.",
                        "Request sent. The app will restart after tasks finish. Delivery is not acknowledged; do not automatically retry."))
        if !requester.isEmpty {
            print(L10n.text("Если этот чат принадлежит \(AppIdentity.displayName), после перезапуска он получит сообщение о продолжении задачи.",
                            "If this chat belongs to \(AppIdentity.displayName), it will receive a message to continue the task after the restart."))
        }
        return true
    }
}

@MainActor final class AppRestartController: NSObject, ObservableObject {
    private weak var delegate: AppDelegate?
    private var timer: Timer?
    @Published private(set) var requested = false
    private(set) var kind = RestartKind.manual
    var terminating = false
    /// True only while the idle timer calls terminate(); a user's Cmd+Q is a plain quit even with a request pending.
    private(set) var restartingNow = false
    @Published private(set) var continuationChatIDs: [String] = [] {
        didSet { delegate?.model?.restartWaitingChatIDs = continuationChatIDs }
    }
    /// Why the app is not idle yet; refreshed by the restart timer.
    @Published private(set) var blockers: [String] = []
    /// This request was already announced to phones as `restarting`.
    var announced = false
    /// Titles captured at request time, shown in the restart menu.
    private(set) var continuationTitles: [String: String] = [:]

    /// Silence after which the app stops the hung turn or leftover background work of a chat that asked for the restart.
    static let initiatorInterruptGrace: TimeInterval = 120
    /// Wait after that stop before the chat no longer holds the restart.
    static let initiatorForceReleaseGrace: TimeInterval = 30
    /// The one stop sent to a chat whose own request it blocks.
    enum InitiatorRecoveryAction: Equatable { case interruptTurn(chatID: String); case stopBackgroundTasks(chatID: String) }
    /// Replaces the stop itself; tests record it.
    var onInitiatorRecovery: ((InitiatorRecoveryAction) -> Void)?
    /// Dismisses non-destructive system alert sheets before termination; tests can override.
    var dismissNonDestructiveAlertSheets: @MainActor () -> Bool = { AppRestartController.dismissSystemAlertSheets() }
    /// True while a modal window or attached sheet would block `NSApplication.terminate`; tests can override.
    var hasBlockingModal: @MainActor () -> Bool = { AppRestartController.hasOpenModalPresentation() }
    /// Triggers app termination; tests can override.
    var performTerminate: @MainActor () -> Void = { NSApplication.shared.terminate(nil) }
    /// Set when `NSApplication.terminate` returned without entering `applicationShouldTerminate`.
    private(set) var terminationBlocked = false
    static var modalBlockerText: String {
        L10n.text("Открыто модальное окно или диалог", "A modal dialog or sheet is open")
    }
    static var terminationBlockedText: String {
        L10n.text("macOS не даёт завершить приложение (проверьте открытые диалоги)", "macOS blocked app termination (check open dialogs)")
    }
    /// Chat ID -> its first request; a repeated request does not extend the grace.
    private(set) var continuationRequestedAt: [String: Date] = [:]
    private(set) var initiatorRecoveryAttemptedAt: [String: Date] = [:]
    /// Chat ID -> when it last had work that must not be stopped; the silence counts from its end.
    private var initiatorProtectedAt: [String: Date] = [:]
    private var restartRequestedAt: Date?
    /// When the Mac last woke: sleep stops the agents too.
    var awakeSince: Date?
    private var lastTick: Date?

    /// Names the agent whose command started this app. The relaunched app would hand them to every agent it starts.
    nonisolated static let inheritedAgentVariables = ["CLAUDE_CODE_SESSION_ID", "ANTIGRAVITY_CONVERSATION_ID", "CODEX_THREAD_ID", ProcessLabels.agentKindKey]
    nonisolated static func sanitizedRelaunchEnvironment(_ environment: [String: String]) -> [String: String] {
        environment.filter { !inheritedAgentVariables.contains($0.key) }
    }

    // Positional arguments keep bundle paths out of shell source. Never kill or reopen a live owner.
    // When a verified build is staged beside the bundle (`<dir>/.pending/<name>`), promote it only after
    // the running process exits so macOS never sees a live app's bundle replaced on disk.
    nonisolated static let helperScript = """
    count=0
    while /bin/kill -0 "$1" 2>/dev/null; do
        count=$((count + 1))
        if [ "$count" -ge 120 ]; then exit 1; fi
        /bin/sleep 1
    done
    dir="$(/usr/bin/dirname "$2")"
    name="$(/usr/bin/basename "$2")"
    pending="$dir/.pending/$name"
    if [ "${3:-open}" != "reopen-only" ] && [ -d "$pending" ] && [ ! -L "$pending" ] && [ -x "$pending/Contents/MacOS/\(AppIdentity.executableName)" ]; then
        replaced="$dir/.replaced"
        backup="$replaced/Switchboard-$(/bin/date +%s)-$$.app"
        /bin/mkdir -p "$replaced" || exit 1
        if [ -e "$2" ] && ! /bin/mv "$2" "$backup"; then exit 1; fi
        if ! /bin/mv "$pending" "$2"; then
            if [ -e "$backup" ]; then /bin/mv "$backup" "$2"; fi
            exit 1
        fi
    fi
    if [ "${3:-open}" != "swap-only" ]; then
        unset \(inheritedAgentVariables.joined(separator: " "))
        /usr/bin/open "$2"
    fi
    """

    nonisolated static func pendingBundleURL(for bundle: URL) -> URL {
        bundle.deletingLastPathComponent()
            .appendingPathComponent(".pending", isDirectory: true)
            .appendingPathComponent(bundle.lastPathComponent, isDirectory: true)
    }

    nonisolated static func hasPendingBundle(for bundle: URL) -> Bool {
        guard bundle.pathExtension == "app" else { return false }
        let pending = pendingBundleURL(for: bundle)
        guard let values = try? pending.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              values.isDirectory == true, values.isSymbolicLink != true else { return false }
        return FileManager.default.isExecutableFile(atPath: pending.appendingPathComponent("Contents/MacOS/\(AppIdentity.executableName)").path)
    }

    func start(delegate: AppDelegate) {
        self.delegate = delegate
        for name in RestartCommand.observedNotifications {
            DistributedNotificationCenter.default().addObserver(self, selector: #selector(receive(_:)),
                name: name, object: Bundle.main.bundleURL.standardizedFileURL.path)
        }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
    }

    @objc private func didWake() { awakeSince = Date() }

    @objc private func receive(_ notification: Notification) {
        record(requester: notification.userInfo, chats: delegate?.model?.state.chats ?? [])
    }

    /// Several chats may ask before the app becomes idle; each one is continued after the single restart.
    func record(requester info: [AnyHashable: Any]?, chats: [Chat], now: Date = Date()) {
        guard !terminating else { return }
        let requester = RestartContinuation.chatID(requestedBy: info, in: chats)
        AppLog.lifecycle.notice("Restart requested by chat \(requester ?? "unknown", privacy: .public)")
        if let chat = requester {
            addContinuationChat(chat, chats: chats, now: now, warnOnBackgroundWork: true)
        }
        enqueueRestart(now: now)
    }

    /// Queues an unarchived chat to be continued after an already-pending restart without starting a new restart.
    func registerContinuation(chatID: String, chats: [Chat], now: Date = Date()) {
        guard requested, !terminating else { return }
        guard let chat = RestartContinuation.chatID(requestedBy: [RestartContinuation.chatKey: chatID], in: chats) else { return }
        AppLog.lifecycle.notice("Chat \(chat, privacy: .public) queued for continuation after pending restart")
        addContinuationChat(chat, chats: chats, now: now, warnOnBackgroundWork: false)
    }

    private func addContinuationChat(_ chat: String, chats: [Chat], now: Date, warnOnBackgroundWork: Bool) {
        // After the start the app takes up the integration itself.
        guard !continuationChatIDs.contains(chat), chats.first(where: { $0.id == chat })?.isUnattendedIntegrator != true else { return }
        continuationTitles[chat] = chats.first { $0.id == chat }?.title
        continuationChatIDs.append(chat)
        continuationRequestedAt[chat] = now
        if warnOnBackgroundWork, let tasks = delegate?.model?.runningBackgroundTaskLabels(for: chat) {
            AppLog.lifecycle.warning("Chat \(chat, privacy: .public) requested a restart while its background work runs: \(tasks.joined(separator: "; "), privacy: .public)")
        }
    }

    /// A restart that a person or a chat asked for. It takes the place of a waiting autonomous one, whose files stay as they are.
    func enqueueRestart(now: Date = Date()) {
        guard !terminating else { return }
        if case .autonomousWatchdog(let restart) = kind {
            AppLog.lifecycle.notice("A manual restart replaces the waiting autonomous one")
            delegate?.model?.autonomyDeployment.restartWithdrawn(restart)
        }
        kind = .manual
        enqueue(now: now)
    }
    /// False when another restart waits, or the watchdog has not confirmed the running build yet.
    @discardableResult func enqueueAutonomousRestart(_ restart: AutonomousRestart, now: Date = Date()) -> Bool {
        guard !requested, !terminating, let model = delegate?.model, model.autonomyWatchdog.boot == nil else { return false }
        kind = .autonomousWatchdog(restart)
        enqueue(now: now)
        return true
    }
    private func enqueue(now: Date) {
        guard !requested else { return }
        requested = true
        restartRequestedAt = now
        delegate?.model?.restartRequested = true
        if let model = delegate?.model { Task { await model.cancelAllOffloads() } }
        // Leave the requesting tool time to return before examining the host's busy state.
        // terminate() must run from the run loop, not from a main-actor job: with .terminateLater it
        // spins a nested run loop until the delegate's Task replies, and that Task cannot start
        // while the serial main queue is still inside the job that called terminate().
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.restartIfIdle() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func cancel() {
        guard !terminating else { return }
        if requested {
            AppLog.lifecycle.notice("Restart request cancelled; it waited for: \(self.blockers.joined(separator: "; "), privacy: .public)")
        }
        if case .autonomousWatchdog(let restart) = kind { delegate?.model?.autonomyDeployment.restartWithdrawn(restart) }
        requested = false; kind = .manual; announced = false; terminationBlocked = false; timer?.invalidate(); timer = nil
        continuationChatIDs = []; continuationTitles = [:]; blockers = []
        continuationRequestedAt = [:]; initiatorRecoveryAttemptedAt = [:]; initiatorProtectedAt = [:]
        restartRequestedAt = nil; awakeSince = nil; lastTick = nil
        delegate?.model?.deadlockedRestartInitiatorChatIDs = []
        delegate?.model?.restartRequested = false
        delegate?.model?.startSummaryQueue()
    }

    /// Work arrived while the app saved its state: the restart stays requested and is announced again once the app is idle.
    func holdForNewWork() {
        terminating = false; announced = false; terminationBlocked = false
        delegate?.model?.mobileRemote.restart = .pending
    }

    /// Written only once the restart is certain, so a cancelled request never continues a chat later.
    func saveContinuation() {
        guard !continuationChatIDs.isEmpty else { return }
        do { try RestartContinuation(chatIDs: continuationChatIDs, requestedAt: Date()).save() }
        catch {
            AppLog.lifecycle.error("Restart continuation not saved: \(error.localizedDescription, privacy: .public)")
            AutonomyDiagnostics.shared.emit(category: "lifecycle", severity: .error, code: "restart-continuation-not-saved")
        }
    }

    func savePlannedRestartIntent(kind: PlannedRestartIntent.Kind, activeAutoAdvancePlanIDs: [String] = [], to url: URL = PlannedRestartIntent.file) {
        do { try PlannedRestartIntent(kind: kind, recordedAt: Date(), activeAutoAdvancePlanIDs: activeAutoAdvancePlanIDs).save(to: url) }
        catch {
            AppLog.lifecycle.error("Restart intent not saved: \(error.localizedDescription, privacy: .public)")
            AutonomyDiagnostics.shared.emit(category: "lifecycle", severity: .error, code: "restart-intent-not-saved")
        }
    }

    func restartIfIdle(now: Date = Date()) {
        guard requested, !terminating, let model = delegate?.model else { return }
        // A tick far later than planned means the Mac slept; a dark wake posts no wake notification.
        if let lastTick, now.timeIntervalSince(lastTick) > 60 { awakeSince = now }
        lastTick = now
        switch evaluatePendingRestart(now: now) {
        case .wait:
            announced = false
            model.mobileRemote.restart = .pending
            return
        case .announce:
            announced = true
            model.mobileRemote.restart = .restarting
            return
        case .restart: break
        }
        // applicationShouldTerminate runs synchronously inside terminate().
        restartingNow = true
        defer { restartingNow = false }
        performTerminate()
        if !terminating {
            if !terminationBlocked {
                AppLog.lifecycle.warning("NSApplication.terminate returned without starting shutdown; holding pending restart")
            }
            terminationBlocked = true
            announced = false
            model.mobileRemote.restart = .pending
            if !blockers.contains(Self.terminationBlockedText) {
                blockers = (blockers + [Self.terminationBlockedText]).sorted()
            }
        } else {
            terminationBlocked = false
        }
    }

    /// One look at the pending request: frees a chat that blocks its own restart, then reports what still holds it.
    func evaluatePendingRestart(now: Date = Date()) -> Step {
        guard requested, !terminating, let model = delegate?.model else { return .wait }
        for chatID in continuationChatIDs { recoverInitiator(chatID, model: model, now: now) }
        model.autonomyEngine.stopStalledTasksForRestart(now: now)
        if model.readyForRestart {
            _ = dismissNonDestructiveAlertSheets()
        } else {
            terminationBlocked = false
        }
        var reasons = model.restartBlockers
        let modalBlocked = hasBlockingModal()
        if modalBlocked {
            reasons.append(Self.modalBlockerText)
            reasons.sort()
        } else if terminationBlocked {
            reasons.append(Self.terminationBlockedText)
            reasons.sort()
        }
        if reasons != blockers {
            blockers = reasons
            let waited = Int(now.timeIntervalSince(restartRequestedAt ?? now))
            AppLog.lifecycle.notice("Pending restart after \(waited, privacy: .public) s waits for: \(reasons.isEmpty ? "nothing" : reasons.joined(separator: "; "), privacy: .public)")
        }
        let ready = model.readyForRestart && !modalBlocked
        if ready && terminationBlocked { return .restart }
        return Self.nextStep(ready: ready, phonePresent: model.mobileRemote.phonePresent, announced: announced)
    }

    static func hasOpenModalPresentation() -> Bool {
        NSApplication.shared.modalWindow != nil || NSApplication.shared.windows.contains(where: { $0.attachedSheet != nil })
    }

    /// Cancels attached alert sheets (`NSAlert` / `_NSAlertPanel`) before restart termination; interactive sheets
    /// (such as settings or editors) are left open and surfaced in `blockers`.
    static func dismissSystemAlertSheets() -> Bool {
        var dismissed = false
        for window in NSApplication.shared.windows {
            guard let sheet = window.attachedSheet else { continue }
            let typeName = String(describing: type(of: sheet))
            if typeName.contains("Alert") {
                window.endSheet(sheet, returnCode: .cancel)
                dismissed = true
            }
        }
        if dismissed {
            AppLog.lifecycle.notice("Dismissed open alert sheet(s) before pending restart")
        }
        return dismissed
    }

    /// A chat that asked for the restart must end its turn. When it hangs instead, or leaves background work behind, the app
    /// stops that work once and, if nothing changes, stops waiting for this chat only.
    private func recoverInitiator(_ chatID: String, model: WorkspaceModel, now: Date) {
        let busy = model.isBusy(threadID: chatID)
        guard busy || model.backgroundWorkChatIDs.contains(chatID) else { resetInitiatorRecovery(chatID, model: model); return }
        if model.isSending(threadID: chatID) || model.pending.contains(where: { $0.threadID == chatID })
            || model.codingWorkerHoldsChat(chatID) || model.crossReviews[chatID] != nil {
            model.deadlockedRestartInitiatorChatIDs.remove(chatID)
            initiatorProtectedAt[chatID] = now
            return
        }
        let lastEventAt = model.turnStallClock.turns[chatID]?.lastEventAt ?? .distantPast
        let excusedUntil = max(model.turnStallClock.awakeSince ?? .distantPast, awakeSince ?? .distantPast, initiatorProtectedAt[chatID] ?? .distantPast)
        if let attempted = initiatorRecoveryAttemptedAt[chatID] {
            if lastEventAt > attempted { resetInitiatorRecovery(chatID, model: model); return }
            guard now.timeIntervalSince(max(attempted, excusedUntil)) >= Self.initiatorForceReleaseGrace,
                  model.deadlockedRestartInitiatorChatIDs.insert(chatID).inserted else { return }
            logRecovery(chatID, "The chat still did not finish; the pending restart no longer waits for its turn or background work", now: now)
            return
        }
        let requestedAt = continuationRequestedAt[chatID] ?? restartRequestedAt ?? now
        guard now.timeIntervalSince(max(requestedAt, lastEventAt, excusedUntil)) >= Self.initiatorInterruptGrace else { return }
        initiatorRecoveryAttemptedAt[chatID] = now
        logRecovery(chatID, busy ? "The turn blocks the restart this chat requested; the app interrupts it"
                    : "Leftover background work blocks the restart this chat requested; the app stops it", now: now)
        let action: InitiatorRecoveryAction = busy ? .interruptTurn(chatID: chatID) : .stopBackgroundTasks(chatID: chatID)
        if let onInitiatorRecovery { onInitiatorRecovery(action); return }
        Task {
            switch action {
            case .interruptTurn(let id): await model.interruptThread(id, pauseOwner: .appError)
            case .stopBackgroundTasks(let id): await model.stopBackgroundTasks(threadID: id)
            }
        }
    }
    private func resetInitiatorRecovery(_ chatID: String, model: WorkspaceModel) {
        initiatorRecoveryAttemptedAt[chatID] = nil
        model.deadlockedRestartInitiatorChatIDs.remove(chatID)
    }
    private func logRecovery(_ chatID: String, _ text: String, now: Date) {
        AppLog.lifecycle.warning("Chat \(chatID, privacy: .public): \(text, privacy: .public)")
        ChatEventLog.append(chat: chatID, kind: "restart", text: text, date: now)
        delegate?.model?.autonomyIntake.collect(.restartRecovery, .p2, code: "restart.initiator-recovery", chatID: chatID, now: now) { text }
    }

    enum Step { case wait, announce, restart }
    /// With a phone in the channel, the restart starts one timer tick after its announcement: the Presence servers
    /// exchange changes about every 1.5 s, and an announcement right before the disconnect can be lost.
    /// Announced once per request, because Presence updates are rate-limited.
    nonisolated static func nextStep(ready: Bool, phonePresent: Bool, announced: Bool) -> Step {
        guard ready else { return .wait }
        return phonePresent && !announced ? .announce : .restart
    }

    enum HelperMode: String {
        case open, swapOnly = "swap-only"
        /// Starts the installed build again and leaves a staged one alone.
        case reopenOnly = "reopen-only"
    }
    func launchHelper(_ mode: HelperMode = .open) throws {
        let bundle = Bundle.main.bundleURL
        guard bundle.pathExtension == "app", FileManager.default.isExecutableFile(
            atPath: bundle.appendingPathComponent("Contents/MacOS/\(AppIdentity.executableName)").path) else { throw RestartFailure.unavailable }
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", Self.helperScript, AppIdentity.relaunchArgv0,
                            String(ProcessInfo.processInfo.processIdentifier), bundle.path,
                            mode.rawValue]
        helper.environment = Self.sanitizedRelaunchEnvironment(ProcessInfo.processInfo.environment)
        helper.standardInput = FileHandle.nullDevice
        helper.standardOutput = FileHandle.nullDevice
        helper.standardError = FileHandle.nullDevice
        try helper.run()
        if mode != .swapOnly { timer?.invalidate(); timer = nil }
    }

    /// Promotes a staged `.pending/Switchboard.app` after a manual quit (Cmd+Q) without reopening the app.
    func launchPendingSwapOnQuit() {
        guard Self.hasPendingBundle(for: Bundle.main.bundleURL) else { return }
        do { try launchHelper(.swapOnly) }
        catch { AppLog.lifecycle.error("Pending bundle swap helper failed: \(error.localizedDescription, privacy: .public)") }
    }
}

extension WorkspaceModel {
    var readyForRestart: Bool {
        !isBootstrapping && !isLaunchConnecting && !hasBusyWorkBlockingRestart && !anyAgentConnecting && pending.isEmpty && !hasDeliverableQueue
            && backgroundWorkChatIDs.subtracting(deadlockedRestartInitiatorChatIDs).isEmpty
            && !hasInFlightCrossReview
            && !hasActiveCodingWorker
            && handoffPlanCountdowns.isEmpty
            && !overviewActions.isWorking
            && sqliteBackupStatus?.running != true
            && !verificationObserver.hasPendingDirectivesWrite
            && verificationObserver.activeExecutorProjects(in: state.projects).isEmpty
            && !autonomySelfCheck.isRunning
    }
    /// Idle chats whose agent still runs background tasks or sub-agents; a restart would end that work.
    /// Running sub-agents also cover the gap between a turn's completion and its background-wait report.
    var backgroundWorkChatIDs: Set<String> {
        activity.backgroundWorkChatIDs
    }
}
