import AppKit
import AppCore
import AppTranscript
import SwiftUI

/// The release identity of the running app: the version from `scripts/app-version.py` (the release in `VERSION`
/// plus a patch step per commit) and the commit count that `scripts/build-app.sh` writes into the bundle,
/// with the build record left next to the binary.
struct AppVersion: Equatable {
    static let repository = "https://github.com/DPostnik/Switchboard"
    static let current = AppVersion(bundle: .main)

    let version: String
    let build: String
    let commit: String?
    let dirty: Bool
    let builtAt: Date?

    init(info: [String: Any], record: [String: Any]) {
        version = info["CFBundleShortVersionString"] as? String ?? "dev"
        build = (info["CFBundleVersion"] as? String) ?? (info["CFBundleVersion"] as? Int).map(String.init) ?? "0"
        commit = record["commit"] as? String
        dirty = record["dirty"] as? Bool ?? false
        builtAt = (record["builtAt"] as? String).flatMap(AppVersion.date)
    }

    init(bundle: Bundle) {
        var record: [String: Any] = [:]
        if let url = bundle.url(forResource: "build-info", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            record = object
        }
        self.init(info: bundle.infoDictionary ?? [:], record: record)
    }

    /// Reads the files directly: `Bundle` caches by path, and a staged bundle is replaced at the same path.
    init?(appBundle url: URL) {
        func contents(_ path: String) -> Data? { try? Data(contentsOf: url.appendingPathComponent(path)) }
        guard let plist = contents("Contents/Info.plist"),
              let info = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any] else { return nil }
        let record = contents("Contents/Resources/build-info.json").flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        self.init(info: info, record: record ?? [:])
    }

    /// The build staged beside the running bundle; it starts at the next restart.
    static func pending(for bundle: URL = Bundle.main.bundleURL) -> AppVersion? {
        guard AppRestartController.hasPendingBundle(for: bundle) else { return nil }
        return AppVersion(appBundle: AppRestartController.pendingBundleURL(for: bundle))
    }

    /// "1.0.0 (263)"
    var label: String { "\(version) (\(build))" }

    /// The commit, with "+" when the build has uncommitted changes.
    var commitLabel: String? { commit.map { dirty ? "\($0)+" : $0 } }

    /// "1.0.0 (263), 47b3984, Oct 31, 2026 at 3:28 PM"
    func summary(language: AppLanguage = L10n.language) -> String {
        [label, commitLabel, builtAt.map { AppVersion.formatted($0, language: language) }].compactMap { $0 }.joined(separator: ", ")
    }

    /// One line for bug reports: version, build, commit and build time.
    func report(language: AppLanguage = L10n.language) -> String { "\(AppIdentity.displayName) \(summary(language: language))" }

    /// What the web client shows as the Mac's version.
    var remote: RemoteAppVersion {
        RemoteAppVersion(label: label, commit: commitLabel, builtAt: builtAt.map { ISO8601DateFormatter().string(from: $0) })
    }

    static func formatted(_ date: Date, language: AppLanguage) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: language == .russian ? "ru_RU" : "en_US")
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    /// Parses the ISO 8601 stamp of `build-info.json` ("2026-10-31T14:28:20.323830+00:00"); the fraction
    /// may have more digits than Foundation accepts, so it is dropped first.
    static func date(_ stamp: String) -> Date? {
        let trimmed = stamp.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        return ISO8601DateFormatter().date(from: trimmed)
    }
}

/// Settings → Advanced → About: version, build and changelog, with a copy button for bug reports.
struct AboutSettings: View {
    var app = AppVersion.current
    @State private var copied = false

    var body: some View {
        AppSettingsCard(L10n.text("О приложении", "About")) {
            LabeledContent(L10n.text("Версия", "Version"), value: app.label)
            if let commit = app.commit {
                LabeledContent(L10n.text("Коммит", "Commit"), value: app.dirty
                               ? L10n.text("\(commit) с незакоммиченными изменениями", "\(commit) with uncommitted changes")
                               : commit)
            }
            if let builtAt = app.builtAt {
                LabeledContent(L10n.text("Собрано", "Built"), value: AppVersion.formatted(builtAt, language: L10n.language))
            }
            HStack(spacing: .ui(8)) {
                Button(L10n.text("История изменений", "Changelog")) {
                    NSWorkspace.shared.open(URL(string: "\(AppVersion.repository)/blob/main/CHANGELOG.md")!)
                }
                .buttonStyle(AppButtonStyle(compact: true))
                Button(copied ? L10n.text("Скопировано", "Copied") : L10n.text("Скопировать версию", "Copy version")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(app.report(), forType: .string)
                    copied = true
                    Task { try? await Task.sleep(for: .seconds(2)); copied = false }
                }
                .buttonStyle(AppButtonStyle(compact: true))
            }
            Text(L10n.text("Версия приложения и номер сборки (число коммитов) также видны в меню \(AppIdentity.displayName) → О программе.",
                           "The app version and build number (commit count) are also shown in \(AppIdentity.displayName) → About."))
                .font(.ui(.caption)).foregroundStyle(.secondary)
        }
    }
}

enum RunningBuildText {
    static func line(_ comparison: RunningBuild.Comparison, language: AppLanguage = L10n.language) -> String? {
        switch comparison {
        case .current: nil
        case .unknown: L10n.text("Сверка с main: неизвестно", "Compared with main: unknown", language: language)
        case .behind(let commits):
            L10n.text("Отстаёт от main, коммитов: \(commits.count)",
                      "Behind main by \(commits.count) commit\(commits.count == 1 ? "" : "s")", language: language)
        }
    }
    static func help(_ comparison: RunningBuild.Comparison, language: AppLanguage = L10n.language) -> String? {
        switch comparison {
        case .current: nil
        case .unknown:
            L10n.text("Сборка сделана с незакоммиченными изменениями, или git не нашёл её коммит.",
                      "The build has uncommitted changes, or git cannot find its commit.", language: language)
        case .behind:
            L10n.text("В main есть код приложения, которого нет в работающей сборке. Нужны сборка и перезапуск.",
                      "main has app code that the running build lacks. A build and a restart are needed.", language: language)
        }
    }
}

/// Bottom of the left column in both modes: the page icons with the running version. A line above them appears only while the
/// build lacks app code from `main` or a restart waits.
struct SidebarFooter<Pages: View>: View {
    @ObservedObject var restart: AppRestartController
    @ObservedObject var monitor: RunningBuildMonitor
    @ViewBuilder var pages: Pages
    @State private var pending: AppVersion?

    var body: some View {
        let app = AppVersion.current
        let next = pending.map { L10n.text("После перезапуска: \($0.summary())", "After restart: \($0.summary())") }
        let running = L10n.text("Работает \(app.report())", "Running \(app.report())")
        let main = monitor.comparison.flatMap { RunningBuildText.line($0) }
        let mainHelp = monitor.comparison.flatMap { RunningBuildText.help($0) }
        let help = [running, main, mainHelp, next].compactMap { $0 }.joined(separator: "\n")
        let behind = if case .behind = monitor.comparison { main } else { String?.none }
        let waiting = restart.requested ? next ?? L10n.text("Ждёт перезапуска", "Restart pending") : nil
        VStack(alignment: .leading, spacing: .ui(4)) {
            if let alert = waiting ?? behind {
                SettingsLink {
                    Text(alert).font(.ui(.caption2)).monospacedDigit().foregroundStyle(AppPalette.attention).lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(PointerButtonStyle(base: .plain)).help(help).padding(.horizontal, .ui(8))
            }
            HStack(spacing: .ui(2)) {
                pages
                Spacer(minLength: .ui(4))
                SettingsLink {
                    Text(app.label).font(.ui(.caption2)).monospacedDigit().foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PointerButtonStyle(base: .plain)).help(help)
                .accessibilityLabel([running, main, next].compactMap { $0 }.joined(separator: ". "))
            }
        }
        .task(id: restart.requested) {
            // Another chat can stage a newer build while the restart waits for idle chats.
            while restart.requested, !Task.isCancelled {
                pending = AppVersion.pending()
                try? await Task.sleep(for: .seconds(10))
            }
            if !restart.requested { pending = nil }
        }
    }
}
