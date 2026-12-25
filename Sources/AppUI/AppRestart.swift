import AppKit
import AgentContract
import AppCore

enum RestartFailure: LocalizedError {
    case unavailable
    var errorDescription: String? {
        L10n.text("Перезапуск доступен только из собранного приложения.", "Restart is available only from the built app bundle.")
    }
}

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

    /// Session IDs the agents export to their commands; read by the requesting CLI process.
    static func requesterInfo(environment: [String: String]) -> [String: String] {
        var info: [String: String] = [:]
        for profile in requesterOrder {
            if let requester = profile.restartRequester, let id = environment[requester.environment], valid(id) { info[requester.key] = id }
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
    if [ -d "$pending" ] && [ ! -L "$pending" ] && [ -x "$pending/Contents/MacOS/\(AppIdentity.executableName)" ]; then
        replaced="$dir/.replaced"
        backup="$replaced/Switchboard-$(/bin/date +%s)-$$.app"
        /bin/mkdir -p "$replaced" || exit 1
        if [ -e "$2" ] && ! /bin/mv "$2" "$backup"; then exit 1; fi
        if ! /bin/mv "$pending" "$2"; then
            if [ -e "$backup" ]; then /bin/mv "$backup" "$2"; fi
            exit 1
        fi
    fi
    if [ "${3:-open}" = "open" ]; then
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
    }

    @objc private func receive(_ notification: Notification) {
        record(requester: notification.userInfo, chats: delegate?.model?.state.chats ?? [])
    }

    /// Several chats may ask before the app becomes idle; each one is continued after the single restart.
    func record(requester info: [AnyHashable: Any]?, chats: [Chat]) {
        guard !terminating else { return }
        if let chat = RestartContinuation.chatID(requestedBy: info, in: chats), !continuationChatIDs.contains(chat) {
            continuationTitles[chat] = chats.first { $0.id == chat }?.title
            continuationChatIDs.append(chat)
        }
        enqueueRestart()
    }

    func enqueueRestart() {
        guard !requested, !terminating else { return }
        requested = true
        delegate?.model?.restartRequested = true
        // Leave the requesting tool time to return before examining the host's busy state.
        // terminate() must run from the run loop, not from a main-actor job: with .terminateLater it
        // spins a nested run loop until the delegate's Task replies, and that Task cannot start
        // while the serial main queue is still inside the job that called terminate().
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.restartIfIdle() }
        }
    }

    func cancel() {
        guard !terminating else { return }
        requested = false; announced = false; timer?.invalidate(); timer = nil
        continuationChatIDs = []; continuationTitles = [:]; blockers = []
        delegate?.model?.restartRequested = false
        delegate?.model?.startSummaryQueue()
    }

    /// Work arrived while the app saved its state: the restart stays requested and is announced again once the app is idle.
    func holdForNewWork() {
        terminating = false; announced = false
        delegate?.model?.mobileRemote.restart = .pending
    }

    /// Written only once the restart is certain, so a cancelled request never continues a chat later.
    func saveContinuation() {
        guard !continuationChatIDs.isEmpty else { return }
        do { try RestartContinuation(chatIDs: continuationChatIDs, requestedAt: Date()).save() }
        catch { AppLog.lifecycle.error("Restart continuation not saved: \(error.localizedDescription, privacy: .public)") }
    }

    private func restartIfIdle() {
        guard requested, !terminating, let model = delegate?.model else { return }
        let reasons = model.restartBlockers
        if reasons != blockers { blockers = reasons }
        switch Self.nextStep(ready: model.readyForRestart, phonePresent: model.mobileRemote.phonePresent, announced: announced) {
        case .wait:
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
        NSApplication.shared.terminate(nil)
    }

    enum Step { case wait, announce, restart }
    /// With a phone in the channel, the restart starts one timer tick after its announcement: the Presence servers
    /// exchange changes about every 1.5 s, and an announcement right before the disconnect can be lost.
    /// Announced once per request, because Presence updates are rate-limited.
    nonisolated static func nextStep(ready: Bool, phonePresent: Bool, announced: Bool) -> Step {
        guard ready else { return .wait }
        return phonePresent && !announced ? .announce : .restart
    }

    func launchHelper(reopen: Bool = true) throws {
        let bundle = Bundle.main.bundleURL
        guard bundle.pathExtension == "app", FileManager.default.isExecutableFile(
            atPath: bundle.appendingPathComponent("Contents/MacOS/\(AppIdentity.executableName)").path) else { throw RestartFailure.unavailable }
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", Self.helperScript, AppIdentity.relaunchArgv0,
                            String(ProcessInfo.processInfo.processIdentifier), bundle.path,
                            reopen ? "open" : "swap-only"]
        helper.standardInput = FileHandle.nullDevice
        helper.standardOutput = FileHandle.nullDevice
        helper.standardError = FileHandle.nullDevice
        try helper.run()
        if reopen { timer?.invalidate(); timer = nil }
    }

    /// Promotes a staged `.pending/Switchboard.app` after a manual quit (Cmd+Q) without reopening the app.
    func launchPendingSwapOnQuit() {
        guard Self.hasPendingBundle(for: Bundle.main.bundleURL) else { return }
        do { try launchHelper(reopen: false) }
        catch { AppLog.lifecycle.error("Pending bundle swap helper failed: \(error.localizedDescription, privacy: .public)") }
    }
}

extension WorkspaceModel {
    var readyForRestart: Bool {
        !isBootstrapping && !isLaunchConnecting && !hasBusyWorkBlockingRestart && !anyAgentConnecting && pending.isEmpty && !hasDeliverableQueue && backgroundWorkChatIDs.isEmpty
            && !hasInFlightCrossReview
            && !hasActiveCodingWorker
            && handoffPlanCountdowns.isEmpty
            && !overviewActions.isWorking
            && !verificationObserver.hasPendingDirectivesWrite
            && verificationObserver.activeExecutorProjects(in: state.projects).isEmpty
    }
    /// Idle chats whose agent still runs background tasks or sub-agents; a restart would end that work.
    /// Running sub-agents also cover the gap between a turn's completion and its background-wait report.
    var backgroundWorkChatIDs: Set<String> {
        activity.backgroundWorkChatIDs
    }
}
