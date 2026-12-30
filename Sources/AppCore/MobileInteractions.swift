import Foundation
import AgentContract

// Mac side of phone questions. Kept out of MobileRemote.swift, which the iOS target compiles without AgentContract.
extension RemoteInteraction {
    /// The phone form of a pending request; nil for approvals. Never answerable when anything had to be cut.
    public init?(_ interaction: AgentInteraction) {
        var lossy = false
        func clip(_ text: String, _ limit: Int) -> String {
            guard text.count > limit else { return text }
            lossy = true; return String(text.prefix(limit))
        }
        func fields(_ list: [AgentInteraction.Field]) -> [RemoteQuestion] {
            if list.count > Self.questionLimit { lossy = true }
            return list.prefix(Self.questionLimit).map { field in
                if field.options.count > Self.optionLimit { lossy = true }
                return RemoteQuestion(id: clip(field.id, Self.textLimit), header: field.header.map { clip($0, Self.headerLimit) },
                    text: clip(field.text, Self.textLimit),
                    options: field.options.prefix(Self.optionLimit).map {
                        RemoteQuestionOption(label: clip($0.label, Self.labelLimit), description: $0.description.map { clip($0, Self.descriptionLimit) },
                                             preview: $0.preview.map { clip($0, Self.previewLimit) })
                    }, secret: field.secret ? true : nil, required: field.required)
            }
        }
        var reason: MacOnly?
        // Asked of the whole list: a secret field past `questionLimit` is not among the published questions.
        let hasSecret = interaction.fields.contains(where: \.secret)
        let id = interaction.id.uuidString
        switch interaction.kind {
        case .approval: return nil
        case .questions(let list):
            self.init(id: id, kind: .questions, questions: fields(list), canAnswer: true, canDecline: false)
        case .form(let message, let list):
            self.init(id: id, kind: .form, message: clip(message, Self.messageLimit), questions: fields(list), canAnswer: true, canDecline: true)
        case .link(let message, _):
            self.init(id: id, kind: .link, message: clip(message, Self.messageLimit), questions: [], canAnswer: false, canDecline: true)
            reason = .link
        case .unsupported(let message):
            self.init(id: id, kind: .unsupported, message: clip(message, Self.messageLimit), questions: [], canAnswer: false, canDecline: true)
            reason = .unsupported
        }
        // Over the budget: drop the explanations first, then shorten what is left. Either way the phone cannot answer.
        if characters > Self.characterBudget {
            lossy = true
            for index in questions.indices {
                questions[index].options = questions[index].options.map { RemoteQuestionOption(label: $0.label) }
            }
        }
        if characters > Self.characterBudget {
            message = message.map { String($0.prefix(500)) }
            for index in questions.indices {
                questions[index].text = String(questions[index].text.prefix(500))
                questions[index].id = String(questions[index].id.prefix(500))
                questions[index].options = questions[index].options.map { RemoteQuestionOption(label: String($0.label.prefix(100))) }
            }
        }
        if reason == nil, hasSecret { reason = .secret }
        if reason == nil, lossy { reason = .tooLarge }
        if let reason { canAnswer = false; macOnly = reason.rawValue }
    }

    /// The whole request without the phone limits; nil when it has a secret field or is not a form.
    public static func full(for interaction: AgentInteraction) -> Self? {
        let kind: Kind, message: String?
        switch interaction.kind {
        case .questions: (kind, message) = (.questions, nil)
        case .form(let text, _): (kind, message) = (.form, text)
        case .approval, .link, .unsupported: return nil
        }
        guard !interaction.fields.contains(where: \.secret) else { return nil }
        return Self(id: interaction.id.uuidString, kind: kind, message: message, questions: interaction.fields.map { field in
            RemoteQuestion(id: field.id, header: field.header, text: field.text,
                           options: field.options.map { RemoteQuestionOption(label: $0.label, description: $0.description, preview: $0.preview) },
                           allowsOther: field.allowsCustomAnswer, required: field.required)
        }, canAnswer: true, canDecline: kind == .form)
    }
    /// The text that `RemoteInteractionDetail` sends in pages: one JSON for one request.
    public static func fullJSON(for interaction: AgentInteraction) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return full(for: interaction).flatMap { try? encoder.encode($0) }.map { String(decoding: $0, as: UTF8.self) }
    }
    public static func fullDigest(for interaction: AgentInteraction) -> String? { fullJSON(for: interaction).map(RemoteQueuedMessage.textHash) }
    /// Checks answers against every field, like `validate(answers:)`, and returns what the agent gets: the value of a chosen option
    /// instead of its label.
    @discardableResult public static func validateFull(answers: [String: String], for interaction: AgentInteraction) throws -> [String: String] {
        guard let full = full(for: interaction) else { throw RemoteFailure.invalidCommand }
        try full.validate(answers: answers)
        return interaction.fields.reduce(into: answers) { result, field in
            if let option = field.options.first(where: { $0.label == answers[field.id] }) { result[field.id] = option.value }
        }
    }
}

private extension AgentInteraction {
    var fields: [Field] {
        switch kind {
        case .questions(let list), .form(_, let list): list
        case .approval, .link, .unsupported: []
        }
    }
}
