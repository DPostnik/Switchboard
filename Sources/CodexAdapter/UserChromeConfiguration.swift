import Foundation
import ContextCore
import AgentContract

/// Launches only the bounded extension adapter with authority issued by the native app.
enum UserChromeConfiguration {
    static let server = SwitchboardMCPServers.userChrome

    static func allowed(enabled: Bool, permissions: AgentPermissionProfile, scheduled: Bool,
                        grant: AgentUserChromeGrant?) -> Bool {
        SwitchboardMCPServers.userChromeAllowed(enabled: enabled, permissions: permissions, scheduled: scheduled, grant: grant)
    }

    static func configuration(enabled: Bool, permissions: AgentPermissionProfile, scheduled: Bool,
                              resources: URL?, grant: AgentUserChromeGrant?) throws -> JSONValue {
        try SwitchboardMCPServers.codexUserChromeConfiguration(enabled: enabled, permissions: permissions,
                                                               scheduled: scheduled, resources: resources, grant: grant)
    }
}
