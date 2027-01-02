import Foundation

/// Where a chat stands for the user. The Overview page, the badge, the sidebar icon and auto-archive read this one answer.
public enum ChatState: Equatable, Sendable {
    /// What the chat needs from the user, most urgent first.
    public enum Waiting: Int, Comparable, Sendable {
        case approval = 0, question, browser, failed, coordinatorPaused, reply, important, pullRequest

        public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

        /// The page shows its own card for these, so the chat is not listed or counted a second time.
        public var hasOwnCard: Bool {
            switch self {
            case .browser, .important, .pullRequest: true
            case .approval, .question, .failed, .coordinatorPaused, .reply: false
            }
        }

        public var title: String {
            switch self {
            case .approval: L10n.text("Нужно одобрение", "Needs approval")
            case .question: L10n.text("Нужен ответ", "Needs an answer")
            case .browser: L10n.text("Нужна помощь в браузере", "Browser needs you")
            case .failed: L10n.text("Ошибка", "Failed")
            case .coordinatorPaused: L10n.text("Остановлен координатором", "Paused by coordinator")
            case .reply: L10n.text("Ждёт твоего ответа", "Waits for your reply")
            case .important: L10n.text("Есть важное сообщение", "Has an important message")
            case .pullRequest: L10n.text("Пул-реквест требует внимания", "Pull request needs attention")
            }
        }
    }
    public enum Progress: Equatable, Sendable { case running, limit, restart, queued, background }

    case waiting(Waiting)
    case inProgress(Progress)
    case done

    /// What is known about a chat. Only `asks` comes from a model or a heuristic (`TurnTriage`); the rest is exact.
    public struct Facts: Equatable, Sendable {
        /// An approval, an access request or a handoff card.
        public var approval = false
        public var question = false
        /// A browser tab parked for the user.
        public var browser = false
        public var running = false
        /// Continues by itself after a usage limit resets.
        public var limit = false
        public var restart = false
        public var failed = false
        /// The coordinator stopped the chat and nothing continued it.
        public var coordinatorPaused = false
        public var queued = false
        /// The final message asks the user something.
        public var asks = false
        public var important = false
        public var pullRequest = false
        public var background = false
        public init() {}
    }

    public static func of(_ facts: Facts) -> Self {
        // Open requests stop the agent, so they win over a running turn.
        if facts.approval { return .waiting(.approval) }
        if facts.question { return .waiting(.question) }
        if facts.browser { return .waiting(.browser) }
        if facts.running { return .inProgress(.running) }
        if facts.limit { return .inProgress(.limit) }
        if facts.restart { return .inProgress(.restart) }
        // A failed turn or a stop by the coordinator pauses the queue, so queued messages do not move it on.
        if facts.failed { return .waiting(.failed) }
        if facts.coordinatorPaused { return .waiting(.coordinatorPaused) }
        if facts.queued { return .inProgress(.queued) }
        // A question stays visible while a dev server or a watcher keeps running.
        if facts.asks { return .waiting(.reply) }
        if facts.important { return .waiting(.important) }
        if facts.pullRequest { return .waiting(.pullRequest) }
        return facts.background ? .inProgress(.background) : .done
    }
}

/// A short line about a finished turn for lists and notifications, taken from the answer itself:
/// its last question when it asks one, otherwise its first sentences. No model call.
public enum TurnRecap {
    public static let limit = 200

    public static func make(_ answer: String) -> String? {
        let lines = plainLines(answer)
        guard !lines.isEmpty else { return nil }
        if let question = lines.last(where: { $0.hasSuffix("?") }), question.count <= limit { return question }
        return opening(lines)
    }

    /// The first sentences of `plainLines`, even when a later line asks something.
    static func opening(_ lines: [String]) -> String? {
        guard !lines.isEmpty else { return nil }
        var recap = ""
        // At most two sentences; one is enough once it is long.
        for (index, sentence) in sentences(lines.joined(separator: " ")).enumerated() {
            recap += (recap.isEmpty ? "" : " ") + sentence
            if index == 1 || recap.count >= 80 { break }
        }
        return recap.count > limit ? String(recap.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…" : recap
    }

    /// Lines without code blocks, tables and Markdown markup.
    static func plainLines(_ text: String) -> [String] {
        var result: [String] = [], fenced = false
        for raw in text.components(separatedBy: .newlines) {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") { fenced.toggle(); continue }
            if fenced || trimmed.hasPrefix("|") || trimmed.hasPrefix("<") { continue }
            var line = trimmed.replacingOccurrences(of: #"!?\[([^\]]*)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
            line = line.replacingOccurrences(of: #"^((#{1,6}|[-*+]|\d+[.)]|>)\s+|\[[ xX]\]\s+|\[![A-Za-z]+\]\s*)*"#, with: "", options: .regularExpression)
            line = line.replacingOccurrences(of: #"\*\*|__|`"#, with: "", options: .regularExpression)
            line = line.trimmingCharacters(in: .whitespaces)
            if !line.isEmpty, line.contains(where: \.isLetter) { result.append(line) }
        }
        return result
    }

    static func sentences(_ text: String) -> [String] {
        // Split only where punctuation is followed by a space, so "2.1.292" stays whole;
        // a part starting in lower case ("e.g. this") belongs to the previous one.
        var result: [String] = []
        let pattern = try! NSRegularExpression(pattern: #"(?<=[.!?…])\s+"#)
        var start = text.startIndex
        let matches = pattern.matches(in: text, range: NSRange(text.startIndex..., in: text))
        for match in matches.map(Optional.some) + [nil] {
            let end = match.flatMap { Range($0.range, in: text)?.lowerBound } ?? text.endIndex
            let part = String(text[start..<end]).trimmingCharacters(in: .whitespaces)
            if let match, let range = Range(match.range, in: text) { start = range.upperBound } else { start = text.endIndex }
            guard !part.isEmpty else { continue }
            if let last = result.last, part.first?.isLowercase == true { result[result.count - 1] = last + " " + part }
            else { result.append(part) }
        }
        return result
    }
}
