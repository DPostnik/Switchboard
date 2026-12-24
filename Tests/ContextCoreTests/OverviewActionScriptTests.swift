import AgentContract
import CryptoKit
import Foundation
import Testing
import TestSupport
@testable import ContextCore

private let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private struct ScriptProject {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("overview-script-" + UUID().uuidString)
    var project: Project
    init(_ script: String, file: String = "scripts/overview_action.py") throws {
        let path = root.appendingPathComponent(file)
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(script.utf8).write(to: path)
        project = Project(path: root.path)
        project.jobRoleID = AgentRoleID.routineOperator
        project.overview = OverviewModule(enabled: true)
    }
    func prepare(role: String = AgentRoleID.routineOperator,
                 helper: Result<ExternalSandboxHelper, ExternalSandboxHelper.Failure> = .failure(.checksum)) -> Result<OverviewActionScript, OverviewActionScript.Refusal> {
        .init { () throws(OverviewActionScript.Refusal) in
            try OverviewActionScript.prepare(project: project, profile: AgentRoleCatalog.preset(role).profile(for: project), helper: helper, resources: repository).get()
        }
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

@Test(.tags(.critical)) func actionScriptIsRefusedBeforeAnythingStarts() throws {
    var fixture = try ScriptProject("")
    defer { fixture.remove() }
    func refusal(_ role: String = AgentRoleID.routineOperator) -> OverviewActionScript.Refusal? {
        if case .failure(let refusal) = fixture.prepare(role: role) { refusal } else { nil }
    }
    #expect(refusal() == .boundary(.helper(.checksum)))
    #expect(refusal(AgentRoleID.reader) == .noShell)
    #expect(refusal(AgentRoleID.editor) == .noShell)
    fixture.project.overview?.actionScript = ""
    #expect(refusal() == .noScript)
    fixture.project.overview?.actionScript = "../outside.py"
    #expect(refusal() == .badPath("../outside.py"))
    fixture.project.overview?.actionScript = "scripts/missing.py"
    #expect(refusal() == .notFound("scripts/missing.py"))
    try FileManager.default.createSymbolicLink(at: fixture.root.appendingPathComponent("link.py"), withDestinationURL: fixture.root.appendingPathComponent("scripts/overview_action.py"))
    fixture.project.overview?.actionScript = "link.py"
    #expect(refusal() == .notFound("link.py"))
}

@Test func actionScriptRequestAlwaysNamesItsInput() throws {
    let data = try JSONEncoder().encode(OverviewActionScript.Request(requestID: "r", cardID: "c", actionID: "skip", input: nil))
    let value = try JSONDecoder().decode(JSONValue.self, from: data)
    #expect(value.object["input"] == .null && value["request_id"].string == "r" && value["card_id"].string == "c" && value["action_id"].string == "skip")
}

private func fakeVerifiedHelper(in directory: URL) throws -> ExternalSandboxHelper {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    var binary = Data([0xCF, 0xFA, 0xED, 0xFE, 0x0C, 0x00, 0x00, 0x01])
    binary.append(Data(repeating: 0, count: 24))
    let executable = directory.appendingPathComponent("nono")
    try binary.write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    let digest = SHA256.hash(data: binary).map { String(format: "%02x", $0) }.joined()
    let lock: [String: String] = [
        "version": "0.83.0",
        "platform": "aarch64-apple-darwin",
        "binary_sha256": digest,
        "identifier": "ai.nolabs.nono",
        "team_identifier": "54DFBSV5GX",
    ]
    let lockURL = directory.appendingPathComponent("runtime.lock.json")
    try JSONSerialization.data(withJSONObject: lock).write(to: lockURL)
    return try ExternalSandboxHelper.verified(executable: executable, lock: lockURL, checkSignature: false)
}

@Test(.tags(.critical)) func actionScriptAppliesAllowedDomainsAndFailsClosedOnInvalidEntries() throws {
    var fixture = try ScriptProject("")
    defer { fixture.remove() }
    let helper = try fakeVerifiedHelper(in: fixture.root.appendingPathComponent("helper"))

    // 1. Bare script (`!appServers`) with valid project allowedDomains keeps the allowlist and pins mediated git.
    fixture.project.accessPresets = ["github"]
    fixture.project.allowedDomains = ["API.Example.com", "github.com"]
    let allowedScript = try fixture.prepare(helper: .success(helper)).get()
    #expect(allowedScript.launch.plan.allowedDomains == ["api.example.com", "github.com"])
    if let git = allowedScript.launch.plan.commands.first(where: { $0.name == "git" }) {
        let encoded = String(decoding: try JSONSerialization.data(withJSONObject: allowedScript.launch.plan.policyDocument()), as: UTF8.self)
        #expect(git.sandbox != nil && encoded.contains("github.com"))
    }

    // 2. Bare script with empty/nil allowedDomains leaves outbound network unrestricted (`nil`).
    fixture.project.allowedDomains = nil
    let openScript = try fixture.prepare(helper: .success(helper)).get()
    #expect(openScript.launch.plan.allowedDomains == nil)

    // 3. Bare script (`!appServers`) with non-empty all-invalid allowedDomains fails closed (never `nil`).
    var invalidProfile = AgentRoleCatalog.preset(AgentRoleID.routineOperator).profile(for: fixture.project)
    invalidProfile.audit = false
    invalidProfile.allowedDomains = ["https://bad.example/path", "*"]
    var invalidInput = ExternalSandboxPlanner.Input(
        project: fixture.root.path,
        profile: invalidProfile,
        providerHome: fixture.root.appendingPathComponent("tmp-home"),
        providerExecutable: URL(fileURLWithPath: "/usr/bin/env"),
        resources: repository
    )
    invalidInput.appServers = false
    let invalidResult = ExternalSandboxPlanner.plan(invalidInput, helper: .success(helper))
    #expect(invalidResult == .failure(.invalidAllowedDomains))
    let ruMessage = ExternalSandboxPlanner.Ineligible.invalidAllowedDomains.description(language: .russian)
    let enMessage = ExternalSandboxPlanner.Ineligible.invalidAllowedDomains.description(language: .english)
    #expect(!ruMessage.isEmpty && !enMessage.isEmpty && ruMessage != enMessage)

    // 4. Provider caller (`appServers == true`) keeps unchanged semantics.
    var providerProfile = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: fixture.project)
    providerProfile.allowedDomains = ["api.example.com"]
    var providerInput = ExternalSandboxPlanner.Input(
        project: fixture.root.path,
        profile: providerProfile,
        providerHome: fixture.root.appendingPathComponent("provider-home"),
        providerExecutable: URL(fileURLWithPath: "/usr/bin/env"),
        resources: repository
    )
    providerInput.appServers = true
    providerInput.modelDomains = []
    let providerNoModel = try ExternalSandboxPlanner.plan(providerInput, helper: .success(helper)).get()
    #expect(providerNoModel.allowedDomains == nil)

    providerInput.modelDomains = ["api.anthropic.com"]
    let providerWithModel = try ExternalSandboxPlanner.plan(providerInput, helper: .success(helper)).get()
    #expect(providerWithModel.allowedDomains == ["api.anthropic.com", "api.example.com"])
}

private let boundaryAvailable: Bool = {
    let environment = ProcessInfo.processInfo.environment
    return FileManager.default.isExecutableFile(atPath: repository.appendingPathComponent(".build/nono/nono").path)
        && environment["SWITCHBOARD_EXTERNAL_SANDBOX"] == nil && environment["SANDBOX_RUNTIME"] == nil
        && !ExternalSandboxLocations.root.resolvingSymlinksInPath().path.hasPrefix(FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path)
}()

/// The real boundary. macOS refuses a sandbox inside another one, so this runs only outside an agent's sandbox.
/// nono also refuses a state folder under the system's temporary folder, which `scripts/test.sh` uses: set SWITCHBOARD_DATA_ROOT
/// to a folder elsewhere to run it.
@Test(.tags(.critical), .enabled(if: boundaryAvailable))
func bareScriptRunsInsideTheRealBoundaryWithTheJobRole() async throws {
    let helper = ExternalSandboxHelper.verifiedCached(executable: repository.appendingPathComponent(".build/nono/nono"),
                                                      lock: repository.appendingPathComponent(".build/nono/runtime.lock.json"))
    func run(_ body: String, timeout: TimeInterval = 30) async throws -> (OverviewActionScript.Outcome, String?) {
        let fixture = try ScriptProject("import json, os, sys, time, pathlib\nrequest = json.load(sys.stdin)\n" + body)
        defer { fixture.remove() }
        let outcome = await (try fixture.prepare(helper: helper).get()).run(.init(requestID: UUID().uuidString, cardID: "V-1", actionID: "skip", input: "approved"), timeout: timeout)
        return (outcome, try? String(contentsOf: fixture.root.appendingPathComponent("result.txt"), encoding: .utf8))
    }
    let (ok, written) = try await run("pathlib.Path('result.txt').write_text(request['card_id'] + request['input'] + os.environ['SWITCHBOARD_EXTERNAL_SANDBOX'])")
    #expect(ok == .succeeded && written == "V-1approved1", "\(ok) \(written ?? "-")")
    let outside = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("switchboard-boundary-probe-" + UUID().uuidString)
    let (denied, _) = try await run("open(\(outside.path.debugDescription), 'w')")
    if case .failed(let text) = denied { #expect(text.contains("Operation not permitted") || text.contains("PermissionError")) } else { Issue.record("\(denied)") }
    #expect(!FileManager.default.fileExists(atPath: outside.path))
    #expect(try await run("sys.exit('nothing applied')").0 == .failed("nothing applied"))
    if case .unknown = try await run("time.sleep(60)", timeout: 3).0 {} else { Issue.record("a slow script must be unknown") }
}
