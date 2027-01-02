@testable import CodexAdapter
import Foundation
import Testing
@testable import AppCore

@Test func optimisticMessagesReconcileWithoutDuplicates() {
    var items = [TranscriptItem(id: "local-user:1", kind: "user", text: "Ещё", phase: "Отправляется…"),
                 TranscriptItem(id: "local-user:2", kind: "user", text: "Ещё", phase: "Отправляется…")]
    let first = TranscriptItem(id: "server-1", kind: "user", text: "Ещё")
    TranscriptItem.merge(first, into: &items)
    TranscriptItem.merge(first, into: &items)
    #expect(items.count == 2)
    #expect(items[1].id == "local-user:2")
    TranscriptItem.merge(TranscriptItem(id: "server-2", kind: "user", text: "Ещё"), into: &items)
    #expect(items.map(\.id) == ["server-1", "server-2"])
    #expect(items.allSatisfy { $0.phase == nil })
}

@Test func usageDoesNotDoubleCountCachedTokens() throws {
    let event = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"tokenUsage":{"last":{"totalTokens":250},"total":{"inputTokens":1000,"cachedInputTokens":700,"outputTokens":90,"reasoningOutputTokens":50},"modelContextWindow":1000}}"#.utf8))
    let usage = CodexDecoding.usageSnapshot(event: event)
    #expect(usage.contextFraction == 0.25)
    #expect(usage.uncached == 300)
    #expect(usage.output == 90)
    #expect(CodexDecoding.usageSnapshot(event: .object([:])).contextFraction == nil)
    #expect(CodexDecoding.usageSnapshot(event: .object([:])).input == nil)
}

@Test func databasePreservesProjectAndThreadIdentity() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let database = AppStore(file: directory.appendingPathComponent("state.sqlite"))
    var state = SavedState()
    var project = Project(path: "/tmp/example")
    project.accessMode = .fullAccess
    state.projects = [project]
    state.chats = [Chat(id: "thread-1", projectID: project.id, title: "Привет", model: "model")]
    try await database.save(state)
    let reopened = AppStore(file: directory.appendingPathComponent("state.sqlite"))
    let restored = try await reopened.load()
    #expect(restored.projects == state.projects)
    #expect(restored.chats == state.chats)
    state.chats[0].title = "Новое имя"
    try await reopened.save(state)
    #expect(try await database.load().chats[0].title == "Новое имя")
    let snapshot = UsageSnapshot(measuredAt: Date(timeIntervalSince1970: 10))
    try await database.saveUsage(threadID: "thread-1", snapshot: snapshot)
    // Usage rows are coalesced; another instance reads them once they are written.
    await database.flushUsage()
    #expect(try await reopened.loadUsage()["thread-1"] == snapshot)
}

@Test func accessModeMigrationAndProjectIsolation() throws {
    let legacy = Data(#"{"projects":[{"id":"00000000-0000-0000-0000-000000000001","name":"legacy","path":"/tmp/legacy"}],"chats":[],"model":""}"#.utf8)
    var state = try JSONDecoder().decode(SavedState.self, from: legacy)
    #expect((state.projects[0].accessMode ?? .standard) == .standard)
    state.projects[0].accessMode = .fullAccess
    state.projects.append(Project(path: "/tmp/another"))
    let restored = try JSONDecoder().decode(SavedState.self, from: JSONEncoder().encode(state))
    #expect(restored.projects[0].accessMode == .fullAccess)
    #expect((restored.projects[1].accessMode ?? .standard) == .standard)
    let full = AgentRoleCatalog.preset(AccessMode.fullAccess.legacyRoleID).profile.codexTurnParameters(projectPath: "/tmp/legacy")
    #expect(full["approvalPolicy"]?.string == "never")
    #expect(full["sandboxPolicy"]?["type"].string == "dangerFullAccess")
    let standard = AgentRoleCatalog.preset(AccessMode.standard.legacyRoleID).profile.codexTurnParameters(projectPath: "/tmp/another")
    #expect(standard["approvalPolicy"]?.string == "on-request")
    #expect(standard["sandboxPolicy"]?["type"].string == "workspaceWrite")
    #expect(standard["sandboxPolicy"]?["writableRoots"].array == [.string("/tmp/another")])
}

@Test func readableScheduleFormatsSupportedRRules() {
    #expect(JobSchedule.readable("FREQ=HOURLY;INTERVAL=2") == L10n.text("Каждые 2 ч.", "Every 2 hr"))
    #expect(JobSchedule.readable("FREQ=HOURLY;BYMINUTE=30") == "FREQ=HOURLY;BYMINUTE=30")
    #expect(JobSchedule.readable("FREQ=HOURLY;INTERVAL=1") == L10n.text("Каждый час", "Every hour"))
    #expect(JobSchedule.readable("FREQ=MINUTELY;INTERVAL=15") == L10n.text("Каждые 15 мин.", "Every 15 min"))
    #expect(JobSchedule.readable("FREQ=DAILY;BYHOUR=9;BYMINUTE=0") == L10n.text("Ежедневно в 09:00", "Daily at 09:00"))
    #expect(JobSchedule.readable("FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR;BYHOUR=9;BYMINUTE=30") == L10n.text("По будням в 09:30", "Weekdays at 09:30"))
    #expect(JobSchedule.readable("FREQ=WEEKLY;BYDAY=SA,SU;BYHOUR=10;BYMINUTE=0") == L10n.text("По выходным в 10:00", "Weekends at 10:00"))
    #expect(JobSchedule.readable("FREQ=WEEKLY;BYDAY=MO,WE,FR;BYHOUR=8;BYMINUTE=15") == L10n.text("Пн, Ср, Пт в 08:15", "Mon, Wed, Fri at 08:15"))
    #expect(JobSchedule.readable("FREQ=DAILY;BYHOUR=9,18;BYMINUTE=0") == L10n.text("Ежедневно в 09:00, 18:00", "Daily at 09:00, 18:00"))
    #expect(JobSchedule.readable("FREQ=WEEKLY;BYHOUR=9;BYMINUTE=0") == "FREQ=WEEKLY;BYHOUR=9;BYMINUTE=0")
    #expect(JobSchedule.readable("FREQ=DAILY;INTERVAL=2;BYHOUR=9;BYMINUTE=0") == "FREQ=DAILY;INTERVAL=2;BYHOUR=9;BYMINUTE=0")
}

@Test func compactionAppearsInTranscript() throws {
    let raw: JSONValue = .object(["id": .string("compaction-1"), "type": .string("contextCompaction")])
    #expect(CodexDecoding.transcriptItem(raw)?.kind == "compaction")
    #expect(CodexDecoding.transcriptItem(.object(["id": .string("unknown"), "type": .string("future")])) == nil)
}

@Test func autoArchiveTimeoutMovesTheOldDefaultOnceAndKeepsLongerChoices() throws {
    func legacy(_ hours: Int?) throws -> SavedState {
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(SavedState())) as? [String: Any])
        object["autoArchiveTimeoutHours"] = hours
        return try JSONDecoder().decode(SavedState.self, from: JSONSerialization.data(withJSONObject: object))
    }
    for (hours, stored, moved) in [(nil, .twentyMinutes, .twentyMinutes), (1, .oneHour, .twentyMinutes), (4, .fourHours, .fourHours), (24, .oneDay, .oneDay),
                                   (72, .threeDays, .threeDays), (7, .twentyMinutes, .twentyMinutes)] as [(Int?, AutoArchiveTimeout, AutoArchiveTimeout)] {
        var state = try legacy(hours)
        #expect(state.resolvedAutoArchiveTimeout == stored)
        let applied = state.applyAutoArchive20MinDefault()
        #expect(applied && state.resolvedAutoArchiveTimeout == moved && state.autoArchiveTimeoutHours == (hours == 1 ? nil : hours))
        // A later choice of 1 hour survives the next launch.
        state.autoArchiveTimeoutMinutes = 60; state.autoArchiveTimeoutHours = 1
        var restored = try JSONDecoder().decode(SavedState.self, from: JSONEncoder().encode(state))
        let repeated = restored.applyAutoArchive20MinDefault()
        #expect(!repeated && restored.resolvedAutoArchiveTimeout == .oneHour)
    }
    var chosen = SavedState(); chosen.autoArchiveTimeoutMinutes = 60; chosen.autoArchiveTimeoutHours = 1
    chosen.applyAutoArchive20MinDefault()
    #expect(chosen.resolvedAutoArchiveTimeout == .oneHour)
}

@Test func turnTriageContractTimeoutAndHeuristic() throws {
    var state = SavedState()
    #expect(state.resolvedAutoArchiveTimeout == .twentyMinutes && AutoArchiveTimeout.twentyMinutes.interval == 1200)
    state.autoArchiveTimeoutHours = 24
    #expect(state.resolvedAutoArchiveTimeout == .oneDay)
    #expect(AutoArchiveTimeout.threeDays.interval == 72 * 3600)
    #expect(AutoArchiveTimeout.fourHours.title(language: .english) == "4h")
    #expect(AutoArchiveTimeout.fourHours.title(language: .russian) == "4 ч")
    #expect(AutoArchiveTimeout.allCases.map { $0.title(language: .english) } == ["20m", "1h", "4h", "24h", "3d"])
    #expect(AutoArchiveTimeout.allCases.map { $0.title(language: .russian) } == ["20 мин", "1 ч", "4 ч", "24 ч", "3 дн"])
    #expect(AutoArchiveTimeout.allCases.map(\.legacyHours) == [nil, 1, 4, 24, 72])
    // Minutes win over the hours an older build stored.
    state.autoArchiveTimeoutMinutes = 60
    #expect(state.resolvedAutoArchiveTimeout == .oneHour)

    let noQuestion = #","question":"","context":"","options":[]}"#, input = try TurnTriage.encode(.init(title: "Plan", messages: []))
    let validated = try TurnTriage.validate(#"{"decision":"waiting","summary":"Waiting for plan options\nfrom user""# + noQuestion, input: input)
    #expect(validated == TurnTriage.Outcome(decision: .waiting, summary: "Waiting for plan options from user"))
    let archived = try TurnTriage.validate(#"{"decision":"done","summary":"Done""# + noQuestion, input: input)
    #expect(archived == TurnTriage.Outcome(decision: .done, summary: "Done"))
    #expect(throws: Error.self) { try TurnTriage.validate(#"{"decision":"waiting","summary":"   ""# + noQuestion, input: input) }

    let questionExcerpt = TurnTriage.Excerpt(title: "Plan", messages: [
        .init(role: "user", text: "Let's design MCP"),
        .init(role: "assistant", text: "Option 1 or Option 2?\nНапиши выбранные варианты.")
    ])
    #expect(TurnTriage.heuristic(questionExcerpt, language: .english).decision == .waiting)

    let doneExcerpt = TurnTriage.Excerpt(title: "Fix", messages: [
        .init(role: "user", text: "Fix build"),
        .init(role: "assistant", text: "Fixed the build and pushed commit abc1234.")
    ])
    #expect(TurnTriage.heuristic(doneExcerpt, language: .english).decision == .done)

    // Completed reports with passive/conditional closing notes or past-tense words must not trigger a hold.
    let conditionalCaveatExcerpts: [TurnTriage.Excerpt] = [
        .init(title: "Gemini reviewer", messages: [
            .init(role: "user", text: "2"),
            .init(role: "assistant", text: "Готово: изменения закоммичены и отправлены в main, коммит a84eb53f. Проверка в GitHub CI ещё идёт.\nЧто не проверено: ревью от настоящего Gemini. Если раунд завершится ошибкой, пришли мне её текст.")
        ]),
        .init(title: "Build version", messages: [
            .init(role: "user", text: "Continue"),
            .init(role: "assistant", text: "Версии теперь видны. Новая сборка установлена, код опубликован.\nВзгляни на обе строки сам. Если вместо версии Mac там будет «неизвестно», напиши мне.")
        ]),
        .init(title: "Conditional reply", messages: [
            .init(role: "user", text: "Deploy"),
            .init(role: "assistant", text: "Committed and pushed to main. CI is still running; if it fails later, reply with the error.")
        ]),
        .init(title: "Past tense", messages: [
            .init(role: "user", text: "Cherry-pick fix"),
            .init(role: "assistant", text: "Cherry-picked onto main, confirmed tests pass, and pushed.")
        ]),
        .init(title: "Russian past tense", messages: [
            .init(role: "user", text: "Проверь фикс"),
            .init(role: "assistant", text: "Подтвердил, что фикс работает, и отправил в main.")
        ])
    ]
    for excerpt in conditionalCaveatExcerpts {
        #expect(TurnTriage.heuristic(excerpt, language: .english).decision == .done)
    }

    // Genuine blocking prompts and confirmation requests must stay open.
    let blockingExcerpts: [TurnTriage.Excerpt] = [
        .init(title: "Confirm push", messages: [
            .init(role: "user", text: "Prepare release"),
            .init(role: "assistant", text: "Ready to push. Please confirm before I continue.")
        ]),
        .init(title: "Pick option", messages: [
            .init(role: "user", text: "Plan"),
            .init(role: "assistant", text: "Reply with 1 or 2 to proceed.")
        ]),
        .init(title: "Russian confirm", messages: [
            .init(role: "user", text: "Задеплой"),
            .init(role: "assistant", text: "Всё собрано. Подтверди запуск деплоя.")
        ])
    ]
    for excerpt in blockingExcerpts {
        #expect(TurnTriage.heuristic(excerpt, language: .english).decision == .waiting)
    }

    #expect(TurnTriage.instructions.contains("passive, optional, or conditional closing notes"))
    #expect(TurnTriage.instructions.contains("will continue by itself") && TurnTriage.instructions.contains("\"backgroundWork\" is true"))
    let running = TurnTriage.excerpt(title: "Build", turns: [], backgroundWork: true)
    #expect(try TurnTriage.encode(running).contains("\"backgroundWork\":true"))
    #expect(try TurnTriage.encode(TurnTriage.excerpt(title: "Build", turns: [])).contains("\"backgroundWork\":false"))
    #expect(TurnTriage.instructions(language: .english).contains("in English, even when the conversation is in another language"))
    #expect(TurnTriage.instructions(language: .russian).contains("in Russian, even when the conversation is in another language"))
    #expect(TurnTriage.instructions(language: .russian).hasPrefix("Required output language: Russian."))
    #expect(TurnTriage.instructions(language: .english).hasPrefix("Required output language: English."))
    #expect(TurnTriage.instructions.contains("never write a vague meta-summary"))
}

/// One answer of the light model to a chat whose final message offers two steps.
private func triageAnswer(_ options: [(String, String)], question: String = "Start with the long chats?", context: String = "They stutter.",
                          decision: String = "waiting", final: String = "I can **start with the long chats** or `measure first`. Which one?") throws -> TurnTriage.Outcome {
    let answer: [String: Any] = ["decision": decision, "summary": "Choose the order.", "question": question, "context": context,
                                 "options": options.map { ["text": $0.0, "quote": $0.1] }]
    let input = try TurnTriage.encode(.init(title: "Speed", messages: [.init(role: "user", text: "Drop the cache?"), .init(role: "assistant", text: final)]))
    return try TurnTriage.validate(String(decoding: JSONSerialization.data(withJSONObject: answer), as: UTF8.self), input: input)
}

@Test func aWaitingCheckCarriesTheQuestionAndOnlyRepliesTheAgentOffered() throws {
    let long = ("Start with the long chats", "start with the long chats"), measure = ("Measure first", "«Measure  first»")
    #expect(try triageAnswer([long, measure]).question
            == .init(text: "Start with the long chats?", context: "They stutter.", options: ["Start with the long chats", "Measure first"]))
    #expect(try triageAnswer([]).question?.options == [])
    // One reply the final message does not offer removes all: a list with a gap would mislead.
    #expect(try triageAnswer([long, ("Drop the cache", "drop the cache")]).question?.options == [])
    #expect(try triageAnswer([long, ("Later", "")]).question?.options == [])
    #expect(try triageAnswer([long, measure, ("A", "which one"), ("B", "which one")]).question?.options.count == 4)
    #expect(try triageAnswer([long, measure, ("A", "which one"), ("B", "which one"), ("C", "which one")]).question?.options == [])
    #expect(TurnTriage.instructions.contains("up to 4 replies") && TurnTriage.instructions.contains("in the second person"))
    // Never cut, never a command, a mention or an ID.
    for text in [String(repeating: "a", count: TurnTriage.maximumOptionLength + 1), "/compact", "!ls", "See @notes.md", "  ",
                 "Open switchboard-chat:8D3C36B0-8E6F-49EF-BB8A-6D885CAF7055"] {
        #expect(try triageAnswer([(text, "measure first")]).question?.options == [])
    }
    // Line breaks and direction marks cannot make the button show something else than it sends.
    #expect(try triageAnswer([("Measure\n\u{202E}first", "measure first")]).question?.options == ["Measure first"])
    let cut = try #require(try triageAnswer([], question: String(repeating: "q", count: 500), context: String(repeating: "c", count: 900)).question)
    #expect(cut.text.count == TurnTriage.maximumQuestionLength && cut.context.count == TurnTriage.maximumContextLength)
    #expect(try triageAnswer([long], question: " ").question == nil)
    #expect(try triageAnswer([long], decision: "done").question == nil)
}

@Test func aCheckWithAWrongShapeIsRefused() throws {
    let input = try TurnTriage.encode(.init(title: "", messages: []))
    for output in [
        #"{"decision":"waiting","summary":"S"}"#,
        #"{"decision":"waiting","summary":"S","question":"Q","context":"","options":[],"extra":1}"#,
        #"{"decision":"maybe","summary":"S","question":"Q","context":"","options":[]}"#,
        #"{"decision":"waiting","summary":"S","question":null,"context":"","options":[]}"#,
        #"{"decision":"waiting","summary":"S","question":"Q","context":"","options":["Yes"]}"#,
        #"{"decision":"waiting","summary":"S","question":"Q","context":"","options":[{"text":"Yes"}]}"#,
        #"{"decision":"waiting","summary":"S","question":"Q","context":"","options":{}}"#,
        #"[]"#, "{\"decision\":\"done\",\"summary\":\"" + String(repeating: "s", count: 9_000) + "\",\"question\":\"\",\"context\":\"\",\"options\":[]}",
    ] {
        #expect(throws: (any Error).self) { try TurnTriage.validate(output, input: input) }
    }
}

@Test func aCheckKnowsTheQuestionTheUserHasResolved() throws {
    let excerpt = TurnTriage.Excerpt(title: "Plan", messages: [.init(role: "assistant", text: "Card ready. Which project is next?")],
                                     launchedHandoff: true, resolvedQuestion: "Is it visible?")
    // Both facts stand after the final message, which stays the source of options and of the offline answer.
    #expect(excerpt.messages.map(\.role) == ["assistant", "event", "event"] && excerpt.launchedHandoff)
    #expect(excerpt.messages[1].text.contains("“Is it visible?”") && excerpt.finalMessage?.role == "assistant")
    #expect(TurnTriage.heuristic(excerpt).summary == "Card ready. Which project is next?")
    #expect(TurnTriage.instructions.contains("marked a question as resolved"))

    func repeats(_ text: String, _ resolved: String?, _ decision: TurnTriage.Decision = .waiting) -> Bool {
        TurnTriage.repeats(.init(decision: decision, summary: "S", question: .init(text: text)), resolved: resolved)
    }
    #expect(repeats("Is «it»  visible?", "is it visible"))
    #expect(!repeats("Is it fast?", "Is it visible?") && !repeats("Is it visible?", nil) && !repeats("?", "!"))
    #expect(!repeats("Is it visible?", "Is it visible?", .done))
    // An offline check has only the summary.
    #expect(TurnTriage.repeats(.init(decision: .waiting, summary: "Is it visible?"), resolved: "Is it visible?"))
}

@Test func aLaunchedCardSettlesTheRequestToLaunchIt() throws {
    func excerpt(_ text: String, launched: Bool) -> TurnTriage.Excerpt {
        .init(title: "Plan", messages: [.init(role: "assistant", text: text)], launchedHandoff: launched)
    }
    #expect(TurnTriage.heuristic(excerpt("Step 1 is ready. Please confirm the launch card.", launched: false)).decision == .waiting)
    #expect(TurnTriage.heuristic(excerpt("Step 1 is ready. Please confirm the launch card.", launched: true)).decision == .done)
    #expect(TurnTriage.heuristic(excerpt("The card is ready. Which project do you mean?", launched: true)).decision == .waiting)
    // The model reads the launch as an event after the final message; options still come from that message.
    let launched = excerpt("Launch the card. I can also fix the build: say so.", launched: true)
    #expect(launched.messages.map(\.role) == ["assistant", "event"] && TurnTriage.instructions.contains("the role \"event\""))
    let output = #"{"decision":"waiting","summary":"S","question":"Fix the build?","context":"","options":[{"text":"Fix the build","quote":"I can also fix the build"}]}"#
    #expect(try TurnTriage.validate(output, input: TurnTriage.encode(launched)).question?.options == ["Fix the build"])
    #expect(TurnTriage.Excerpt(title: "Empty", messages: [], launchedHandoff: true).messages.isEmpty)
}
