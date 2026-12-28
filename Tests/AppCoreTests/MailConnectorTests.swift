import Foundation
import Testing
@testable import AppCore
import AgentContract

@Test func mailAccountPresetsAndSecurityReservations() {
    var config = MailAccountConfig()
    #expect(!config.isComplete)
    config.enabled = true
    config.email = "  Dev@Gmail.com "
    #expect(config.normalizedEmail == "dev@gmail.com")
    #expect(config.imapHost == "imap.gmail.com")
    #expect(config.smtpPort == 465)
    #expect(config.isComplete)

    config.applyPreset(.icloud)
    #expect(config.imapHost == "imap.mail.me.com")
    #expect(config.smtpPort == 587)

    // Keychain item reserved from project grants (invariant 11).
    let item = AgentPermissionProfile.KeychainItem(service: MailKeychain.service, account: "dev@gmail.com")
    #expect(KeychainItemRule.checked(item) == .failure(.reserved))

    // Project `.mcp.json` cannot shadow `switchboard_mail`.
    #expect(!ProjectMCPServers.isValidName(MailBroker.serverName))
}

@Test func mailBrokerGrantRevokeAndSocketProtocol() async throws {
    let dir = URL(fileURLWithPath: "/tmp/sbmail-test-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    // A grant only needs to know that a password is saved. Reading it for every chat would make macOS ask each time.
    let broker = MailBroker(root: dir, passwordLoader: { _ in
        Issue.record("a grant read the mail password")
        return nil
    }, passwordStored: { $0 == "dev@gmail.com" })
    let account = MailAccountConfig(enabled: true, preset: .gmail, email: "dev@gmail.com")
    await broker.configure(account: account)

    // No saved password -> no grant.
    await broker.configure(account: MailAccountConfig(enabled: true, preset: .gmail, email: "other@gmail.com"))
    #expect(try await broker.grant(chat: "chat-1", connectors: .read, scheduled: false) == nil)
    await broker.configure(account: account)

    // Connectors off -> no grant.
    #expect(try await broker.grant(chat: "chat-1", connectors: .off, scheduled: false) == nil)

    // Read-only / scheduled -> read-only grant.
    let roGrant = try #require(try await broker.grant(chat: "chat-ro", connectors: .read, scheduled: false))
    #expect(!roGrant.allowWrites)
    let schedGrant = try #require(try await broker.grant(chat: "chat-sched", connectors: .askWrites, scheduled: true))
    #expect(!schedGrant.allowWrites)

    // Interactive askWrites -> write-enabled grant, gated by writeApprover.
    let rwGrant = try #require(try await broker.grant(chat: "chat-rw", connectors: .askWrites, scheduled: false))
    #expect(rwGrant.allowWrites)
    await broker.setWriteApprover { req in req.subject == "Approved" }

    let script = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("MailRuntime/server.py")
    if FileManager.default.fileExists(atPath: script.path) {
        let args = MailBroker.serverArguments(resources: URL(fileURLWithPath: FileManager.default.currentDirectoryPath), grant: rwGrant)
        #expect(args?.contains("--allow-writes") == true)
    }

    // Revoke cleans up the active grant.
    await broker.revoke(chat: "chat-rw")
    await broker.shutdown()
}
