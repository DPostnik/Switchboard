import AppCore
import Foundation

/// A tile of the Overview page. The first five need the user; the last two only inform.
enum OverviewCategory: String, Hashable, CaseIterable {
    case questions, decisions, attention, merge, notices, working, done

    var needsUser: Bool { self != .working && self != .done }

    func title(language: AppLanguage = L10n.language) -> String {
        switch self {
        case .questions: L10n.text("Вопросы агентов", "Agent questions", language: language)
        case .decisions: L10n.text("Решения", "Decisions", language: language)
        case .attention: L10n.text("Требует внимания", "Needs attention", language: language)
        case .merge: L10n.text("Ветки к слиянию", "Branches to merge", language: language)
        case .notices: L10n.text("Уведомления", "Notifications", language: language)
        case .working: L10n.text("В работе", "In progress", language: language)
        case .done: L10n.text("Сделано", "Done", language: language)
        }
    }

    init(_ item: OverviewWaitingItem) {
        self = switch item {
        case .chat(_, .failed), .important, .autonomyEvent, .pullRequest: .attention
        case .chat, .card, .browser: .questions
        case .notice: .notices
        }
    }
    init(_ item: AutonomyBacklogRunsView.Item) {
        self = switch item {
        case .blocked, .notice, .stopped: .attention
        case .active: .working
        case .ready, .unpushed: .merge
        }
    }
}

/// One card of a category page.
enum OverviewCategoryItem: Identifiable {
    case waiting(OverviewWaitingGroup.Entry), unread(OverviewChat), run(AutonomyBacklogRunsView.Item)
    case duplicate(AutonomyBacklogDuplicateWarning), autoReady(AutonomyAutoReadyEntry)
    case done(OverviewDoneEntry), event(OverviewAutonomyEvent)
    case backupAlert(BackupRemoteErrorCode)
    /// Messages of the chat wait for its session, which did not come back from Google Drive.
    case coldRestoreAlert(chatID: String, projectID: UUID, title: String, code: ColdSessionErrorCode)

    var id: String {
        switch self {
        case .waiting(let entry): entry.item.id(in: entry.project)
        case .unread(let chat): "unread:" + chat.id
        case .run(let item): item.id
        case .duplicate(let warning): "duplicate:" + warning.id
        case .autoReady(let entry): "auto-ready:" + entry.id
        case .done(let entry): "done:" + entry.id
        case .event(let event): "event:\(event.id)"
        case .backupAlert(let code): "backup:" + code.rawValue
        case .coldRestoreAlert(let chatID, _, _, _): "cold-restore:" + chatID
        }
    }
    var projectID: UUID? {
        switch self {
        case .waiting(let entry): entry.project
        case .unread(let chat): chat.chat.projectID
        case .run(let item): item.projectID
        case .duplicate(let warning): warning.projectID
        case .autoReady(let entry): entry.projectID
        case .done(let entry): entry.projectID
        case .event(let event): event.projectID
        case .backupAlert: nil
        case .coldRestoreAlert(_, let projectID, _, _): projectID
        }
    }
}

enum OverviewCategoryLayout {
    /// A page with more items shows no list (Daniil, 2026-12-28).
    static let pageLimit = 7

    static func needsDeck(_ count: Int) -> Bool { count > pageLimit }

    /// The items of a page; an index past the end, after items have left, gives the last page.
    static func page<Item>(_ items: [Item], _ index: Int) -> (items: [Item], index: Int, count: Int) {
        let count = max(1, (items.count + pageLimit - 1) / pageLimit), index = min(max(0, index), count - 1)
        return (Array(items.dropFirst(index * pageLimit).prefix(pageLimit)), index, count)
    }
}

/// What the tiles count and the category pages list, for all projects or one.
struct OverviewCategories {
    /// How many items of a category belong to a project; nil for items of no project.
    struct Share: Equatable {
        let projectID: UUID?
        let count: Int
    }
    private var items: [OverviewCategory: [OverviewCategoryItem]] = [:]
    /// The review of decisions lists them itself, so only their numbers are here.
    let backlogDecisions: Int, incidentDecisions: Int
    /// The projects of the chats in progress, one entry per chat. The page shows these chats in project tiles, not as cards.
    let workingChatProjects: [UUID]

    init(waiting: [OverviewWaitingGroup.Entry] = [], unread: [OverviewChat] = [], runs: [AutonomyBacklogRunsView.Item] = [], duplicates: [AutonomyBacklogDuplicateWarning] = [],
         autoReady: [AutonomyAutoReadyEntry] = [], done: [OverviewDoneEntry] = [], events: [OverviewAutonomyEvent] = [], workingChatProjects: [UUID] = [],
         backlogDecisions: Int = 0, incidentDecisions: Int = 0, backupAlert: BackupRemoteErrorCode? = nil, coldRestoreAlerts: [OverviewCategoryItem] = []) {
        self.workingChatProjects = workingChatProjects
        self.backlogDecisions = backlogDecisions; self.incidentDecisions = incidentDecisions
        items[.attention] = (backupAlert.map { [.backupAlert($0)] } ?? []) + coldRestoreAlerts
        for entry in waiting { items[OverviewCategory(entry.item), default: []].append(.waiting(entry)) }
        for item in runs { items[OverviewCategory(item), default: []].append(.run(item)) }
        items[.attention, default: []] += duplicates.map { .duplicate($0) }
        items[.notices, default: []] += unread.map { .unread($0) }
        items[.working, default: []] += autoReady.map { .autoReady($0) }
        // An open event waits for the user in `attention`. A trouble is no finished work, also after it was resolved.
        let reports = events.filter { !$0.isOpen && ($0.kind == .digest || $0.kind == .deliverables) }
        let settled = done.map { (date: $0.at, item: OverviewCategoryItem.done($0)) } + reports.map { (date: $0.updatedAt, item: .event($0)) }
        items[.done] = settled.sorted { $0.date > $1.date }.map(\.item)
    }

    func items(_ category: OverviewCategory) -> [OverviewCategoryItem] { items[category] ?? [] }

    func count(_ category: OverviewCategory) -> Int {
        switch category {
        case .decisions: backlogDecisions + incidentDecisions
        case .working: items(category).count + workingChatProjects.count
        default: items(category).count
        }
    }
    /// The categories with something in them, in the order of the tiles.
    func shown(needsUser: Bool) -> [OverviewCategory] { OverviewCategory.allCases.filter { $0.needsUser == needsUser && count($0) > 0 } }

    /// The projects of a tile's items, the largest share first.
    func shares(_ category: OverviewCategory) -> [Share] {
        Self.shares((category == .working ? workingChatProjects : []) + items(category).map(\.projectID))
    }
    static func shares(_ projects: [UUID?]) -> [Share] {
        var order: [UUID?] = [], counts: [UUID?: Int] = [:]
        for project in projects {
            if counts[project] == nil { order.append(project) }
            counts[project, default: 0] += 1
        }
        return order.enumerated().map { (index: $0.offset, share: Share(projectID: $0.element, count: counts[$0.element] ?? 0)) }
            .sorted { ($1.share.count, $0.index) < ($0.share.count, $1.index) }.map(\.share)
    }
    /// "switchboard 8 · acedia 4 · super-wiki 2", and "…" for the projects after the third.
    static func breakdown(_ shares: [Share], name: (UUID?) -> String) -> String {
        (shares.prefix(3).map { "\(name($0.projectID)) \($0.count)" } + (shares.count > 3 ? ["…"] : [])).joined(separator: " · ")
    }
}

extension WorkspaceModel {
    /// Nil `projectID`: all projects.
    func overviewCategories(projectID: UUID?, now: Date = Date()) -> OverviewCategories {
        func shows(_ id: UUID?) -> Bool { projectID == nil || id == projectID }
        let decisions = autonomyDecisionItems(projectID: projectID)
        let incidents = decisions.count(where: \.isIncident)
        // A hidden project has a page too.
        let chats = if let project = projectID.flatMap(project) { overviewChats(for: project) } else { overviewChats }
        return OverviewCategories(
            waiting: overviewWaiting.filter { shows($0.project) },
            unread: overviewUnreadDone.filter { shows($0.chat.projectID) },
            runs: AutonomyBacklogRunsView.items(model: self, executor: autonomyBacklogExecutor, projectID: projectID),
            duplicates: autonomyBacklogGrooming.duplicateWarnings.filter { shows($0.projectID) },
            autoReady: autoReadyOverviewItems(projectID: projectID),
            done: overviewRecentDone(now: now).filter { shows($0.projectID) },
            events: autonomyIntake.overviewEvents.filter { shows($0.projectID) },
            workingChatProjects: chats.compactMap { if case .inProgress = $0.state { $0.chat.projectID } else { nil } },
            backlogDecisions: decisions.count - incidents, incidentDecisions: incidents,
            backupAlert: projectID == nil ? backupAttentionCode : nil, coldRestoreAlerts: coldRestoreAlerts(projectID: projectID))
    }
}
