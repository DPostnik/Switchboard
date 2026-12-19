import Foundation
import Testing
import TestSupport
import CryptoKit
@testable import ContextCore
@testable import ContextDesk

private func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

@MainActor @Test func agentCatalogControllerInstallsPinnedBinaryAndNeverRetriesFailures() async throws {
    let host = CatalogHost(), agents = try catalogTemporaryDirectory()
    let good = Data("#!/bin/sh\necho 1.5.26\n".utf8)
    host.serve("/antigravity", body: good)
    host.serve("/fail") { _ in .init(fail: true) }

    let catalog = AgentCatalogController(directory: agents,
                                         installer: BinaryArchiveInstaller(directory: agents, configuration: host.configuration))
    // Loading records makes zero network requests.
    await catalog.load()
    #expect(host.requests.isEmpty && catalog.records.isEmpty)

    let link = AgentCatalogLink(
        id: "antigravity-cli", name: "Antigravity", version: "1.5.26",
        binary: AgentCatalogBinary(archive: host.url("/antigravity"), sha256: sha256(good), cmd: "./antigravity", args: ["acp"]),
        checkEnvironment: [:])
    let record = try #require(await catalog.install(link))
    #expect(record.version == "1.5.26" && record.checksum == .verified)
    #expect(catalog.records["antigravity-cli"]?.version == "1.5.26")
    #expect(catalog.messages["antigravity-cli"]?.isError == false)
    #expect(host.requests.count == 1)

    // A failed install is reported once, never retried, and preserves the existing record.
    let failing = AgentCatalogLink(
        id: "antigravity-cli", name: "Antigravity", version: "1.5.27",
        binary: AgentCatalogBinary(archive: host.url("/fail"), sha256: nil, cmd: "./antigravity", args: ["acp"]),
        checkEnvironment: [:])
    #expect(await catalog.install(failing) == nil)
    #expect(catalog.messages["antigravity-cli"]?.isError == true)
    #expect(host.requests.count == 2)
    #expect(catalog.records["antigravity-cli"]?.version == "1.5.26")

    #expect(await catalog.remove("antigravity-cli"))
    #expect(catalog.records.isEmpty)
}
