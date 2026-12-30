import AppCore
import AppTranscript
import SwiftUI
import AppKit
import UserNotifications

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    weak var model: WorkspaceModel?
    let keepAwake = KeepAwake()
    let restart = AppRestartController()
    private var shutdownDeadline: DispatchWorkItem?
    /// SwiftUI's openWindow, captured from a scene view: after Cmd+W the main window is gone
    /// and only the scene can recreate it, so AppKit lookups through `windows` find nothing.
    var openMainWindow: (() -> Void)?
    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
        NSApplication.shared.setActivationPolicy(.regular)
        restart.start(delegate: self)
        nightlyTestsObserver = NightlyTestsReport.observe()
        Perf.start()
        startHostIfNeeded()
    }
    private(set) var hostStarted = false
    private var bootTask: Task<Void, Never>?
    /// Wires the model to the app and boots it once. Runs at launch, not from a window: the host also works without one.
    func startHostIfNeeded() {
        guard !hostStarted, let model else { return }
        hostStarted = true
        let visibleWindows = NSApplication.shared.windows.filter(\.isVisible).count
        AppLog.lifecycle.notice("Host startup triggered from app lifecycle (visibleWindows: \(visibleWindows, privacy: .public))")
        model.verificationObserver.onCancelPendingRestart = { [weak self] in self?.restart.cancel() }
        model.restartRequested = restart.requested
        model.requestAutonomousWatchdogRestart = { [weak self] in self?.restart.enqueueAutonomousRestart($0) ?? false }
        model.registerRestartContinuation = { [weak self, weak model] chatID in
            guard let model else { return }
            self?.restart.registerContinuation(chatID: chatID, chats: model.state.chats)
        }
        model.mobileRemote.requestRestart = { [weak self] in self?.restart.enqueueRestart() }
        TranscriptFlushTriggers.install(model)
        MemoryPressureRelief.install(model)
        TranscriptLinks.openChat = { [weak model] id in model?.openChatLink(id) }
        TranscriptLinks.openTurnChanges = { [weak model] chatID, changes, file in
            if let model { TurnChangesWindow.show(changes, chatID: chatID, model: model, file: file) }
        }
        TurnChangesWindow.showMainWindow = { [weak self] in self?.showMainWindow() }
        TranscriptImagePaths.openImage = { ImageViewerState.shared.show($0, gallery: $1) }
        EditorLauncher.projectFolders = { [weak model] in
            guard let model else { return [] }
            return model.state.projects.map(\.path) + model.state.chats.compactMap { $0.worktree?.workingDirectory }
        }
        // The socket path is fixed: outside the app (tests) this would take the socket of the running app.
        if Bundle.main.bundleURL.pathExtension == "app" {
            FringeLinkServer.start(model: model, showMainWindow: { [weak self] in self?.showMainWindow() })
        }
        bootTask = Task { await model.boot() }
    }
    private var nightlyTestsObserver: NSObjectProtocol?
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag, openMainWindow != nil || NSApplication.shared.windows.contains(where: { $0.canBecomeMain }) else {
            // After a launch without a window only SwiftUI can create the first one.
            return true
        }
        showMainWindow()
        return false
    }
    func showMainWindow() {
        NSApplication.shared.activate(ignoringOtherApps: true)
        if let openMainWindow { openMainWindow() }
        else { NSApplication.shared.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil) }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if restart.terminating { return .terminateLater }
        // The idle restart may end a stuck turn; nobody answers an alert then.
        let idleRestart = restart.restartingNow && model?.readyForRestart == true
        if !idleRestart, let model, model.anyBusy || model.hasActiveCodingWorker || !model.backgroundWorkChatIDs.isEmpty {
            let alert = NSAlert(); alert.messageText = L10n.text("Задача ещё выполняется", "A task is still running")
            alert.informativeText = L10n.text("Выход остановит подключение к Codex и задания Claude Code. Скрыть окно можно без остановки.", "Quitting will close the Codex connection and stop Claude Code tasks. You can hide the window without stopping them.")
            alert.addButton(withTitle: L10n.text("Выйти", "Quit"))
            alert.addButton(withTitle: L10n.text("Остаться", "Stay")).keyEquivalent = "\u{1b}"
            if alert.runModal() != .alertFirstButtonReturn { return .terminateCancel }
        }
        // A user's quit wins over a pending restart: the restart path would cancel it while work runs.
        let restarting = restart.restartingNow
        if !restarting && restart.requested { restart.cancel() }
        restart.terminating = true
        let quitStarted = ContinuousClock.now
        AppLog.lifecycle.notice("Quit started (restart: \(restarting, privacy: .public))")
        // The window stays responsive for the seconds the shutdown takes; a message sent now is held for the next launch.
        model?.shuttingDown = true
        let autonomous: AutonomousRestart? = if restarting, case .autonomousWatchdog(let value) = restart.kind { value } else { nil }
        // Checks and the data copy of an autonomous restart have their own limits, and nothing is shut down yet.
        if autonomous == nil { armShutdownDeadline() }
        Task {
            var handOver: AutonomyWatchdogHandOver?
            if let autonomous {
                do {
                    guard let model else { throw RestartFailure.unavailable }
                    let prepared = try await model.prepareAutonomousRestart(autonomous)
                    handOver = prepared
                    restart.saveContinuation()
                    restart.savePlannedRestartIntent(kind: .plannedRestart, activeAutoAdvancePlanIDs: model.activeAutoAdvancePlanIDsForPlannedRestart())
                    armShutdownDeadline { try? prepared.launch() }
                } catch {
                    try? FileManager.default.removeItem(at: RestartContinuation.file)
                    try? FileManager.default.removeItem(at: PlannedRestartIntent.file)
                    await model?.abandonAutonomousRestart(autonomous)
                    stayOpen(after: error)
                    sender.reply(toApplicationShouldTerminate: false)
                    return
                }
            } else if restarting {
                do {
                    guard let model else { throw RestartFailure.unavailable }
                    try await model.store.save(model.state)
                    // Coalesced state saves and recorded items are written with a delay; the relaunch must not lose them.
                    await model.flushPersist()
                    await model.store.flushTranscripts()
                    // Saving suspends; work may have arrived in the meantime.
                    guard model.readyForRestart else {
                        restart.holdForNewWork()
                        model.shuttingDown = false
                        model.releaseQueueHeldForRestart()
                        disarmShutdownDeadline("work arrived while saving")
                        sender.reply(toApplicationShouldTerminate: false)
                        return
                    }
                    restart.saveContinuation()
                    restart.savePlannedRestartIntent(kind: .plannedRestart, activeAutoAdvancePlanIDs: model.activeAutoAdvancePlanIDsForPlannedRestart())
                    try restart.launchHelper()
                    model.markWatchdogCleanQuit()
                } catch {
                    try? FileManager.default.removeItem(at: RestartContinuation.file)
                    try? FileManager.default.removeItem(at: PlannedRestartIntent.file)
                    stayOpen(after: error)
                    sender.reply(toApplicationShouldTerminate: false)
                    return
                }
            } else {
                restart.savePlannedRestartIntent(kind: .cleanQuit)
                model?.markWatchdogCleanQuit()
                restart.launchPendingSwapOnQuit()
            }
            await model?.shutdown()
            // State changes and items that arrived while shutting down are still pending.
            await model?.flushPersist()
            await model?.store.flushTranscripts()
            if let handOver, let autonomous {
                shutdownDeadline?.cancel()
                do { try handOver.launch() } catch {
                    AppLog.lifecycle.error("Watchdog did not start: \(error.localizedDescription, privacy: .public)")
                    await model?.abandonAutonomousRestart(autonomous, reason: "watchdog_launch_failed")
                    do { try restart.launchHelper(.reopenOnly) } catch { AppLog.lifecycle.error("Reopen helper failed: \(error.localizedDescription, privacy: .public)") }
                }
            }
            let elapsedMs = Int(quitStarted.duration(to: .now) / .milliseconds(1))
            AppLog.lifecycle.notice("Quit finished in \(elapsedMs, privacy: .public) ms")
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
    private func stayOpen(after error: any Error) {
        restart.terminating = false
        restart.cancel()
        disarmShutdownDeadline("restart preparation failed")
        model?.shuttingDown = false
        model?.releaseQueueHeldForRestart()
        model?.error = L10n.text("Не удалось подготовить перезапуск: ", "Could not prepare restart: ") + error.localizedDescription
    }
    // Quit runs in terminateLater state where the app ignores input and Cmd+Q, so a stalled
    // shutdown step would otherwise need Force Quit. The deadline runs off the main thread.
    private func armShutdownDeadline(beforeExit: @escaping @Sendable () -> Void = {}) {
        shutdownDeadline?.cancel()
        let item = Self.stalledShutdownExit(beforeExit)
        shutdownDeadline = item
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 15, execute: item)
    }
    // Nonisolated so the off-main deadline never asserts main-actor isolation.
    nonisolated private static func stalledShutdownExit(_ beforeExit: @escaping @Sendable () -> Void) -> DispatchWorkItem {
        DispatchWorkItem {
            AppLog.lifecycle.fault("Shutdown did not finish within 15 s; exiting without the remaining steps")
            beforeExit()
            _exit(0)
        }
    }
    private func disarmShutdownDeadline(_ reason: String) {
        shutdownDeadline?.cancel(); shutdownDeadline = nil
        AppLog.lifecycle.notice("Quit cancelled: \(reason, privacy: .public)")
    }
    func applicationWillTerminate(_ notification: Notification) {
        bootTask?.cancel()
        DirectRemoteHost.shutdownOnTerminate()
        keepAwake.stop()
    }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        if NightlyTestsReport.isReport(response.notification.request.content.userInfo) {
            await MainActor.run { NightlyTestsReport.openLog() }
            return
        }
        let threadID = response.notification.request.content.userInfo["threadID"] as? String ?? ""
        let attention = response.notification.request.content.userInfo["attentionID"] != nil
        await MainActor.run { showMainWindow() }
        if let value = response.notification.request.content.userInfo["jobID"] as? String,
           let jobID = UUID(uuidString: value),
           await model?.jobLedger.jobs.contains(where: { $0.id == jobID }) == true {
            await model?.openScheduledJob(jobID); return
        }
        if attention { await model?.openAttention(tab: .home); return }
        await model?.focusAction(threadID: threadID)
    }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        willPresent notification: UNNotification) async -> UNNotificationPresentationOptions { [.banner, .sound] }
}

struct WorkspaceApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    /// Held for the app's lifetime but not observed: the App body, and with it every menu command, no longer
    /// re-evaluates on model changes. The window, the settings scene and the menus observe what they need.
    @State private var model: WorkspaceModel
    init() {
        // Establish the app-scoped language before SwiftUI constructs native menus.
        L10n.language.save()
        // Keep native controls and TextKit aligned with the selected theme and Increase Contrast setting.
        let themeStore = AppThemeStore.shared
        themeStore.setIncreasedContrast(NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
        NSApplication.shared.appearance = themeStore.theme.nsAppearance
        themeStore.onThemeChange = { theme in
            NSApplication.shared.appearance = theme.nsAppearance
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                AppThemeStore.shared.setIncreasedContrast(NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
            }
        }
        let model = WorkspaceModel()
        _model = State(initialValue: model)
        delegate.model = model
    }

    var body: some Scene {
        Window(AppIdentity.displayName, id: "main") {
            MainWindowContent(model: model, menu: model.menu, delegate: delegate)
        }
        .defaultSize(width: 1120, height: 760)
        .launchWindowBehavior(suppressed: CommandLine.arguments.contains("--no-window"))
        .commands {
            CommandGroup(before: .appTermination) {
                RestartMenu(restart: delegate.restart)
                Divider()
            }
            CommandGroup(before: .windowList) {
                MainWindowMenuItem()
                Divider()
            }
            CommandGroup(after: .toolbar) {
                AppThemeMenu()
                Divider()
                InterfaceZoomMenu()
                Divider()
                ChatPanelCommands(model: model, menu: model.menu)
                Divider()
            }
            CommandMenu(L10n.text("Браузеры", "Browsers")) {
                RunningBrowsersMenu(model: model, browsers: model.browsersMenu)
            }
            CommandGroup(replacing: .help) {
                SettingsLink { Text("Язык / Language…") }
            }
            CommandGroup(after: .newItem) {
                ChatCommands(model: model, menu: model.menu)
            }
            CommandGroup(after: .textEditing) {
                FindCommand()
            }
            CommandMenu(L10n.text("Переход", "Go")) {
                NavigationCommands(model: model, menu: model.menu)
            }
        }
        Settings {
            SettingsContent(model: model, menu: model.menu)
        }
    }
}

private extension Scene {
    /// `--no-window` starts the host without its main window. macOS 14 cannot suppress it and always opens the window.
    func launchWindowBehavior(suppressed: Bool) -> some Scene {
        if #available(macOS 15.0, *) {
            return defaultLaunchBehavior(suppressed ? .suppressed : .automatic)
        }
        return self
    }
}

/// The main window's root; observes `AppMenuState` (not the full `WorkspaceModel`) so only boot readiness redraws it.
private struct MainWindowContent: View {
    let model: WorkspaceModel
    @ObservedObject var menu: AppMenuState
    let delegate: AppDelegate
    var body: some View {
        Group {
            if !menu.ready {
                StartupLoadingView()
            } else {
                WorkspaceView(model: model, restart: delegate.restart)
                    .overlay { CommandPaletteHost(model: model, navigation: model.navigation) }
            }
        }
            .buttonStyle(PointerButtonStyle(base: .automatic))
            .progressViewStyle(AppSpinnerProgressViewStyle())
            .tint(AppPalette.accent)
            .modifier(InterfaceZoomed())
            .preferredColorScheme(AppThemeStore.shared.theme.colorScheme)
            .environment(\.locale, L10n.locale)
            .frame(minWidth: 900, minHeight: 620)
            .background(AppWindowBackground())
            .background(MainWindowPlacer())
            .modifier(MainWindowOpener(delegate: delegate))
    }
}

@MainActor private final class SettingsWindowRef {
    weak var window: NSWindow?
}

/// Captures the enclosing Settings `NSWindow` once on window attach without mutating AppKit state during SwiftUI updates.
private struct SettingsWindowBridge: NSViewRepresentable {
    let ref: SettingsWindowRef

    func makeNSView(context: Context) -> NSView {
        ObserverView(ref: ref)
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class ObserverView: NSView {
        let ref: SettingsWindowRef
        init(ref: SettingsWindowRef) { self.ref = ref; super.init(frame: .zero) }
        required init?(coder: NSCoder) { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            ref.window = window
            if !window.styleMask.contains(.closable) { window.styleMask.insert(.closable) }
            if let closeButton = window.standardWindowButton(.closeButton) {
                if closeButton.isHidden { closeButton.isHidden = false }
                if !closeButton.isEnabled { closeButton.isEnabled = true }
            }
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

private struct SettingsContent: View {
    let model: WorkspaceModel
    @ObservedObject var menu: AppMenuState
    @Environment(\.dismiss) private var dismiss
    @State private var windowRef = SettingsWindowRef()

    private func closeSettings() {
        if let window = windowRef.window {
            window.performClose(nil)
        } else {
            dismiss()
        }
    }

    var body: some View {
        Group {
            if !menu.ready {
                StartupLoadingView()
            } else {
                SettingsView(model: model, onClose: closeSettings)
            }
        }
            .buttonStyle(PointerButtonStyle(base: .automatic))
            .progressViewStyle(AppSpinnerProgressViewStyle())
            .tint(AppPalette.accent)
            .modifier(InterfaceZoomed())
            .preferredColorScheme(AppThemeStore.shared.theme.colorScheme)
            .environment(\.locale, L10n.locale)
            .frame(width: 780, height: 640)
            .background(AppPalette.canvas)
            .background(AppWindowBackground())
            .background(SettingsWindowBridge(ref: windowRef))
    }
}

/// File menu items that depend on the model; they observe `AppMenuState`, which publishes only when they flip.
private struct ChatCommands: View {
    let model: WorkspaceModel
    @ObservedObject var menu: AppMenuState
    var body: some View {
        Button(L10n.text("Открыть проект…", "Open Project…")) { model.openProject() }.keyboardShortcut("o")
            .disabled(!menu.ready)
        Button(L10n.text("Новый чат", "New chat")) { model.newChat() }.keyboardShortcut("n")
            .disabled(!menu.ready || !menu.hasProject)
    }
}

private struct RestartMenu: View {
    @ObservedObject var restart: AppRestartController
    var body: some View {
        Button(restart.requested
               ? L10n.text("Перезапуск ожидает завершения задач…", "Restart waiting for tasks…")
               : L10n.text("Перезапустить после завершения задач", "Restart after tasks finish")) { restart.enqueueRestart() }
            .disabled(restart.requested)
        if restart.requested && !restart.blockers.isEmpty {
            Section(L10n.text("Ждёт", "Waiting for")) {
                ForEach(restart.blockers, id: \.self) { Text($0) }
            }
        }
        if !restart.continuationChatIDs.isEmpty {
            Section(L10n.text("Продолжат после перезапуска", "Will continue after restart")) {
                ForEach(restart.continuationChatIDs, id: \.self) { id in
                    Text(restart.continuationTitles[id] ?? id)
                }
            }
        }
        Button(L10n.text("Отменить ожидающий перезапуск", "Cancel pending restart")) { restart.cancel() }
            .disabled(!restart.requested)
    }
}

/// Hands the scene's openWindow to the app delegate for Dock and notification reopen.
private struct MainWindowOpener: ViewModifier {
    let delegate: AppDelegate
    @Environment(\.openWindow) private var openWindow
    func body(content: Content) -> some View {
        content.onAppear { [openWindow] in delegate.openMainWindow = { openWindow(id: "main") } }
    }
}

private struct MainWindowMenuItem: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button(L10n.text("Главное окно", "Main Window")) { openWindow(id: "main") }
            .keyboardShortcut("0", modifiers: [.command, .shift])
    }
}

private struct StartupLoadingView: View {
    var body: some View {
        VStack(spacing: 16) {
            ProgressView().controlSize(.large)
            Text(L10n.text("Загружаем \(AppIdentity.displayName)…", "Loading \(AppIdentity.displayName)…")).font(.ui(.headline))
            Text(L10n.text("Подключаемся и проверяем аккаунт", "Connecting and checking your account")).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppPalette.canvas)
        .accessibilityElement(children: .combine)
    }
}

/// Names the chat behind each running Chrome for Testing; choosing one opens the chat and shows its browser.
/// It observes `RunningBrowsersState` only, so a model change that leaves the browsers alone does not rebuild it.
struct RunningBrowsersMenu: View {
    let model: WorkspaceModel
    @ObservedObject var browsers: RunningBrowsersState
    var body: some View {
        let entries = browsers.entries
        if entries.isEmpty {
            Text(L10n.text("Нет открытых браузеров чатов", "No chat browsers are open"))
        } else {
            Text(L10n.text("Открыто браузеров: \(entries.count)", "Open browsers: \(entries.count)"))
            ForEach(entries) { entry in
                Button(entry.label) {
                    Task {
                        guard let chat = model.chat(entry.id) else { return }
                        await model.openChat(chat)
                        model.showBrowser(chatID: entry.id)
                    }
                }
            }
        }
    }
}

/// The Browsers menu's rows (chat title · project), published only when they change.
@MainActor final class RunningBrowsersState: ObservableObject {
    struct Entry: Equatable, Identifiable {
        let id: String
        let label: String
    }
    @Published private(set) var entries: [Entry] = []
    func update(_ entries: [Entry]) {
        if self.entries != entries { self.entries = entries }
    }
}
