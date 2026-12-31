import Foundation
import CryptoKit
import AgentContract

/// A compiled view of the project's existing command grants. This is not an approval responder: a provider's
/// mandatory approval remains mandatory even when an observation matches a project grant.
public struct AgentCommandPolicy: Sendable {
    public struct Prefix: Equatable, Sendable {
        public let ruleID: String
        public let tokens: [String]
        public var command: String { tokens.joined(separator: " ") }
        private static let interpreters: Set<String> = ["sh", "bash", "zsh", "dash", "fish", "ksh", "python", "python3", "node", "nodejs", "perl", "ruby", "osascript"]
        public var requiresWorkingDirectory: Bool {
            if tokens.contains(where: { $0.contains("/") && !$0.hasPrefix("/") }) { return true }
            return Self.interpreters.contains((tokens[0] as NSString).lastPathComponent) && tokens.count > 1 && !tokens[1].hasPrefix("/")
        }

        /// Persisted settings are literal argv prefixes, never shell programs, expansions, globs or assignments.
        public init?(_ text: String) {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            let tokens = trimmed.split(separator: " ").map(String.init)
            let forbidden = CharacterSet(charactersIn: "\n\r\t\0'\"`$;|&<>(){}[]*?!\\=~")
            guard !tokens.isEmpty, trimmed.rangeOfCharacter(from: forbidden) == nil else { return nil }
            let executable = (tokens[0] as NSString).lastPathComponent
            if Self.interpreters.contains(executable) {
                guard tokens.count > 1, tokens[1] != "-", !tokens[1].hasPrefix("-") else { return nil }
            }
            self.tokens = tokens
            ruleID = "project.command." + SHA256.hash(data: Data(tokens.joined(separator: "\0").utf8))
                .map { String(format: "%02x", $0) }.joined()
        }
        public func matches(_ arguments: [String]) -> Bool {
            arguments.count >= tokens.count && Array(arguments.prefix(tokens.count)) == tokens
        }
    }
    public enum Decision: String, Sendable { case notGranted, granted, unsupportedGrant, providerApprovalRequired }
    public enum Reason: String, Sendable { case noMatchingGrant, projectCommand, nativeRulesUnavailable, mandatoryProviderApproval }
    public struct Assessment: Equatable, Sendable {
        public let decision: Decision
        public let ruleIDs: [String]
        public let reason: Reason
    }
    public let trustedPrefixes: [Prefix]
    public let rejectedPrefixes: [String]
    private let sandbox: AgentPermissionProfile.CommandSandbox?

    public init(_ profile: AgentPermissionProfile) {
        let effective = profile.effective
        sandbox = effective.filesystem != .unrestricted && effective.shell == .on ? effective.commandSandbox : nil
        var prefixes: [Prefix] = [], rejected: [String] = []
        for command in sandbox?.unsandboxed ?? [] {
            guard let prefix = Prefix(command) else { rejected.append(command); continue }
            if !prefixes.contains(prefix) { prefixes.append(prefix) }
        }
        trustedPrefixes = prefixes; rejectedPrefixes = rejected
    }
    /// Observation only. Never use a matching grant to answer a provider's mandatory approval callback.
    public func assess(command: String, support: AgentPermissionSupport, providerRequiresApproval: Bool = false) -> Assessment {
        let commands = Self.heads(command + " ")
        let rules = trustedPrefixes.filter { prefix in
            commands.contains { head in Self.words(head).map { prefix.matches($0.map(\.text)) } == true }
        }.map(\.ruleID)
        guard trusts(command), !rules.isEmpty else {
            return .init(decision: providerRequiresApproval ? .providerApprovalRequired : .notGranted, ruleIDs: [],
                         reason: providerRequiresApproval ? .mandatoryProviderApproval : .noMatchingGrant)
        }
        if providerRequiresApproval {
            return .init(decision: .providerApprovalRequired, ruleIDs: rules, reason: .mandatoryProviderApproval)
        }
        guard support.enforced.contains(.trustedCommands) else {
            return .init(decision: .unsupportedGrant, ruleIDs: rules, reason: .nativeRulesUnavailable)
        }
        return .init(decision: .granted, ruleIDs: rules, reason: .projectCommand)
    }
    /// Diagnostic matching for a provider's displayed invocation, never for enforcement. Native Codex approval
    /// commands may wrap the actual command in one shell invocation. Recognize only an exact, literal quoted payload;
    /// do not interpret expansions, quote concatenation, nested wrappers or arguments after the payload.
    public func assessInvocation(command: String, support: AgentPermissionSupport) -> Assessment? {
        func observed(_ command: String) -> Assessment? {
            let assessment = assess(command: command, support: support)
            guard !assessment.ruleIDs.isEmpty else { return nil }
            if assessment.decision == .unsupportedGrant { return assessment }
            return .init(decision: .providerApprovalRequired, ruleIDs: assessment.ruleIDs, reason: .mandatoryProviderApproval)
        }
        let text = command.trimmingCharacters(in: .whitespaces)
        let shells = ["/bin/zsh", "/bin/bash"]
        let executable = text.split(whereSeparator: \.isWhitespace).first.map(String.init)
        guard executable.map(shells.contains) == true else { return observed(command) }
        for shell in shells {
            for option in ["-c", "-lc"] {
                let opening = shell + " " + option + " '"
                guard text.hasPrefix(opening), text.hasSuffix("'"), text.count > opening.count else { continue }
                let payload = String(text.dropFirst(opening.count).dropLast())
                let forbidden = CharacterSet(charactersIn: "'\\$`\n\r\0")
                guard !payload.isEmpty, payload.rangeOfCharacter(from: forbidden) == nil else { return nil }
                // Keep the native-support gap visible. Even when the inner command is supported, the wrapper itself
                // remains outside the trust matcher and still requires the provider's explicit approval.
                return observed(payload)
            }
        }
        return nil
    }
    /// Why `trusts` refuses a command. Stable identifiers: the capability ledger records them as reasons.
    public enum TrustRejection: String, Sendable, CaseIterable {
        /// A command substitution or backtick other than `$(pwd)` / `$(git rev-parse --show-toplevel)`.
        case substitution
        /// A `cd` to anything but the session working directory before a script given by a relative path.
        case cdBeforeScript
        /// A segment that is neither a trusted command, a no-file command nor an accepted reader or filter.
        case unknownFilter
        /// A redirection that reads a file or writes outside temporary folders.
        case redirection
        /// No trusted command in the line, or no command sandbox (and so no grants) for this profile.
        case noGrant
        /// A backslash-newline line continuation.
        case lineContinuation
    }
    /// Whether a command outside the sandbox runs without a prompt: every segment, as written, is a trusted command,
    /// a no-file command (`cd`, `echo`, `true`, `pwd`, `date`, `printf`, `exit` with a status), a filter that reads
    /// only its input (`| tail -5`, `| grep -E 'x'`), or a reader (`cat`, `grep`, `sed -n 1,20p`, `wc -l`, `tail`,
    /// `head`) of a temporary file the same sequential command overwrote before. Allowed redirections: descriptor
    /// copies (`2>&1`), `/dev/null` and files in temporary folders, also as `$TMPDIR/…` when the command never sets
    /// `TMPDIR`. Environment prefixes and wrappers (`GIT_SSH_COMMAND=…`, `env`, `nohup`), reading redirections and any
    /// other target could run or reach anything outside the sandbox, so they are asked.
    public func trusts(_ command: String) -> Bool { trusts(command, cwd: nil) }
    /// `cwd` is the session's working directory, the project that owns the trusted commands: a `cd` to it (also as
    /// `"$(pwd)"` or `"$(git rev-parse --show-toplevel)"`) may precede a trusted script given by a relative path.
    public func trusts(_ command: String, cwd: String?) -> Bool { rejection(command, cwd: cwd) == nil }
    /// Nil when `trusts(command, cwd:)` holds, otherwise a `TrustRejection` identifier.
    public func trustRejection(_ command: String, cwd: String?) -> String? { rejection(command, cwd: cwd)?.rawValue }

    func rejection(_ original: String, cwd: String?) -> TrustRejection? {
        guard sandbox != nil else { return .noGrant }
        guard !original.contains("\\\n") else { return .lineContinuation }
        guard !original.contains("\u{E000}") else { return .unknownFilter }
        // The two directory queries are read-only and stand for the working directory; they are replaced by one
        // token before parsing. The segment scanner is used for deny/ask inspection, not as a complete shell grammar:
        // never derive an allow decision from any other executable substitution (including the scanner's depth limit).
        let command = Self.withoutDirectorySubstitutions(original)
        guard !command.contains("$("), !command.contains("`") else { return .substitution }
        // Comments and ANSI-C quoting (`$'\''`) would end or open quotes where the word parser does not see them.
        guard !Self.hasComment(command), !command.contains("$'") else { return .unknownFilter }
        // The segment parser splits at `&`: descriptor copies (`2>&1`) only route output and are dropped first, and
        // `&>` writes like `>`. Both only remove characters, so quoted text cannot gain a command this way.
        let normalized = command.replacingOccurrences(of: #"(^|\s)\d*>&\d+(?=\s|[;|&)]|$)"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: "&>", with: ">")
        let temporaryVariable = Self.onlyExpandsTemporaryVariable(command)
        let segments = ShellSegments.commands(normalized + " ").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        // A relative script prefix belongs to the session's working directory. Any `cd` elsewhere (another project, a
        // writable root, `cd` alone, `cd -`) could run another project's same-named script, in whatever order or
        // branch (`||`) it appears; leave such compound commands for an explicit approval.
        let session = cwd.flatMap(Self.canonicalDirectory)
        let leavesSession = segments.contains { segment in
            guard let raw = Self.words(segment), let words = Self.withoutSafeRedirections(raw, temporaryVariable: temporaryVariable)
            else { return false }
            let command = Self.withoutGrouping(words)
            guard command.first?.text == "cd", command.first?.quoted == false else { return false }
            return !Self.entersSession(Array(command.dropFirst()), session: session)
        }
        // Temporary files an earlier segment overwrote with `>`: readers may read their output back. Only in a
        // sequential command: in a pipeline or with `&` the reader could run before the file is overwritten.
        var written = Set<String>()
        var matchedGrant = false
        let sequential = Self.isSequential(normalized)
        for segment in segments {
            guard let raw = Self.words(segment) else { return .unknownFilter }
            guard let unredirected = Self.withoutSafeRedirections(raw, temporaryVariable: temporaryVariable) else { return .redirection }
            let words = Self.withoutGrouping(unredirected)
            defer { if sequential { written.formUnion(Self.overwrittenFiles(raw)) } }
            guard let head = words.first?.text else { continue }
            // Only assignments (`status=$?`) set a variable; before a command they would change what it runs.
            if words.count == 1, !words[0].quoted,
               words[0].text.range(of: #"^(code|exit_code|status)=\$\?$"#, options: .regularExpression) != nil { continue }
            let texts = words.map(\.text)
            if head == "cd" || Self.usesNoFiles(texts) { continue }
            if let prefix = trustedPrefixes.first(where: { $0.matches(texts) }) {
                if leavesSession, prefix.requiresWorkingDirectory { return .cdBeforeScript }
                matchedGrant = true
                continue
            }
            guard Self.readsOnlyInput(texts, written: written) else { return .unknownFilter }
        }
        return !segments.isEmpty && matchedGrant ? nil : .noGrant
    }
    /// Stands for `$(pwd)` and `$(git rev-parse --show-toplevel)`; a private-use character no accepted command contains.
    static let directoryToken = "\u{E000}session-directory\u{E000}"
    static func withoutDirectorySubstitutions(_ command: String) -> String {
        command.replacingOccurrences(of: #"\$\((pwd|git rev-parse --show-toplevel)\)"#, with: directoryToken, options: .regularExpression)
    }
    /// Words without grouping (`{`, `(`, `!` before and `}`, `)` after the command).
    static func withoutGrouping(_ words: [Word]) -> [Word] {
        var words = words
        while let first = words.first, !first.quoted, ["{", "(", "!"].contains(first.text) { words.removeFirst() }
        while let last = words.last, !last.quoted, ["}", ")"].contains(last.text) { words.removeLast() }
        return words
    }
    /// Commands that open no file and run nothing (`cd` is checked separately; `printf -v` would set a variable,
    /// `date` with an operand would set the clock).
    static func usesNoFiles(_ words: [String]) -> Bool {
        guard let head = words.first else { return false }
        let arguments = words.dropFirst()
        switch head {
        case "echo", "true": return true
        case "pwd": return arguments.allSatisfy { ["-L", "-P"].contains($0) }
        case "date": return arguments.allSatisfy { $0 == "-u" || $0.hasPrefix("+") }
        case "printf": return !arguments.isEmpty && !arguments.contains { $0.hasPrefix("-v") }
        case "exit":
            // `exit $code` after `code=$?` returns the trusted command's status.
            return arguments.count <= 1
                && arguments.allSatisfy { $0.range(of: #"^(\d+|\$[A-Za-z_?][A-Za-z0-9_]*)$"#, options: .regularExpression) != nil }
        default: return false
        }
    }
    /// Whether the operands of a `cd` name the session directory: exactly one absolute path (or `~/…`, or the
    /// directory token) that canonicalizes to it. Expansions, globs and `..` never match.
    static func entersSession(_ operands: [Word], session: String?) -> Bool {
        guard let session, operands.count == 1 else { return false }
        let operand = operands[0]
        // Unquoted, the shell splits the substituted path at spaces, and `cd a b` in zsh changes to another directory.
        if operand.text == directoryToken { return operand.quoted || session.rangeOfCharacter(from: .whitespacesAndNewlines) == nil }
        guard !(operand.quoted && operand.text.hasPrefix("~")),
              operand.text.rangeOfCharacter(from: CharacterSet(charactersIn: "$*?[]{}`\u{E000}")) == nil,
              !operand.text.split(separator: "/").contains("..") else { return false }
        return canonicalDirectory(operand.text) == session
    }
    /// An absolute directory path with `~` expanded, symbolic links resolved and no trailing slash.
    static func canonicalDirectory(_ path: String) -> String? {
        var path = path.trimmingCharacters(in: .whitespaces)
        if path == "~" || path.hasPrefix("~/") { path = NSHomeDirectory() + path.dropFirst() }
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
        return URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }
    /// Whether the command has a shell comment: an unquoted, unescaped `#` at the start of a word (line start, after
    /// whitespace or after `;`, `|`, `&`, `(`, `)`, `{`, `}`). A `#` inside quotes or within a word is data.
    static func hasComment(_ command: String) -> Bool {
        let chars = Array(command)
        var index = 0, wordStart = true
        var quote: Character?
        while index < chars.count {
            let char = chars[index]
            if quote == "'" {
                if char == "'" { quote = nil }
                wordStart = false
            } else if quote == "\"" {
                if char == "\\" { index += 1 } else if char == "\"" { quote = nil }
                wordStart = false
            } else if char == "\\" {
                index += 1; wordStart = false
            } else if char == "'" || char == "\"" {
                quote = char; wordStart = false
            } else if char == "#" {
                if wordStart { return true }
            } else {
                wordStart = char.isWhitespace || ";|&(){}".contains(char)
            }
            index += 1
        }
        return false
    }
    /// No pipe (`|`, `|&`) or background `&` outside quotes; `||`, `&&`, `;` and newlines keep segments in order.
    static func isSequential(_ command: String) -> Bool {
        let chars = Array(command)
        var index = 0
        var quote: Character?
        while index < chars.count {
            let char = chars[index]
            if quote == "'" {
                if char == "'" { quote = nil }
            } else if char == "\\" {
                index += 1
            } else if quote == "\"" {
                if char == "\"" { quote = nil }
            } else if char == "'" || char == "\"" {
                quote = char
            } else if char == "|" || char == "&" {
                if index + 1 < chars.count, chars[index + 1] == char { index += 2; continue }
                return false
            }
            index += 1
        }
        return true
    }
    /// Whether every mention of `TMPDIR` reads it (`$TMPDIR`, `${TMPDIR}`), so the command cannot point it elsewhere.
    static func onlyExpandsTemporaryVariable(_ command: String) -> Bool {
        func count(_ text: String) -> Int { command.components(separatedBy: text).count - 1 }
        return count("TMPDIR") == count("$TMPDIR") + count("${TMPDIR}")
    }
    /// Targets of truncating output redirections (`>`, `2>`; not `>>` or descriptor copies).
    static func overwrittenFiles(_ words: [Word]) -> [String] {
        var result: [String] = []
        for (index, word) in words.enumerated() where !word.quoted || word.unquotedRedirection {
            guard let range = word.text.range(of: #"^\d*>(?![>&])"#, options: .regularExpression) else { continue }
            let target = String(word.text[range.upperBound...])
            if !target.isEmpty { result.append(target) } else if index + 1 < words.count { result.append(words[index + 1].text) }
        }
        return result
    }
    /// A filter after a pipe that reads only its input: no file operands. Readers may also read a temporary file an
    /// earlier segment of the same sequential command overwrote (`written`), such as a trusted command's log:
    /// `tail`, `head`, `cat`, `wc`, `grep` (a path-like pattern is refused) and `sed -n <address>p` (no other script).
    static func readsOnlyInput(_ words: [String], written: Set<String> = []) -> Bool {
        guard let head = words.first else { return false }
        let arguments = Array(words.dropFirst())
        func number(_ word: String) -> Bool { !word.isEmpty && word.allSatisfy(\.isNumber) }
        func flags(_ word: String, allowed: String) -> Bool {
            word.hasPrefix("-") && !word.hasPrefix("--") && word.count > 1 && word.dropFirst().allSatisfy { allowed.contains($0) }
        }
        switch head {
        case "tail", "head":
            var index = 0
            while index < arguments.count {
                let word = arguments[index]
                if word == "-n" || word == "-c" {
                    index += 1
                    guard index < arguments.count, number(arguments[index]) else { return false }
                } else if ["-q", "-v"].contains(word) || (word.hasPrefix("-") && number(String(word.dropFirst()))) {
                    // Count shorthand (`-15`) and output formatting flags have no file operands.
                } else if written.contains(word) {
                    // Only a file overwritten earlier in this same sequential command may be read back.
                } else { return false }
                index += 1
            }
            return true
        case "cat": return arguments.allSatisfy(written.contains)
        case "wc": return arguments.allSatisfy { flags($0, allowed: "clmwL") || written.contains($0) }
        case "sed":
            // Print a line range only (`sed -n 1,20p`, `sed -n '$p'`): any other script could write (`w`), read (`r`)
            // or run (`e`) files, and `-i` edits in place.
            guard arguments.count >= 2, arguments[0] == "-n",
                  arguments[1].range(of: #"^(\d+|\$)(,(\d+|\$))?p$"#, options: .regularExpression) != nil else { return false }
            return arguments.dropFirst(2).allSatisfy(written.contains)
        case "sort": return arguments.allSatisfy { flags($0, allowed: "bdfghinrRuVz") }
        case "uniq": return arguments.allSatisfy { flags($0, allowed: "cduiz") }
        case "sleep": return arguments.allSatisfy(number)
        case "grep", "egrep":
            // Options without file arguments, one pattern (`-e` takes the next word as the pattern), then only files
            // from `written`.
            var pattern: String?, files: [String] = [], index = 0
            while index < arguments.count {
                let word = arguments[index]
                if word == "-e" {
                    index += 1
                    guard index < arguments.count, pattern == nil else { return false }
                    pattern = arguments[index]
                } else if word.hasPrefix("-") && word != "-" {
                    guard flags(word, allowed: "EFGivwxclnoqshHbz") else { return false }
                } else if pattern == nil {
                    pattern = word
                } else {
                    files.append(word)
                }
                index += 1
            }
            guard files.allSatisfy(written.contains) else { return false }
            // With file operands, a path-like pattern is refused rather than guessed at.
            if !files.isEmpty, let pattern, pattern.hasPrefix("/") || pattern.hasPrefix("~") { return false }
            return true
        default: return false
        }
    }
    struct Word: Equatable {
        var text: String
        var quoted: Bool
        var unquotedRedirection: Bool = false
    }
    /// Shell words with quotes and backslash escapes removed; nil for an unfinished quote or a trailing backslash.
    /// An escaped character counts as quoted: it is never a redirection, a `~` or grouping.
    static func words(_ segment: String) -> [Word]? {
        var result: [Word] = [], current = "", quoted = false, inWord = false, unquotedRedirection = false
        var quote: Character?
        let chars = Array(segment)
        var index = 0
        while index < chars.count {
            let char = chars[index]
            index += 1
            if quote == "'" {
                if char == "'" { quote = nil } else { current.append(char) }
            } else if quote == "\"" {
                if char == "\"" { quote = nil }
                else if char == "\\", index < chars.count, "$`\"\\\n".contains(chars[index]) { current.append(chars[index]); index += 1 }
                else { current.append(char) }
            } else if char == "\\" {
                guard index < chars.count else { return nil }
                current.append(chars[index]); index += 1; quoted = true; inWord = true
            } else if char == "'" || char == "\"" {
                quote = char; quoted = true; inWord = true
            } else if char == " " || char == "\t" {
                if inWord {
                    result.append(.init(text: current, quoted: quoted, unquotedRedirection: unquotedRedirection))
                    current = ""; quoted = false; inWord = false; unquotedRedirection = false
                }
            } else {
                if char == ">" || char == "<" { unquotedRedirection = true }
                current.append(char); inWord = true
            }
        }
        guard quote == nil else { return nil }
        if inWord { result.append(.init(text: current, quoted: quoted, unquotedRedirection: unquotedRedirection)) }
        return result
    }
    /// Words without harmless redirections; nil when a redirection reads a file or writes outside temporary folders.
    static func withoutSafeRedirections(_ words: [Word], temporaryVariable: Bool = false) -> [Word]? {
        var result: [Word] = [], index = 0
        while index < words.count {
            let word = words[index]
            guard !word.quoted || word.unquotedRedirection, let range = word.text.range(of: #"^(\d*|&)(>>?|<)(&\d+)?"#, options: .regularExpression) else {
                if (!word.quoted || word.unquotedRedirection), word.text.contains(where: { $0 == ">" || $0 == "<" }) { return nil }
                result.append(word); index += 1; continue
            }
            let operatorText = String(word.text[range])
            if operatorText.contains("<") { return nil }
            if operatorText.contains(">&") { index += 1; continue }
            var target = String(word.text[range.upperBound...])
            if target.isEmpty {
                guard index + 1 < words.count else { return nil }
                target = words[index + 1].text; index += 1
            }
            guard target == "/dev/null" || isTemporary(target, temporaryVariable: temporaryVariable) else { return nil }
            index += 1
        }
        return result
    }
    /// A plain absolute path inside a temporary folder (no `..`, `~` or variables other than a leading `$TMPDIR/`
    /// when `temporaryVariable` says the command never sets it).
    static func isTemporary(_ path: String, temporaryVariable: Bool = false) -> Bool {
        if temporaryVariable, let rest = ["$TMPDIR/", "${TMPDIR}/"].first(where: path.hasPrefix).map({ String(path.dropFirst($0.count)) }) {
            guard !rest.isEmpty, !rest.contains("$"), !rest.contains("`"), !rest.split(separator: "/").contains(".."),
                  let root = ProcessInfo.processInfo.environment["TMPDIR"], root.hasPrefix("/") else { return false }
            return isTemporary((root as NSString).appendingPathComponent(rest))
        }
        guard path.hasPrefix("/"), !path.contains("$"), !path.utf8.contains(0), !path.split(separator: "/").contains("..") else { return false }
        let roots = ["/tmp", "/private/tmp", "/var/folders", "/private/var/folders"]
        guard roots.contains(where: { path.hasPrefix($0 + "/") }) else { return false }
        // Existing output symlinks and symlinked parents may point outside temporary storage. Do not grant those
        // redirects on lexical spelling alone. This check observes the current filesystem, not a future race.
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        return roots.contains { resolved.hasPrefix($0 + "/") }
    }

    /// The commands a shell line runs (see `ShellSegments`), with leading environment assignments and
    /// command wrappers (`nohup`, `env`, `exec`…) removed so the real command is what gets matched.
    public static func heads(_ text: String) -> [String] { ShellSegments.commands(text).map(head) }
    /// One segment without its leading environment assignments and literal wrapper words.
    static func head(_ segment: String) -> String {
        var head = segment.trimmingCharacters(in: .whitespaces)
        var changed = true
        while changed {
            changed = false
            if let space = head.firstIndex(of: " "), head[..<space].contains("="), !head[..<space].contains("/") {
                head = String(head[head.index(after: space)...]).trimmingCharacters(in: .whitespaces); changed = true
            }
            for wrapper in ShellSegments.wrappers where head.hasPrefix(wrapper + " ") {
                head = String(head.dropFirst(wrapper.count + 1)).trimmingCharacters(in: .whitespaces); changed = true
            }
        }
        return head
    }

    /// Options of a command wrapper that take the next word as their value (`env -u NAME`, `nice -n 5`, `exec -a NAME`).
    static let wrapperOptionsWithValue: [String: Set<String>] = [
        "env": ["-u", "-P", "-S"], "nice": ["-n"], "exec": ["-a"],
        "xargs": ["-E", "-I", "-J", "-L", "-n", "-P", "-R", "-S", "-s"]
    ]
    /// A head as the shell resolves its command, for restriction lists only (deny, network, ask): quotes and backslash
    /// escapes removed from every word, the command word reduced to its file name (`/usr/bin/security`, `'security'`,
    /// `\sudo`, `./osascript` all become the bare name), and wrappers with their options (`env -i`, `command -p`,
    /// `nice -n 5`, `/usr/bin/env`, `env -S '…'`) and `NAME=value` prefixes stripped again after that. Never used to trust a
    /// command: a path ending in `git` is not the `git` a trusted prefix names. A head that does not parse (an unclosed quote)
    /// is returned unchanged; `command -v`/`-V` only looks a name up and stays as it is.
    public static func resolvedHead(_ head: String) -> String {
        guard var words = words(head)?.map(\.text), !words.isEmpty else { return head }
        for _ in 0..<ShellSegments.maximumDepth {
            guard let first = words.first else { break }
            if first.range(of: #"^[A-Za-z_][A-Za-z0-9_]*="#, options: .regularExpression) != nil { words.removeFirst(); continue }
            let name = first.split(separator: "/").last.map(String.init) ?? first
            guard ShellSegments.wrappers.contains(name) else { words[0] = name; break }
            var index = 1
            while index < words.count, words[index].hasPrefix("-"), words[index] != "-" || name == "env" {
                let option = words[index]
                if option == "--" { index += 1; break }
                if name == "command", option.contains("v") || option.contains("V") { return words.joined(separator: " ") }
                if name == "env", option == "-S" || option.hasPrefix("-S") && option.count > 2 {
                    let value = option == "-S" ? (index + 1 < words.count ? words[index + 1] : "") : String(option.dropFirst(2))
                    let rest = Array(words[min(words.count, index + (option == "-S" ? 2 : 1))...])
                    words = [name] + (Self.words(value)?.map(\.text) ?? [value]) + rest
                    index = 1; continue
                }
                index += wrapperOptionsWithValue[name, default: []].contains(option) ? 2 : 1
            }
            words.removeFirst(min(index, words.count))
        }
        return words.joined(separator: " ")
    }
    /// Each command of a shell line as written (`heads`) and as resolved (`resolvedHead` of the whole segment, so a wrapper's
    /// options are still in front of the command), in the same order.
    public static func inspectedHeads(_ text: String) -> [(written: String, resolved: String)] {
        inspectedHeads(ShellSegments.commands(text))
    }
    private static func inspectedHeads(_ segments: [String]) -> [(written: String, resolved: String)] {
        segments.map(withoutKeywords).map { (written: head($0), resolved: resolvedHead($0)) }
    }
    /// A segment without the shell keywords that stand before its command (`do rm …`, `then …`, `{ …`).
    private static func withoutKeywords(_ segment: String) -> String {
        segment.replacingOccurrences(of: #"^((do|then|else|elif|if|while|until|\{|!)\s+)+"#, with: "", options: .regularExpression)
    }

    /// Commands that reach the network; denied when the role has shell on but network off.
    public static let networkCommands = ["curl ", "wget ", "ssh ", "scp ", "sftp ", "nc ", "git push", "git fetch", "git pull", "git clone",
                                         "npm install", "npm i ", "npx ", "pip install", "pip3 install", "brew install", "brew upgrade"]

    /// Shared shell command inspection against the role's deny, network and ask lists (used by Claude and ACP).
    /// Deny-list first (with the mediated Keychain-item exemption under the external boundary), then network, then ask-list
    /// (with safe removal inside the project, writable extra roots or temporary folders).
    public enum CommandRestriction: Equatable, Sendable {
        case allow
        case ask
        case deny(String)
        case network(String)
    }

    public typealias ExecutionMode = AgentApprovalMetadata.ExecutionMode

    /// Outcome of evaluating one shell command under the fail-closed decision matrix.
    public enum CommandDecision: Equatable, Sendable {
        case allow(reason: String)
        case ask(reason: String)
        case deny(reason: String)
    }

    /// Fail-closed decision matrix for one shell command across enforcement mode (`nono` external boundary,
    /// 5-minute Claude OAuth renewal fallback, or no boundary), role profile, and attendance (`interactive` vs
    /// `headless`/unattended). Headless and non-asking roles (`approvals == .never`, e.g. `routineOperator`) never
    /// prompt and never widen outside the CLI sandbox or explicit safe trusted minimum during OAuth fallback.
    public static func decideBash(command: String, profile: AgentPermissionProfile, cwd: String?,
                                  mode: ExecutionMode, headless: Bool,
                                  dangerouslyDisableSandbox: Bool = false, temporaryRoot: String? = nil) -> CommandDecision {
        let effective = profile.effective
        if effective.filesystem == .unrestricted { return .allow(reason: "unrestricted") }
        guard effective.shell == .on else { return .deny(reason: "shellOff") }
        let attended = !headless && effective.approvals == .ask
        switch inspectRestriction(command: command, profile: profile, cwd: cwd, boundary: mode == .externalBoundary,
                                   temporaryRoot: mode == .externalBoundary ? temporaryRoot : nil) {
        case .deny: return .deny(reason: "denyList")
        case .network: return .deny(reason: "network")
        case .ask: return attended ? .ask(reason: "askList") : .deny(reason: "askList")
        case .allow: break
        }
        switch mode {
        case .externalBoundary:
            // Under `nono` the OS holds the whole process tree; `dangerouslyDisableSandbox` changes nothing.
            return .allow(reason: "boundary")
        case .oauthFallback, .noBoundary:
            guard effective.commandSandbox != nil else {
                return attended ? .ask(reason: "noSandbox") : .deny(reason: "unattended")
            }
            guard dangerouslyDisableSandbox else { return .allow(reason: "sandboxed") }
            let policy = AgentCommandPolicy(profile)
            if policy.trusts(command, cwd: cwd) { return .allow(reason: "trusted") }
            let reason = "disableSandboxRequested:" + (policy.trustRejection(command, cwd: cwd) ?? "untrusted")
            return attended ? .ask(reason: reason) : .deny(reason: reason)
        }
    }

    /// Strips shell descriptor-copy redirections (`2>&1`, `>&2`) so `&` does not split a command head into a dangling `2>`.
    static func stripDescriptorCopies(_ command: String) -> String {
        command.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"(^|\s)\d*>&\d+(?=\s|[;|&)]|$)"#, with: " ", options: .regularExpression)
    }

    /// Whether one command head is an Apple signing identity lookup (`security find-identity …`), invoked by bare
    /// unquoted `security` with only harmless redirections. Under the external boundary (`nono`), the OS closes the
    /// Keychain when `apple-signing` is off and `invocation_policy` admits only `find-identity` when `apple-signing` is
    /// on (or refuses it when only `keychainItems` are listed), so the role hook lets it reach `nono` instead of
    /// stopping the turn on `denyList` before the agent can diagnose missing signing access or propose `apple-signing`.
    public static func isSigningIdentityLookup(_ head: String) -> Bool {
        guard let parsed = words(stripDescriptorCopies(head)),
              let cleaned = withoutSafeRedirections(parsed),
              cleaned.count >= 2,
              let first = cleaned.first, first.text == "security", !first.quoted,
              cleaned[1].text == "find-identity" else { return false }
        return true
    }

    /// Whether any segment of a shell command line is a bare `security find-identity …` lookup.
    public static func containsSigningIdentityLookup(_ command: String) -> Bool {
        heads(stripDescriptorCopies(command)).contains(where: isSigningIdentityLookup)
    }

    /// `temporaryRoot` is the folder `TMPDIR` names in the shell that runs the command. Only an adapter that sets that
    /// variable itself for every command (Claude under the external boundary) passes it; see `safeRemoval`.
    public static func inspectRestriction(command: String, profile: AgentPermissionProfile, cwd: String?, boundary: Bool,
                                          temporaryRoot: String? = nil) -> CommandRestriction {
        let effective = profile.effective
        let text = stripDescriptorCopies(command) + " "
        let keychainItems = boundary && effective.shell == .on ? KeychainItemRule.usable(effective.commandSandbox?.keychainItems ?? []) : []
        let signingLookup = boundary && effective.shell == .on
        let scan = ShellSegments.scan(text), heads = inspectedHeads(scan.commands)
        if let hit = effective.commandInspection.deny.first(where: { pattern in
            heads.contains { head in
                (head.resolved + " ").hasPrefix(pattern)
                    && !(pattern == "security " && (KeychainItemRule.isItemRead(head.written, items: keychainItems)
                                                    || (signingLookup && isSigningIdentityLookup(head.written))))
            }
        }) {
            return .deny(hit.trimmingCharacters(in: .whitespaces))
        }
        if effective.commandInspection.denyRootRemoval, heads.contains(where: { isRootRemoval($0.resolved, cwd: cwd) }) {
            return .deny("rm -rf /")
        }
        if !effective.network, let hit = networkCommands.first(where: { pattern in heads.contains { ($0.resolved + " ").hasPrefix(pattern) } }) {
            return .network(hit.trimmingCharacters(in: .whitespaces))
        }
        return askListHit(scan: scan, heads: heads, effective: effective, cwd: cwd, temporaryRoot: temporaryRoot) == nil ? .allow : .ask
    }

    /// An ask-list rule and the command of the line it matched, on one line and clipped for an approval card.
    public struct AskListHit: Equatable, Sendable {
        public let pattern: String
        public let fragment: String
        static let maximumFragment = 160

        init(pattern: String, command: String) {
            self.pattern = pattern
            let line = command.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            fragment = line.count > Self.maximumFragment ? line.prefix(Self.maximumFragment - 1) + "…" : line
        }
    }

    /// The role `ask`-list rule matched by `command` (e.g. `git reset --hard`) with the matched command, or nil when no
    /// ask-list rule matches (including safe `rm` inside writable project, extra, or temporary roots).
    public static func askListHit(command: String, profile: AgentPermissionProfile, cwd: String?, temporaryRoot: String? = nil) -> AskListHit? {
        let scan = ShellSegments.scan(stripDescriptorCopies(command) + " ")
        return askListHit(scan: scan, heads: inspectedHeads(scan.commands), effective: profile.effective, cwd: cwd, temporaryRoot: temporaryRoot)
    }
    public static func askListMatch(command: String, profile: AgentPermissionProfile, cwd: String?, temporaryRoot: String? = nil) -> String? {
        askListHit(command: command, profile: profile, cwd: cwd, temporaryRoot: temporaryRoot)?.pattern
    }

    private static func askListHit(scan: ShellSegments.Scan, heads: [(written: String, resolved: String)],
                                   effective: AgentPermissionProfile, cwd: String?, temporaryRoot: String?) -> AskListHit? {
        let writableRoots = effective.extraRoots.filter(\.writable).map(\.path)
        let keepsVariable = keepsTemporaryVariable(scan.withoutHeredocs, heads: heads)
        let root = keepsVariable ? temporaryRoot : nil
        let variables = temporaryVariables(scan, heads: heads, keepsTemporaryVariable: keepsVariable, temporaryRoot: root)
        for (index, head) in heads.enumerated() {
            guard let pattern = effective.commandInspection.ask.first(where: { (head.resolved + " ").hasPrefix($0) }) else { continue }
            if pattern.hasPrefix("rm "), head.written.hasPrefix("rm "), let cwd,
               safeRemoval(head.written, cwd: cwd, writableRoots: writableRoots, temporaryRoot: root,
                           variables: variables.filter { $0.value.firstIndex < index }) { continue }
            return AskListHit(pattern: pattern.trimmingCharacters(in: .whitespaces), command: head.written)
        }
        return nil
    }

    /// `rm` targets that are plain paths inside the project, a writable extra root or a temporary folder.
    /// Variables, substitutions, `~`, globs at the root and `..` are never considered safe, except `$TMPDIR` when the caller
    /// knows its value for the whole command (`temporaryRoot`, see `isTemporaryOperand`) and the command's own temporary
    /// `variables` (see `temporaryVariables`).
    static func safeRemoval(_ head: String, cwd: String, writableRoots: [String], temporaryRoot: String? = nil,
                            variables: [String: TemporaryVariable] = [:]) -> Bool {
        let head = head.replacingOccurrences(of: "\\\n", with: "")
        guard let tokens = rawTokens(head), let words = words(head), tokens.count == words.count else { return false }
        let temporary = temporaryRoots + [ProcessInfo.processInfo.environment["TMPDIR"]].compactMap { $0 }
        let roots = [cwd] + writableRoots + temporary
        var hasTarget = false
        for (token, word) in zip(tokens, words).dropFirst() {
            if let temporaryRoot, isTemporaryOperand(token, root: temporaryRoot) { hasTarget = true; continue }
            if isTemporaryVariableOperand(token, variables: variables) { hasTarget = true; continue }
            let path = word.text
            guard !path.contains("$"), !path.contains("`") else { return false }
            if path.hasPrefix("-") { continue }
            hasTarget = true
            guard !path.isEmpty, !path.hasPrefix("~"), !path.split(separator: "/").contains(".."),
                  path != "/", path != ".", path != "*", !path.hasPrefix("/*") else { return false }
            let absolute = path.hasPrefix("/") ? path : cwd + "/" + path
            guard roots.contains(where: { root in
                let base = root.hasSuffix("/") ? String(root.dropLast()) : root
                return absolute.hasPrefix(base + "/") && absolute.count > base.count + 1
            }) else { return false }
        }
        return hasTarget
    }

    /// Whether `$TMPDIR` in a command still has the value the process started with: every mention only reads it, and nothing
    /// runs text this parser cannot see as the shell does.
    private static func keepsTemporaryVariable(_ command: String, heads: [(written: String, resolved: String)]) -> Bool {
        onlyExpandsTemporaryVariable(command.replacingOccurrences(of: "\\\n", with: "")) && !runsOpaqueText(heads)
            && !heads.contains { setsVariable("TMPDIR", $0.resolved) }
    }
    /// `eval`, `source`, `sh -c`: they run text this parser cannot see as the shell does.
    private static func runsOpaqueText(_ heads: [(written: String, resolved: String)]) -> Bool {
        heads.contains { head in
            let words = head.resolved.split(separator: " ")
            guard let name = words.first.map(String.init) else { return false }
            return ["eval", "source", "."].contains(name) || (ShellSegments.shells.contains(name)
                && words.dropFirst().contains { $0.hasPrefix("-") && !$0.hasPrefix("--") && $0.contains("c") })
        }
    }

    // MARK: Temporary variables of one command

    /// A variable that every assignment in the command points into temporary storage.
    struct TemporaryVariable {
        /// Place of the first assignment among the command's heads; only a later `rm` may use the variable.
        var firstIndex: Int
        var assignments = 0
        /// The assigned paths, as far as the command states them (`mktemp -d` without a template states none).
        var paths: [String] = []
        /// The value may contain characters at which the shell splits an unquoted expansion.
        var needsQuotes = false
    }
    /// Names the shell itself changes.
    private static let shellVariables: Set<String> = ["_", "PWD", "OLDPWD", "REPLY", "reply", "OPTARG", "OPTIND", "MATCH", "match", "TMPDIR", "IFS",
                                                      "RANDOM", "SECONDS", "LINENO", "status", "argv", "path", "PATH", "HOME"]

    /// Variables the command assigns itself, each time as a statement of its own, to a literal temporary path, a path in
    /// `"$TMPDIR"` or `$(mktemp -d …)`. Any other assignment or change anywhere in the command drops the variable, whatever
    /// its place: a loop or function can run it before the `rm`.
    private static func temporaryVariables(_ scan: ShellSegments.Scan, heads: [(written: String, resolved: String)],
                                           keepsTemporaryVariable: Bool, temporaryRoot: String?) -> [String: TemporaryVariable] {
        let code = scan.code.replacingOccurrences(of: "\\\n", with: "")
        func matches(_ pattern: String) -> Int {
            (try? NSRegularExpression(pattern: pattern))?.numberOfMatches(in: code, range: NSRange(code.startIndex..., in: code)) ?? .max
        }
        guard !runsOpaqueText(heads), !code.contains("::="), matches(#"\bmktemp\s*\(|\b(function|alias)\s+mktemp\b"#) == 0 else { return [:] }
        let environment = ProcessInfo.processInfo.environment
        var result: [String: TemporaryVariable] = [:], safeStatements = Set<Int>()
        for statement in scan.statements where !statement.afterOr {
            let text = withoutKeywords(statement.text)
                .replacingOccurrences(of: #"^(local|export|readonly)\s+"#, with: "", options: .regularExpression)
            guard let equals = text.firstIndex(of: "=") else { continue }
            let name = String(text[..<equals])
            // A skipped assignment leaves the variable unset only when the environment does not define it.
            guard name.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil, !shellVariables.contains(name), environment[name] == nil,
                  let paths = temporaryPaths(String(text[text.index(after: equals)...]), keepsTemporaryVariable: keepsTemporaryVariable,
                                             temporaryRoot: temporaryRoot) else { continue }
            var variable = result[name] ?? TemporaryVariable(firstIndex: statement.index, needsQuotes: code.contains("IFS"))
            variable.assignments += 1
            variable.paths += paths
            if paths.contains(where: { $0.contains(where: \.isWhitespace) }) { variable.needsQuotes = true }
            result[name] = variable
            safeStatements.insert(statement.index)
        }
        return result.filter { name, variable in
            matches(#"(?<![A-Za-z0-9_$./-])\#(name)(\[[^\]]*\])?(\+|:)?="#) == variable.assignments
                && matches(#"\(\([^\n]*?(?<![A-Za-z0-9_])\#(name)(?![A-Za-z0-9_])"#) == 0
                && !heads.enumerated().contains { !safeStatements.contains($0.offset) && setsVariable(name, $0.element.resolved) }
        }
    }
    /// Whether a builtin that sets variables by name may set `name`: it is among the operands, or an operand's name is computed.
    private static func setsVariable(_ name: String, _ head: String) -> Bool {
        let words = head.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let command = words.first else { return false }
        var operands = Array(words.dropFirst())
        switch command {
        case "for", "foreach", "select": operands = Array(operands.prefix { $0 != "in" })
        case "export", "readonly": operands.removeAll { $0 == name }
        case "printf": guard operands.contains(where: { $0.hasPrefix("-v") }) else { return false }
        case "unset", "read", "local", "declare", "typeset", "integer", "float", "getopts", "mapfile", "readarray", "let", "vared", "trap": break
        default: return false
        }
        return operands.contains { operand in
            if operand.hasPrefix("-"), operand.hasSuffix(name) { return true }
            if command != "trap", operand.prefix(while: { $0 != "=" }).contains(where: { "$`".contains($0) }) { return true }
            return operand.range(of: #"(?<!\$|\$\{|[A-Za-z0-9_])\#(name)(?![A-Za-z0-9_])"#, options: .regularExpression) != nil
        }
    }
    /// The right side of an assignment that names a temporary path: that path, or none when `mktemp` chooses it alone. Nil for any other value.
    private static func temporaryPaths(_ text: String, keepsTemporaryVariable: Bool, temporaryRoot: String?) -> [String]? {
        var text = text
        if text.hasPrefix("\"$("), text.hasSuffix(")\"") { text = String(text.dropFirst().dropLast()) }
        guard text.hasPrefix("$("), text.hasSuffix(")") else { return temporaryPath(text, temporaryRoot: temporaryRoot).map { [$0] } }
        guard let words = rawTokens(String(text.dropFirst(2).dropLast())), words.starts(with: ["mktemp", "-d"]) else { return nil }
        let arguments = Array(words.dropFirst(2))
        if arguments.count == 1 { return temporaryPath(arguments[0], temporaryRoot: temporaryRoot).map { [$0] } }
        let prefixed = arguments.count == 2 && arguments[0] == "-t" && arguments[1].range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil
        return keepsTemporaryVariable && (arguments.isEmpty || prefixed) ? [] : nil
    }
    /// The path a word names when it is a plain path below a temporary folder, literal or in `"$TMPDIR"`, that no existing
    /// link leads out of it.
    private static func temporaryPath(_ word: String, temporaryRoot: String?) -> String? {
        if let operand = temporaryVariablePath(word) {
            guard let temporaryRoot, isPlainPath(operand.path), let base = realDirectory(temporaryRoot), base != "/" else { return nil }
            let path = (temporaryRoot as NSString).appendingPathComponent(operand.path)
            return resolves(path, inside: [base]) ? path : nil
        }
        var path = word
        if let quote = path.first, "'\"".contains(quote), path.count > 2, path.last == quote { path = String(path.dropFirst().dropLast()) }
        guard temporaryRoots.contains(where: { path.hasPrefix($0 + "/") }), isPlainPath(path) else { return nil }
        return resolves(path, inside: temporaryRoots.compactMap(realDirectory)) ? path : nil
    }
    private static let temporaryRoots = ["/tmp", "/private/tmp", "/var/folders", "/private/var/folders"]
    private static func isPlainPath(_ path: String) -> Bool {
        path.range(of: #"^[A-Za-z0-9._@%+,:/-]+$"#, options: .regularExpression) != nil && !path.hasSuffix("/")
            && !path.split(separator: "/").contains { $0 == ".." || $0 == "." }
    }
    /// Whether the deepest existing part of `path` really lies in one of the real folders `bases`.
    private static func resolves(_ path: String, inside bases: [String]) -> Bool {
        var path = path
        while path != "/" {
            if let real = realDirectory(path) { return bases.contains { real == $0 || real.hasPrefix($0 + "/") } }
            path = (path as NSString).deletingLastPathComponent
        }
        return false
    }
    /// `$W`, `"$W"`, `"$W/<path>"`, `"$W"/<path>` (also `${W}`) of one of the command's temporary variables.
    private static func isTemporaryVariableOperand(_ token: String, variables: [String: TemporaryVariable]) -> Bool {
        let token = token.replacingOccurrences(of: #"^("?)\$\{([A-Za-z_][A-Za-z0-9_]*)\}(?=["/]|$)"#, with: "$1\\$$2", options: .regularExpression)
        let quoted = token.hasPrefix("\"")
        guard token.range(of: #"^("\$\w+(/[^"]+)?"|"\$\w+"/[^"]+|\$\w+(/[^"]+)?)$"#, options: .regularExpression) != nil else { return false }
        let text = token.replacingOccurrences(of: "\"", with: "").dropFirst()
        let name = String(text.prefix { $0 != "/" }), path = String(text.dropFirst(name.count + 1))
        guard let variable = variables[name], quoted || !variable.needsQuotes else { return false }
        guard text.contains("/") else { return true }
        // A failed `mktemp` or a skipped assignment leaves the variable empty: `"$W/etc"` is then `/etc`.
        guard isPlainPath(path), let first = path.split(separator: "/").first, access("/" + first, F_OK) != 0 else { return false }
        return variable.paths.allSatisfy { value in
            let bases = temporaryRoots.compactMap(realDirectory) + [realDirectory((value as NSString).deletingLastPathComponent)].compactMap { $0 }
            return resolves(value + "/" + path, inside: bases)
        }
    }

    /// The words of a command as written, quotes included; nil for an unfinished quote.
    private static func rawTokens(_ text: String) -> [String]? {
        var result: [String] = [], current = "", escaped = false
        var quote: Character?
        for char in text {
            if escaped { escaped = false }
            else if char == "\\", quote != "'" { escaped = true }
            else if let open = quote { if char == open { quote = nil } }
            else if char == "'" || char == "\"" { quote = char }
            else if char == " " || char == "\t" {
                if !current.isEmpty { result.append(current); current = "" }
                continue
            }
            current.append(char)
        }
        guard quote == nil, !escaped else { return nil }
        if !current.isEmpty { result.append(current) }
        return result
    }
    /// The part after `$TMPDIR/` of `"$TMPDIR/<path>"` or `"$TMPDIR"/<path>` (also `${TMPDIR}`), not checked yet.
    private static func temporaryVariablePath(_ token: String) -> (path: String, quoted: Bool)? {
        for name in ["$TMPDIR", "${TMPDIR}"] {
            if token.hasPrefix("\"\(name)/"), token.hasSuffix("\"") { return (String(token.dropFirst(name.count + 2).dropLast()), true) }
            if token.hasPrefix("\"\(name)\"/") { return (String(token.dropFirst(name.count + 3)), false) }
        }
        return nil
    }
    /// `"$TMPDIR/<path>"` or `"$TMPDIR"/<path>` whose parent folder really lies in `root`. Only the second form may end in a
    /// file name glob, and the name must keep a letter or digit: `*`, `.*` and `..` never pass.
    /// The links on the way are resolved now, before the command runs: a link that another process puts there afterwards is
    /// not seen (time of check, time of use). The external boundary still limits what `rm` can then reach.
    private static func isTemporaryOperand(_ token: String, root: String) -> Bool {
        guard let operand = temporaryVariablePath(token) else { return false }
        let path = operand.path, name = path.split(separator: "/").last ?? ""
        let folders = operand.quoted ? path : String(path.dropLast(name.count))
        let forbidden = CharacterSet(charactersIn: "$`[]{}~\\\"'!<>").union(.controlCharacters).union(.newlines)
        guard !path.isEmpty, !path.hasSuffix("/"), path.rangeOfCharacter(from: forbidden) == nil,
              !folders.contains("*"), !folders.contains("?"),
              !name.contains(where: { "*?".contains($0) }) || (!name.hasPrefix("..") && name.contains { $0.isASCII && ($0.isLetter || $0.isNumber) }),
              !path.split(separator: "/").contains(where: { $0 == ".." || $0 == "." }),
              let base = realDirectory(root), base != "/",
              let parent = realDirectory(((root as NSString).appendingPathComponent(path) as NSString).deletingLastPathComponent) else { return false }
        return parent == base || parent.hasPrefix(base + "/")
    }
    /// `realpath`; nil when any component is missing.
    private static func realDirectory(_ path: String) -> String? {
        guard path.hasPrefix("/"), let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static let systemRoots = ["/", "/Users", "/System", "/Library", "/Applications", "/private", "/etc"]
    /// A recursive `rm` of the root, the home folder or a top system folder, or of everything directly inside one (`/*`).
    /// `head` is a `resolvedHead`, so quotes are gone and a target with a space reads as two: that can only refuse more.
    static func isRootRemoval(_ head: String, cwd: String? = nil) -> Bool {
        let words = head.split(whereSeparator: \.isWhitespace).map(String.init)
        guard words.first == "rm" else { return false }
        var recursive = false, operandsOnly = false, operands: [String] = []
        for word in words.dropFirst() {
            if operandsOnly || !word.hasPrefix("-") || word == "-" { operands.append(word) }
            else if word == "--" { operandsOnly = true }
            else if word.hasPrefix("--") { recursive = recursive || "--recursive".hasPrefix(word) }
            else { recursive = recursive || word.contains("r") || word.contains("R") }
        }
        guard recursive else { return false }
        let home = NSHomeDirectory(), roots = Set((systemRoots + [home]).map { $0.lowercased() })
        return operands.contains { operand in
            var path = operand
            for name in ["~" + NSUserName(), "~", "$HOME", "${HOME}"] where path == name || path.hasPrefix(name + "/") {
                path = home + path.dropFirst(name.count); break
            }
            if !path.hasPrefix("/") {
                guard let cwd, !path.hasPrefix("$"), !path.hasPrefix("~") else { return false }
                path = cwd + "/" + path
            }
            var parts: [Substring] = []
            for part in path.split(separator: "/") where part != "." {
                if part == ".." { _ = parts.popLast() } else { parts.append(part) }
            }
            // `*`, `.*`, `.[!.]*`: every entry of the folder.
            if let last = parts.last, last.contains("*"), last.allSatisfy({ "*.?[]!^{},".contains($0) }) { parts.removeLast() }
            // The startup volume ignores case.
            return roots.contains(("/" + parts.joined(separator: "/")).lowercased())
        }
    }

}
