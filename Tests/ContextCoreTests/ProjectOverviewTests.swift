import Darwin
import Foundation
import Testing
@testable import ContextCore

/// The example file shared with the web client and the job-search generator.
private let exampleFile = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Fixtures/overview/overview-v1.json")

private func parse(_ blocks: [String: Any], version: Any? = 1, generated: Any? = "2026-12-23T13:55:00+01:00") throws -> ProjectOverview {
    var root = blocks
    root["version"] = version; root["generated_at"] = generated
    return try ProjectOverview.parse(JSONSerialization.data(withJSONObject: root))
}
private func card(_ id: String = "R-1", _ fields: [String: Any] = [:]) -> [String: Any] {
    ["id": id, "kind": "reply", "title": "Title"].merging(fields) { $1 }
}
private func action(_ fields: [String: Any] = [:]) -> [String: Any] { ["id": "send", "label": "Send", "handler": "agent"].merging(fields) { $1 } }
private func iso(_ text: String) throws -> Date { try Date.ISO8601FormatStyle().parse(text) }

@Test func overviewExampleFileParsesEveryBlock() throws {
    let overview = try ProjectOverview.parse(Data(contentsOf: exampleFile))
    #expect(overview.generatedAt == (try iso("2026-12-23T12:55:00Z")))
    #expect(overview.skippedCards == 0 && overview.skippedEvents == 0 && !overview.metricsInvalid)
    let cards = try #require(overview.cards)
    #expect(cards.map(\.id) == ["R-0172", "V-1521", "M-0008"] && cards.map(\.kind) == [.reply, .browserAssist, .meeting])
    #expect(cards[0].url?.host() == "example.com" && cards[0].body?.contains("\n\n") == true && cards[0].expiresAt == nil)
    #expect(cards[0].actions.map(\.handler) == [.agent, .script] && cards[0].actions[0].style == .primary)
    #expect(cards[0].actions[0].input == .text(prefillsBody: true, required: true) && cards[0].actions[1].confirm)
    let expiry = try iso("2026-12-26T10:20:00Z")
    #expect(cards[1].actions[0].requiresMac && cards[1].expiresAt == expiry)
    #expect(cards[2].actions[0].input == .choice([.init(id: "mon", label: "Monday 10:00"), .init(id: "tue", label: "Tuesday 15:00")], required: true))
    #expect(overview.metrics?.columns.count == 3 && overview.metrics?.rows.last?.values == [1, 3, 28])
    #expect(overview.events?.map(\.tone) == [.good, .problem] && overview.events?.first?.url == nil)
    #expect(overview.hiddenJobs == ["Example cleanup"])
}

@Test func overviewRequiresAKnownVersionAndATimeWithAnOffset() throws {
    #expect(throws: ProjectOverview.Failure.unsupportedVersion) { try parse([:], version: 2) }
    #expect(throws: ProjectOverview.Failure.missingField("version")) { try parse([:], version: "1") }
    #expect(throws: ProjectOverview.Failure.missingField("generated_at")) { try parse([:], generated: "2026-12-23T13:55:00") }
    #expect(throws: ProjectOverview.Failure.notJSON) { try ProjectOverview.parse(Data("[1]".utf8)) }
    #expect(throws: ProjectOverview.Failure.notJSON) { try ProjectOverview.parse(Data("{".utf8)) }
    // Python writes microseconds.
    #expect(try parse([:], generated: "2026-12-23T13:55:00.123456+01:00").generatedAt == iso("2026-12-23T12:55:00Z"))
    let empty = try parse([:])
    #expect(empty.cards == nil && empty.metrics == nil && empty.events == nil && !empty.metricsInvalid && empty.hiddenJobs.isEmpty)
}

@Test func oneInvalidCardIsSkippedAndTheRestStay() throws {
    func skipped(_ fields: [String: Any]) -> Bool {
        let overview = try? parse(["action_cards": [card("good"), card("bad", fields)]])
        #expect(overview?.cards?.first?.id == "good")
        return overview?.skippedCards == 1 && overview?.cards?.count == 1
    }
    let long = { (count: Int) in String(repeating: "я", count: count) }
    #expect(!skipped(["title": long(120), "summary": long(300), "body": long(2_000)]))
    #expect(skipped(["title": long(121)]) && skipped(["summary": long(301)]) && skipped(["body": long(2_001)]))
    #expect(skipped(["title": " "]) && skipped(["title": 5]) && skipped(["id": NSNull()]) && skipped(["id": "good"]))
    #expect(skipped(["expires_at": "tomorrow"]) && skipped(["created_at": 5]))
    let actions = (1...5).map { action(["id": "a\($0)"]) }
    #expect(!skipped(["actions": Array(actions.prefix(4))]) && skipped(["actions": actions]))
    #expect(skipped(["actions": [action(["id": "Send!"])]]) && skipped(["actions": [action(["id": long(41)])]]) && skipped(["actions": [action(), action()]]))
    #expect(skipped(["actions": [action(["input": ["type": "choice", "options": []]])]]))
    // A length is counted as Python's `len` counts it: this emoji is one character for Swift and seven for Python.
    #expect(skipped(["title": String(repeating: "👨‍👩‍👧‍👦", count: 20)]))
    #expect(try parse(["action_cards": "none"]).skippedCards == 1)
}

@Test func unknownValuesOfACardFallBackSafely() throws {
    let overview = try parse(["action_cards": [card("a", ["kind": "poll", "url": "file:///etc/passwd", "actions": [
        action(["handler": "shell", "style": "neon"]), action(["id": "other", "input": ["type": "slider"]])]])]])
    let card = try #require(overview.cards?.first)
    #expect(card.kind == .task && card.url == nil)
    // No known handler or input: such an action can never run.
    #expect(card.actions.map(\.handler) == [nil, nil] && card.actions[0].style == .normal)
    for url in ["http://example.com", "https:", "javascript:alert(1)", "https:///path"] {
        #expect(try parse(["action_cards": [["id": "a", "title": "T", "url": url]]]).cards?.first?.url == nil)
    }
}

@Test func overviewListsAndMetricsKeepTheirLimits() throws {
    let cards = try parse(["action_cards": (1...33).map { card("c\($0)") }])
    #expect(cards.cards?.count == 30 && cards.cards?.last?.id == "c30" && cards.skippedCards == 3)
    let events = try parse(["event_feed": (1...21).map { ["id": "e\($0)", "at": "2026-12-23T12:47:00Z", "text": "T"] }])
    #expect(events.events?.count == 20 && events.skippedEvents == 1)
    func metrics(columns: Int, rows: Int, values: Int? = nil) throws -> ProjectOverview {
        let row: [String: Any] = ["label": "R", "values": [Double](repeating: 1.5, count: values ?? columns)]
        let strip: [String: Any] = ["columns": [String](repeating: "C", count: columns), "rows": [[String: Any]](repeating: row, count: rows)]
        return try parse(["metrics_strip": strip])
    }
    #expect(try metrics(columns: 4, rows: 8).metrics?.rows.count == 8)
    for broken in [try metrics(columns: 5, rows: 1), try metrics(columns: 1, rows: 9), try metrics(columns: 2, rows: 1, values: 3), try metrics(columns: 0, rows: 1)] {
        #expect(broken.metrics == nil && broken.metricsInvalid)
    }
}

@Test func expiredCardsLeaveAndOldDataIsMarked() throws {
    let overview = try parse(["action_cards": [card("keeps"), card("expires", ["expires_at": "2026-12-23T15:00:00+01:00"])]])
    let expiry = try iso("2026-12-23T14:00:00Z"), generated = overview.generatedAt
    #expect(overview.activeCards(at: expiry.addingTimeInterval(-1)).map(\.id) == ["keeps", "expires"])
    #expect(overview.activeCards(at: expiry).map(\.id) == ["keeps"])
    #expect(!overview.isStale(at: generated.addingTimeInterval(24 * 3600)) && overview.isStale(at: generated.addingTimeInterval(24 * 3600 + 1)))
}

@Test func overviewModuleStoresOnlyWhatDiffersFromTheDefaults() throws {
    #expect(OverviewModule().normalized == nil)
    #expect(OverviewModule(enabled: false, dataFile: " runtime/overview.json ", actionScript: "scripts/overview_action.py").normalized == nil)
    let module = try #require(OverviewModule(enabled: true, dataFile: "", actionScript: "", handler: ModelChoice(model: "m")).normalized)
    #expect(module.resolvedDataFile == OverviewModule.defaultDataFile && module.actionScript == "" && module.handler == nil)
    #expect(OverviewModule.components("./runtime//overview.json") == ["runtime", "overview.json"])
    for path in ["", "/etc/passwd", "../other.json", "runtime/../../other.json", ".."] { #expect(OverviewModule.components(path) == nil) }
    // A project saved before the module existed.
    var old = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(Project(path: "/tmp/a"))).object
    old["overview"] = nil
    #expect(try !JSONDecoder().decode(Project.self, from: JSONEncoder().encode(JSONValue.object(old))).hasOverviewModule)
}

// MARK: - Reading

private func temporaryProject() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root.appendingPathComponent("project/runtime"), withIntermediateDirectories: true)
    return root
}
private func read(_ project: URL, _ file: String = OverviewModule.defaultDataFile) throws(ProjectOverviewFile.Failure) -> ProjectOverview {
    let folder = try ProjectOverviewFile.openFolder(project: project.path, file: file)
    defer { close(folder) }
    guard let output = try ProjectOverviewFile.read(folder: folder, file: file) else { throw .missing }
    return try output.result.get()
}

@Test func overviewFileRefusesLinksAndPathsOutsideTheProject() throws {
    let root = try temporaryProject(), manager = FileManager.default
    defer { try? manager.removeItem(at: root) }
    let project = root.appendingPathComponent("project"), outside = root.appendingPathComponent("outside")
    let file = project.appendingPathComponent("runtime/overview.json"), example = try Data(contentsOf: exampleFile)
    try manager.createDirectory(at: outside, withIntermediateDirectories: true)
    try example.write(to: outside.appendingPathComponent("overview.json"))

    #expect(throws: ProjectOverviewFile.Failure.missing) { try read(project) }
    try example.write(to: file)
    #expect(try read(project).cards?.count == 3)
    #expect(throws: ProjectOverviewFile.Failure.badPath) { try read(project, "../outside/overview.json") }
    #expect(throws: ProjectOverviewFile.Failure.badPath) { try read(project, outside.appendingPathComponent("overview.json").path) }

    // The file itself, or a folder on the way to it, is a link.
    try manager.removeItem(at: file)
    try manager.createSymbolicLink(at: file, withDestinationURL: outside.appendingPathComponent("overview.json"))
    #expect(throws: ProjectOverviewFile.Failure.notReadable) { try read(project) }
    try manager.createSymbolicLink(at: project.appendingPathComponent("linked"), withDestinationURL: outside)
    #expect(throws: ProjectOverviewFile.Failure.notReadable) { try read(project, "linked/overview.json") }

    // Neither a folder nor a pipe is read, and a pipe does not block.
    #expect(throws: ProjectOverviewFile.Failure.notReadable) { try read(project, "runtime") }
    #expect(mkfifo(project.appendingPathComponent("runtime/pipe").path, 0o600) == 0)
    #expect(throws: ProjectOverviewFile.Failure.notReadable) { try read(project, "runtime/pipe") }
}

@Test func overviewFileKeepsItsSizeLimitAndSkipsUnchangedFiles() throws {
    let root = try temporaryProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("project"), file = project.appendingPathComponent("runtime/overview.json")
    let start = Data(#"{"version":1,"generated_at":"2026-12-23T13:55:00Z"}"#.utf8), limit = ProjectOverview.Limit.fileBytes
    try (start + Data(repeating: 0x20, count: limit - start.count)).write(to: file)
    #expect(try read(project).cards == nil)
    try (start + Data(repeating: 0x20, count: limit - start.count + 1)).write(to: file)
    #expect(throws: ProjectOverviewFile.Failure.tooLarge) { try read(project) }

    try start.write(to: file)
    let folder = try ProjectOverviewFile.openFolder(project: project.path, file: OverviewModule.defaultDataFile)
    defer { close(folder) }
    let first = try #require(try ProjectOverviewFile.read(folder: folder, file: OverviewModule.defaultDataFile))
    #expect(try ProjectOverviewFile.read(folder: folder, file: OverviewModule.defaultDataFile, known: first.fingerprint) == nil)
    try start.write(to: file, options: .atomic)
    #expect(try ProjectOverviewFile.read(folder: folder, file: OverviewModule.defaultDataFile, known: first.fingerprint) != nil)
}
