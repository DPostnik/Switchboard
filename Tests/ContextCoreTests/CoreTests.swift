@testable import CodexAdapter
import Foundation
import Testing
@testable import ContextCore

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

@Test func turnTriageContractTimeoutAndHeuristic() throws {
    var state = SavedState()
    #expect(state.resolvedAutoArchiveTimeout == .oneHour)
    state.autoArchiveTimeoutHours = 24
    #expect(state.resolvedAutoArchiveTimeout == .oneDay)
    #expect(AutoArchiveTimeout.threeDays.interval == 72 * 3600)
    #expect(AutoArchiveTimeout.fourHours.title(language: .english) == "4h")
    #expect(AutoArchiveTimeout.fourHours.title(language: .russian) == "4 ч")

    let validated = try TurnTriage.validate(#"{"decision":"waiting","summary":"Waiting for plan options\nfrom user"}"#)
    #expect(validated == TurnTriage.Outcome(decision: .waiting, summary: "Waiting for plan options from user"))
    let archived = try TurnTriage.validate(#"{"decision":"done","summary":"Done"}"#)
    #expect(archived == TurnTriage.Outcome(decision: .done, summary: "Done"))
    #expect(throws: Error.self) { try TurnTriage.validate(#"{"decision":"waiting","summary":"   "}"#) }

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
}
