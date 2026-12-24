import Foundation

/// Matching and ranking for the command palette (Cmd+K). Every word of the query must occur in the title or the
/// detail (a chat's project); title matches outrank detail matches, word starts outrank inner substrings, and a
/// title that only contains the letters in order (fuzzy) ranks last. Ties go to the most recent entry.
public enum PaletteSearch {
    public struct Candidate<ID: Hashable & Sendable>: Sendable {
        public var id: ID
        public var title: String
        /// Secondary text that also matches, ranked below the title: the project of a chat, the path of a project.
        public var detail: String
        /// Newer first among equal matches; nil keeps the given order (actions).
        public var recency: Date?
        public init(id: ID, title: String, detail: String = "", recency: Date? = nil) {
            self.id = id; self.title = title; self.detail = detail; self.recency = recency
        }
    }

    /// Case, diacritics (ё = е) and width are ignored.
    public static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    static func words(_ folded: String) -> [Substring] {
        folded.split { !$0.isLetter && !$0.isNumber }
    }

    /// Match score of `query`; nil when a word of the query is missing. An empty query matches everything with 0.
    public static func score(query: String, title: String, detail: String = "") -> Int? {
        let folded = fold(query).trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = folded.split(whereSeparator: \.isWhitespace)
        guard !tokens.isEmpty else { return 0 }
        let title = fold(title), detail = fold(detail)
        let titleWords = words(title), detailWords = words(detail)
        var total = 0
        for token in tokens {
            if title.hasPrefix(token) { total += 100 }
            else if titleWords.contains(where: { $0.hasPrefix(token) }) { total += 80 }
            else if title.contains(token) { total += 50 }
            else if detailWords.contains(where: { $0.hasPrefix(token) }) { total += 30 }
            else if detail.contains(token) { total += 20 }
            else if token.count >= 2, isSubsequence(token, of: title) { total += 10 }
            else { return nil }
        }
        if title == folded { total += 100 } else if tokens.count > 1, title.hasPrefix(folded) { total += 50 }
        return total
    }

    /// Matching candidates, best first; equal scores newest first, then in the given order. `limit` caps the result.
    public static func rank<ID>(_ candidates: [Candidate<ID>], query: String, limit: Int = .max) -> [ID] {
        let scored = candidates.enumerated().compactMap { offset, candidate in
            score(query: query, title: candidate.title, detail: candidate.detail).map { (candidate, $0, offset) }
        }
        return scored.sorted { a, b in
            if a.1 != b.1 { return a.1 > b.1 }
            switch (a.0.recency, b.0.recency) {
            case let (x?, y?) where x != y: return x > y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.2 < b.2
            }
        }.prefix(max(0, limit)).map(\.0.id)
    }

    static func isSubsequence(_ needle: Substring, of haystack: String) -> Bool {
        var remaining = needle[...]
        for character in haystack where character == remaining.first {
            remaining = remaining.dropFirst()
            if remaining.isEmpty { return true }
        }
        return remaining.isEmpty
    }
}

/// What the sidebar shows besides the saved state: its search text and which projects are open and how far.
/// The view owns these; the chat shortcuts (Cmd+1…9, previous/next chat) read a copy to follow the visible list.
public struct SidebarListing: Equatable, Sendable {
    public var search = ""
    /// Projects opened while the search is empty.
    public var expanded: Set<UUID> = []
    /// Projects closed during a search; every matching project starts open.
    public var collapsedInSearch: Set<UUID> = []
    /// Chats shown per project after "Show more"; absent shows one page.
    public var visibleCounts: [UUID: Int] = [:]
    public var pageSize = 5
    /// During a search, chat rows shown under the open projects before "Show all"; nil shows every match.
    public var searchLimit: Int?
    /// Done chats last updated before this fold into their project's "Done" line; nil folds none.
    public var doneBefore: Date?
    /// Rows shown under an opened "Done" line; absent while it is closed.
    public var doneCounts: [UUID: Int] = [:]
    /// A project shows at least this many chats, so one with only done chats does not open to a single line.
    public static let minimumRows = 3
    public init(search: String = "", expanded: Set<UUID> = [], collapsedInSearch: Set<UUID> = [], visibleCounts: [UUID: Int] = [:], pageSize: Int = 5,
                searchLimit: Int? = nil, doneBefore: Date? = nil, doneCounts: [UUID: Int] = [:]) {
        self.search = search; self.expanded = expanded; self.collapsedInSearch = collapsedInSearch
        self.visibleCounts = visibleCounts; self.pageSize = pageSize; self.searchLimit = searchLimit
        self.doneBefore = doneBefore; self.doneCounts = doneCounts
    }

    public func isExpanded(_ project: UUID) -> Bool {
        search.isEmpty ? expanded.contains(project) : !collapsedInSearch.contains(project)
    }
    /// How many of a project's chats are shown before "Show more" (without the search's row limit).
    public func limit(_ project: UUID, chatCount: Int) -> Int {
        search.isEmpty ? (visibleCounts[project] ?? pageSize) : chatCount
    }
}

/// A project as the sidebar lists it: its chats matching the search, in sidebar order, and how many are shown.
public struct SidebarSection: Equatable, Sendable {
    public let project: Project
    public let chats: [Chat]
    /// The chats behind the "Done" line, not in `chats`.
    public let done: [Chat]
    public let expanded: Bool
    /// Rows under the header: one page or the "Show more" count, or during a search the project's share of the
    /// row limit (a closed project keeps one page for its opening animation).
    public let limit: Int
}

/// The sidebar's projects with the search applied; `hidden` matching chats wait behind "Show all".
public struct SidebarSections: Equatable, Sendable {
    public var sections: [SidebarSection] = []
    /// Matching chats under the open projects, shown or not.
    public var matching = 0
    public var hidden = 0
    public init() {}
}

/// The sidebar's filters for its search field, shared by the list itself and the chat shortcuts.
extension SavedState {
    private func projectMatches(_ project: Project, search: String) -> Bool {
        project.name.localizedCaseInsensitiveContains(search) || project.path.localizedCaseInsensitiveContains(search)
    }
    public func sidebarShowsFavorite(_ chat: Chat, search: String) -> Bool {
        search.isEmpty || chat.title.localizedCaseInsensitiveContains(search)
            || projects.contains { $0.id == chat.projectID && projectMatches($0, search: search) }
    }
    public func sidebarShowsProject(_ project: Project, search: String) -> Bool {
        search.isEmpty || projectMatches(project, search: search)
            || chats.contains { $0.projectID == project.id && !$0.isArchived && $0.title.localizedCaseInsensitiveContains(search) }
    }
    public func sidebarShowsChat(_ chat: Chat, in project: Project, search: String) -> Bool {
        search.isEmpty || projectMatches(project, search: search) || chat.title.localizedCaseInsensitiveContains(search)
    }

    /// A scheduled run's or handler chat in a project with the Overview module: the project's routines block lists it instead.
    /// Pinning it or writing in it brings it to the sidebar. Runs from builds that did not mark their chat stay listed.
    public func sidebarHides(_ chat: Chat) -> Bool {
        guard chat.scheduledJobID != nil || chat.isScheduledRecord || chat.isOverviewHandler, !chat.isPinned, chat.userJoined != true else { return false }
        return projects.contains { $0.id == chat.projectID && $0.hasOverviewModule }
    }

    /// Chats outside the archive in stored order. By index: iterating the elements copies every archived chat.
    public func activeChats() -> [Chat] {
        let chats = chats
        return chats.indices.filter { chats[$0].archived != true }.map { chats[$0] }
    }

    /// Active chats per project in sidebar order (`orderedChats`), without `sidebarHides`; `active` is `activeChats()`, which callers may keep.
    public func activeChatsByProject(_ active: [Chat]? = nil) -> [UUID: [Chat]] {
        Dictionary(grouping: (active ?? activeChats()).filter { !sidebarHides($0) }, by: \.projectID).mapValues(Self.sidebarOrdered)
    }

    /// The listed projects and their chats; `chatsByProject` is `activeChatsByProject()`, which callers may keep
    /// between renders. `folds` tells which chats go behind the "Done" line; a search shows every match in place.
    public func sidebarSections(_ listing: SidebarListing, chatsByProject: [UUID: [Chat]]? = nil, folds: ((Chat) -> Bool)? = nil) -> SidebarSections {
        let grouped = chatsByProject ?? activeChatsByProject()
        let search = listing.search
        var result = SidebarSections()
        var remaining = search.isEmpty ? nil : listing.searchLimit
        for project in visibleProjects {
            let chats = grouped[project.id] ?? []
            var matching: [Chat], done: [Chat] = []
            if search.isEmpty || projectMatches(project, search: search) { matching = chats }
            else {
                matching = chats.filter { $0.title.localizedCaseInsensitiveContains(search) }
                guard !matching.isEmpty else { continue }
            }
            if search.isEmpty, let folds { (matching, done) = Self.foldingDone(matching, folds) }
            let expanded = listing.isExpanded(project.id)
            var limit = listing.limit(project.id, chatCount: matching.count)
            if !expanded, !search.isEmpty {
                limit = min(matching.count, listing.pageSize)
            } else if expanded, !search.isEmpty {
                result.matching += matching.count
                if let left = remaining {
                    limit = min(matching.count, left)
                    remaining = left - limit
                    result.hidden += matching.count - limit
                }
            }
            result.sections.append(SidebarSection(project: project, chats: matching, done: done, expanded: expanded, limit: limit))
        }
        return result
    }

    private static func foldingDone(_ chats: [Chat], _ folds: (Chat) -> Bool) -> (shown: [Chat], done: [Chat]) {
        let done = chats.map(folds)
        var spare = SidebarListing.minimumRows - done.count { !$0 }
        var result: (shown: [Chat], done: [Chat]) = ([], [])
        for (chat, isDone) in zip(chats, done) {
            if isDone, spare <= 0 { result.done.append(chat); continue }
            if isDone { spare -= 1 }
            result.shown.append(chat)
        }
        return result
    }

    /// Chat rows of the sidebar from top to bottom: favorites, then the shown chats of each open project.
    /// A favorite also appears under its project, as in the sidebar, so the N-th row is the N-th chat on screen.
    /// `includeCollapsed` also walks closed projects and chats behind "Show more" and "Done", in the same order.
    public func sidebarChatRows(_ listing: SidebarListing, includeCollapsed: Bool = false, folds: ((Chat) -> Bool)? = nil) -> [String] {
        var rows = visiblePinnedChats.filter { sidebarShowsFavorite($0, search: listing.search) }.map(\.id)
        for section in sidebarSections(listing, folds: folds).sections where includeCollapsed || section.expanded {
            rows += (includeCollapsed ? section.chats[...] : section.chats.prefix(section.limit)).map(\.id)
            rows += section.done.prefix(includeCollapsed ? section.done.count : listing.doneCounts[section.project.id] ?? 0).map(\.id)
        }
        return rows
    }

    /// Cmd+1…9: active chats of visible projects, most recently updated first - the command palette's order
    /// for an empty query, so its ⌘1…⌘9 hints match.
    public func recentChats(limit: Int = 9) -> [String] {
        let hidden = Set(projects.filter(\.isHidden).map(\.id))
        let active = chats.filter { !$0.isArchived && !hidden.contains($0.projectID) }
        return PaletteSearch.rank(active.map { PaletteSearch.Candidate(id: $0.id, title: $0.title, recency: $0.updated) },
                                  query: "", limit: limit)
    }

    /// The chat `offset` rows away from `current` in sidebar order, wrapping at the ends; each chat counts once.
    /// Closed projects count too, so the shortcut still moves when only the current chat is on screen.
    /// Without a current chat on the list, forward starts at the first chat and backward at the last.
    public func adjacentSidebarChat(from current: String?, offset: Int, listing: SidebarListing, folds: ((Chat) -> Bool)? = nil) -> String? {
        var seen: Set<String> = []
        let rows = sidebarChatRows(listing, includeCollapsed: true, folds: folds).filter { seen.insert($0).inserted }
        guard !rows.isEmpty, offset != 0 else { return nil }
        guard let current, let index = rows.firstIndex(of: current) else { return offset > 0 ? rows.first : rows.last }
        let count = rows.count
        return rows[((index + offset) % count + count) % count]
    }
}
