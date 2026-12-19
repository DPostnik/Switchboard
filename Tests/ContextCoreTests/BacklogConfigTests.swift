import Foundation
import Testing
import AgentContract
@testable import ContextCore

@Test func backlogHubValidationRejectsUnsafeRootsAndEscapingPaths() throws {
    let home = "/Users/tester"
    let dataRoots = [home + "/Library/Application Support/Switchboard"]

    // Valid hub with relative backlog file and inbox folder
    let valid = BacklogHubConfig(hubPath: "~/wiki-hub/", backlogFile: "wiki/backlog.md", inboxFolder: "inbox")
    guard case .success(let normalized) = BacklogHub.validate(valid, home: home, dataRoots: dataRoots) else {
        Issue.record("Expected valid hub config to succeed")
        return
    }
    #expect(normalized.hubPath == "/Users/tester/wiki-hub")
    #expect(normalized.backlogFile == "wiki/backlog.md")
    #expect(normalized.inboxFolder == "inbox")

    // Blank inbox normalizes to nil (direct mode)
    let blankInbox = BacklogHubConfig(hubPath: "/Users/tester/wiki-hub", backlogFile: "BACKLOG.md", inboxFolder: "   ")
    if case .success(let direct) = BacklogHub.validate(blankInbox, home: home, dataRoots: dataRoots) {
        #expect(direct.inboxFolder == nil)
    } else {
        Issue.record("Expected blank inbox to normalize to nil")
    }

    // Refused hub paths
    for badHub in ["relative/path", home, home + "/Library/Application Support/Switchboard/sub"] {
        let result = BacklogHub.validate(.init(hubPath: badHub, backlogFile: "BACKLOG.md"), home: home, dataRoots: dataRoots)
        guard case .failure(.hubPath) = result else {
            Issue.record("Expected hub path refusal for \(badHub)")
            return
        }
    }

    // Refused relative backlog files
    for badFile in ["", "/etc/passwd", "../secret.md", "wiki/../backlog.md", ".git/config.md", ".env.md", "notes/file.sh", "wiki\\backlog.md"] {
        let result = BacklogHub.validate(.init(hubPath: "/Users/tester/wiki-hub", backlogFile: badFile), home: home, dataRoots: dataRoots)
        #expect(result == .failure(.invalidBacklogFile), "Expected invalidBacklogFile for \(badFile)")
    }

    // Refused inbox folders
    for badInbox in ["/tmp/inbox", "../inbox", ".git", "inbox\\sub", ".env"] {
        let result = BacklogHub.validate(.init(hubPath: "/Users/tester/wiki-hub", backlogFile: "BACKLOG.md", inboxFolder: badInbox),
                                         home: home, dataRoots: dataRoots)
        #expect(result == .failure(.invalidInboxFolder), "Expected invalidInboxFolder for \(badInbox)")
    }
}

@Test func backlogHubDetectsWikiAndFallbackDefaults() throws {
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent("backlog-detect-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temp) }

    // Empty hub defaults to BACKLOG.md and no inbox
    let empty = BacklogHub.detectDefaults(for: temp.path)
    #expect(empty.backlogFile == "BACKLOG.md")
    #expect(empty.inboxFolder == nil)

    // Hub with wiki/backlog.md and inbox/ detects both
    try FileManager.default.createDirectory(at: temp.appendingPathComponent("wiki"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: temp.appendingPathComponent("inbox"), withIntermediateDirectories: true)
    try Data("# Backlog\n".utf8).write(to: temp.appendingPathComponent("wiki/backlog.md"))

    let wiki = BacklogHub.detectDefaults(for: temp.path)
    #expect(wiki.backlogFile == "wiki/backlog.md")
    #expect(wiki.inboxFolder == "inbox")
}

@Test func backlogRoleWriteGateAndCapabilitiesRoundTrip() throws {
    let reader = AgentPermissionProfile(filesystem: .readOnly, network: true, webSearch: false, shell: .off,
                                        browser: .off, connectors: .off, approvals: .never)
    let editor = AgentPermissionProfile.workspace()
    let developer = AgentPermissionProfile(filesystem: .project(extraRoots: []), network: true, webSearch: true, shell: .on,
                                           browser: .app, connectors: .off, approvals: .ask)
    let op = AgentPermissionProfile.unrestricted

    #expect(BacklogHub.allowsWrites(reader) == false)
    #expect(BacklogHub.allowsWrites(editor) == true)
    #expect(BacklogHub.allowsWrites(developer) == true)
    #expect(BacklogHub.allowsWrites(op) == true)

    let hub = BacklogHubConfig(hubPath: "/Users/tester/wiki", backlogFile: "wiki/backlog.md", inboxFolder: "inbox")
    let roArgs = ChatDirectory.serverArguments(
        script: "/s.py", snapshot: nil, chat: "c1",
        backlog: .init(projectPath: "/Users/tester/app", projectName: "app", hub: hub, allowWrites: false)
    )
    let roCaps = ChatDirectory.Capabilities.from(serverArguments: roArgs)
    #expect(roCaps.backlogRead == true)
    #expect(roCaps.backlogWrite == false)

    let rwArgs = ChatDirectory.serverArguments(
        script: "/s.py", snapshot: nil, chat: "c1",
        backlog: .init(projectPath: "/Users/tester/app", projectName: "app", hub: hub, allowWrites: true)
    )
    let rwCaps = ChatDirectory.Capabilities.from(serverArguments: rwArgs)
    #expect(rwCaps.backlogRead == true)
    #expect(rwCaps.backlogWrite == true)
    #expect(rwArgs.contains("--backlog-hub"))
    #expect(rwArgs.contains("--backlog-hub-inbox"))
    #expect(rwArgs.contains("--backlog-allow-writes"))

    // SavedState JSON round-trip preserves backlogHub and remains backward-compatible when omitted
    var state = SavedState()
    state.backlogHub = hub
    let encoded = try JSONEncoder().encode(state)
    let decoded = try JSONDecoder().decode(SavedState.self, from: encoded)
    #expect(decoded.backlogHub == hub)
}
