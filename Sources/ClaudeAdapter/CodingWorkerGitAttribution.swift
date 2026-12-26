import Foundation
import AgentContract
import AppCore

/// Files the worker and its sub-agents changed with an edit tool, read from the CLI's frames.
struct CodingWorkerTouchedPaths {
    struct Path: Equatable { let path: String; let bySubagent: Bool }
    private static let tools: Set<String> = ["Edit", "Write", "MultiEdit", "NotebookEdit"]
    private var calls: [(id: String, path: Path)] = []

    var paths: [Path] { calls.map(\.path) }

    mutating func observe(_ frame: JSONValue) {
        switch frame["type"].string {
        case "assistant":
            for part in frame["message"]["content"].array where part["type"].string == "tool_use" {
                guard let id = part["id"].string, let name = part["name"].string, Self.tools.contains(name),
                      let path = part["input"]["file_path"].string ?? part["input"]["notebook_path"].string, !path.isEmpty,
                      !calls.contains(where: { $0.id == id }) else { continue }
                calls.append((id, .init(path: path, bySubagent: frame["parent_tool_use_id"].string != nil)))
            }
        case "user":
            // A refused or failed edit changed nothing; one without a result may have.
            let failed = Set(frame["message"]["content"].array.filter { $0["is_error"].bool == true }.compactMap { $0["tool_use_id"].string })
            if !failed.isEmpty { calls.removeAll { failed.contains($0.id) } }
        default: break
        }
    }
}

/// Git state of the worker's repository before and after a run, and the split of the changes between their authors.
enum CodingWorkerGit {
    /// Above this many dirty files the two states are not compared file by file.
    static let entryLimit = 500

    struct Entry: Equatable {
        var code: String
        var path: String
        /// The old path of a rename or copy.
        var original: String?
        /// Content identity of the file, so a further edit of an already dirty file shows.
        var fingerprint: [Int64]?
        var line: String { original.map { "\(code) \($0) -> \(path)" } ?? "\(code) \(path)" }
    }

    struct Snapshot: Equatable {
        var toplevel: String
        /// Nil in a repository without commits.
        var head: String?
        var entries: [Entry]
        var truncated: Bool { entries.count > CodingWorkerGit.entryLimit }
    }

    /// `git status --porcelain=v1 -z`: `XY path`, and for a rename or copy the old path as the next field.
    static func parseStatus(_ output: Data) -> [Entry] {
        var fields = Self.fields(output)[...], entries: [Entry] = []
        while let field = fields.popFirst() {
            guard field.count > 3 else { continue }
            let code = String(field.prefix(2))
            let original = code.contains("R") || code.contains("C") ? fields.popFirst() : nil
            entries.append(.init(code: code.trimmingCharacters(in: .whitespaces), path: String(field.dropFirst(3)), original: original))
        }
        return entries
    }

    /// `git diff --name-status -z`: status, path, and for a rename or copy status, old path, new path.
    static func parseNameStatus(_ output: Data) -> [Entry] {
        var fields = Self.fields(output)[...], entries: [Entry] = []
        while let status = fields.popFirst(), let code = status.first, let first = fields.popFirst() {
            if code == "R" || code == "C" {
                guard let path = fields.popFirst() else { break }
                entries.append(.init(code: String(code), path: path, original: first))
            } else {
                entries.append(.init(code: String(code), path: first))
            }
        }
        return entries
    }

    private static func fields(_ output: Data) -> [String] {
        output.split(separator: 0, omittingEmptySubsequences: true).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Nil when `cwd` is in no repository or git failed.
    static func snapshot(cwd: String) async -> Snapshot? {
        // Detached: `GitRunner` refuses to start in a cancelled task, and a stopped worker still reports its changes.
        await Task.detached(priority: .utility) {
            guard let top = await git(["rev-parse", "--show-toplevel"], in: cwd).map({ String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .newlines) }),
                  top.hasPrefix("/"), let status = await git(["status", "--porcelain=v1", "-z", "--untracked-files=all"], in: cwd) else { return nil }
            let head = await git(["rev-parse", "--verify", "-q", "HEAD"], in: cwd).map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
            var snapshot = Snapshot(toplevel: ClaudeIntegration.canonicalPath(top) ?? top, head: head, entries: parseStatus(status))
            if !snapshot.truncated {
                for index in snapshot.entries.indices {
                    snapshot.entries[index].fingerprint = fingerprint(snapshot.toplevel + "/" + snapshot.entries[index].path)
                }
            }
            return snapshot
        }.value
    }

    /// Takes the state after the run and compares it with `before`.
    static func attribution(before: Snapshot?, touched: [CodingWorkerTouchedPaths.Path],
                            requestedFiles: [String] = [], cwd: String) async -> CodingWorkerAttribution {
        let after = await snapshot(cwd: cwd)
        var moved: String?, committed: [Entry]? = []
        if let before, let after, before.head != after.head {
            moved = "\(before.head?.prefix(12) ?? "none")..\(after.head?.prefix(12) ?? "none")"
            committed = nil
            if let old = before.head, let new = after.head {
                (committed, moved) = await Task.detached(priority: .utility) { [moved] in
                    let isAncestor = await git(["merge-base", "--is-ancestor", old, new], in: cwd) != nil
                    // Two trees compare the same way whether or not one commit descends from the other.
                    let diff = await git(["diff", "--no-ext-diff", "--name-status", "-z", "\(old)..\(new)"], in: cwd)
                    return (diff.map(parseNameStatus), isAncestor ? moved : (moved ?? "") + " (not a descendant: branch switch, reset or rebase)")
                }.value
            }
        }
        return attribute(before: before, after: after, committed: committed, headMoved: moved,
                         touched: touched, requestedFiles: requestedFiles, cwd: cwd)
    }

    /// `committed` holds the files that differ between the two HEADs; nil when git could not list them.
    static func attribute(before: Snapshot?, after: Snapshot?, committed: [Entry]?, headMoved: String?,
                          touched: [CodingWorkerTouchedPaths.Path], requestedFiles: [String] = [],
                          cwd: String) -> CodingWorkerAttribution {
        let old = index(before?.entries ?? []), new = index(after?.entries ?? []), commits = index(committed ?? [])
        let top = after?.toplevel ?? before?.toplevel

        var worker: [String] = [], workerKeys: Set<String> = []
        let ownEdits = Set(touched.filter { !$0.bySubagent }.map { location($0.path, cwd: cwd, toplevel: top).key })
        for item in touched {
            let (path, key, inside) = location(item.path, cwd: cwd, toplevel: top)
            guard workerKeys.insert(key).inserted else { continue }
            var line = new[key]?.line ?? commits[key]?.line ?? path
            if !inside, top != nil { line += " [outside the repository]" }
            else if new[key] == nil, commits[key] != nil { line += " [committed]" }
            else if new[key] == nil, after != nil { line += " [no difference in git]" }
            if old[key] != nil { line += " [modified on top of pre-existing changes]" }
            if !ownEdits.contains(key) { line += " [by sub-agent]" }
            worker.append(line)
        }

        var incomplete: String?
        if before == nil || after == nil { incomplete = "no git state to compare" }
        else if before?.truncated == true || after?.truncated == true { incomplete = "more than \(entryLimit) dirty files" }
        else if committed == nil { incomplete = "HEAD moved and git could not compare the commits" }

        // Workers often batch multi-file edits through Bash/python3; changes inside the assigned scope count as worker edits.
        let scopeKeys: [String] = requestedFiles.compactMap { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let resolved = location(trimmed, cwd: cwd, toplevel: top)
            guard resolved.inside || top == nil else { return nil }
            let normalized = resolved.key.hasSuffix("/") ? String(resolved.key.dropLast()) : resolved.key
            return normalized.isEmpty ? nil : normalized
        }
        let scopeExact = Set(scopeKeys)
        func inRequestedScope(_ entryKey: String) -> Bool {
            scopeExact.contains(entryKey) || scopeKeys.contains { entryKey.hasPrefix($0 + "/") }
        }

        var other: [String] = [], otherKeys: Set<String> = []
        func recordChange(_ key: String, _ line: String, workerLine: String) {
            guard !workerKeys.contains(key) else { return }
            if inRequestedScope(key) {
                workerKeys.insert(key)
                worker.append(workerLine)
            } else if otherKeys.insert(key).inserted {
                other.append(line)
            }
        }
        if let before, let after, !before.truncated, !after.truncated {
            for entry in after.entries {
                let key = Self.key(entry.path)
                guard let earlier = old[key] else {
                    recordChange(key, entry.line, workerLine: entry.line + " [in scope]")
                    continue
                }
                if earlier != entry {
                    recordChange(key, entry.line + " [already dirty before the run]",
                                 workerLine: entry.line + " [modified on top of pre-existing changes] [in scope]")
                }
            }
        }
        for entry in committed ?? [] {
            recordChange(key(entry.path), entry.line + " [committed]",
                         workerLine: entry.line + " [committed] [in scope]")
        }
        if let before, let after, !before.truncated, !after.truncated {
            for entry in before.entries where new[key(entry.path)] == nil {
                recordChange(key(entry.path), entry.path + " [no longer dirty]",
                             workerLine: entry.path + " [no longer dirty] [in scope]")
            }
        }

        let untouched = before?.entries.filter { !workerKeys.contains(key($0.path)) && !otherKeys.contains(key($0.path)) }.map(\.line)
        return .init(workerChangedFiles: worker, otherChangedDuringRun: other, preexistingDirtyFiles: untouched,
                     headMoved: headMoved, incompleteReason: incomplete)
    }

    private static func index(_ entries: [Entry]) -> [String: Entry] {
        Dictionary(entries.map { (key($0.path), $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// APFS ignores case and Unicode normalization in names; git, the CLI and the model may each spell a name differently.
    static func key(_ path: String) -> String { path.precomposedStringWithCanonicalMapping.lowercased() }

    /// A tool's path relative to the repository, or absolute when it is outside.
    private static func location(_ path: String, cwd: String, toplevel: String?) -> (path: String, key: String, inside: Bool) {
        let absolute = path.hasPrefix("/") ? path : cwd + "/" + path
        let real = (ClaudeIntegration.canonicalPath(absolute) ?? URL(fileURLWithPath: absolute).standardizedFileURL.path)
            .precomposedStringWithCanonicalMapping
        guard let toplevel else { return (real, key(real), false) }
        let prefix = (toplevel + "/").precomposedStringWithCanonicalMapping
        guard key(real).hasPrefix(key(prefix)) else { return (real, key(real), false) }
        let relative = String(real.dropFirst(prefix.count))
        return (relative, key(relative), true)
    }

    private static func fingerprint(_ path: String) -> [Int64]? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return [Int64(info.st_ino), Int64(info.st_mode), Int64(info.st_size), Int64(info.st_mtimespec.tv_sec), Int64(info.st_mtimespec.tv_nsec)]
    }

    private static func git(_ arguments: [String], in directory: String) async -> Data? {
        // The repository's own config must not start a program here.
        guard let result = try? await GitRunner(timeout: 5).run(["--no-optional-locks", "-c", "core.fsmonitor=false"] + arguments, in: directory),
              result.succeeded else { return nil }
        return result.output
    }
}
