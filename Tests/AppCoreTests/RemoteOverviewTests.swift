import Foundation
import Testing
@testable import AppCore

private let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/overview")

private func example(_ routines: [RemoteOverview.Routine] = [], hasScript: Bool = true) throws -> RemoteOverview {
    let overview = try ProjectOverview.parse(Data(contentsOf: fixtures.appendingPathComponent("overview-v1.json"))), card = try #require(overview.cards?[1])
    var record = OverviewActionRecord(.init(id: "5b1f2c1e-0000-4000-8000-0000000000aa", projectID: UUID(), cardID: card.id, actionID: "assist_open",
                                            digest: card.digest, input: nil), action: card.actions[0])
    record.state = .notConfirmed; record.message = "The handler finished, but the card did not change."; record.chatID = "handler-chat"
    var published = RemoteOverview(overview: overview, failure: nil, file: "runtime/overview.json", cards: overview.cards ?? [], records: [record], hasScript: hasScript, routines: routines)
    published.handlerChat = "handler-chat"
    return published
}
private func bytes(_ overview: RemoteOverview) throws -> Int { try JSONEncoder().encode(overview).count }

/// The web client's tests read the same published file (`Web/src/protocol/overview.test.ts`).
@Test func publishedOverviewMatchesTheFileSharedWithTheWebClient() throws {
    let published = try example([
        .init(id: "5b1f2c1e-0000-4000-8000-000000000001", name: "Morning search", enabled: true, next: "2026-12-24T07:00:00Z", status: "completed",
              at: "2026-12-23T12:40:00Z", chat: "routine-chat", canRestoreChat: true),
        .init(id: "5b1f2c1e-0000-4000-8000-000000000002", name: "Weekly report", enabled: false, manual: true, blocker: "limit"),
    ])
    let expected = try JSONSerialization.jsonObject(with: Data(contentsOf: fixtures.appendingPathComponent("overview-v1-published.json"))) as? NSDictionary
    #expect(try JSONSerialization.jsonObject(with: JSONEncoder().encode(published)) as? NSDictionary == expected)
    #expect(published.limited() == published)
    #expect(try example(hasScript: false).cards?.map { $0.actions?.map(\.blocker) } == [[nil, "noScript"], ["mac", "noScript"], [nil]])
}

@Test func overviewOverTheLimitLosesOldEventsThenBodiesThenTheRest() throws {
    var overview = try example()
    let limit = try bytes(overview)
    // Events: the oldest goes, wherever it is in the list.
    overview.events?.insert(.init(id: "old", at: "2026-12-01T00:00:00Z", text: String(repeating: "я", count: 60), tone: "neutral"), at: 0)
    var reduced = overview.limited(to: limit + 20)
    #expect(reduced.events?.map(\.id) == ["e-901", "e-900"] && reduced.droppedEvents == 1 && reduced.cards == overview.cards)

    // Bodies: from the last card, and only as many as needed.
    overview = try example()
    overview.events = nil
    overview.cards?[2].body = String(repeating: "b", count: 2_000)
    reduced = overview.limited(to: try bytes(overview) - 100)
    #expect(reduced.cards?.map(\.bodyOnMac) == [nil, nil, true] && reduced.cards?[2].body == nil && reduced.cards?[0].body == overview.cards?[0].body)

    // The largest data the contract allows, in a script that takes several bytes per character, still fits.
    let wide = String(repeating: "😀", count: 2_000)
    overview.cards = (0..<30).map { .init(id: "\($0)", kind: "reply", title: String(wide.prefix(120)), summary: String(wide.prefix(300)), body: wide) }
    overview.events = (0..<20).map { .init(id: "\($0)", at: "2026-12-23T00:00:00Z", text: String(wide.prefix(300)), tone: "good") }
    overview.routines = (0..<200).map { .init(id: "\($0)", name: String(wide.prefix(120)), enabled: true) }
    reduced = overview.limited()
    #expect(try bytes(reduced) <= RemoteOverview.byteLimit)
    #expect(reduced.droppedEvents == 20 && reduced.routines.count == 10 && reduced.droppedRoutines == 190)
    #expect((reduced.cards?.count ?? 0) + (reduced.droppedCards ?? 0) == 30 && reduced.cards?.isEmpty == false)
    #expect(reduced.metrics == overview.metrics)
}

@Test func overviewProblemsAndChatStatesTravelAsCodes() throws {
    let missing = RemoteOverview(overview: nil, failure: .missing, file: "data/o.json", cards: [], routines: [])
    #expect(missing.problem == "missing" && missing.problemDetail == "data/o.json" && missing.generatedAt == nil && missing.cards == nil)
    let field = RemoteOverview(overview: nil, failure: .invalid(.missingField("version")), file: "data/o.json", cards: [], routines: [])
    #expect(field.problem == "missingField" && field.problemDetail == "version")

    #expect(RemoteChatState(.waiting(.reply), summary: "Which one?", routine: false) == .init(section: "waiting", reason: "reply", summary: "Which one?"))
    let question = RemoteChatQuestion(text: "Добавить 4 задачи в бэклог?", context: "A, B, C и D.", options: ["Добавить все 4", "Только A и B"], checkedAt: "2026-12-28T10:00:00Z")
    #expect(RemoteChatState(.waiting(.reply), summary: "Добавить 4 задачи?", routine: false, question: question).question == question)
    #expect(RemoteChatState(.done, summary: "Done", routine: false, question: question).question == nil)
    #expect(RemoteChatState(.waiting(.pullRequest), summary: nil, routine: true) == .init(section: "waiting", reason: "pullRequest", ownCard: true, routine: true))
    #expect(RemoteChatState(.inProgress(.limit), summary: "old", routine: false) == .init(section: "progress", reason: "limit"))
    #expect(RemoteChatState(.done, summary: String(repeating: "s", count: 400), routine: false).summary?.count == RemoteChatState.summaryLimit)
}

@Test func dismissAndAnswerChatWaitingCommandsValidateAndDecode() throws {
    let project = UUID().uuidString, chatID = "chat-1"
    let dismiss = try RemoteCommand.dismissChatWaiting(owner: "o", device: "d", project: project, chat: chatID, resolved: true)
    try dismiss.validate()
    #expect(dismiss.chat == RemoteControl.chatWaitingPrefix + chatID && !dismiss.createsChat)
    #expect(try dismiss.control() == RemoteControl(action: RemoteControl.dismissChatWaiting, chat: chatID, resolved: true))

    let answer = try RemoteCommand.answerChatQuestion(owner: "o", device: "d", project: project, chat: chatID, option: "Добавить все 4", checkedAt: "2026-12-28T10:00:00Z")
    try answer.validate()
    #expect(answer.chat == RemoteControl.chatAnswerPrefix + chatID && !answer.createsChat)
    #expect(try answer.control() == RemoteControl(action: RemoteControl.answerChatQuestion, digest: "2026-12-28T10:00:00Z", input: "Добавить все 4", chat: chatID))
}

@Test func projectListStaysHomeOnlyWhenTheSchemaAllowsItAndNothingChanged() throws {
    let project = RemoteProject(id: "p", name: "Project")
    let baseline = RemoteSnapshot(projects: [project], chats: [])
    var next = baseline
    next.chats = [RemoteChat(id: "a", project: "p", title: "A", running: false, messages: [], approvals: [])]
    func body(_ snapshot: RemoteSnapshot, _ previous: RemoteSnapshot?, _ keeps: Bool) throws -> [String: Any] {
        let patch = RemoteSnapshotPatch(device: RemoteDevice(id: "d", owner: "o", snapshot: snapshot), previous: previous, keepsProjects: keeps)
        return try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(patch)) as? [String: Any])
    }
    // The key stays: PostgREST chooses the function by its argument names.
    #expect(try body(next, baseline, true)["project_list"] is NSNull)
    #expect(try (body(next, baseline, true)["changed_chats"] as? [Any])?.count == 1)
    #expect(try body(next, baseline, false)["project_list"] is [Any])
    #expect(try body(next, nil, true)["project_list"] is [Any])
    next.projects[0].name = "Renamed"
    #expect(try body(next, baseline, true)["project_list"] is [Any])
}

@Test func cloudPatchCarriesTheModelAndRoleListsOnce() throws {
    func snapshot(role: String = "Developer") -> RemoteSnapshot {
        let roles = [RemoteRoleOption(id: "reader", name: "Reader"), RemoteRoleOption(id: "developer", name: role)]
        func settings(_ roles: [RemoteRoleOption]) -> RemoteChatSettings {
            RemoteChatSettings(options: RemoteChatOptions(model: "m"), projectAccess: .standard, canEdit: true, projectRole: "developer", roles: roles)
        }
        let projects = (0..<20).map { index in
            var project = RemoteProject(id: "p\(index)", name: "Project")
            project.models = (0..<8).map { RemoteModelOption(id: "m\($0)", name: "Model \($0)", efforts: ["low", "medium", "high"], defaultEffort: "medium") }
            project.newChatModels = project.models?.map { RemoteModelOption(id: $0.id, name: $0.name, agent: "codex", efforts: $0.efforts, defaultEffort: $0.defaultEffort) }
            project.settings = settings(roles)
            return project
        }
        let chats = (0..<60).map { index in
            var chat = RemoteChat(id: "c\(index)", project: "p1", title: "Chat", running: false, messages: [], approvals: [])
            chat.settings = settings(index == 0 ? [roles[0]] : roles)
            return chat
        }
        return RemoteSnapshot(projects: projects, chats: chats)
    }
    func patch(_ next: RemoteSnapshot, _ previous: RemoteSnapshot? = nil) -> RemoteSnapshotPatch {
        RemoteSnapshotPatch(device: RemoteDevice(id: "d", owner: "o", snapshot: next), previous: previous, keepsProjects: true)
    }
    let full = snapshot(), first = patch(full)
    let projects = try #require(first.project_list)
    #expect(projects[0] == full.projects[0])
    #expect(projects.dropFirst().allSatisfy { $0.sharesModels == true && $0.models == nil && $0.newChatModels == nil && $0.settings?.sharesRoles == true && $0.settings?.roles == nil })
    // The fixed role of a strict Reader is not the shared list.
    #expect(first.changed_chats[0] == full.chats[0])
    #expect(first.changed_chats.dropFirst().allSatisfy { $0.settings?.sharesRoles == true && $0.settings?.roles == nil })
    #expect(try JSONEncoder().encode(first).count * 2 < JSONEncoder().encode(full).count)

    // A changed list goes out once, on the project list: the chats in the cloud only refer to it.
    let renamed = patch(snapshot(role: "Coder"), full)
    #expect(renamed.project_list?.first?.settings?.roles?.last?.name == "Coder")
    #expect(renamed.changed_chats.isEmpty)
    #expect(patch(full, full).project_list == nil)

    // A project with other models keeps its own.
    var other = full
    other.projects[1].newChatModels = []
    let own = try #require(patch(other).project_list)[1]
    #expect(own.sharesModels == nil && own.models == full.projects[1].models && own.newChatModels == [])
}

@Test func controlCommandCarriesOneActionAndNothingElse() throws {
    let job = UUID().uuidString, project = UUID().uuidString
    let command = try RemoteCommand.runJob(owner: "o", device: "d", project: project, job: job)
    try command.validate()
    #expect(command.chat == "job:" + job.lowercased() && !command.createsChat && !RemoteCommand.messageKinds.contains(command.kind))
    #expect(try command.control() == RemoteControl(action: "run_job", job: job.lowercased()))
    for change in [{ $0.text = "run_job" }, { $0.text = "{}" }, { $0.turn = "t" }, { $0.approval = UUID().uuidString }, { $0.answers = ["q": "a"] },
                   { $0.text = #"{"action":"run_job","note":""# + String(repeating: "x", count: RemoteControl.textBytes) + #""}"# }] as [(inout RemoteCommand) -> Void] {
        var bad = command
        change(&bad)
        #expect(throws: RemoteFailure.self) { try bad.validate() }
    }
}

@Test func aCardClickNamesTheCardVersionTheUserSaw() throws {
    let digest = String(repeating: "a", count: 64), project = UUID().uuidString
    let command = try RemoteCommand.cardAction(owner: "o", device: "d", project: project, card: "R-0172", action: "send_reply", digest: digest, input: "Hello")
    try command.validate()
    #expect(command.chat == "card:" + digest && !command.createsChat)
    #expect(try command.control() == RemoteControl(action: "card_action", card: "R-0172", cardAction: "send_reply", digest: digest, input: "Hello"))
}
