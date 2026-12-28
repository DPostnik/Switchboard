import Foundation

/// A user-facing media or document file produced by a completed handoff plan step (video, image, audio, or report).
public struct HandoffPlanDeliverable: Codable, Hashable, Identifiable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable, UnknownTolerantEnum {
        case video
        case image
        case audio
        case document

        public static var unknownFallback: Self { .document }

        /// Media files sort ahead of supporting documents so primary outputs (such as videos) appear first.
        var displayOrder: Int {
            switch self {
            case .video: 0
            case .image: 1
            case .audio: 2
            case .document: 3
            }
        }
    }

    /// Standardized absolute path on disk.
    public var path: String
    public var kind: Kind
    /// Lowercased ID of the plan step that produced this file, when known.
    public var stepID: String?
    public var stepTitle: String?
    /// True when the agent named the file on a "Deliverables:" or "Report:" line. Markdown counts only then.
    public var explicit: Bool?

    public var id: String { path }
    public var url: URL { URL(fileURLWithPath: path) }
    public var fileName: String { url.lastPathComponent }

    public init(path: String, kind: Kind, stepID: String? = nil, stepTitle: String? = nil, explicit: Bool? = nil) {
        self.path = URL(fileURLWithPath: path).standardizedFileURL.path
        self.kind = kind
        self.stepID = stepID?.lowercased()
        self.stepTitle = stepTitle
        self.explicit = explicit
    }

    /// Project-relative path when inside `projectPath`, otherwise tilde-abbreviated path.
    public func displayPath(relativeTo projectPath: String?) -> String {
        if let projectPath, !projectPath.isEmpty {
            let root = URL(fileURLWithPath: projectPath, isDirectory: true).standardizedFileURL.path
            let prefix = root.hasSuffix("/") ? root : root + "/"
            if path.hasPrefix(prefix) {
                return String(path.dropFirst(prefix.count))
            }
        }
        return (path as NSString).abbreviatingWithTildeInPath
    }
}

/// Extracts and aggregates user-facing media and document deliverables from completed handoff plan steps.
public enum HandoffPlanDeliverables {
    public typealias FileCheck = @Sendable (String) -> Bool

    public static let maxPerStep = 12
    public static let maxPerPlan = 24
    /// A plan that finished longer ago keeps its files but gets no Overview event.
    public static let surfaceMaxAge: TimeInterval = 24 * 3600

    private static let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "webm", "mkv", "avi"]
    private static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "heic", "webp", "tiff", "tif", "bmp"]
    private static let audioExtensions: Set<String> = ["mp3", "m4a", "wav", "aac", "ogg", "flac"]
    private static let documentExtensions: Set<String> = [
        "pdf", "html", "htm", "docx", "doc", "pptx", "ppt", "xlsx", "xls",
        "csv", "rtf", "epub", "pages", "key", "numbers",
    ]
    private static let markdownExtensions: Set<String> = ["md", "markdown"]

    /// Directory segments that hold build artifacts, dependencies, tests, sources, or repo metadata rather than user-facing deliverables.
    private static let excludedDirectorySegments: Set<String> = [
        ".git", ".build", "node_modules", "__pycache__", "deriveddata", ".next", ".turbo",
        "dist", "build", "tests", "__tests__", "changelog.d", ".agents", ".github",
        "wiki", "inbox", "guides", "skills", "references", "fixtures", "scripts", "sources", "src", "web",
    ]

    /// Repository bookkeeping Markdown files that are not user-facing reports.
    private static let excludedMarkdownFileNames: Set<String> = [
        "agents.md", "claude.md", "changelog.md", "readme.md", "license.md", "contributing.md",
        "permissions.md", "skill.md", "feature_map.md", "improvements.md", "todo.md", "memory.md",
        "code_of_conduct.md", "security.md", "backlog.md", "log.md", "index.md", "plan.md", "spec.md", "notes.md", "repo-inbox.md",
    ]

    private static let fenceRegex = try? NSRegularExpression(pattern: #"(?ms)^[ \t]*(`{3,}|~{3,}).*?^[ \t]*\1[ \t]*$"#)
    private static let markdownLinkRegex = try? NSRegularExpression(
        pattern: #"\[[^\]\n]*\]\(<?((?<=<)[^<>\n]+(?=>)|[^)\s<]+)>?(?:\s+"[^"\n]*")?\)"#
    )
    /// A line that declares its files as results, such as "- **Report:** `docs/report.md`".
    private static let declarationRegex = try? NSRegularExpression(
        pattern: #"^[ \t]*(?:#{1,6}[ \t]+)?(?:(?:[-*+•]|\d+[.)])[ \t]+)?(?:\*\*|__)?(?:Deliverables?|Artifacts?|Report|Guide|Материалы|Артефакты?|Отч[её]т|Гайд)(?:\*\*|__)?[ \t]*:"#,
        options: [.caseInsensitive, .anchorsMatchLines]
    )
    private static let codeSpanRegex = try? NSRegularExpression(pattern: #"`([^`\n]+)`"#)
    private static let plainPathRegex = try? NSRegularExpression(
        pattern: #"(?<![\w/.@:-])(?:file://|~/|/)?(?:[\w.@-]+/)+[\w@-][\w.@-]*\.[A-Za-z0-9]{1,10}(?::\d+(?::\d+)?)?"#
    )

    /// Markdown has a kind only when it was `declared` as a deliverable.
    public static func kind(forPath path: String, declared: Bool = false) -> HandoffPlanDeliverable.Kind? {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        guard !ext.isEmpty else { return nil }
        if videoExtensions.contains(ext) { return .video }
        if imageExtensions.contains(ext) { return .image }
        if audioExtensions.contains(ext) { return .audio }
        if documentExtensions.contains(ext) || (declared && markdownExtensions.contains(ext)) { return .document }
        return nil
    }

    public static func defaultIsFile(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }

    /// Extracts user-facing deliverables from step texts (summary, notes, final assistant replies) and changed files.
    public static func extract(
        texts: [String],
        changedFiles: [String] = [],
        baseDirectories: [URL] = [],
        planDocumentPath: String? = nil,
        stepID: String? = nil,
        stepTitle: String? = nil,
        isFile: FileCheck = defaultIsFile
    ) -> [HandoffPlanDeliverable] {
        let excludedSpecPaths = resolvedSpecPaths(planDocumentPath, baseDirectories: baseDirectories)
        var found: [HandoffPlanDeliverable] = []
        var seen: Set<String> = []

        func consider(_ rawPath: String, explicit: Bool, declared: Bool = false) {
            for resolved in resolveCandidates(rawPath, baseDirectories: baseDirectories, explicit: explicit) {
                if seen.contains(resolved) { return }
                guard let kind = kind(forPath: resolved, declared: declared),
                      !isExcluded(path: resolved, baseDirectories: baseDirectories, excludedSpecPaths: excludedSpecPaths),
                      isFile(resolved) else {
                    continue
                }
                seen.insert(resolved)
                found.append(HandoffPlanDeliverable(path: resolved, kind: kind, stepID: stepID, stepTitle: stepTitle, explicit: declared ? true : nil))
                return
            }
        }

        for text in texts where !text.isEmpty {
            for ref in extractRawReferences(from: text) {
                consider(ref.raw, explicit: ref.explicit, declared: ref.declared)
            }
        }
        for file in changedFiles where !file.isEmpty {
            consider(file, explicit: true)
        }

        let ordered = found.enumerated().sorted { lhs, rhs in
            let leftOrder = lhs.element.kind.displayOrder
            let rightOrder = rhs.element.kind.displayOrder
            return leftOrder != rightOrder ? leftOrder < rightOrder : lhs.offset < rhs.offset
        }.map(\.element)
        return Array(ordered.prefix(maxPerStep))
    }

    /// Returns deliverables for one step, preferring persisted `control.stepDeliverables` and falling back to
    /// synchronous extraction from the step's own summary, notes, and changed files. Empty once the user dismissed them.
    public static func stepDeliverables(
        for step: HandoffPlanStep,
        in plan: HandoffPlan,
        control: HandoffPlanControl,
        projectPath: String?,
        isFile: FileCheck = defaultIsFile
    ) -> [HandoffPlanDeliverable] {
        guard control.deliverablesDismissedAt == nil else { return [] }
        let stepKey = step.id.lowercased()
        let bases = projectPath.map { [URL(fileURLWithPath: $0, isDirectory: true)] } ?? []
        if let stored = control.stepDeliverables[stepKey] ?? control.stepDeliverables[step.id] {
            // Older builds stored files that no longer count.
            let excludedSpecPaths = resolvedSpecPaths(plan.documentPath, baseDirectories: bases)
            return stored.filter {
                kind(forPath: $0.path, declared: $0.explicit == true) != nil
                    && !isExcluded(path: $0.path, baseDirectories: bases, excludedSpecPaths: excludedSpecPaths)
            }
        }
        let isCompleted = step.status == .completed
            || control.manualStepCompletions[stepKey] != nil
            || control.manualStepCompletions[step.id] != nil
        guard isCompleted else { return [] }
        let manualSummary = control.manualStepCompletions[stepKey]?.summary ?? control.manualStepCompletions[step.id]?.summary
        let texts = [step.summary, step.nextStepNotes, manualSummary].compactMap(\.self)
        return extract(
            texts: texts,
            changedFiles: step.changedFiles ?? [],
            baseDirectories: bases,
            planDocumentPath: plan.documentPath,
            stepID: stepKey,
            stepTitle: step.title,
            isFile: isFile
        )
    }

    /// Aggregates unique deliverables across all steps of a plan, media first.
    public static func planDeliverables(
        for plan: HandoffPlan,
        control: HandoffPlanControl,
        projectPath: (UUID) -> String?,
        isFile: FileCheck = defaultIsFile
    ) -> [HandoffPlanDeliverable] {
        var combined: [HandoffPlanDeliverable] = []
        var seen: Set<String> = []
        for step in plan.steps {
            let items = stepDeliverables(for: step, in: plan, control: control, projectPath: projectPath(step.targetProjectID), isFile: isFile)
            for item in items where seen.insert(item.path).inserted {
                combined.append(item)
            }
        }
        let ordered = combined.enumerated().sorted { lhs, rhs in
            let leftOrder = lhs.element.kind.displayOrder
            let rightOrder = rhs.element.kind.displayOrder
            return leftOrder != rightOrder ? leftOrder < rightOrder : lhs.offset < rhs.offset
        }.map(\.element)
        return Array(ordered.prefix(maxPerPlan))
    }

    /// Concise human-readable list of deliverable paths for Overview events and coordinator digests.
    public static func summaryLine(
        for deliverables: [HandoffPlanDeliverable],
        projectPath: String? = nil,
        limit: Int = 5,
        language: AppLanguage = L10n.language
    ) -> String? {
        guard !deliverables.isEmpty else { return nil }
        let shown = deliverables.prefix(limit).map { $0.displayPath(relativeTo: projectPath) }
        let extra = deliverables.count - shown.count
        let joined = shown.joined(separator: ", ")
        let suffix = extra > 0 ? L10n.text(" (+\(extra) ещё)", " (+\(extra) more)", language: language) : ""
        return L10n.text("Материалы: ", "Deliverables: ", language: language) + joined + suffix
    }

    // MARK: - Private parsing helpers

    private static func extractRawReferences(from text: String) -> [(raw: String, explicit: Bool, declared: Bool)] {
        guard text.contains("/") || text.contains("`") || text.contains("](") else { return [] }
        var remaining = text as NSString
        if (text.contains("```") || text.contains("~~~")), let fenceRegex {
            remaining = fenceRegex.stringByReplacingMatches(
                in: text,
                range: NSRange(location: 0, length: remaining.length),
                withTemplate: " "
            ) as NSString
        }
        var found: [(range: NSRange, raw: String, explicit: Bool)] = []
        func take(_ regex: NSRegularExpression?, group: Int, explicit: Bool) {
            guard let regex else { return }
            for match in regex.matches(in: remaining as String, range: NSRange(location: 0, length: remaining.length)) {
                guard !found.contains(where: { NSIntersectionRange($0.range, match.range).length > 0 }) else { continue }
                let raw = remaining.substring(with: match.range(at: group))
                found.append((match.range, raw, explicit))
            }
        }
        take(markdownLinkRegex, group: 1, explicit: true)
        take(codeSpanRegex, group: 1, explicit: false)
        take(plainPathRegex, group: 0, explicit: false)
        let declarations = declarationRegex?.matches(in: remaining as String, range: NSRange(location: 0, length: remaining.length))
            .map { remaining.lineRange(for: $0.range) } ?? []
        return found.sorted { $0.range.location < $1.range.location }.map { item in
            (item.raw, item.explicit, declarations.contains { NSLocationInRange(item.range.location, $0) })
        }
    }

    private static func resolveCandidates(_ raw: String, baseDirectories: [URL], explicit: Bool) -> [String] {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return [] }
        if path.hasPrefix("file://") {
            guard let url = URL(string: path), url.host == nil || url.host == "" || url.host == "localhost" else { return [] }
            path = url.path
        } else if path.contains("://") {
            return []
        }
        if explicit {
            path = path.removingPercentEncoding ?? path
        }
        if let hash = path.firstIndex(of: "#"), hash != path.startIndex {
            path = String(path[..<hash])
        }
        if let lineRange = path.range(of: #":\d+(?::\d+)?$"#, options: .regularExpression) {
            path.removeSubrange(lineRange)
        }
        guard !path.isEmpty, !path.contains(" ") || explicit || path.hasPrefix("/") || path.hasPrefix("~/") else { return [] }
        if path.hasPrefix("~/") {
            path = FileManager.default.homeDirectoryForCurrentUser.path + path.dropFirst(1)
        }
        if path.hasPrefix("/") {
            let resolved = URL(fileURLWithPath: path).standardizedFileURL.path
            return resolved.count > 1 ? [resolved] : []
        }
        guard path.contains("/") || explicit else { return [] }
        return baseDirectories.map { URL(fileURLWithPath: path, relativeTo: $0).standardizedFileURL.path }
    }

    private static func resolvedSpecPaths(_ planDocumentPath: String?, baseDirectories: [URL]) -> Set<String> {
        guard let doc = planDocumentPath?.trimmingCharacters(in: .whitespacesAndNewlines), !doc.isEmpty else { return [] }
        return Set(resolveCandidates(doc, baseDirectories: baseDirectories, explicit: true))
    }

    private static func isExcluded(path: String, baseDirectories: [URL], excludedSpecPaths: Set<String>) -> Bool {
        if excludedSpecPaths.contains(path) { return true }
        let url = URL(fileURLWithPath: path)
        let ext = url.pathExtension.lowercased()
        let fileName = url.lastPathComponent.lowercased()
        if markdownExtensions.contains(ext), excludedMarkdownFileNames.contains(fileName) {
            return true
        }
        // Inspect path components relative to the project directory when inside one; otherwise inspect all components.
        let relativeComponents: [String]
        if let base = baseDirectories.first(where: { base in
            let prefix = base.standardizedFileURL.path.hasSuffix("/") ? base.standardizedFileURL.path : base.standardizedFileURL.path + "/"
            return path.hasPrefix(prefix)
        }) {
            let prefix = base.standardizedFileURL.path.hasSuffix("/") ? base.standardizedFileURL.path : base.standardizedFileURL.path + "/"
            relativeComponents = String(path.dropFirst(prefix.count)).split(separator: "/").dropLast().map { $0.lowercased() }
        } else {
            relativeComponents = url.pathComponents.dropLast().map { $0.lowercased() }
        }
        return relativeComponents.contains { excludedDirectorySegments.contains($0) }
    }
}
