import Foundation
import ContextCore
import AgentContract

/// Launches only the bounded extension adapter with authority issued by the native app.
enum UserChromeConfiguration {
    static let server = "switchboard_user_chrome"

    static func allowed(enabled: Bool, permissions: AgentPermissionProfile, scheduled: Bool,
                        grant: AgentUserChromeGrant?) -> Bool {
        enabled && permissions.effective.browser == .appAndUserChrome && !scheduled && grant != nil
    }

    static func configuration(enabled: Bool, permissions: AgentPermissionProfile, scheduled: Bool,
                              resources: URL?, grant: AgentUserChromeGrant?) throws -> JSONValue {
        var entry: [String: JSONValue] = ["command": .string("/usr/bin/false"), "args": .array([]),
                                         "enabled": .bool(false), "required": .bool(false)]
        if allowed(enabled: enabled, permissions: permissions, scheduled: scheduled, grant: grant), let grant {
            guard let resources,
                  FileManager.default.fileExists(atPath: resources.appendingPathComponent("UserChromeRuntime/server.py").path) else {
                throw ClientFailure(L10n.text("Компонент расширения Chrome отсутствует в сборке приложения.",
                                             "The Chrome extension component is missing from this app build."))
            }
            guard !grant.chatID.isEmpty, UUID(uuidString: grant.profileID) != nil,
                  grant.stateDirectory.isFileURL, grant.capabilityFile.isFileURL,
                  grant.capabilityFile.standardizedFileURL.path.hasPrefix(grant.stateDirectory.standardizedFileURL.path + "/") else {
                throw ClientFailure(L10n.text("Разрешение расширения Chrome недействительно. Подключи профиль заново.",
                                             "The Chrome extension grant is invalid. Connect the profile again."))
            }
            entry["command"] = .string("/usr/bin/python3")
            entry["args"] = .array(["-I", resources.appendingPathComponent("UserChromeRuntime/server.py").path,
                                    "mcp", "--state-dir", grant.stateDirectory.path, "--chat-id", grant.chatID,
                                    "--profile-id", grant.profileID, "--capability-file", grant.capabilityFile.path].map(JSONValue.string))
            entry["enabled"] = .bool(true)
            entry["required"] = .bool(true)
            entry["startup_timeout_sec"] = .number(30)
            entry["tool_timeout_sec"] = .number(90)
        }
        return .object(["mcp_servers.\(server)": .object(entry)])
    }

    static let instructions = """
    The switchboard_user_chrome tools control the user's regular Google Chrome through the paired Switchboard extension, with its current tabs and site sign-ins.
    When asked to use the user's Chrome, use these tools. Otherwise start with switchboard_browser and switch to the user's Chrome if sign-in import fails or the site blocks the isolated browser.
    Chrome must be running and the Switchboard extension must be connected to the paired profile. Report the specific setup or connection blocker. Do not restart Chrome, change its profile, copy credentials, or retry actions with uncertain outcomes.
    List tabs first. Create a new tab for your task unless the user requested an existing tab. Close only tabs you created; never close the browser or unrelated tabs. Browser access does not authorize sending messages, purchases, or other external commitments.
    Read or screenshot before input and pass the exact expectedURL and documentToken. Omit actionId on ordinary steps (the server generates a UUID); after an unknown outcome, observe the tab (read/find/screenshot/verify) before the next mutation. Prefer DOM (find by label words, read with mode="controls"|"text" and controlsOffset/textOffset pagination, or mode="full" for full text) and ref/set_value actions before screenshots; ref actions scroll automatically. Fill multiple independent fields in one call via input action="batch" with steps (up to 15 ref steps), and use options returned by input on custom comboboxes. read and find return element refs and form state (values, checked, required, errors, alerts). screenshot shows the page and clip zooms into a region. Click (click, double_click, triple_click, right_click) by ref or by x,y in pixels of the latest screenshot; after a scroll or navigation take a new screenshot. type goes into the field at ref or the focused field; key accepts modifiers such as cmd+a or shift+Tab; set_value sets selects and checkboxes; scroll works at a ref, at x,y or at the centre. For file uploads, never click a file field or upload button directly; call switchboard_user_chrome_upload with project-local paths, expectedURL, documentToken, and either the ref of the file field, label, or upload button (e.g. "Upload resume") or x,y of the latest screenshot, then confirm the uploaded file name on the page. Pass waitSeconds to read or screenshot for a loading page. Use frameId from read.frames for elements inside a frame.
    """
}
