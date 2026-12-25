import CryptoKit
import Darwin
import Foundation

/// The project's Overview module (project settings, set only by the user). Nil on `Project` means off with default values.
public struct OverviewModule: Codable, Hashable, Sendable {
    public static let defaultDataFile = "runtime/overview.json"
    public static let defaultActionScript = "scripts/overview_action.py"

    public var enabled: Bool
    /// Relative path inside the project; nil means `defaultDataFile`.
    public var dataFile: String?
    /// Relative path inside the project; nil means `defaultActionScript`, empty means no script actions.
    public var actionScript: String?
    /// The agent of the handler chat (`AgentID` raw value) with its model and effort; nil follows the project's defaults.
    public var handlerAgent: String?
    public var handler: ModelChoice?

    public init(enabled: Bool = false, dataFile: String? = nil, actionScript: String? = nil, handlerAgent: String? = nil, handler: ModelChoice? = nil) {
        self.enabled = enabled; self.dataFile = dataFile; self.actionScript = actionScript
        self.handlerAgent = handlerAgent; self.handler = handler
    }

    public var resolvedDataFile: String { dataFile ?? Self.defaultDataFile }

    /// Default values as nil and trimmed paths; nil when nothing differs from an untouched, switched-off module.
    public var normalized: OverviewModule? {
        func trimmed(_ value: String?) -> String? { value?.trimmingCharacters(in: .whitespacesAndNewlines) }
        var value = self
        value.dataFile = trimmed(dataFile).flatMap { $0.isEmpty || $0 == Self.defaultDataFile ? nil : $0 }
        value.actionScript = trimmed(actionScript).flatMap { $0 == Self.defaultActionScript ? nil : $0 }
        if value.handlerAgent == nil || value.handler?.isEmpty == true { value.handler = nil }
        return value == OverviewModule() ? nil : value
    }

    /// The path's parts, or nil when it is absolute, empty or leaves the project.
    public static func components(_ path: String) -> [String]? {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0") else { return nil }
        let parts = path.split(separator: "/").map(String.init).filter { $0 != "." }
        return parts.isEmpty || parts.contains("..") ? nil : parts
    }
}

/// Version 1 of `runtime/overview.json`: data a project writes for the Overview page. Everything in it is untrusted text;
/// it never holds a command, a path to run or a prompt.
public struct ProjectOverview: Equatable, Sendable {
    public static let version = 1
    public enum Limit {
        public static let fileBytes = 256 * 1024
        public static let cards = 30, actions = 4
        public static let title = 120, summary = 300, body = 2_000
        /// The text a user sends with an action; it usually starts from a body.
        public static let input = 4_000
        public static let metricRows = 8, metricColumns = 4
        public static let events = 20
    }
    public static let staleAfter: TimeInterval = 24 * 3600

    public enum Failure: Error, Equatable, Sendable { case notJSON, unsupportedVersion, missingField(String) }

    public struct Card: Identifiable, Equatable, Sendable {
        public enum Kind: String, Sendable { case reply, browserAssist = "browser_assist", meeting, task }
        public let id: String
        public let kind: Kind
        public let title: String
        public let summary: String?
        public let body: String?
        public let url: URL?
        public let createdAt: Date?
        public let expiresAt: Date?
        public let actions: [Action]
        /// SHA-256 over everything above. An action names the digest of the card the user saw, so a changed card is refused.
        public let digest: String

        init(id: String, kind: Kind, title: String, summary: String?, body: String?, url: URL?, createdAt: Date?, expiresAt: Date?, actions: [Action]) {
            self.id = id; self.kind = kind; self.title = title; self.summary = summary; self.body = body; self.url = url
            self.createdAt = createdAt; self.expiresAt = expiresAt; self.actions = actions
            func time(_ date: Date?) -> String? { date.map { String(Int($0.timeIntervalSince1970)) } }
            let fields = [id, kind.rawValue, title, summary, body, url?.absoluteString, time(createdAt), time(expiresAt)] + actions.flatMap(\.digestFields)
            // An encoded list keeps the fields apart, whatever text they hold.
            let data = (try? JSONEncoder().encode(fields)) ?? Data()
            digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
    }

    public struct Action: Identifiable, Equatable, Sendable {
        public enum Handler: String, Sendable { case script, agent }
        public enum Style: String, Sendable { case primary, normal, destructive }
        public enum Input: Equatable, Sendable {
            case text(prefillsBody: Bool, required: Bool)
            case choice([Option], required: Bool)
        }
        public struct Option: Identifiable, Equatable, Sendable {
            public let id: String
            public let label: String
        }
        public let id: String
        public let label: String
        /// Nil for a handler or an input type this build does not know; such an action can never run.
        public let handler: Handler?
        public let style: Style
        public let confirm: Bool
        public let requiresMac: Bool
        public let input: Input?

        fileprivate var digestFields: [String?] {
            let form: [String?] = switch input {
            case nil: ["none"]
            case .text(let prefillsBody, let required): ["text", "\(prefillsBody)", "\(required)"]
            case .choice(let options, let required): ["choice", "\(required)", "\(options.count)"] + options.flatMap { [$0.id, $0.label] }
            }
            return [id, label, handler?.rawValue, style.rawValue, "\(confirm)", "\(requiresMac)"] + form
        }
    }

    public struct Metrics: Equatable, Sendable {
        public struct Row: Equatable, Sendable {
            public let label: String
            public let values: [Double]
        }
        public let title: String?
        public let columns: [String]
        public let rows: [Row]
    }

    public struct Event: Identifiable, Equatable, Sendable {
        public enum Tone: String, Sendable { case neutral, good, problem }
        public let id: String
        public let at: Date
        public let text: String
        public let tone: Tone
        public let url: URL?
    }

    public let generatedAt: Date
    /// Nil when the project does not send the block; the page then leaves it out.
    public let cards: [Card]?
    public let metrics: Metrics?
    public let events: [Event]?
    /// Scheduled job names the project keeps out of the routines block.
    public let hiddenJobs: Set<String>
    /// Cards and events that break the contract or its limits, and a metrics block that does.
    public let skippedCards: Int
    public let skippedEvents: Int
    public let metricsInvalid: Bool

    public func activeCards(at now: Date) -> [Card] { (cards ?? []).filter { $0.expiresAt.map { $0 > now } ?? true } }
    public func isStale(at now: Date) -> Bool { now.timeIntervalSince(generatedAt) > Self.staleAfter }
}

// MARK: - Parsing

extension ProjectOverview {
    public static func parse(_ data: Data) throws -> ProjectOverview {
        guard let root = try? JSONDecoder().decode(JSONValue.self, from: data), case .object = root else { throw Failure.notJSON }
        guard case .number(let number) = root["version"] else { throw Failure.missingField("version") }
        guard number == Double(version) else { throw Failure.unsupportedVersion }
        guard let generated = date(root["generated_at"]) else { throw Failure.missingField("generated_at") }

        let (cards, skippedCards) = list(root["action_cards"], limit: Limit.cards, card)
        let (events, skippedEvents) = list(root["event_feed"], limit: Limit.events, event)
        let metrics = metrics(root["metrics_strip"])
        return ProjectOverview(generatedAt: generated, cards: cards, metrics: metrics, events: events,
                               hiddenJobs: Set(root["routines_panel"]["hidden_jobs"].array.compactMap(\.string)),
                               skippedCards: skippedCards, skippedEvents: skippedEvents,
                               metricsInvalid: metrics == nil && root["metrics_strip"] != .null)
    }

    /// Valid items with unique IDs up to `limit`, and how many were left out. Nil when the block is missing.
    private static func list<Item: Identifiable>(_ value: JSONValue, limit: Int, _ parse: (JSONValue) -> Item?) -> ([Item]?, Int) {
        guard value != .null else { return (nil, 0) }
        guard case .array(let raw) = value else { return ([], 1) }
        var seen: Set<Item.ID> = [], items: [Item] = []
        for value in raw {
            guard items.count < limit else { break }
            if let item = parse(value), seen.insert(item.id).inserted { items.append(item) }
        }
        return (items, raw.count - items.count)
    }

    private static func card(_ value: JSONValue) -> Card? {
        guard let id = text(value["id"], limit: Limit.title), let title = text(value["title"], limit: Limit.title),
              let summary = optional(value["summary"], { text($0, limit: Limit.summary, allowsEmpty: true) }),
              let body = optional(value["body"], { text($0, limit: Limit.body, allowsEmpty: true) }),
              let created = optional(value["created_at"], date), let expires = optional(value["expires_at"], date),
              value["actions"].array.count <= Limit.actions else { return nil }
        let actions = value["actions"].array.compactMap(action)
        guard actions.count == value["actions"].array.count, Set(actions.map(\.id)).count == actions.count else { return nil }
        return Card(id: id, kind: value["kind"].string.flatMap(Card.Kind.init) ?? .task, title: title, summary: summary, body: body,
                    url: link(value["url"]), createdAt: created, expiresAt: expires, actions: actions)
    }

    private static func action(_ value: JSONValue) -> Action? {
        guard let id = value["id"].string, id.range(of: #"\A[a-z0-9_]{1,40}\z"#, options: .regularExpression) != nil,
              let label = text(value["label"], limit: Limit.title) else { return nil }
        let raw = value["input"], required = raw["required"].bool == true
        var input: Action.Input?, known = true
        switch raw["type"].string {
        case "text": input = .text(prefillsBody: raw["prefill"].string == "body", required: required)
        case "choice":
            let options = raw["options"].array.compactMap { option -> Action.Option? in
                guard let id = text(option["id"], limit: Limit.title), let label = text(option["label"], limit: Limit.title) else { return nil }
                return Action.Option(id: id, label: label)
            }
            guard !options.isEmpty, options.count == raw["options"].array.count, Set(options.map(\.id)).count == options.count else { return nil }
            input = .choice(options, required: required)
        default: known = raw == .null
        }
        return Action(id: id, label: label, handler: known ? value["handler"].string.flatMap(Action.Handler.init) : nil,
                      style: value["style"].string.flatMap(Action.Style.init) ?? .normal, confirm: value["confirm"].bool == true,
                      requiresMac: value["requires"].string == "mac", input: input)
    }

    private static func metrics(_ value: JSONValue) -> Metrics? {
        let columns = value["columns"].array, rows = value["rows"].array
        guard (1...Limit.metricColumns).contains(columns.count), (1...Limit.metricRows).contains(rows.count),
              let title = optional(value["title"], { text($0, limit: Limit.title, allowsEmpty: true) }) else { return nil }
        let names = columns.compactMap { text($0, limit: Limit.title) }
        let parsed = rows.compactMap { row -> Metrics.Row? in
            let values = row["values"].array.compactMap { value -> Double? in if case .number(let number) = value { number } else { nil } }
            guard let label = text(row["label"], limit: Limit.title), values.count == columns.count,
                  row["values"].array.count == columns.count else { return nil }
            return Metrics.Row(label: label, values: values)
        }
        guard names.count == columns.count, parsed.count == rows.count else { return nil }
        return Metrics(title: title, columns: names, rows: parsed)
    }

    private static func event(_ value: JSONValue) -> Event? {
        guard let id = text(value["id"], limit: Limit.title), let at = date(value["at"]),
              let text = text(value["text"], limit: Limit.summary) else { return nil }
        return Event(id: id, at: at, text: text, tone: value["tone"].string.flatMap(Event.Tone.init) ?? .neutral, url: link(value["url"]))
    }

    /// `.some(nil)` for a missing value; nil when the value is there but not valid.
    private static func optional<T>(_ value: JSONValue, _ parse: (JSONValue) -> T?) -> T?? {
        value == .null ? .some(nil) : parse(value).map(Optional.some)
    }

    /// Lengths count Unicode scalars, as Python's `len` does in the project's generator.
    private static func text(_ value: JSONValue, limit: Int, allowsEmpty: Bool = false) -> String? {
        guard let string = value.string, string.unicodeScalars.count <= limit,
              allowsEmpty || !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return string
    }

    /// A link that is not `https` is dropped; the item itself stays readable.
    private static func link(_ value: JSONValue) -> URL? {
        guard let url = value.string.flatMap(URL.init(string:)), url.scheme?.lowercased() == "https", url.host()?.isEmpty == false else { return nil }
        return url
    }

    /// ISO 8601 with an offset. Fractions of a second (Python's `isoformat`) are dropped.
    private static func date(_ value: JSONValue) -> Date? {
        guard let string = value.string,
              string.range(of: #"\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?(Z|[+-]\d\d:\d\d)\z"#, options: .regularExpression) != nil else { return nil }
        return try? Date.ISO8601FormatStyle().parse(string.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression))
    }
}

// MARK: - Reading

/// Reads the data file without following a link anywhere below the project folder. Blocking; call it off the main thread.
public enum ProjectOverviewFile {
    public enum Failure: Error, Equatable, Sendable {
        /// The path in the settings is absolute, empty or leaves the project.
        case badPath
        case missing
        /// A symbolic link, a folder, a pipe or a file without read access.
        case notReadable
        case tooLarge
        case invalid(ProjectOverview.Failure)
    }

    /// Changes whenever the file is replaced or rewritten.
    public struct Fingerprint: Equatable, Sendable {
        let device: Int32, inode: UInt64, size: Int64, modified: Int, modifiedNanoseconds: Int, changed: Int, changedNanoseconds: Int
    }

    /// The open folder that holds the file; the caller closes the descriptor.
    public static func openFolder(project: String, file: String) throws(Failure) -> Int32 {
        guard let parts = OverviewModule.components(file) else { throw .badPath }
        var folder = open(project, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        for part in parts.dropLast() where folder >= 0 {
            let next = openat(folder, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let code = errno
            close(folder)
            errno = code
            folder = next
        }
        guard folder >= 0 else { throw openFailure() }
        return folder
    }

    /// Nil when the file still has `known` as its fingerprint.
    public static func read(folder: Int32, file: String, known: Fingerprint? = nil) throws(Failure) -> (fingerprint: Fingerprint, result: Result<ProjectOverview, Failure>)? {
        Perf.recordMainThreadIO("ProjectOverviewFile.read")
        guard let name = OverviewModule.components(file)?.last else { throw .badPath }
        // Without O_NONBLOCK, opening a named pipe would wait for a writer.
        let descriptor = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw openFailure() }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw .notReadable }
        let fingerprint = Fingerprint(device: info.st_dev, inode: UInt64(info.st_ino), size: Int64(info.st_size),
                                      modified: info.st_mtimespec.tv_sec, modifiedNanoseconds: info.st_mtimespec.tv_nsec,
                                      changed: info.st_ctimespec.tv_sec, changedNanoseconds: info.st_ctimespec.tv_nsec)
        if fingerprint == known { return nil }
        // One byte more than allowed, so a file that grew after `fstat` is still refused.
        let limit = ProjectOverview.Limit.fileBytes
        guard info.st_size <= limit else { return (fingerprint, .failure(.tooLarge)) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        guard let data = try? handle.read(upToCount: limit + 1) ?? Data() else { throw .notReadable }
        guard data.count <= limit else { return (fingerprint, .failure(.tooLarge)) }
        do { return (fingerprint, .success(try ProjectOverview.parse(data))) }
        catch { return (fingerprint, .failure(.invalid(error as? ProjectOverview.Failure ?? .notJSON))) }
    }

    private static func openFailure() -> Failure { errno == ENOENT ? .missing : .notReadable }
}
