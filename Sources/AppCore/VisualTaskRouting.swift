import AgentContract
import Foundation

/// Global Switchboard rule for routing image, visual mockup, and UI design/redesign tasks to Claude
/// across all projects (direct Claude spawn in Coordinator/Autonomy, and Claude coding-worker
/// delegation from Antigravity chats).
public struct VisualTaskRoutingSettings: Codable, Hashable, Sendable {
    public static let defaultModel = CodingWorkerSettings.defaultModel

    public static let `default` = VisualTaskRoutingSettings(
        enabled: true,
        model: defaultModel
    )

    public var enabled: Bool
    public var model: String

    public init(enabled: Bool = true, model: String = defaultModel) {
        self.enabled = enabled
        self.model = model
    }

    public var clamped: VisualTaskRoutingSettings {
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return VisualTaskRoutingSettings(
            enabled: enabled,
            model: trimmedModel.isEmpty ? Self.defaultModel : trimmedModel
        )
    }
}

/// Deterministic classifier, provider-order preference, and prompt guidance for `VisualTaskRoutingSettings`.
public enum VisualTaskRouting {
    private static let visualAssetExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "gif", "svg", "icns", "ico", "heic", "avif", "psd", "fig", "sketch",
    ]

    /// Container/OS/disk "image" phrases that are infrastructure, not visual/graphic work.
    private static let nonVisualImageRegex = try? NSRegularExpression(
        pattern: #"(?i)\b(?:docker|container|base|disk|vm|iso|boot|oci|system|kernel|recovery|os)\s+images?\b"#
    )

    private static let englishSignalRegex = try? NSRegularExpression(
        pattern: #"(?i)\b(?:redesign(?:ed|ing|s)?|ui[\s/-]*design|ux[\s/-]*design|visual[\s-]+(?:design|mockup|mockups|polish|refresh|overhaul|redesign|asset|assets|layout|style)|design[\s-]+system|mockups?|wireframes?|figma|typography|color[\s-]+palette|landing[\s-]+page[\s-]+design|images?|screenshots?|illustrations?|favicons?|app[\s-]+icons?|icon[\s-]+sets?|avatars?|thumbnails?|banners?|sprites?|logos?|artwork|photos?|graphics?|svg|png|webp|jpeg)\b"#
    )

    private static let russianSignalRegex = try? NSRegularExpression(
        pattern: #"(?i)(?:^|[^\p{L}\p{N}_])(?:редизайн\p{L}*|визуальн\p{L}*|макет\p{L}*|прототип\p{L}*|фигм\p{L}*|дизайн\s+интерфейс\p{L}*|(?:ui|ux)[-\s]?дизайн\p{L}*|изображен\p{L}*|картинк\p{L}*|иконк\p{L}*|иллюстрац\p{L}*|логотип\p{L}*|баннер\p{L}*|скриншот\p{L}*|аватар\p{L}*)"#
    )

    /// Returns true when the task title, details, summary, or predicted files indicate image, visual mockup,
    /// or UI design/redesign work.
    public static func matches(title: String, details: String? = nil, summary: String? = nil, files: [String] = []) -> Bool {
        if files.contains(where: isVisualAssetPath) { return true }
        let combined = [title, details ?? "", summary ?? ""].joined(separator: "\n")
        guard !combined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let sanitized = nonVisualImageRegex?.stringByReplacingMatches(
            in: combined,
            range: NSRange(combined.startIndex..., in: combined),
            withTemplate: " "
        ) ?? combined
        let range = NSRange(sanitized.startIndex..., in: sanitized)
        return englishSignalRegex?.firstMatch(in: sanitized, range: range) != nil
            || russianSignalRegex?.firstMatch(in: sanitized, range: range) != nil
    }

    private static func isVisualAssetPath(_ path: String) -> Bool {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        return !ext.isEmpty && visualAssetExtensions.contains(ext)
    }

    /// Moves `.claudeCode` to the front of `base` when the rule is enabled and the task matches visual/UI criteria.
    public static func providerOrder(base: [AgentID], settings: VisualTaskRoutingSettings, matchesVisualTask: Bool) -> [AgentID] {
        guard settings.clamped.enabled, matchesVisualTask else { return base }
        return [.claudeCode] + base.filter { $0 != .claudeCode }
    }

    /// Returns the configured Claude model for a matching visual task on `.claudeCode`, or nil otherwise.
    public static func preferredModel(for agent: AgentID, settings: VisualTaskRoutingSettings, matchesVisualTask: Bool) -> String? {
        let resolved = settings.clamped
        guard resolved.enabled, matchesVisualTask, agent == .claudeCode else { return nil }
        return resolved.model
    }

    /// Per-turn instruction injected into `<switchboard-current-turn-context>` for the Overview Coordinator.
    public static func coordinatorGuidance(settings: VisualTaskRoutingSettings) -> String? {
        let resolved = settings.clamped
        guard resolved.enabled else { return nil }
        let quotedModel = String(decoding: (try? JSONEncoder().encode(resolved.model)) ?? Data(), as: UTF8.self)
        return "Visual/image/UI-redesign routing (user-configured Switchboard rule): for tasks whose primary focus is images, visual mockups, or UI design/redesign in any project, spawn directly on Claude by passing `model: \(quotedModel)` in `prepare_handoff` or `create_handoff_plan` unless the user named another model."
    }

    /// Per-turn instruction injected into `<switchboard-current-turn-context>` for Antigravity (Gemini) chats
    /// when `run_coding_worker` is active.
    public static func antigravityDelegationGuidance(settings: VisualTaskRoutingSettings, codingWorkerTarget: String?) -> String? {
        let resolved = settings.clamped
        guard resolved.enabled,
              let target = codingWorkerTarget?.trimmingCharacters(in: .whitespacesAndNewlines),
              !target.isEmpty else { return nil }
        return "Visual/image/UI-redesign delegation (user-configured Switchboard rule): delegate image, visual mockup, and UI design/redesign work in any project to the Claude worker via `switchboard_chats:run_coding_worker` (including small 1–2 file visual edits that you would otherwise do directly), unless the user explicitly asks you to do it directly."
    }
}
