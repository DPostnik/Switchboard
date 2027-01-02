import XCTest
@testable import AppCore
@testable import AppUI

final class SettingsSearchTests: XCTestCase {
    func testNormalizeFoldsYoAndTrimsWhitespace() {
        XCTAssertEqual(SettingsSearch.normalize("  Разрешённые Домены  "), "разрешенные домены")
        XCTAssertEqual(SettingsSearch.tokens("  .env, папки / cookie "), [".env", "папки", "cookie"])
    }

    func testCatalogsHaveUniqueIDs() {
        let appEntries = AppSettingsCatalog.entries()
        XCTAssertEqual(Set(appEntries.map(\.id)).count, appEntries.count)

        let projectEntries = ProjectSettingsCatalog.entries()
        XCTAssertEqual(Set(projectEntries.map(\.id)).count, projectEntries.count)
    }

    func testAppSettingsSearchFindsSoundFoldersPhoneAndCrossWindowHints() {
        let entries = AppSettingsCatalog.entries()

        let notificationsRU = SettingsSearch.match(entries, query: "уведомления")
        XCTAssertEqual(notificationsRU.local.first?.target, AppSettingsTarget(tab: .notifications, anchor: "notifications.macos"))

        let notificationsEN = SettingsSearch.match(entries, query: "notifications")
        XCTAssertEqual(notificationsEN.local.first?.target, AppSettingsTarget(tab: .notifications, anchor: "notifications.macos"))

        let folders = SettingsSearch.match(entries, query: "папки")
        XCTAssertEqual(folders.local.first?.target, AppSettingsTarget(tab: .advanced, advancedPanel: .folders, anchor: "advanced.folders"))

        let backlogRU = SettingsSearch.match(entries, query: "бэклог")
        XCTAssertEqual(backlogRU.local.first?.target, AppSettingsTarget(tab: .advanced, advancedPanel: .backlog, anchor: "advanced.backlog"))

        let backlogEN = SettingsSearch.match(entries, query: "superwiki")
        XCTAssertEqual(backlogEN.local.first?.target, AppSettingsTarget(tab: .advanced, advancedPanel: .backlog, anchor: "advanced.backlog"))

        let phone = SettingsSearch.match(entries, query: "телефон")
        XCTAssertEqual(phone.local.first?.target, AppSettingsTarget(tab: .advanced, advancedPanel: .mobile, anchor: "advanced.mobile"))

        let about = SettingsSearch.match(entries, query: "версия")
        XCTAssertTrue(about.local.contains { $0.target == AppSettingsTarget(tab: .advanced, advancedPanel: .system, anchor: "advanced.about") })

        let processes = SettingsSearch.match(entries, query: "процессы")
        XCTAssertEqual(processes.local.first?.target, AppSettingsTarget(tab: .advanced, advancedPanel: .system, anchor: "advanced.processes"))

        let keychain = SettingsSearch.match(entries, query: "keychain")
        XCTAssertTrue(keychain.local.isEmpty)
        XCTAssertEqual(keychain.otherWindow.first?.id, "project.sandbox")

        let cookie = SettingsSearch.match(entries, query: "cookie")
        XCTAssertEqual(cookie.otherWindow.first?.id, "project.cookies")
    }

    func testSemanticMemoryHasNoAppSettingsPanelAndIsFoundInTheProject() {
        for query in ["память", "funes"] {
            let app = SettingsSearch.match(AppSettingsCatalog.entries(), query: query)
            XCTAssertTrue(app.local.isEmpty)
            XCTAssertEqual(app.otherWindow.first?.id, "project.memory")
            XCTAssertEqual(SettingsSearch.match(ProjectSettingsCatalog.entries(), query: query).local.first?.target,
                           ProjectSettingsTarget(pane: .advanced, anchor: "mcp.memory"))
        }
    }

    func testProjectSettingsSearchExpandsFoldersAndExpertSandbox() {
        let entries = ProjectSettingsCatalog.entries()

        let cookies = SettingsSearch.match(entries, query: "cookie")
        XCTAssertEqual(cookies.local.first?.target, ProjectSettingsTarget(pane: .browser, anchor: "browser.cookies"))

        let folders = SettingsSearch.match(entries, query: "папки")
        XCTAssertEqual(folders.local.first?.target, ProjectSettingsTarget(pane: .roles, anchor: "roles.folders", expandFolders: true))

        let keychain = SettingsSearch.match(entries, query: "keychain")
        XCTAssertEqual(keychain.local.first?.target, ProjectSettingsTarget(pane: .sandbox, anchor: "sandbox.keychain", expandExpertSandbox: true))

        let proxy = SettingsSearch.match(entries, query: "фантомный")
        XCTAssertEqual(proxy.local.first?.target, ProjectSettingsTarget(pane: .sandbox, anchor: "sandbox.proxy", expandExpertSandbox: true))

        let ssh = SettingsSearch.match(entries, query: "ssh")
        XCTAssertEqual(ssh.local.first?.target, ProjectSettingsTarget(pane: .sandbox, anchor: "sandbox.ssh", expandExpertSandbox: true))

        let domains = SettingsSearch.match(entries, query: "домены")
        XCTAssertTrue(domains.local.contains { $0.target == ProjectSettingsTarget(pane: .sandbox, anchor: "sandbox.domains", expandExpertSandbox: true) })

        let commands = SettingsSearch.match(entries, query: "вне песочницы")
        XCTAssertEqual(commands.local.first?.target, ProjectSettingsTarget(pane: .sandbox, anchor: "sandbox.commands", expandExpertSandbox: true))

        let mcp = SettingsSearch.match(entries, query: "mcp")
        XCTAssertEqual(mcp.local.first?.target, ProjectSettingsTarget(pane: .advanced, anchor: "mcp.servers"))

        let notifications = SettingsSearch.match(entries, query: "уведомления")
        XCTAssertTrue(notifications.local.isEmpty)
        XCTAssertEqual(notifications.otherWindow.first?.id, "app.notifications")
    }

    func testProjectSandboxMetricsCountAndBadges() {
        let count = ProjectSandboxMetrics.expertRuleCount(
            commandsText: "zsh scripts/build-app.sh\n\n   \nswift test\n",
            keychainCount: 2,
            proxyCount: 1,
            sshCount: 1,
            domainsText: "github.com\n  \n*.npmjs.org"
        )
        XCTAssertEqual(count, 8)

        XCTAssertEqual(ProjectSandboxMetrics.expertRulesBadge(0, language: .russian), "Нет правил")
        XCTAssertEqual(ProjectSandboxMetrics.expertRulesBadge(1, language: .russian), "1 правило")
        XCTAssertEqual(ProjectSandboxMetrics.expertRulesBadge(3, language: .russian), "3 правила")
        XCTAssertEqual(ProjectSandboxMetrics.expertRulesBadge(5, language: .russian), "5 правил")
        XCTAssertEqual(ProjectSandboxMetrics.expertRulesBadge(11, language: .russian), "11 правил")
        XCTAssertEqual(ProjectSandboxMetrics.expertRulesBadge(21, language: .russian), "21 правило")

        XCTAssertEqual(ProjectSandboxMetrics.expertRulesBadge(0, language: .english), "No rules")
        XCTAssertEqual(ProjectSandboxMetrics.expertRulesBadge(1, language: .english), "1 rule")
        XCTAssertEqual(ProjectSandboxMetrics.expertRulesBadge(4, language: .english), "4 rules")
    }
}
