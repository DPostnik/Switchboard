import CryptoKit
import Foundation
import Testing
import TestSupport
import AgentContract
@testable import AppCore

private typealias Target = AgentPermissionProfile.SSHTarget
private func target(_ host: String = "a.example.com", user: String = "deploy", key: String = "key_a", port: Int? = nil) -> Target {
    Target(host: host, user: user, keyName: key, port: port)
}
private func rejection(_ target: Target) -> SSHTargetRule.Rejection? {
    if case .failure(let reason) = SSHTargetRule.checked(target) { reason } else { nil }
}
private func reason(_ result: Result<String, SSHTargetSkipReason>) -> SSHTargetSkipReason? {
    if case .failure(let reason) = result { reason } else { nil }
}
private func opensshKey(cipher: String) -> String {
    let data = Data(Array("openssh-key-v1\0".utf8) + [0, 0, 0, UInt8(cipher.utf8.count)] + Array(cipher.utf8) + [UInt8](repeating: 7, count: 64))
    return "-----BEGIN OPENSSH PRIVATE KEY-----\n" + data.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed]) + "\n-----END OPENSSH PRIVATE KEY-----\n"
}
/// A temporary home with an empty `.ssh`.
private func withHome(_ body: (_ home: URL, _ ssh: URL) throws -> Void) throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), ssh = home.appendingPathComponent(".ssh")
    try FileManager.default.createDirectory(at: ssh, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: home) }
    try body(home, ssh)
}

@Test(.tags(.critical)) func sshTargetsAreNormalizedAndUnsafeOnesRefused() throws {
    #expect(try SSHTargetRule.checked(target(" Mac.Tail1234.TS.net ", user: "Deploy", port: 22)).get() == target("mac.tail1234.ts.net", user: "Deploy"))
    for host in ["mac-mini", "10.0.0.7", "a.example.com"] { #expect(rejection(target(host)) == nil, "\(host)") }
    for host in ["", "-oProxyCommand=x", "a b", "u@a", "a:22", "a/b", "a..b", "a.", "a-.b", "::1", "127.1", "256.1.1.1", "010.0.0.1", "a\nb", "хост", "a_b",
                 String(repeating: "a.", count: 127) + "a"] {
        #expect(rejection(target(host)) == .host, "\(host)")
    }
    for user in ["", "-l", "a b", "a@b", "a$b", "a\nb", String(repeating: "a", count: 65)] { #expect(rejection(target(user: user)) == .user, "\(user)") }
    for port in [0, -1, 65536] { #expect(rejection(target(port: port)) == .port, "\(port)") }
    for key in ["", ".hidden", "-i", "a/b", "../id", "a..b", "a b", "a\"b", "a\nb", "a%h"] { #expect(rejection(target(key: key)) == .keyName, "\(key)") }
    // APFS ignores case, so the reserved names do too.
    for key in ["config", "CONFIG", "Known_Hosts", "known_hosts.old", "authorized_keys", "authorized_keys2", "environment", "rc", "id_ed25519.pub", "Key.PUB"] {
        #expect(rejection(target(key: key)) == .reservedKeyName, "\(key)")
    }
    for reason in [SSHTargetRule.Rejection.host, .user, .port, .keyName, .reservedKeyName, .duplicate, .limit] {
        #expect(reason.message(language: .russian) != reason.message(language: .english))
    }
}

@Test func sshTargetsAreUniquePerUserAndHostAndLimited() throws {
    let first = target()
    for same in [first, target("A.example.com", key: "key_b"), target(port: 2222)] {
        #expect(SSHTargetRule.adding(same, to: [first]) == .failure(.duplicate))
    }
    #expect(try SSHTargetRule.adding(target(user: "root"), to: [first]).get().count == 2)
    #expect(SSHTargetRule.usable([first, target(key: "key_b"), target(key: "config"), target(user: "root")]) == [first, target(user: "root")])
    let full = (0..<20).map { target("h\($0).example.com") }
    #expect(SSHTargetRule.usable(full).count == SSHTargetRule.maximumPerProject && SSHTargetRule.maximumPerProject == 16)
    #expect(SSHTargetRule.adding(target("new.example.com"), to: Array(full.prefix(16))) == .failure(.limit))
}

@Test func sshPredicatesKeepEnablingOnTheMac() {
    let targets = [target(port: 2222), target("10.0.0.7", user: "root", key: "secret_name")]
    #expect(SSHTargetRule.remoteSummary(targets) == ["deploy@a.example.com:2222", "root@10.0.0.7"])
    #expect(RoleAddOn.allCases.filter(SSHTargetRule.canEnableFromRemote) == [.mail, .userChrome, .ssh])
    #expect(RoleAddOn.allCases.filter(SSHTargetRule.canEnableProjectDefaultFromRemote) == [.mail, .userChrome])
    #expect(SSHTargetRule.allowsRemoteProposalApproval(adding: []) && SSHTargetRule.allowsRemoteProposalApproval(adding: targets))
    let eligible = AgentRoleID.order.filter { SSHTargetRule.isAddOnEligible(role: AgentRoleCatalog.preset($0), usesExternalBoundary: true, targets: targets) }
    #expect(eligible == [AgentRoleID.developer, AgentRoleID.routineOperator])
    let developer = AgentRoleCatalog.preset(AgentRoleID.developer)
    #expect(!SSHTargetRule.isAddOnEligible(role: developer, usesExternalBoundary: false, targets: targets))
    #expect(!SSHTargetRule.isAddOnEligible(role: developer, usesExternalBoundary: true, targets: []))
    for role in AgentRoleCatalog.internalRoles { #expect(!SSHTargetRule.isAddOnEligible(role: role, usesExternalBoundary: true, targets: targets), "\(role.id)") }
    #expect(SSHTargetRule.agentInstructions(targets: []) == nil)
    let text = SSHTargetRule.agentInstructions(targets: targets) ?? ""
    #expect(text.contains("`deploy@a.example.com`, `root@10.0.0.7`") && !text.contains("secret_name") && !text.contains("key_a"))
}

@Test func sshGrantOriginsFollowTheExactTarget() {
    var before = Project(path: "/tmp/ssh-origins"); before.sshTargets = [target(), target(user: "root")]
    before.reconcileGrantOrigins(previous: Project(path: before.path), source: "settings")
    let key = GrantOrigin.sshTargetKey(target())
    #expect(before.grantOrigins?[key]?.source == "settings" && before.grantOrigins?.count == 2)
    var after = before; after.sshTargets = [target(key: "key_b")]
    after.reconcileGrantOrigins(previous: before, source: "proposal")
    #expect(after.grantOrigins?.count == 1 && after.grantOrigins?[key]?.source == "proposal")
}

@Test(.tags(.critical)) func sshKeyMustBeAPlainPrivateKeyInsideTheFolder() throws {
    try withHome { home, ssh in
        func check(_ key: String) -> Result<String, SSHTargetSkipReason> { SSHTargetRule.resolvedKeyFile(target(key: key), home: home) }
        func write(_ name: String, _ text: String) throws { try Data(text.utf8).write(to: ssh.appendingPathComponent(name)) }
        try write("open", opensshKey(cipher: "none"))
        try write("locked", opensshKey(cipher: "aes256-ctr"))
        try write("pem", "-----BEGIN RSA PRIVATE KEY-----\nMIIE\n-----END RSA PRIVATE KEY-----\n")
        try write("pem_locked", "-----BEGIN RSA PRIVATE KEY-----\nProc-Type: 4,ENCRYPTED\nDEK-Info: AES-128-CBC,00\n\nMIIE\n")
        try write("pkcs8_locked", "-----BEGIN ENCRYPTED PRIVATE KEY-----\nMIIE\n")
        try write("notes", "password: hunter2\n")
        try write("broken", "-----BEGIN OPENSSH PRIVATE KEY-----\nAAAA\n")
        try FileManager.default.createDirectory(at: ssh.appendingPathComponent("folder"), withIntermediateDirectories: true)
        let outside = home.appendingPathComponent("outside"); try Data(opensshKey(cipher: "none").utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: ssh.appendingPathComponent("link_out"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: ssh.appendingPathComponent("link_in"), withDestinationURL: ssh.appendingPathComponent("open"))
        let open = ExternalSandboxPlanner.canonical(ssh.path) + "/open"
        #expect(try check("open").get() == open && check("link_in").get() == open)
        #expect(reason(check("pem")) == nil)
        for key in ["locked", "pem_locked", "pkcs8_locked"] { #expect(reason(check(key)) == .keyEncrypted, "\(key)") }
        for key in ["notes", "broken", "folder"] { #expect(reason(check(key)) == .keyNotRegular, "\(key)") }
        #expect(reason(check("absent")) == .keyMissing && reason(check("link_out")) == .keyOutsideSSH && reason(check("../outside")) == .keyOutsideSSH)
    }
}

@Test(.tags(.critical)) func knownHostsLookupMatchesLikeSSH() throws {
    let salt = Data("0123456789abcdefghij".utf8)
    let hash = Data(HMAC<Insecure.SHA1>.authenticationCode(for: Data("a.example.com".utf8), using: SymmetricKey(data: salt)))
    let hashed = "|1|\(salt.base64EncodedString())|\(hash.base64EncodedString()) ssh-ed25519 HASHED"
    func lines(_ target: Target, _ text: String) -> String? { try? SSHTargetRule.knownHosts(target, in: text).get() }
    let other = "# a.example.com ssh-ed25519 COMMENT\nxa.example.com ssh-ed25519 X\na.example.com.evil ssh-ed25519 Y\n"
    #expect(lines(target(), other) == nil)
    #expect(lines(target(), other + hashed) == hashed + "\n" && lines(target("b.example.com"), hashed) == nil)
    #expect(lines(target(), "b,A.example.com,10.0.0.1 ssh-rsa K") == "b,A.example.com,10.0.0.1 ssh-rsa K\n")
    #expect(lines(target(), "*.example.com ssh-rsa K") != nil && lines(target(), "*.example.com,!a.example.com ssh-rsa K") == nil && lines(target(), "axexample.com ssh-rsa K") == nil)
    #expect(lines(target(), "@cert-authority *.example.com ssh-rsa CA") != nil)
    // A revoked key travels along but trusts nothing by itself.
    #expect(lines(target(), "@revoked * ssh-rsa BAD") == nil)
    #expect(lines(target(), "@revoked * ssh-rsa BAD\na.example.com ssh-rsa K") == "@revoked * ssh-rsa BAD\na.example.com ssh-rsa K\n")
    #expect(lines(target(), "[a.example.com]:2222 ssh-rsa P") == nil && lines(target(port: 2222), "[a.example.com]:2222 ssh-rsa P") != nil)
    #expect(lines(target(port: 2222), "a.example.com ssh-rsa K") != nil && lines(target(port: 2222), "[a.example.com]:23 ssh-rsa P") == nil)
}

@Test func knownHostsAreReadAgainOnlyAfterTheFileChanges() throws {
    try withHome { home, ssh in
        let file = ssh.appendingPathComponent("known_hosts"), stamp = Date(timeIntervalSince1970: 1_000_000)
        #expect(reason(SSHTargetRule.knownHosts(target(), home: home)) == .knownHostsFileMissing)
        func write(_ text: String, modified: Date) throws {
            // In place: an atomic write would also change the inode.
            try Data(text.utf8).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        }
        try write("a.example.com ssh-rsa ONE\n", modified: stamp)
        #expect(try SSHTargetRule.knownHosts(target(), home: home).get() == "a.example.com ssh-rsa ONE\n")
        #expect(reason(SSHTargetRule.knownHosts(target("b.example.com"), home: home)) == .knownHostsHostMissing)
        try write("a.example.com ssh-rsa TWO\n", modified: stamp)
        #expect(try SSHTargetRule.knownHosts(target(), home: home).get() == "a.example.com ssh-rsa ONE\n")
        try write("b.example.com ssh-rsa TWO\n", modified: stamp.addingTimeInterval(1))
        #expect(reason(SSHTargetRule.knownHosts(target(), home: home)) == .knownHostsHostMissing)
        #expect(try SSHTargetRule.knownHosts(target("b.example.com"), home: home).get() == "b.example.com ssh-rsa TWO\n")

        try Data(opensshKey(cipher: "none").utf8).write(to: ssh.appendingPathComponent("key_a"))
        #expect(SSHTargetHostStatus(target("b.example.com"), home: home).isReady)
        let status = SSHTargetHostStatus(target(key: "absent"), home: home)
        #expect(status.keyIssue == .keyMissing && status.hostIssue == .knownHostsHostMissing && !status.isReady)
    }
}

@Test func everySkipReasonHasBothLanguages() {
    for reason in SSHTargetSkipReason.allCases { #expect(reason.message(language: .russian) != reason.message(language: .english), "\(reason)") }
}
