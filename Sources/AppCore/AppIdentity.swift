/// The app's display names and stable identifiers: the same values as `app-identity.json`, as compile-time constants.
/// Display values may change with a rename. Stable identifiers name stored data, grants and running processes, so a new
/// value needs a migration.
public enum AppIdentity {
    // MARK: display
    public static let displayName = "Switchboard"
    public static let executableName = "Switchboard"
    public static let bundleName = "Switchboard.app"
    public static let webTitle = "Switchboard"
    public static let webShortName = "Switchboard"
    public static let extensionName = "Switchboard for Chrome"
    public static let extensionNameRu = "Switchboard для Chrome"
    public static let webDomain = "switchboard.daniilpostnik.com"

    // MARK: stableIds
    public static let swiftPackageName = "WorkspaceApp"
    public static let swiftProductName = "WorkspaceApp"
    public static let bundleID = "local.daniil.switchboard"
    public static let logSubsystem = "local.daniil.switchboard"
    public static let dataDirName = "Switchboard"
    /// Legacy alias: chats and other projects recorded paths under the pre-rename data folder, now a link to the current one.
    /// Remove when no stored path uses the old folder and the link is deleted.
    public static let legacyDataDirName = "Context Desk"
    public static let sandboxDirName = "Switchboard-sandbox"
    public static let cachesDirName = "Switchboard"
    /// Legacy alias: the pre-rename Chromium cache mirror is still found and deleted. Remove when no Mac has that folder.
    public static let legacyCachesDirName = "Context Desk"
    public static let logsDirName = "Switchboard"
    public static let worktreesDirName = ".switchboard/worktrees"
    public static let worktreeBranchPrefix = "switchboard/"
    public static let nativeMessagingHost = "local.daniil.switchboard.browser"
    public static let mcpPrefix = "switchboard"
    public static let envPrefix = "SWITCHBOARD"
    public static let keychainPrefix = "Switchboard"
    /// Legacy alias: the stored Supabase session lives under this service, and a new name would mean copying the secret.
    /// Remove when the session is stored under a new service after a sign-in or a migration.
    public static let mobileRemoteKeychainService = "ContextDesk.MobileRemote.v1"
    public static let restartNotification = "local.daniil.switchboard.restart-when-idle.v1"
    /// Legacy alias: builds from before Step 2 listen only to this name. Remove after Step 3 switches every sender to
    /// `restartNotification` and no such build runs.
    public static let legacyRestartNotification = "local.daniil.contextdesk.restart-when-idle.v1"
    /// Legacy alias: preferences are copied once from the pre-rename bundle id. Remove when no Mac still has to migrate.
    public static let legacyPreferencesDomain = "local.daniil.contextdesk"
    /// Legacy alias: existing Claude session records are stored in this folder. Remove when a migration moves them.
    public static let claudeSessionsDir = "contextdesk-sessions"
    public static let browserIpcPrefix = "switchboard-browser-"

    // MARK: derived
    public static let mcpBrowser = mcpPrefix + "_browser"
    public static let mcpUserChrome = mcpPrefix + "_user_chrome"
    public static let mcpChats = mcpPrefix + "_chats"
    public static let mcpMail = mcpPrefix + "_mail"
    public static let mcpMemory = mcpPrefix + "_memory"
    public static let mcpDiagnostics = mcpPrefix + "_diagnostics"
    /// Base name without a version: `KeychainItemRule.reserved` matches prefixes, so every version stays reserved.
    public static let keychainMailService = keychainPrefix + ".Mail"
    /// Base name without a version, like `keychainMailService`. The sender is retired; its key stays reserved.
    public static let keychainAPNsService = keychainPrefix + ".APNs"
    public static let keychainWebPushService = keychainPrefix + ".WebPush.v1"
    public static let keychainBrowserImportPolicyService = keychainPrefix + ".BrowserImportPolicy.v1"
    /// Base name without a version, like `keychainMailService`: the backup encryption key and the S3 credentials.
    public static let keychainBackupService = keychainPrefix + ".SQLiteBackup"
    /// The Mac's Direct Tailscale secrets: Web session hashes and the bridge keys.
    public static let keychainDirectRemoteService = keychainPrefix + ".DirectRemote.v1"
    /// The bridge key on the MacBook. Reserved here too: the bridge may run on a Mac with agents.
    public static let keychainBridgeService = keychainPrefix + ".Bridge.v1"
    public static let relaunchArgv0 = mcpPrefix + "-relaunch"
    public static let projectOrderUTType = bundleID + ".project-order"
    public static let chatOrderUTType = bundleID + ".chat-order"
    public static let sidebarRowUTType = bundleID + ".sidebar-row"
}
