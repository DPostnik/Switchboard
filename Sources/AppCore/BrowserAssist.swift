import Foundation

/// A tab an agent parked for the user (`browser_assist`). Written only by `BrowserRuntime/assist.py`.
public struct ParkedTab: Codable, Equatable, Sendable, Identifiable {
    public static let waiting = "waiting", closeUncertain = "close_uncertain"
    public var session: String
    /// The browser environment, which belongs to one chat.
    public var environment: UUID
    public var site: String
    public var reason: String
    public var state: String
    public var parkedAt: Date
    /// New for every parking: the same tab can be parked again. Nil in entries of an older runtime.
    public var parkId: String?
    public var id: String { session }
    public init(session: String, environment: UUID, site: String, reason: String, state: String = ParkedTab.waiting, parkedAt: Date, parkId: String? = nil) {
        self.session = session; self.environment = environment; self.site = site
        self.reason = reason; self.state = state; self.parkedAt = parkedAt; self.parkId = parkId
    }
}

/// The app's side of a parked tab. Only the app writes it; the runtime reads `doneAt` and `deadlineAt`.
public struct ParkedTabClock: Codable, Equatable, Sendable {
    public var doneAt: Date?
    public var lastActivityAt: Date?
    /// Set before the continuation is queued, so an idle chat gets it at most once.
    public var continuationQueuedAt: Date?
    public var deadlineAt: Date
    /// The parking this clock answers; the runtime ignores an answer to another one.
    public var parkId: String?
    public init(tab: ParkedTab) { deadlineAt = BrowserWaitLimit.deadline(since: tab.parkedAt); parkId = tab.parkId }
    public func belongs(to tab: ParkedTab) -> Bool { parkId == tab.parkId }

    /// Keeps the deadline in step with the other fields.
    public mutating func refresh(tab: ParkedTab, activity: Date? = nil) {
        if let activity, activity > lastActivityAt ?? tab.parkedAt { lastActivityAt = activity }
        deadlineAt = BrowserWaitLimit.deadline(since: tab.parkedAt, lastActivity: lastActivityAt, done: doneAt)
    }
}

/// How long an unattended browser tab may stay open (user decision 2026-12-23).
public enum BrowserWaitLimit {
    public static let idle: TimeInterval = 600
    public static let hard: TimeInterval = 1800

    /// User activity restarts the idle limit up to the hard limit. After Done the agent gets a full idle limit to take the tab back.
    public static func deadline(since: Date, lastActivity: Date? = nil, done: Date? = nil) -> Date {
        if let done { return done.addingTimeInterval(idle) }
        return min(max(since, lastActivity ?? since).addingTimeInterval(idle), since.addingTimeInterval(hard))
    }

    /// A browser that nobody uses: counts from the last browser call while its chat works, so every call extends it, and
    /// from the end of the work after that (user decision 2026-12-24).
    public static let grace: TimeInterval = 180

    /// A Chrome with only blank tabs after the last turn: the runtime's own 90 s only help while the agent still works.
    public static let blank: TimeInterval = 10

    /// Without a hard limit: a person may still be typing in a page that a chat left open.
    public static func chatDeadline(since: Date, lastActivity: Date?, limit: TimeInterval) -> Date {
        max(since.addingTimeInterval(limit), (lastActivity ?? .distantPast).addingTimeInterval(idle))
    }

    /// Blank tabs hold no work of a person, so input there (an earlier CAPTCHA click) delays the quit only while it is fresh.
    public static let blankActivity: TimeInterval = 30
    public static func blankDeadline(since: Date, lastActivity: Date?) -> Date {
        max(since.addingTimeInterval(blank), (lastActivity ?? .distantPast).addingTimeInterval(blankActivity))
    }
}

public struct ParkedTabStore: Sendable {
    public let directory: URL
    public init(root: URL = BrowserEnvironmentStore.directory) { directory = root.appendingPathComponent("assist", isDirectory: true) }

    /// Tabs that still concern the user. Damaged, foreign and ended entries are skipped.
    public func load() -> [(tab: ParkedTab, clock: ParkedTabClock?)] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.compactMap { name -> (tab: ParkedTab, clock: ParkedTabClock?)? in
            guard name.wholeMatch(of: /[0-9a-f]{32}\.json/) != nil,
                  let tab: ParkedTab = read(name), tab.session + ".json" == name,
                  [ParkedTab.waiting, ParkedTab.closeUncertain].contains(tab.state) else { return nil }
            return (tab, read(tab.session + ".app.json"))
        }.sorted { $0.tab.parkedAt < $1.tab.parkedAt }
    }

    public func save(_ clock: ParkedTabClock, session: String) throws {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .secondsSince1970
        let file = directory.appendingPathComponent(session + ".app.json")
        try encoder.encode(clock).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    private func read<T: Decodable>(_ name: String) -> T? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)), data.count <= 16_384 else { return nil }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .secondsSince1970
        return try? decoder.decode(T.self, from: data)
    }
}
