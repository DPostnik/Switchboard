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

@Test func mailBrokerKeychainPromptNeverBlocksGrantsForOtherChats() async throws {
    let dir = URL(fileURLWithPath: "/tmp/sbmail-nonblock-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    final class Probe: @unchecked Sendable {
        let promptOpened = DispatchSemaphore(value: 0)
        let releasePrompt = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var loaderOnMainThread = true
        var storedOnMainThread = true
    }
    let probe = Probe()

    let broker = MailBroker(
        root: dir,
        passwordLoader: { _ in
            probe.lock.withLock { probe.loaderOnMainThread = Thread.isMainThread }
            probe.promptOpened.signal()
            _ = probe.releasePrompt.wait(timeout: .now() + 10)
            return "app-password-secret"
        },
        passwordStored: { email in
            probe.lock.withLock { probe.storedOnMainThread = Thread.isMainThread }
            return email == "dev@gmail.com"
        }
    )
    await broker.configure(account: MailAccountConfig(enabled: true, preset: .gmail, email: "dev@gmail.com"))
    let initialGrant = try #require(try await broker.grant(chat: "mail-chat", connectors: .read, scheduled: false))
    let token = try String(contentsOf: initialGrant.capabilityFile, encoding: .utf8)
    let socketPath = await broker.socketURL.path

    // Connect a client requesting credentials so MailBroker enters the blocking Keychain read.
    let responseTask = Task.detached { () -> Bool in
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: 104) { _ = strlcpy($0, socketPath, 104) }
        }
        let len = socklen_t(MemoryLayout<sa_family_t>.size + socketPath.utf8.count + 1)
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, len) }
        }
        guard connected == 0 else { return false }
        let req = try! JSONSerialization.data(withJSONObject: ["op": "credentials", "token": token])
        var n = UInt32(req.count).littleEndian
        var frame = Data(bytes: &n, count: 4); frame.append(req)
        _ = frame.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, frame.count) }
        var header = Data(count: 4)
        let hRead = header.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, 4) }
        guard hRead == 4 else { return false }
        let bodyLen = Int(header.withUnsafeBytes { $0.load(as: UInt32.self).littleEndian })
        var body = Data(count: bodyLen)
        var offset = 0
        while offset < bodyLen {
            let r = body.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!.advanced(by: offset), bodyLen - offset) }
            guard r > 0 else { return false }
            offset += r
        }
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        return json?["ok"] as? Bool == true
    }

    // Wait until the simulated Keychain prompt is actively blocking.
    let promptOpened: DispatchTimeoutResult = await withCheckedContinuation { continuation in
        DispatchQueue.global().async {
            continuation.resume(returning: probe.promptOpened.wait(timeout: .now() + 5))
        }
    }
    #expect(promptOpened == .success)

    // While the Keychain prompt is still open, another chat (e.g. Coordinator) must obtain a grant immediately.
    let otherGrant = try await broker.grant(chat: "coordinator-chat", connectors: .read, scheduled: false)
    #expect(otherGrant != nil)

    // Release the simulated Keychain prompt and confirm the original request completes cleanly.
    probe.releasePrompt.signal()
    let ok = await responseTask.value
    #expect(ok)
    #expect(probe.lock.withLock { !probe.loaderOnMainThread && !probe.storedOnMainThread })

    await broker.shutdown()
}
