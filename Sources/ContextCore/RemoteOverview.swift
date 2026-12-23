import Foundation

extension RemoteOverview {
    /// `cards` are the overview's cards that have not expired; their actions stay on the Mac.
    public init(overview: ProjectOverview?, failure: ProjectOverviewFile.Failure?, file: String, cards: [ProjectOverview.Card], routines: [Routine]) {
        self.init(routines: routines)
        if let failure { (problem, problemDetail) = failure.remote(file: file) }
        guard let overview else { return }
        generatedAt = overview.generatedAt.ISO8601Format()
        skippedCards = overview.skippedCards > 0 ? overview.skippedCards : nil
        skippedEvents = overview.skippedEvents > 0 ? overview.skippedEvents : nil
        metricsInvalid = overview.metricsInvalid ? true : nil
        self.cards = overview.cards.map { _ in
            cards.map { Card(id: $0.id, kind: $0.kind.rawValue, title: $0.title, summary: $0.summary, body: $0.body, url: $0.url?.absoluteString,
                             createdAt: $0.createdAt?.ISO8601Format(), expiresAt: $0.expiresAt?.ISO8601Format()) }
        }
        metrics = overview.metrics.map { Metrics(title: $0.title, columns: $0.columns, rows: $0.rows.map { .init(label: $0.label, values: $0.values) }) }
        events = overview.events?.map { Event(id: $0.id, at: $0.at.ISO8601Format(), text: $0.text, tone: $0.tone.rawValue, url: $0.url?.absoluteString) }
    }

    /// The copy that fits into `limit` encoded bytes: the oldest events go first, then card bodies, the last card's first.
    /// Cards and routines themselves go only when that is not enough.
    public func limited(to limit: Int = byteLimit) -> RemoteOverview {
        var result = self
        func fits() -> Bool { (try? JSONEncoder().encode(result).count).map { $0 <= limit } ?? false }
        while !fits(), let oldest = result.events?.indices.min(by: { result.events![$0].at < result.events![$1].at }) {
            result.events?.remove(at: oldest); result.droppedEvents = (result.droppedEvents ?? 0) + 1
        }
        for index in (result.cards ?? []).indices.reversed() where result.cards?[index].body != nil && !fits() {
            result.cards?[index].body = nil; result.cards?[index].bodyOnMac = true
        }
        while !fits(), result.routines.count > 10 {
            result.routines.removeLast(); result.droppedRoutines = (result.droppedRoutines ?? 0) + 1
        }
        while !fits(), result.cards?.isEmpty == false {
            result.cards?.removeLast(); result.droppedCards = (result.droppedCards ?? 0) + 1
        }
        return result
    }
}

extension ProjectOverviewFile.Failure {
    fileprivate func remote(file: String) -> (String, String?) {
        switch self {
        case .badPath: ("badPath", file)
        case .missing: ("missing", file)
        case .notReadable: ("notReadable", file)
        case .tooLarge: ("tooLarge", file)
        case .invalid(.notJSON): ("damaged", file)
        case .invalid(.unsupportedVersion): ("unsupportedVersion", nil)
        case .invalid(.missingField(let field)): ("missingField", field)
        }
    }
}

extension RemoteChatState {
    public init(_ state: ChatState, summary: String?, routine: Bool) {
        let hidden: Bool? = routine ? true : nil
        switch state {
        case .waiting(let reason):
            self.init(section: "waiting", reason: "\(reason)", summary: summary, ownCard: reason.hasOwnCard ? true : nil, routine: hidden)
        case .inProgress(let reason): self.init(section: "progress", reason: "\(reason)", routine: hidden)
        case .done: self.init(section: "done", summary: summary, routine: hidden)
        }
    }
}
