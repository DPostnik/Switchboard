import Foundation
import os
import AgentContract

/// Shared pieces of the structured tool calls (stage C, 2026-11-02): the titles both adapters give their calls, input
/// summaries, unified-diff hunks as ACP diff entries, the line diff the transcript draws, and model settings as config
/// options. Pure functions; the adapters decide what their native calls mean.
public enum ToolCallText {
    /// The last path component, or the path itself when it has none.
    public static func name(_ path: String) -> String {
        let last = (path as NSString).lastPathComponent
        return last.isEmpty ? path : last
    }
    /// Reading a skill's `SKILL.md` is loading that skill (Codex reads it like any file).
    public static func read(_ path: String) -> String {
        if let skill = skillName(reading: path) { return self.skill(skill) }
        return L10n.text("Чтение \(name(path))", "Read \(name(path))")
    }
    public static func skill(_ name: String) -> String { L10n.text("Скилл: \(name)", "Skill: \(name)") }
    /// The skill a path's file holds: the folder of a `SKILL.md`; nil for any other file.
    public static func skillName(reading path: String) -> String? {
        guard (path as NSString).lastPathComponent == "SKILL.md" else { return nil }
        let folder = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
        return folder.isEmpty || folder == "/" ? nil : folder
    }
    public static func edit(_ path: String) -> String { L10n.text("Изменение \(name(path))", "Edit \(name(path))") }
    public static func write(_ path: String) -> String { L10n.text("Запись \(name(path))", "Write \(name(path))") }
    public static func create(_ path: String) -> String { L10n.text("Создание \(name(path))", "Create \(name(path))") }
    public static func delete(_ path: String) -> String { L10n.text("Удаление \(name(path))", "Delete \(name(path))") }
    public static func move(_ path: String, to target: String) -> String {
        L10n.text("Перенос \(name(path)) → \(name(target))", "Move \(name(path)) → \(name(target))")
    }
    public static func files(_ count: Int) -> String { L10n.text("Изменение файлов: \(count)", "Edit \(count) files") }
    public static func search(_ pattern: String) -> String { L10n.text("Поиск «\(pattern)»", "Search “\(pattern)”") }
    public static func webSearch(_ query: String) -> String { L10n.text("Поиск в интернете: \(query)", "Web search: \(query)") }
    public static func fetch(_ url: String) -> String { L10n.text("Загрузка \(url)", "Fetch \(url)") }
    public static var plan: String { L10n.text("Обновление плана", "Update plan") }

    /// The status badge of a call row.
    public static func status(_ status: AgentToolCall.Status) -> String {
        switch status {
        case .pending: L10n.text("ожидает", "pending")
        case .inProgress: L10n.text("выполняется", "running")
        case .completed: L10n.text("готово", "done")
        case .failed: L10n.text("ошибка", "failed")
        case .awaitingApproval: L10n.text("ждёт разрешения", "awaiting approval")
        case .rejected: L10n.text("отклонено", "denied")
        case .cancelled: L10n.text("остановлено", "stopped")
        }
    }

    /// The header of a plan checklist: "Plan · 2 of 5".
    public static func planHeader(done: Int, total: Int) -> String {
        L10n.text("План · \(done) из \(total)", "Plan · \(done) of \(total)")
    }

    /// A one-line compact JSON summary of a call's input, at most `limit` characters; nil for an empty input.
    public static func inputSummary(_ input: JSONValue, limit: Int = 200) -> String? {
        if case .object(let object) = input, object.isEmpty { return nil }
        if input == .null { return nil }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(input) else { return nil }
        let text = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\n", with: " ")
        return text.count > limit ? String(text.prefix(limit - 1)) + "…" : text
    }
}

extension AgentToolCall.Diff {
    /// The hunks of a unified diff for one file as diff entries: each carries its old and new side (context lines on
    /// both) and the new file's start line. Nil when the text has no hunk header.
    public static func hunks(unifiedDiff text: String, path: String) -> [Self]? {
        var result: [Self] = [], old: [String] = [], new: [String] = [], line: Int?, open = false
        func close() {
            if open { result.append(Self(path: path, oldText: old.joined(separator: "\n"), newText: new.joined(separator: "\n"), line: line)) }
            old = []; new = []; open = false
        }
        let lines = text.components(separatedBy: "\n")
        for (index, raw) in lines.enumerated() {
            if raw.hasPrefix("@@") {
                close(); open = true
                // "@@ -12,3 +14,5 @@": the new side starts at line 14.
                line = raw.range(of: #"\+(\d+)"#, options: .regularExpression).flatMap { Int(raw[$0].dropFirst()) }
                continue
            }
            guard open else { continue }
            if raw.hasPrefix("+") { new.append(String(raw.dropFirst())) }
            else if raw.hasPrefix("-") { old.append(String(raw.dropFirst())) }
            else if raw.hasPrefix(" ") { old.append(String(raw.dropFirst())); new.append(String(raw.dropFirst())) }
            else if raw.hasPrefix("\\") { continue } // "\ No newline at end of file"
            else if raw.isEmpty, index < lines.count - 1 { old.append(""); new.append("") }
        }
        close()
        return result.isEmpty ? nil : result
    }
}

/// The line diff the transcript draws for a diff entry.
public enum ToolCallDiffLines {
    public enum Sign: Sendable, Equatable { case context, added, removed }
    public struct Line: Sendable, Equatable {
        public var sign: Sign
        public var text: String
        public init(_ sign: Sign, _ text: String) { self.sign = sign; self.text = text }
    }
    /// Above this many lines on a side the sides are not matched: every old line shows as removed, every new one as added.
    public static let matchLimit = 600

    private struct CacheKey: Hashable, Sendable {
        let old: String?
        let new: String
    }

    private struct CacheState {
        var entries: [CacheKey: [Line]] = [:]
        var order: [CacheKey] = []
    }

    private static let maxCachedEntries = 128
    private static let maxCachedBytes = 256 * 1024
    private static let cache = OSAllocatedUnfairLock(initialState: CacheState())

    /// Clears the diff result cache (for tests and cold benchmarks).
    public static func clearCache() {
        cache.withLock { state in
            state.entries.removeAll(keepingCapacity: false)
            state.order.removeAll(keepingCapacity: false)
        }
    }

    /// Old and new side as context, removed and added lines (common prefix/suffix trim + Myers shortest edit script).
    /// A new file is all added lines; a deleted one all removed lines.
    public static func lines(old: String?, new: String) -> [Line] {
        let cacheable = (old?.utf8.count ?? 0) + new.utf8.count <= maxCachedBytes
        let key = CacheKey(old: old, new: new)
        if cacheable, let cached = cache.withLock({ $0.entries[key] }) {
            return cached
        }
        let result = computeLines(old: old, new: new)
        if cacheable {
            cache.withLock { state in
                if state.entries[key] == nil {
                    if state.order.count >= maxCachedEntries, let evicted = state.order.first {
                        state.order.removeFirst()
                        state.entries.removeValue(forKey: evicted)
                    }
                    state.order.append(key)
                }
                state.entries[key] = result
            }
        }
        return result
    }

    private static func computeLines(old: String?, new: String) -> [Line] {
        let before = old.map(split) ?? [], after = split(new)
        guard !before.isEmpty else { return after.map { Line(.added, $0) } }
        guard !after.isEmpty else { return before.map { Line(.removed, $0) } }
        guard before.count <= matchLimit, after.count <= matchLimit else {
            return before.map { Line(.removed, $0) } + after.map { Line(.added, $0) }
        }
        // Trim unchanged leading and trailing lines before running Myers diff on the changed middle slice.
        let minCount = min(before.count, after.count)
        var prefixCount = 0
        while prefixCount < minCount && before[prefixCount] == after[prefixCount] {
            prefixCount += 1
        }
        var suffixCount = 0
        let remaining = minCount - prefixCount
        while suffixCount < remaining
                && before[before.count - 1 - suffixCount] == after[after.count - 1 - suffixCount] {
            suffixCount += 1
        }
        let beforeMid = before[prefixCount..<(before.count - suffixCount)]
        let afterMid = after[prefixCount..<(after.count - suffixCount)]

        var result: [Line] = []
        result.reserveCapacity(prefixCount + beforeMid.count + afterMid.count + suffixCount)
        for index in 0..<prefixCount {
            result.append(Line(.context, before[index]))
        }
        if beforeMid.isEmpty {
            for line in afterMid { result.append(Line(.added, line)) }
        } else if afterMid.isEmpty {
            for line in beforeMid { result.append(Line(.removed, line)) }
        } else {
            let diff = afterMid.difference(from: beforeMid)
            var removed = [Bool](repeating: false, count: beforeMid.count)
            var inserted = [Bool](repeating: false, count: afterMid.count)
            for change in diff {
                switch change {
                case .remove(let offset, _, _): removed[offset] = true
                case .insert(let offset, _, _): inserted[offset] = true
                }
            }
            var i = 0, j = 0
            let beforeStart = beforeMid.startIndex
            let afterStart = afterMid.startIndex
            while i < beforeMid.count || j < afterMid.count {
                // Removed lines come before the added lines that replace them.
                while i < beforeMid.count && removed[i] {
                    result.append(Line(.removed, beforeMid[beforeStart + i]))
                    i += 1
                }
                while j < afterMid.count && inserted[j] {
                    result.append(Line(.added, afterMid[afterStart + j]))
                    j += 1
                }
                if i < beforeMid.count && j < afterMid.count {
                    result.append(Line(.context, beforeMid[beforeStart + i]))
                    i += 1
                    j += 1
                }
            }
        }
        let suffixStart = before.count - suffixCount
        for index in suffixStart..<before.count {
            result.append(Line(.context, before[index]))
        }
        return result
    }

    private static func split(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        return lines
    }
}

extension AgentConfigOption {
    /// Model and reasoning effort as config options, from a model list (the current values are kept even when the
    /// list does not name them).
    public static func modelAndEffort(models: [AgentModelInfo], model: String, effort: String?) -> [Self] {
        var modelValues = models.map { Value(id: $0.id, name: $0.displayName) }
        if !model.isEmpty, !modelValues.contains(where: { $0.id == model }) { modelValues.insert(Value(id: model, name: model), at: 0) }
        var options = [Self(id: "model", name: L10n.text("Модель", "Model"), category: .model, kind: .select(modelValues), current: model)]
        let efforts = models.first { $0.id == model }?.efforts ?? []
        let current = effort ?? models.first { $0.id == model }?.defaultEffort ?? ""
        var effortValues = efforts.map { Value(id: $0, name: effortName($0)) }
        if !current.isEmpty, !effortValues.contains(where: { $0.id == current }) { effortValues.append(Value(id: current, name: effortName(current))) }
        if !effortValues.isEmpty {
            options.append(Self(id: "effort", name: L10n.text("Усилие", "Effort"), category: .thoughtLevel, kind: .select(effortValues), current: current))
        }
        return options
    }

    public static func effortName(_ value: String) -> String {
        switch value {
        case "none": L10n.text("Без рассуждения", "None")
        case "minimal": L10n.text("Минимальное", "Minimal")
        case "low": L10n.text("Низкое", "Low")
        case "medium": L10n.text("Среднее", "Medium")
        case "high": L10n.text("Высокое", "High")
        case "xhigh": L10n.text("Повышенное", "Extra high")
        case "max": L10n.text("Максимальное", "Maximum")
        default: value
        }
    }
}
