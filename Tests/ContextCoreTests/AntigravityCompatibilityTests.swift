@testable import ACPAdapter
import AgentContract
import ContextCore
import Foundation
import Testing

@Test(arguments: [("1.6.2", true as Bool?), ("1.5.26", true as Bool?), ("1.6.3", false), ("1.7.0", nil), ("0.0.0", nil)])
func antigravityVersionPolicyMatchesContract(version: String, verified: Bool?) {
    let engine = ACPIntegration.engine(version, verified: AntigravityProfile.verifiedVersions)
    switch verified {
    case .some(true):
        #expect(engine == AgentEngineVersion(version: version, verified: true))
    case .some(false):
        #expect(engine == AgentEngineVersion(version: version, verified: false, nearestVerified: "1.6.2"))
    case nil:
        #expect(engine == nil)
    }
}

private func liveAntigravityExecutable() -> URL? {
    let fm = FileManager.default
    if let path = ProcessInfo.processInfo.environment["SWITCHBOARD_ANTIGRAVITY_EXECUTABLE"],
       path.hasPrefix("/"), fm.isExecutableFile(atPath: path) {
        return URL(fileURLWithPath: path)
    }
    return AntigravityProfile.candidates(home: AntigravityProfile.home)
        .first(where: { fm.isExecutableFile(atPath: $0) })
        .map { URL(fileURLWithPath: $0) }
}

/// Explicit opt-in (`SWITCHBOARD_ANTIGRAVITY_COMPATIBILITY_LIVE=1`, run by `scripts/compat-check.py` for an unverified
/// installed version): exercises `--version`, ACP `initialize`, and unauthenticated `session/new` refusal in a fresh,
/// signed-out temporary home without model inference. Skips cleanly when no Antigravity binary is installed (e.g. CI).
@Test func installedAntigravityHandshakeWithoutInference() async throws {
    guard ProcessInfo.processInfo.environment["SWITCHBOARD_ANTIGRAVITY_COMPATIBILITY_LIVE"] == "1" else { return }
    guard let executable = liveAntigravityExecutable() else { return }

    let home = FileManager.default.temporaryDirectory.appendingPathComponent("antigravity-compat-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: home) }
    try AntigravityProfile.prepare(home: home)

    let environment = AntigravityProfile.environment(executable: executable, inherited: ProcessInfo.processInfo.environment)
    let versionResult = try await AgentCatalogProcess.run(executable, ["--version"], environment: environment, directory: home,
                                                          timeout: 20, scratch: home)
    #expect(versionResult.status == 0)
    let cliVersion = versionResult.output.trimmingCharacters(in: .whitespacesAndNewlines)
    #expect(!cliVersion.isEmpty)
    print("ANTIGRAVITY VERSION: \(cliVersion)")

    let connection = ACPConnection()
    try await connection.start(executable: executable, arguments: AntigravityProfile.arguments(home: home),
                               environment: environment, directory: home)
    let driftTask = Task {
        var found: [String] = []
        for await event in connection.events {
            if case .message(let message) = event {
                found += ACPProtocolSurface.drift(message).map { "\($0.0.rawValue) \($0.1)" }
            }
        }
        return found
    }

    do {
        let clientInfo = ACPImplementation(name: "switchboard-compat", title: "Switchboard", version: "1.0")
        let initRequest = ACPInitializeRequest(protocolVersion: ACPProtocolSurface.protocolVersion,
                                               clientCapabilities: .honest, clientInfo: clientInfo)
        let rawInit = try await connection.request("initialize", params: ACPCodec.encode(initRequest), timeout: .seconds(30), closeOnTimeout: true)
        let initResponse = try ACPCodec.decode(ACPInitializeResponse.self, from: rawInit)
        #expect(initResponse.protocolVersion == ACPProtocolSurface.protocolVersion)
        #expect(initResponse.agentInfo?.version == cliVersion)
        #expect(initResponse.authMethods.contains { $0.id == AntigravityProfile.signInMethod && $0.isAgentFlow })
        #expect(initResponse.agentCapabilities.loadSession)
        #expect(initResponse.agentCapabilities.sessionCapabilities.resume != nil)
        #expect(initResponse.agentCapabilities.auth.logout != nil)
        #expect(initResponse.agentCapabilities.supportsAntigravitySystemPromptAppend)

        // Fresh signed-out profile must fail closed with Authentication required (-32000) without inference.
        do {
            let newSession = ACPSessionRequest(cwd: home.path, mcpServers: [], meta: nil)
            _ = try await connection.request("session/new", params: ACPCodec.encode(newSession), timeout: .seconds(30), closeOnTimeout: true)
            Issue.record("Unauthenticated session/new unexpectedly succeeded")
        } catch let error as ACPTransportError {
            if case .remote(let code, _) = error {
                #expect(code == -32000)
            } else {
                Issue.record("Expected remote -32000 auth refusal, got \(error)")
            }
        }
    } catch {
        await connection.stop()
        _ = await driftTask.value
        throw error
    }

    await connection.stop()
    let drift = await driftTask.value
    #expect(drift == [], "ACP frames this adapter does not know at handshake")
}
