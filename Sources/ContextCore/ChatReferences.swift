import Foundation

/// The one parser of `switchboard-chat:<chat ID>` links on the Mac; `Web/src/protocol/links.ts` follows the same rules.
public enum ChatLink {
    public static let scheme = "switchboard-chat"
    /// IDs of chats started in the web client or on the phone carry a prefix before the UUID.
    public static let knownIDPrefixes = [WebChats.prefix, "mobile:"]
    /// A copied reference in prose or inline code; punctuation after the UUID stays outside.
    public static let reference = try! NSRegularExpression(
        pattern: #"(?<![\w:/.@-])"# + scheme + ":(?:" + knownIDPrefixes.joined(separator: "|") + #")?[0-9A-F]{8}(?:-[0-9A-F]{4}){3}-[0-9A-F]{12}(?![\w-])"#,
        options: .caseInsensitive)

    /// The chat ID of a link, or nil when the value is not a chat link or is malformed.
    public static func parseID(_ value: String) -> String? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let head = value.range(of: scheme + ":", options: [.caseInsensitive, .anchored]) else { return nil }
        var id = value[head.upperBound...]
        if id.hasPrefix("//") { id = id.dropFirst(2) }
        guard let decoded = String(id).removingPercentEncoding?.trimmingCharacters(in: .whitespacesAndNewlines),
              !decoded.isEmpty, decoded.utf16.count <= 500, decoded.rangeOfCharacter(from: forbidden) == nil else { return nil }
        return decoded
    }
    private static let forbidden = CharacterSet.whitespacesAndNewlines.union(.controlCharacters).union(CharacterSet(charactersIn: "<>\""))
}

/// Chats the user named in another chat's messages (`switchboard-chat:<ID>` or a bare chat or session ID).
/// The chat directory server lets a chat inspect only these chats unless the user gave it access to all chats.
/// One owner-only JSON file per chat under `chat-references/`; it only grows while the chat exists.
public enum ChatReferences {
    public static let directoryName = "chat-references"
    private static let pattern = try! NSRegularExpression(pattern: "[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}")

    /// Every UUID in the text, lowercased, in order and without repeats; the caller maps them to known chats.
    public static func identifiers(in text: String) -> [String] {
        var seen = Set<String>()
        return pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range, in: text).map { text[$0].lowercased() }
        }.filter { seen.insert($0).inserted }
    }
    public static func file(chat: String, root: URL = Locations.root) -> URL? {
        guard ChatEventLog.isSafeName(chat) else { return nil }
        return root.appendingPathComponent(directoryName, isDirectory: true).appendingPathComponent(chat + ".json")
    }
    public static func load(chat: String, root: URL = Locations.root) -> [String] {
        guard let url = file(chat: chat, root: root), let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return [] }
        return stored.chats
    }
    /// Adds chat IDs to the chat's list; returns the full list.
    @discardableResult public static func record(_ chats: [String], chat: String, root: URL = Locations.root) throws -> [String] {
        let known = load(chat: chat, root: root)
        let merged = known + chats.filter { !known.contains($0) && $0 != chat }
        guard merged != known, let url = file(chat: chat, root: root) else { return known }
        try ChatEventLog.makeDirectory(url.deletingLastPathComponent())
        try JSONEncoder().encode(Stored(chats: merged)).write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return merged
    }
    public static func remove(chat: String, root: URL = Locations.root) {
        if let url = file(chat: chat, root: root) { try? FileManager.default.removeItem(at: url) }
    }
    private struct Stored: Codable { var chats: [String] }
}

/// What the app saw in a chat that its transcript does not show: turn starts and ends, diagnostics, background waits,
/// processes stopped for it. One owner-only JSON Lines file per chat under `chat-events/`, cut to the latest entries;
/// the chat directory server's `inspect_chat` reads it, because agents cannot read the system log from their sandbox.
public enum ChatEventLog {
    public static let directoryName = "chat-events"
    static let keep = 200, trimBytes = 96 * 1024
    private static let ioQueue = DispatchQueue(label: "local.daniil.switchboard.chat-event-log", qos: .utility)

    public struct Event: Codable, Equatable, Sendable {
        public var date: Date
        public var kind: String
        public var text: String
    }
    public static func file(chat: String, root: URL = Locations.root) -> URL? {
        guard isSafeName(chat) else { return nil }
        return root.appendingPathComponent(directoryName, isDirectory: true).appendingPathComponent(chat + ".jsonl")
    }
    public static func append(chat: String, kind: String, text: String, date: Date = Date(), root: URL = Locations.root) {
        guard let url = file(chat: chat, root: root) else { return }
        let clipped = String(text.prefix(2000))
        ioQueue.async {
            Perf.recordMainThreadIO("ChatEventLog.append")
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
            guard var line = try? encoder.encode(Event(date: date, kind: kind, text: clipped)) else { return }
            line.append(0x0A)
            do {
                try makeDirectory(url.deletingLastPathComponent())
                if !FileManager.default.fileExists(atPath: url.path) {
                    guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { return }
                }
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                let size = try handle.seekToEnd()
                try handle.write(contentsOf: line)
                if size + UInt64(line.count) > UInt64(trimBytes) { try trim(url) }
            } catch {}
        }
    }
    public static func events(chat: String, root: URL = Locations.root) -> [Event] {
        guard let url = file(chat: chat, root: root) else { return [] }
        return ioQueue.sync {
            guard let data = try? Data(contentsOf: url) else { return [] }
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
            return data.split(separator: 0x0A).compactMap { try? decoder.decode(Event.self, from: Data($0)) }
        }
    }
    public static func remove(chat: String, root: URL = Locations.root) {
        guard let url = file(chat: chat, root: root) else { return }
        ioQueue.async { try? FileManager.default.removeItem(at: url) }
    }
    /// Drains pending event-log writes with a bounded timeout (default 1 s) for clean quit/restart.
    @discardableResult public static func flush(timeout: TimeInterval = 1.0) async -> Bool {
        let bounded = max(0, timeout)
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let state = NSLock()
            nonisolated(unsafe) var resumed = false
            let finish: @Sendable (Bool) -> Void = { completed in
                state.lock()
                let shouldResume = !resumed
                resumed = true
                state.unlock()
                if shouldResume { continuation.resume(returning: completed) }
            }
            let timer = DispatchWorkItem { finish(false) }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + bounded, execute: timer)
            ioQueue.async {
                timer.cancel()
                finish(true)
            }
        }
    }
    /// Synchronous bounded flush for non-async tests or exit hooks.
    @discardableResult public static func flushSync(timeout: TimeInterval = 1.0) -> Bool {
        let semaphore = DispatchSemaphore(value: 0)
        ioQueue.async { semaphore.signal() }
        return semaphore.wait(timeout: .now() + max(0, timeout)) == .success
    }
    private static func trim(_ url: URL) throws {
        let lines = try Data(contentsOf: url).split(separator: 0x0A).suffix(keep)
        try Data(lines.joined(separator: [0x0A]) + [0x0A]).write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    /// Chat and session IDs only: letters, digits and hyphens, so an ID never leaves its folder.
    static func isSafeName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 128 && name.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "-" }
    }
    static func makeDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
}
