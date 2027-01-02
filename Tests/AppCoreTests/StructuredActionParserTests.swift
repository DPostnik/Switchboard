import Foundation
import Testing
import AgentContract
@testable import AppCore

private let reply = """
Готово: тесты прошли.

> [!ACTION]
> **Какие правки внести в бэклог?**
>
> - Добавить экспорт
>   - в CSV
> - Убрать старый экран
>
> 1. Только экспорт — экран останется
> 2. **Обе правки** *(рекомендую)* — закроет обе задачи
> 3. **Ничего**
"""

@Test func theFinalActionBlockGivesTheQuestionItsContextAndTheReplies() throws {
    let action = try #require(StructuredActionParser.parse(reply))
    #expect(action.question == "Какие правки внести в бэклог?")
    // The bullets keep their lines and nesting; the finished facts above the block stay out.
    #expect(action.context == "- Добавить экспорт\n  - в CSV\n- Убрать старый экран")
    #expect(action.options == [
        .init(text: "Только экспорт", detail: "экран останется"),
        .init(text: "Обе правки", detail: "закроет обе задачи", recommended: true),
        .init(text: "Ничего"),
    ])
    let outcome = action.outcome
    #expect(outcome.decision == .waiting && outcome.source == .action && outcome.summary == action.question)
    #expect(outcome.question == .init(text: action.question, context: action.context, options: ["Обе правки", "Только экспорт", "Ничего"]))
}

@Test func onlyAFinalActionBlockOutsideCodeCounts() {
    #expect(StructuredActionParser.parse("Which one?\n\n> [!NOTE]\n> Which one?") == nil)
    #expect(StructuredActionParser.parse("```md\n> [!ACTION]\n> Which one?\n```") == nil)
    #expect(StructuredActionParser.parse("> [!ACTION]") == nil)
    // Two short lines below are a slip; more text means that the block is not the end of the reply.
    #expect(StructuredActionParser.parse(reply + "\n\nЖду ответа.\n`docs/plan.md`")?.options.count == 3)
    #expect(StructuredActionParser.parse(reply + "\n\nОдин.\nДва.\nТри.") == nil)
    #expect(StructuredActionParser.parse(reply + "\n\n" + String(repeating: "x", count: 200)) == nil)
    #expect(StructuredActionParser.parse("> [!ACTION]\n> Old?\n\n> [!action] New?\r\n> Why.")?.question == "New?")
}

@Test func anOpenQuestionAndAListThatIsNotAnOfferHaveNoOptions() throws {
    func parse(_ lines: String...) -> StructuredAction? { StructuredActionParser.parse("> [!ACTION]\n" + lines.map { "> " + $0 }.joined(separator: "\n")) }
    #expect(parse("How should the app be named?")?.options == [])
    // Numbered steps before the end are context.
    let steps = try #require(parse("Run the plan?", "", "1. Build", "2. Test", "", "It takes an hour."))
    #expect(steps.options.isEmpty && steps.context == "1. Build\n2. Test\n\nIt takes an hour.")
    // One reply that cannot be sent removes all of them, and the list stays readable.
    for bad in ["/compact", "!ls", "#note", "See @notes.md", "Yes", String(repeating: "a", count: TurnTriage.maximumOptionLength + 1),
                "Open switchboard-chat:8D3C36B0-8E6F-49EF-BB8A-6D885CAF7055"] {
        let action = try #require(parse("Go on?", "", "1. **Yes** — now", "2. **\(bad)** — later"))
        #expect(action.options.isEmpty && action.context.contains("— now"), "\(bad)")
    }
    let four = ["1. A", "2. B", "3. C", "4. D"]
    #expect(StructuredActionParser.parse((["[!ACTION]", "Which?", ""] + four).map { "> " + $0 }.joined(separator: "\n"))?.options.count == 4)
    #expect(StructuredActionParser.parse((["[!ACTION]", "Which?", ""] + four + ["5. E"]).map { "> " + $0 }.joined(separator: "\n"))?.options == [])
    #expect(parse("Which?", "", "1. A", "1. B")?.options == [])
    #expect(parse("Which?", "", "1. **Yes (recommended)**: now")?.options == [.init(text: "Yes", detail: "now", recommended: true)])
}

@Test func longQuestionsAndContextAreCutWithoutLosingTheAsk() throws {
    let story = String(repeating: "The build is slow. ", count: 12)
    let long = try #require(StructuredActionParser.parse("> [!ACTION]\n> \(story)Shall I split it?"))
    #expect(long.question == "Shall I split it?" && long.context.hasPrefix("The build is slow."))
    let bullets = (0..<200).map { "> - item number \($0)" }.joined(separator: "\n")
    let cut = try #require(StructuredActionParser.parse("> [!ACTION]\n> Which?\n>\n" + bullets))
    #expect(cut.context.count <= StructuredActionParser.maximumContextLength && cut.context.count > 1_000)
    // Whole items only.
    #expect(cut.context.split(separator: "\n").dropLast().allSatisfy { $0.range(of: #"^- item number \d+$"#, options: .regularExpression) != nil })
    #expect(RemoteChatQuestion(text: "Which?", context: cut.context, checkedAt: "").context == cut.context)
}

@Test func otherReadersOfTheAnswerUnderstandTheBlock() {
    #expect(CoordinatorTakeoverTriage.extractOptions(from: reply).map(\.index) == [1, 2, 3])
    #expect(TurnRecap.make("> [!ACTION]\n> Name the project.") == "Name the project.")
}

@Test func triageAnswersInTheLanguageOfTheConversation() {
    func language(_ messages: TurnTriage.Message...) -> AppLanguage { TurnTriage.language(of: .init(title: "", messages: messages, launchedHandoff: true)) }
    #expect(language(.init(role: "assistant", text: "Исправил `TurnTriage.swift`, коммит abc1234 в main.")) == .russian)
    #expect(language(.init(role: "assistant", text: "Fixed the title «Готово» in the settings page and pushed the commit to main.")) == .english)
    // The agent's answer wins over an English task, for example one from the coordinator.
    #expect(language(.init(role: "user", text: "Fix the build and report", origin: .coordinator), .init(role: "assistant", text: "Сборка исправлена.")) == .russian)
    #expect(language(.init(role: "user", text: "Fix the build")) == .english)
    #expect(language(.init(role: "assistant", text: "42")) == .russian && language() == .russian)
}
