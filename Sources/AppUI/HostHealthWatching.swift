import AppCore
import Darwin
import Foundation
import UserNotifications

/// Watches `/Library/Logs/DiagnosticReports/syspolicyd-*.ips` for crash loops and notifies the app model.
/// Read-only: never kills or restarts `syspolicyd` or any other system process.
@MainActor final class HostHealthWatcher {
    private var detector: SyspolicydCrashDetector
    private var tracker = HostHealthAlertTracker()
    private let pollInterval: Duration
    private var pollTask: Task<Void, Never>?
    private var directorySource: DispatchSourceFileSystemObject?
    private var onUpdate: (@MainActor (HostHealthAlert?, Bool) -> Void)?

    init(
        detector: SyspolicydCrashDetector = SyspolicydCrashDetector(),
        pollInterval: Duration = .seconds(30)
    ) {
        self.detector = detector
        self.pollInterval = pollInterval
    }

    func start(
        detector: SyspolicydCrashDetector? = nil,
        onUpdate: @escaping @MainActor (HostHealthAlert?, Bool) -> Void
    ) {
        stop()
        if let detector { self.detector = detector }
        self.onUpdate = onUpdate
        runEvaluation()
        startDirectoryWatcher()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                do { try await Task.sleep(for: self.pollInterval) } catch { return }
                guard !Task.isCancelled else { return }
                self.runEvaluation()
            }
        }
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
        directorySource?.cancel()
        directorySource = nil
        onUpdate = nil
    }

    /// Evaluates the detector once and updates the deduplication tracker.
    @discardableResult
    func evaluateNow(now: Date = Date()) -> (alert: HostHealthAlert?, shouldNotify: Bool) {
        let evaluated = detector.evaluate(now: now)
        let toNotify = tracker.update(with: evaluated)
        return (tracker.activeAlert, toNotify != nil)
    }

    private func runEvaluation() {
        let result = evaluateNow()
        onUpdate?(result.alert, result.shouldNotify)
    }

    private func startDirectoryWatcher() {
        let fd = open(detector.reportsDirectory.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .extend],
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                self?.runEvaluation()
            }
        }
        source.setCancelHandler {
            close(fd)
        }
        directorySource = source
        source.resume()
    }
}

@MainActor extension WorkspaceModel {
    func startHostHealthWatcher(detector: SyspolicydCrashDetector = SyspolicydCrashDetector()) {
        hostHealthWatcher.start(detector: detector) { [weak self] alert, shouldNotify in
            self?.handleHostHealthUpdate(alert: alert, shouldNotify: shouldNotify)
        }
    }

    func handleHostHealthUpdate(alert: HostHealthAlert?, shouldNotify: Bool) {
        let previous = hostHealthAlert
        hostHealthAlert = alert
        if dismissedHostHealthEventID != nil, dismissedHostHealthEventID != alert?.eventID { dismissedHostHealthEventID = nil }
        if let alert, shouldNotify {
            AppLog.lifecycle.error(
                "Host health alert: syspolicyd crashed \(alert.crashCount, privacy: .public) times in 1h; pausing new builds and test runs; last fixture: \(alert.lastFixture ?? "none", privacy: .public)"
            )
            postHostHealthNotification(alert)
        } else if previous != nil, alert == nil {
            AppLog.lifecycle.notice("Host health alert cleared: syspolicyd crash count dropped below threshold")
        }
    }

    private func postHostHealthNotification(_ alert: HostHealthAlert) {
        mobileRemote.postHostHealthPush(id: alert.eventID, crashes: alert.crashCount, fixture: alert.lastFixture)
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let content = UNMutableNotificationContent()
        content.title = alert.title()
        content.body = alert.body()
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: alert.eventID, content: content, trigger: nil),
            withCompletionHandler: nil
        )
    }
}
