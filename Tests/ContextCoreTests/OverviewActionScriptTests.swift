import AgentContract
import Foundation
import Testing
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

@Test func actionScriptIsRefusedBeforeAnythingStarts() throws {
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

private let boundaryAvailable: Bool = {
    let environment = ProcessInfo.processInfo.environment
    return FileManager.default.isExecutableFile(atPath: repository.appendingPathComponent(".build/nono/nono").path)
        && environment["SWITCHBOARD_EXTERNAL_SANDBOX"] == nil && environment["SANDBOX_RUNTIME"] == nil
        && !ExternalSandboxLocations.root.resolvingSymlinksInPath().path.hasPrefix(FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path)
}()

/// The real boundary. macOS refuses a sandbox inside another one, so this runs only outside an agent's sandbox.
/// nono also refuses a state folder under the system's temporary folder, which `scripts/test.sh` uses: set SWITCHBOARD_DATA_ROOT
/// to a folder elsewhere to run it.
@Test(.enabled(if: boundaryAvailable))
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
