import AgentContract
import Foundation

/// One reply offered in a final `[!ACTION]` block.
public struct AgentTurnOption: Equatable, Sendable {
    /// The user's complete reply; a button shows and sends exactly this text.
    public let text: String
    /// What choosing it does.
    public let detail: String?
    public let recommended: Bool

    public init(text: String, detail: String? = nil, recommended: Bool = false) {
        self.text = text; self.detail = detail; self.recommended = recommended
    }
}

/// What a final `[!ACTION]` block asks the user.
public struct StructuredAction: Equatable, Sendable {
    public let question: String
    /// Markdown with its line breaks and lists.
    public let context: String
    /// In the order of the block.
    public let options: [AgentTurnOption]

    /// The check of a turn that ends with this block. The first option becomes the primary button, so a recommended one leads.
    public var outcome: TurnTriage.Outcome {
        let ordered = options.filter(\.recommended) + options.filter { !$0.recommended }
        return .init(decision: .waiting, summary: TurnTriage.sanitize(question),
                     question: .init(text: question, context: context, options: ordered.map(\.text)), source: .action)
    }
}

/// Reads the block that `AgentAutonomy` makes agents end a reply with when it needs the user, without a model.
/// Nil means that the reply does not follow the contract, and `TurnTriage` decides.
public enum StructuredActionParser {
    public static let maximumContextLength = 1_200
    /// Agents sometimes add a short line below the block although it must be last.
    static let maximumTrailingLines = 2, maximumTrailingLineLength = 160

    public static func parse(_ answer: String) -> StructuredAction? {
        guard answer.range(of: "[!action]", options: .caseInsensitive) != nil else { return nil }
        let source = MarkdownBlocks.lines(answer)
        for node in MarkdownBlocks.nodes(from: source).reversed() {
            guard case .callout(let callout) = node.block, callout.kind == .action else { continue }
            let trailing = source[node.lines.upperBound...].map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard trailing.count <= maximumTrailingLines, trailing.allSatisfy({ $0.count <= maximumTrailingLineLength }) else { return nil }
            return action(MarkdownBlocks.lines((callout.title ?? "") + "\n" + callout.body))
        }
        return nil
    }

    private static func action(_ lines: [String]) -> StructuredAction? {
        let nodes = MarkdownBlocks.nodes(from: lines), offered = offers(nodes), end = offered?.start ?? lines.count
        let prose = nodes.flatMap { node -> [(index: Int, text: String)] in
            switch node.block {
            case .paragraph, .heading: node.lines.filter { $0 < end }.map { ($0, plain(lines[$0])) }.filter { !$0.1.isEmpty }
            default: []
            }
        }
        guard let asked = prose.first(where: { $0.text.hasSuffix("?") }) ?? prose.first else { return nil }
        var question = asked.text
        if question.count > TurnTriage.maximumQuestionLength {
            question = TurnTriage.sanitize(TurnRecap.sentences(question).last { $0.hasSuffix("?") } ?? question, limit: TurnTriage.maximumQuestionLength)
        }
        // A line that is only partly in the question stays in the context whole.
        let rest = lines.indices.filter { $0 < end && !($0 == asked.index && question == asked.text) }.map { lines[$0] }
        return StructuredAction(question: question, context: context(rest), options: offered?.options ?? [])
    }

    /// The numbered list that ends the block. All its items are options or none is: a list with a gap would mislead.
    private static func offers(_ nodes: [MarkdownNode]) -> (start: Int, options: [AgentTurnOption])? {
        let run = nodes.reversed().prefix { node in
            guard case .listItem(let item) = node.block else { return false }
            return item.depth > 0 || item.marker != .bullet
        }.reversed()
        guard let first = run.first else { return nil }
        var items: [String] = []
        for case .listItem(let item) in run.map(\.block) {
            if item.depth > 0, let last = items.indices.last { items[last] += "\n" + item.text; continue }
            guard item.depth == 0, item.marker == .ordered(items.count + 1) else { return nil }
            items.append(item.text)
        }
        let options = items.map(option)
        guard options.count <= TurnTriage.maximumOptions, options.allSatisfy({ TurnTriage.isSendable($0.text) }),
              Set(options.map(\.text)).count == options.count else { return nil }
        return (first.lines.lowerBound, options)
    }

    /// `**Short reply** *(recommended)* — effect`; without bold text the reply ends at the first dash.
    private static func option(_ source: String) -> AgentTurnOption {
        let mark = #"\(\s*(?:рекоменд|recommend)[^)]*\)"#
        let line = TurnTriage.singleLine(source)
        let unmarked = line.replacingOccurrences(of: #"([*_]{1,2})"# + mark + #"\1|"# + mark, with: " ", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespaces)
        var text = unmarked, detail = ""
        if let bold = unmarked.range(of: #"^\*\*.+?\*\*"#, options: .regularExpression) {
            text = String(unmarked[bold]); detail = String(unmarked[bold.upperBound...])
        } else if let dash = unmarked.range(of: #"\s[—–-]\s"#, options: .regularExpression) {
            text = String(unmarked[..<dash.lowerBound]); detail = String(unmarked[dash.upperBound...])
        }
        detail = TurnTriage.sanitize(detail.replacingOccurrences(of: #"^[\s—–:-]+"#, with: "", options: .regularExpression))
        return AgentTurnOption(text: plain(text).trimmingCharacters(in: CharacterSet(charactersIn: ": ")),
                               detail: detail.isEmpty ? nil : detail, recommended: unmarked != line)
    }

    /// One line without emphasis, code and heading marks.
    private static func plain(_ line: String) -> String {
        TurnTriage.singleLine(line.replacingOccurrences(of: #"^\s*#{1,6}\s+|\*\*|__|`"#, with: "", options: .regularExpression))
            .trimmingCharacters(in: CharacterSet(charactersIn: "*_ "))
    }

    private static func context(_ lines: [String]) -> String {
        let clean = lines.map { line in
            line.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : String($0) }.joined()
                .replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
        }.joined(separator: "\n").replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression).trimmingCharacters(in: .newlines)
        guard clean.count > maximumContextLength else { return clean }
        let head = clean.prefix(maximumContextLength - 2)
        // A cut list keeps whole items.
        if let end = head.lastIndex(of: "\n") { return head[..<end].trimmingCharacters(in: .newlines) + "\n…" }
        return head.trimmingCharacters(in: .whitespaces) + "…"
    }
}
