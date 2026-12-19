import Foundation
import Testing
import TestSupport
import CryptoKit
@testable import ACPAdapter
@testable import ContextCore

private func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

private func run(_ tool: String, _ arguments: [String], in directory: URL) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool); process.arguments = arguments; process.currentDirectoryURL = directory
    process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
    try process.run(); process.waitUntilExit()
    #expect(process.terminationStatus == 0)
}

/// `<name>.tar.gz` (or `.zip`) of a folder holding `bin/agent`, a script printing `version`, plus `extra(folder)`.
private func archive(_ name: String, version: String = "2.0.0", exitCode: Int = 0, extra: (URL) throws -> Void = { _ in }) throws -> Data {
    let root = try catalogTemporaryDirectory(), content = root.appendingPathComponent("content")
    try FileManager.default.createDirectory(at: content.appendingPathComponent("bin"), withIntermediateDirectories: true)
    let agent = content.appendingPathComponent("bin/agent")
    let body = exitCode == 0 ? "#!/bin/sh\necho \"agent \(version)\"\n" : "#!/bin/sh\nexit \(exitCode)\n"
    try body.write(to: agent, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: agent.path)
    try extra(content)
    let output = root.appendingPathComponent(name)
    if name.hasSuffix(".zip") { try run("/usr/bin/ditto", ["-c", "-k", "content", output.path], in: root) }
    else { try run("/usr/bin/tar", ["-czf", output.path, "-C", content.path, "."], in: root) }
    return try Data(contentsOf: output)
}

/// A one-member ustar archive whose member name is taken as given (for traversal attempts).
private func ustar(member: String, body: Data = Data("x".utf8)) -> Data {
    var header = Data(count: 512)
    func put(_ text: String, at offset: Int) { for (i, byte) in text.utf8.enumerated() { header[offset + i] = byte } }
    put(member, at: 0); put("0000644\0", at: 100); put("0000000\0", at: 108); put("0000000\0", at: 116)
    put(String(format: "%011o\0", body.count), at: 124); put("00000000000\0", at: 136)
    put("        ", at: 148); put("0", at: 156); put("ustar\0", at: 257); put("00", at: 263)
    let sum = header.reduce(0) { $0 + Int($1) }
    put(String(format: "%06o\0 ", sum), at: 148)
    var data = header + body + Data(count: (512 - body.count % 512) % 512)
    data += Data(count: 1024)
    return data
}

private func binaryTarget(_ host: CatalogHost, file: String, sha: String?, cmd: String = "./bin/agent") -> AgentCatalogBinary {
    AgentCatalogBinary(archive: host.url("/" + file), sha256: sha, cmd: cmd, args: ["acp"])
}

@Test func binaryArchiveInstallVerifiesChecksumUpgradesRollsBackAndRemoves() async throws {
    let agents = try catalogTemporaryDirectory(), host = CatalogHost()
    let tgz = try archive("agent.tar.gz", version: "2.0.0"), zip = try archive("agent.zip", version: "2.1.0")
    let broken = try archive("broken.tar.gz", version: "2.2.0", exitCode: 1)
    host.serve("/agent.tar.gz", body: tgz); host.serve("/agent.zip", body: zip); host.serve("/broken.tar.gz", body: broken)
    let tool = BinaryArchiveInstaller(directory: agents, configuration: host.configuration)

    await #expect(throws: AgentInstallFailure.checksumMismatch) {
        try await tool.install(id: "binagent", name: "Bin Agent", version: "2.0.0",
                               binary: binaryTarget(host, file: "agent.tar.gz", sha: String(repeating: "0", count: 64)))
    }
    #expect(BinaryArchiveInstaller.record(id: "binagent", directory: agents) == nil)
    #expect(host.requests.count == 1)

    let verified = try await tool.install(id: "binagent", name: "Bin Agent", version: "2.0.0",
                                          binary: binaryTarget(host, file: "agent.tar.gz", sha: sha256(tgz)))
    #expect(verified.checksum == .verified)
    #expect(verified.distribution == .binary)
    #expect(verified.versionConfirmed)
    #expect(verified.command == agents.appendingPathComponent("binagent/2.0.0/bin/agent").path)

    // A failed --version check leaves the previously installed version intact.
    await #expect(throws: AgentInstallFailure.self) {
        try await tool.install(id: "binagent", name: "Bin Agent", version: "2.2.0",
                               binary: binaryTarget(host, file: "broken.tar.gz", sha: sha256(broken)))
    }
    #expect(BinaryArchiveInstaller.record(id: "binagent", directory: agents)?.version == "2.0.0")

    // Upgrading to a new verified/unverified version replaces the old version folder cleanly.
    let upgraded = try await tool.install(id: "binagent", name: "Bin Agent", version: "2.1.0",
                                          binary: binaryTarget(host, file: "agent.zip", sha: nil))
    #expect(upgraded.checksum == .unverified)
    #expect(BinaryArchiveInstaller.installedCommand(id: "binagent", directory: agents)?.path == upgraded.command)
    #expect(try FileManager.default.contentsOfDirectory(atPath: agents.appendingPathComponent("binagent").path).sorted() == ["2.1.0", "installed.json"])

    // Legacy `catalog.json` cache left over from old AgentCatalogStore is harmlessly ignored by records().
    try Data("{\"stale\":true}".utf8).write(to: agents.appendingPathComponent("catalog.json"))
    #expect(await tool.records().map(\.id) == ["binagent"])

    try await tool.remove("binagent")
    #expect(!FileManager.default.fileExists(atPath: agents.appendingPathComponent("binagent").path))
    #expect(BinaryArchiveInstaller.installedCommand(id: "binagent", directory: agents) == nil)
    await #expect(throws: AgentInstallFailure.notInstalled("binagent")) { try await tool.remove("binagent") }
}

@Test func binaryArchiveInstallRefusesUnsafeArchives() async throws {
    let agents = try catalogTemporaryDirectory(), host = CatalogHost()
    let traversal = ustar(member: "../escaped.txt"), absolute = ustar(member: "/tmp/escaped-\(UUID().uuidString).txt")
    let outsideLink = try archive("link.tar.gz") { content in
        try FileManager.default.createSymbolicLink(atPath: content.appendingPathComponent("bin/escape").path, withDestinationPath: "../../../outside")
    }
    let absoluteLink = try archive("abs.tar.gz") { content in
        try FileManager.default.createSymbolicLink(atPath: content.appendingPathComponent("etc").path, withDestinationPath: "/etc")
    }
    host.serve("/traversal.tar", body: traversal); host.serve("/absolute.tar", body: absolute)
    host.serve("/link.tar.gz", body: outsideLink); host.serve("/abs.tar.gz", body: absoluteLink)
    let tool = BinaryArchiveInstaller(directory: agents, configuration: host.configuration)
    for file in ["traversal.tar", "absolute.tar", "link.tar.gz", "abs.tar.gz"] {
        do {
            try await tool.install(id: "binagent", name: "Bin Agent", version: "2.0.0", binary: binaryTarget(host, file: file, sha: nil))
            Issue.record("installed \(file)")
        } catch AgentInstallFailure.unsafeArchive {
        } catch { Issue.record("\(file): \(error)") }
    }
    #expect(!FileManager.default.fileExists(atPath: agents.appendingPathComponent("binagent/escaped.txt").path))
    #expect(!FileManager.default.fileExists(atPath: agents.appendingPathComponent("escaped.txt").path))
    #expect(BinaryArchiveInstaller.record(id: "binagent", directory: agents) == nil)
    let left = (try? FileManager.default.contentsOfDirectory(atPath: agents.appendingPathComponent("binagent").path)) ?? []
    #expect(left.isEmpty)
}

@Test func binaryArchiveInstallEnforcesSizeCaps() async throws {
    let agents = try catalogTemporaryDirectory(), host = CatalogHost()
    let big = try archive("big.tar.gz") { content in
        var generator = SystemRandomNumberGenerator()
        try Data((0..<64 * 1024).map { _ in UInt8.random(in: 0...255, using: &generator) }).write(to: content.appendingPathComponent("payload.bin"))
    }
    host.serve("/big.tar.gz", body: big)
    var small = BinaryArchiveInstaller.Limits(); small.download = 1024
    await #expect(throws: AgentInstallFailure.tooLarge) {
        try await BinaryArchiveInstaller(directory: agents, configuration: host.configuration, limits: small)
            .install(id: "binagent", name: "Bin Agent", version: "2.0.0", binary: binaryTarget(host, file: "big.tar.gz", sha: nil))
    }
    var unpacked = BinaryArchiveInstaller.Limits(); unpacked.extracted = 16 * 1024
    await #expect(throws: AgentInstallFailure.self) {
        try await BinaryArchiveInstaller(directory: agents, configuration: host.configuration, limits: unpacked)
            .install(id: "binagent", name: "Bin Agent", version: "2.0.0", binary: binaryTarget(host, file: "big.tar.gz", sha: nil))
    }
    #expect(BinaryArchiveInstaller.record(id: "binagent", directory: agents) == nil)
}

@Test func binaryArchiveRawInstallAndAntigravityProfileDiscovery() async throws {
    let root = try catalogTemporaryDirectory(), host = CatalogHost()
    let home = root.appendingPathComponent("antigravity", isDirectory: true)
    let agents = AntigravityProfile.catalogDirectory(home: home)
    let body = Data("#!/bin/sh\necho 1.5.26\n".utf8)
    host.serve("/antigravity", body: body)
    let binary = AgentCatalogBinary(archive: host.url("/antigravity"), sha256: sha256(body), cmd: "./antigravity", args: ["acp"])
    let record = try await BinaryArchiveInstaller(directory: agents, configuration: host.configuration)
        .install(id: AntigravityProfile.catalogID, name: "Antigravity", version: "1.5.26", binary: binary,
                 checkEnvironment: AntigravityProfile.installCheckEnvironment)
    #expect(record.command == agents.appendingPathComponent("antigravity-cli/1.5.26/antigravity").path)
    #expect(record.checksum == .verified)
    let found = try AntigravityProfile.profile.executable(home: home, environment: ["PATH": ""])
    #expect(found.path == record.command)
}
