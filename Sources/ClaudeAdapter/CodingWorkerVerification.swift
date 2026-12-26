import Foundation
import AgentContract
import AppCore

/// Follows the worker's `verification_command` through the CLI's frames. Only the exact command that ended in the foreground
/// counts as passed; every doubt gives a weaker status, because the calling chat may skip its own test run after `passed`.
struct CodingWorkerVerificationTracker {
    private enum Outcome { case notRun, running, passed, failed, unverified }
    private enum Match { case exact, partial }

    /// Claude Code 2.1.355 names these: `TodoWrite` and the task list that replaces it, and reading a background command's output.
    private static let readOnlyTools: Set<String> = [
        "Read", "Grep", "Glob", "TodoWrite", "TaskCreate", "TaskUpdate", "TaskList", "TaskGet", "TaskOutput",
        "mcp__switchboard_chats__project_diagnostics",
    ]
    /// "Command running in background with ID: x", "Command was moved to the background (ID: x)",
    /// "Command was manually backgrounded by user with ID: x".
    private static let backgroundMarker = try! NSRegularExpression(
        pattern: #"(?i)command (?:is |was )?(?:running in (?:the )?background|moved to the background|(?:manually )?backgrounded)[^\n]{0,60}?\bID:? ?([A-Za-z0-9_-]+)"#)

    private let command: String?
    private let folders: [String]
    private var outcome = Outcome.notRun
    private var call: String?
    private var exact = false
    private var backgrounded = false
    private var task: String?
    /// Something that can change files ran after the latest verification started.
    private var modified = false
    private var seen: Set<String> = []
    /// Calls of sub-agents without a result yet: they run next to the worker's own calls.
    private var subagentCalls: Set<String> = []
    private var lastCommand: (call: String, line: String, output: String?)?

    init(command: String?, cwd: String) {
        let folders = Array(Set([cwd, ClaudeIntegration.canonicalPath(cwd)].compactMap { $0 }))
        self.folders = folders
        let normalized = command.map { Self.withoutFolderChange($0, folders: folders) }
        self.command = normalized?.isEmpty == false ? normalized : nil
    }

    var status: CodingWorkerVerificationStatus {
        switch outcome {
        case .notRun: .notRun
        case .running: .inFlight
        case .passed: modified ? .passedThenModified : .passed
        case .failed: .failed
        case .unverified: .ranUnverified
        }
    }

    /// The worker's last shell command and the end of its output, redacted before it is cut.
    var lastCommandTail: String? {
        guard let lastCommand else { return nil }
        let line = ClaudeSubagentTracker.clip(CodingWorkerRedaction.redact(lastCommand.line), 300)
        let output = CodingWorkerRedaction.redact(lastCommand.output ?? "(no result: the command still ran when the worker ended)")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let room = CodingWorkerResult.maxCommandTailChars - line.count - 4
        return "$ \(line)\n" + (output.count > room ? "…" + output.suffix(room) : output)
    }

    /// `background` must have observed the same frame first.
    mutating func observe(_ frame: JSONValue, background: ClaudeBackgroundTaskTracker) {
        let isSubagent = frame["parent_tool_use_id"].string != nil
        switch frame["type"].string {
        case "assistant":
            for part in frame["message"]["content"].array where part["type"].string == "tool_use" { start(part, isSubagent: isSubagent) }
        case "user":
            for part in frame["message"]["content"].array where part["type"].string == "tool_result" {
                finish(part, structured: frame["tool_use_result"], background: background)
            }
        default: break
        }
        guard let call, let moved = background.task(startedBy: call) ?? task.flatMap({ background.task($0) }) else { return }
        backgrounded = true
        task = moved.id
        outcome = moved.status == .running ? .running : .unverified
    }

    private mutating func start(_ part: JSONValue, isSubagent: Bool) {
        guard let id = part["id"].string, seen.insert(id).inserted else { return }
        let name = part["name"].string ?? "", line = name == "Bash" ? part["input"]["command"].string ?? "" : nil
        if let line, !isSubagent { lastCommand = (id, line, nil) }
        if let line, let found = match(line) {
            call = id
            exact = found == .exact && !isSubagent
            backgrounded = part["input"]["run_in_background"].bool == true
            task = nil
            modified = !subagentCalls.isEmpty
            outcome = .running
            return
        }
        guard !Self.readOnlyTools.contains(name), !(line.map { Self.isReadOnlyGit($0, folders: folders) } ?? false) else { return }
        modified = true
        if isSubagent { subagentCalls.insert(id) }
    }

    private mutating func finish(_ part: JSONValue, structured: JSONValue, background: ClaudeBackgroundTaskTracker) {
        guard let id = part["tool_use_id"].string else { return }
        subagentCalls.remove(id)
        guard id == lastCommand?.call || id == call else { return }
        let text = ClaudeIntegration.toolResultText(part["content"]), isError = part["is_error"].bool == true
        if id == lastCommand?.call { lastCommand?.output = text }
        guard id == call else { return }
        if let moved = structured["backgroundTaskId"].string ?? Self.backgroundTask(in: text) {
            backgrounded = true
            task = moved
        }
        if backgrounded {
            // Without an error the command runs on; its task event ends it.
            if isError { outcome = .unverified }
        } else if !exact {
            outcome = .unverified
        } else {
            outcome = isError ? .failed : .passed
            // Another command still running in the background can change files under and after the tests.
            if background.tasks.contains(where: { $0.status == .running && $0.kind == .shell }) { modified = true }
        }
    }

    private static func backgroundTask(in text: String) -> String? {
        guard let match = backgroundMarker.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    // MARK: Command text

    private func match(_ line: String) -> Match? {
        guard let command else { return nil }
        let own = Self.withoutFolderChange(line, folders: folders)
        if own == command { return Self.operators(in: command).isDisjoint(with: Self.hidingOperators) ? .exact : .partial }
        // The command as one step of a longer line, not as text inside another command's arguments.
        var from = own.startIndex
        while let range = own.range(of: command, range: from..<own.endIndex) {
            let before = own[..<range.lowerBound].last { !$0.isWhitespace || $0.isNewline }
            let after = range.upperBound < own.endIndex ? own[range.upperBound] : " "
            if before.map({ "&|;({".contains($0) || $0.isNewline }) ?? true, after.isWhitespace || "&|;)<>".contains(after) { return .partial }
            from = range.upperBound
        }
        return nil
    }

    /// The command without a leading `cd <worker folder> &&`.
    private static func withoutFolderChange(_ line: String, folders: [String]) -> String {
        let line = line.trimmingCharacters(in: .whitespacesAndNewlines)
        for folder in folders {
            for spelling in [folder, "\"\(folder)\"", "'\(folder)'"] where line.hasPrefix("cd \(spelling)") {
                let rest = line.dropFirst(3 + spelling.count).drop { $0 == " " || $0 == "/" }
                if rest.hasPrefix("&&") { return rest.dropFirst(2).trimmingCharacters(in: .whitespacesAndNewlines) }
            }
        }
        return line
    }

    /// With one of these the exit code of the line is not the exit code of every command in it; `&&` keeps a failure.
    private static let hidingOperators: Set<String> = ["|", "||", ";", "&", "<", ">", "\n"]

    /// Shell operators and `$(`/backtick substitutions of a line, outside quotes that make them text.
    private static func operators(in line: String) -> Set<String> {
        var found: Set<String> = [], quote: Character?
        let chars = Array(line)
        var index = 0
        while index < chars.count {
            let char = chars[index], next = index + 1 < chars.count ? chars[index + 1] : nil
            if char == "\\", quote != "'" { index += 2; continue }
            if quote != "'", char == "`" || (char == "$" && next == "(") { found.insert("$(") }
            if let open = quote {
                if char == open { quote = nil }
            } else if char == "'" || char == "\"" {
                quote = char
            } else if (char == "&" || char == "|"), next == char {
                found.insert(String([char, char]))
                index += 1
            } else if "|;&<>".contains(char) {
                found.insert(String(char))
            } else if char.isNewline {
                found.insert("\n")
            }
            index += 1
        }
        return found
    }

    private static func isReadOnlyGit(_ line: String, folders: [String]) -> Bool {
        let own = withoutFolderChange(line, folders: folders)
        guard operators(in: own).isEmpty else { return false }
        var words = own.split(separator: " ").map(String.init)
        guard words.first == "git" else { return false }
        words.removeFirst()
        if words.first == "--no-pager" { words.removeFirst() }
        guard let verb = words.first, ["status", "diff", "log"].contains(verb) else { return false }
        return !words.contains { $0.hasPrefix("--output") || $0 == "--ext-diff" }
    }
}
