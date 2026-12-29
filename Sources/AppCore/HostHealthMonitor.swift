import Foundation

/// One `syspolicyd-*.ips` crash report found in `/Library/Logs/DiagnosticReports`.
public struct SyspolicydCrashReport: Sendable, Equatable {
    public var filename: String
    public var path: String
    public var modifiedAt: Date

    public init(filename: String, path: String, modifiedAt: Date) {
        self.filename = filename
        self.path = path
        self.modifiedAt = modifiedAt
    }
}

/// Active host health alert raised when `syspolicyd` enters a crash loop.
public struct HostHealthAlert: Sendable, Equatable {
    public var crashCount: Int
    public var threshold: Int
    public var windowSeconds: TimeInterval
    public var latestCrashAt: Date
    public var latestReportName: String
    public var lastFixture: String?

    public init(
        crashCount: Int,
        threshold: Int = SyspolicydCrashDetector.defaultThreshold,
        windowSeconds: TimeInterval = SyspolicydCrashDetector.defaultWindow,
        latestCrashAt: Date,
        latestReportName: String,
        lastFixture: String?
    ) {
        self.crashCount = crashCount
        self.threshold = threshold
        self.windowSeconds = windowSeconds
        self.latestCrashAt = latestCrashAt
        self.latestReportName = latestReportName
        self.lastFixture = lastFixture
    }

    public var eventID: String {
        "host-health:syspolicyd:\(Int(latestCrashAt.timeIntervalSince1970))"
    }

    public func title(language: AppLanguage = L10n.language) -> String {
        Self.localizedTitle(crashes: crashCount, language: language)
    }

    public func body(language: AppLanguage = L10n.language) -> String {
        Self.localizedBody(fixture: lastFixture, language: language)
    }

    public static func localizedTitle(crashes: Int, language: AppLanguage = L10n.language) -> String {
        L10n.text(
            "Сбой syspolicyd (\(crashes) за час)",
            "syspolicyd crash loop (\(crashes) in 1h)",
            language: language
        )
    }

    public static func localizedBody(fixture: String?, language: AppLanguage = L10n.language) -> String {
        if let fixture, !fixture.isEmpty {
            return L10n.text(
                "Новые сборки и тесты приостановлены. Последняя фикстура: \(fixture).",
                "New builds and test runs are paused. Last fixture: \(fixture).",
                language: language
            )
        }
        return L10n.text(
            "Новые сборки и тесты приостановлены. Последняя фикстура не записана.",
            "New builds and test runs are paused. No recent fixture recorded.",
            language: language
        )
    }
}

/// Scans `/Library/Logs/DiagnosticReports/syspolicyd-*.ips` to detect a crash loop before WindowServer freezes.
/// Read-only: never kills or restarts system processes.
public struct SyspolicydCrashDetector: Sendable {
    public static let defaultReportsDirectory = URL(fileURLWithPath: "/Library/Logs/DiagnosticReports", isDirectory: true)
    public static let defaultLastFixtureFile = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches/Switchboard/last-fixture.txt")
    public static let defaultThreshold = 3
    public static let defaultWindow: TimeInterval = 3600

    public let reportsDirectory: URL
    public let lastFixtureFile: URL
    public let threshold: Int
    public let window: TimeInterval

    public init(
        reportsDirectory: URL = defaultReportsDirectory,
        lastFixtureFile: URL = defaultLastFixtureFile,
        threshold: Int = defaultThreshold,
        window: TimeInterval = defaultWindow
    ) {
        self.reportsDirectory = reportsDirectory
        self.lastFixtureFile = lastFixtureFile
        self.threshold = max(1, threshold)
        self.window = max(1, window)
    }

    public static func matchesReportFilename(_ filename: String) -> Bool {
        filename.hasPrefix("syspolicyd-") && filename.hasSuffix(".ips")
    }

    /// Returns `syspolicyd-*.ips` crash reports modified within the rolling `window` ending at `now`, oldest first.
    public func recentCrashes(now: Date = Date()) -> [SyspolicydCrashReport] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey]
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: reportsDirectory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        let cutoff = now.addingTimeInterval(-window)
        var crashes: [SyspolicydCrashReport] = []
        for url in entries {
            let name = url.lastPathComponent
            guard Self.matchesReportFilename(name),
                  let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true,
                  let modifiedAt = values.contentModificationDate,
                  modifiedAt >= cutoff else {
                continue
            }
            crashes.append(SyspolicydCrashReport(filename: name, path: url.path, modifiedAt: modifiedAt))
        }
        return crashes.sorted {
            if $0.modifiedAt != $1.modifiedAt { return $0.modifiedAt < $1.modifiedAt }
            return $0.filename < $1.filename
        }
    }

    /// Reads and formats the last launched test fixture recorded by `Tests/Fixtures/fixture-launcher`.
    public func readLastFixture() -> String? {
        guard let data = try? Data(contentsOf: lastFixtureFile),
              data.count <= 4096,
              let raw = String(data: data, encoding: .utf8) else {
            return nil
        }
        return Self.formatFixtureDisplay(raw)
    }

    public static func formatFixtureDisplay(_ raw: String) -> String? {
        let cleaned = raw.unicodeScalars
            .filter { !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) }
            .map(String.init)
            .joined()
            .trimmingCharacters(in: .whitespaces)
        guard !cleaned.isEmpty else { return nil }
        let display: String
        if cleaned.hasPrefix("/") {
            let parts = cleaned.split(separator: "/").map(String.init)
            if parts.count >= 3, parts[parts.count - 2] == "MacOS" {
                display = parts.suffix(3).joined(separator: "/")
            } else if parts.count >= 2 {
                display = parts.suffix(2).joined(separator: "/")
            } else {
                display = cleaned
            }
        } else {
            display = cleaned
        }
        return display.count > 160 ? String(display.prefix(159)) + "…" : display
    }

    /// Evaluates whether the rolling crash count meets or exceeds `threshold`.
    public func evaluate(now: Date = Date()) -> HostHealthAlert? {
        let crashes = recentCrashes(now: now)
        guard crashes.count >= threshold, let latest = crashes.last else { return nil }
        return HostHealthAlert(
            crashCount: crashes.count,
            threshold: threshold,
            windowSeconds: window,
            latestCrashAt: latest.modifiedAt,
            latestReportName: latest.filename,
            lastFixture: readLastFixture()
        )
    }
}

/// Deduplicates host health notifications across repeated scans while an episode stays active.
public struct HostHealthAlertTracker: Sendable, Equatable {
    public private(set) var activeAlert: HostHealthAlert?
    private var notifiedEpisodeActive = false

    public init() {}

    /// Updates state with the latest evaluation. Returns the alert when a new notification should be sent.
    public mutating func update(with alert: HostHealthAlert?) -> HostHealthAlert? {
        guard let alert else {
            activeAlert = nil
            notifiedEpisodeActive = false
            return nil
        }
        activeAlert = alert
        if !notifiedEpisodeActive {
            notifiedEpisodeActive = true
            return alert
        }
        return nil
    }
}
