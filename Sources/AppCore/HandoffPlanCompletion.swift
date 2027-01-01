import Foundation

/// Pure classification, final-summary synthesis, and video-guide step builder for completed handoff plans.
public enum HandoffPlanCompletion {
    public static let maxSummarySteps = 6
    public static let maxStepSummaryChars = 180

    private static let videoGuideMarkers: [String] = [
        "feature-video-guide", "video guide", "video-guide", "demo video", "screencast",
        "walkthrough video", "feature video", "видеогайд", "видео-гайд", "видеообзор", "демо-видео", "демо видео",
    ]

    private static let uiFeatureSignals: [String] = [
        "screen", "panel", "drawer", "modal", "sheet", "popover", "sidebar", "toolbar",
        "dashboard", "lightbox", "preview", "overlay", "onboarding", "settings ui",
        "settings view", "settings page", "ui ", " ui", "ux ", " ux", "view", "page",
        "tab", "card", "widget", "gallery", "player", "viewer",
        "экран", "панел", "шторк", "модалк", "сайдер", "сайдбар", "тулбар", "дашборд",
        "превью", "просмотр", "интерфейс", "вкладк", "карточк", "виджет", "галере", "настройк",
    ]

    private static let nonFeatureTitleSignals: [String] = [
        "fix ", "bugfix", "hotfix", "refactor", "cleanup", "clean up", "lint", "chore",
        "ci ", "test ", "tests", "migration", "backend", "permission", "sandbox", "script",
        "исправлен", "почин", "багфикс", "рефактор", "очистк", "тест", "доступ", "песочниц", "скрипт", "бэкенд",
    ]

    private static let webUIExtensions: Set<String> = ["tsx", "jsx", "vue", "svelte", "css", "scss", "html"]

    /// True when any non-skipped step in `plan` already covers a feature video guide.
    public static func hasVideoGuideStep(in plan: HandoffPlan, control: HandoffPlanControl? = nil) -> Bool {
        for step in plan.steps {
            let key = step.id.lowercased()
            if control?.skippedStepIDs.contains(key) == true || control?.skippedStepIDs.contains(step.id) == true {
                continue
            }
            let combined = (step.title + "\n" + step.prompt).lowercased()
            if videoGuideMarkers.contains(where: { combined.contains($0) }) {
                return true
            }
        }
        return false
    }

    /// True when the plan already produced at least one video deliverable.
    public static func hasVideoDeliverable(in deliverables: [HandoffPlanDeliverable]) -> Bool {
        deliverables.contains { $0.kind == .video }
    }

    /// Unique non-test UI source files changed across all steps of the plan.
    public static func uiChangedFiles(in plan: HandoffPlan) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        for step in plan.steps {
            for raw in step.changedFiles ?? [] {
                let path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !path.isEmpty, isUIFile(path), seen.insert(path).inserted else { continue }
                result.append(path)
            }
        }
        return result
    }

    /// True when a file path belongs to user-facing UI code (SwiftUI/AppKit views or Web UI components/styles), excluding tests.
    public static func isUIFile(_ rawPath: String) -> Bool {
        let lower = rawPath.lowercased()
        let components = lower.split(separator: "/").map(String.init)
        if components.contains(where: { $0 == "tests" || $0 == "__tests__" || $0 == "fixtures" || $0 == "scripts" }) {
            return false
        }
        let fileName = components.last ?? lower
        if fileName.hasSuffix("tests.swift") || fileName.contains(".test.") || fileName.contains(".spec.") {
            return false
        }
        let ext = (fileName as NSString).pathExtension
        if webUIExtensions.contains(ext) {
            return true
        }
        if ext == "swift" {
            let inUISource = components.contains("appui") || components.contains("apptranscript") || components.contains("bridgeapp")
            if inUISource && (fileName.contains("view") || fileName.contains("sheet") || fileName.contains("drawer")
                              || fileName.contains("panel") || fileName.contains("modal") || fileName.contains("card")
                              || fileName.contains("bar") || fileName.contains("row") || fileName.contains("strip")
                              || fileName.contains("popover") || fileName.contains("toolbar") || fileName.contains("menu")) {
                return true
            }
        }
        return false
    }

    /// Heuristic: true when a multi-step plan ships a notable user-facing UI feature rather than backend/fixes/tests.
    public static func looksLikeUIFeature(plan: HandoffPlan, control: HandoffPlanControl? = nil) -> Bool {
        let activeSteps = plan.steps.filter { step in
            let key = step.id.lowercased()
            return control?.skippedStepIDs.contains(key) != true && control?.skippedStepIDs.contains(step.id) != true
        }
        guard activeSteps.count >= 2 else { return false }

        let titleLower = plan.title.lowercased()
        let looksNonFeatureTitle = nonFeatureTitleSignals.contains { titleLower.contains($0) }
        let uiFiles = uiChangedFiles(in: plan)
        if uiFiles.count >= 2 {
            return !looksNonFeatureTitle || containsUIFeatureSignal(titleLower)
        }

        if looksNonFeatureTitle && !containsUIFeatureSignal(titleLower) {
            return false
        }
        let combinedTitles = ([plan.title] + activeSteps.map(\.title)).joined(separator: " ").lowercased()
        return containsUIFeatureSignal(combinedTitles)
    }

    /// True when a finished, non-withdrawn UI feature plan has no video guide step, no video deliverable,
    /// and the user has not dismissed the reminder.
    public static func needsVideoGuide(
        plan: HandoffPlan,
        control: HandoffPlanControl,
        deliverables: [HandoffPlanDeliverable]
    ) -> Bool {
        guard !control.isWithdrawn,
              control.videoGuideDismissedAt == nil,
              control.finishedAt != nil || plan.isFinished(control: control),
              plan.completedCount(control: control) > 0,
              plan.steps.count < HandoffPlan.maximumSteps else {
            return false
        }
        // Overview asks on every refresh: the scan of the full step prompts comes last.
        return !hasVideoDeliverable(in: deliverables)
            && looksLikeUIFeature(plan: plan, control: control)
            && !hasVideoGuideStep(in: plan, control: control)
    }

    /// Builds a readable user-facing summary of a completed plan from its step reports and deliverables.
    public static func buildFinalSummary(
        plan: HandoffPlan,
        control: HandoffPlanControl,
        deliverables: [HandoffPlanDeliverable],
        projectPath: String? = nil,
        language: AppLanguage = L10n.language
    ) -> String {
        let total = plan.steps.count
        let done = plan.completedCount(control: control)
        var lines: [String] = []
        if done < total {
            lines.append(L10n.text(
                "План завершён с замечаниями: выполнено \(done) из \(total) шагов.",
                "Plan finished with issues: completed \(done) of \(total) steps.",
                language: language
            ))
        } else {
            lines.append(L10n.text(
                "Выполнены все \(done) из \(total) шагов.",
                "Completed all \(done) of \(total) steps.",
                language: language
            ))
        }

        let completedEntries: [(title: String, summary: String?)] = plan.steps.compactMap { step in
            let key = step.id.lowercased()
            let skipped = control.skippedStepIDs.contains(key) || control.skippedStepIDs.contains(step.id)
            guard !skipped else { return nil }
            let manual = control.manualStepCompletions[key]?.summary ?? control.manualStepCompletions[step.id]?.summary
            let isDone = step.status == .completed || manual != nil
            guard isDone else { return nil }
            let rawSummary = step.summary ?? manual
            return (step.title, rawSummary.flatMap(compactStepSummary))
        }

        for entry in completedEntries.prefix(maxSummarySteps) {
            if let summary = entry.summary, !summary.isEmpty {
                lines.append("• \(entry.title) — \(summary)")
            } else {
                lines.append("• \(entry.title)")
            }
        }
        if completedEntries.count > maxSummarySteps {
            let extra = completedEntries.count - maxSummarySteps
            lines.append(L10n.text("• И ещё \(extra) шаг(а).", "• And \(extra) more step(s).", language: language))
        }

        if let deliverablesLine = HandoffPlanDeliverables.summaryLine(for: deliverables, projectPath: projectPath, language: language) {
            lines.append(deliverablesLine)
        }
        if needsVideoGuide(plan: plan, control: control, deliverables: deliverables) {
            lines.append(missingVideoGuideNote(language: language))
        }

        return lines.joined(separator: "\n")
    }

    public static func missingVideoGuideNote(language: AppLanguage = L10n.language) -> String {
        L10n.text(
            "Видеогайд для этой UI-фичи ещё не записан.",
            "No video guide has been recorded for this UI feature yet.",
            language: language
        )
    }

    /// Creates a self-contained final `feature-video-guide` step to append to a completed UI feature plan.
    public static func makeVideoGuideStep(
        for plan: HandoffPlan,
        control: HandoffPlanControl,
        projectID: UUID,
        projectName: String,
        language: AppLanguage = L10n.language
    ) -> HandoffPlanStep {
        let titlePrefix = L10n.text("Видеогайд: ", "Video guide: ", language: language)
        let title = HandoffPlan.truncateUTF8(titlePrefix + plan.title, maxBytes: HandoffPlan.maximumTitleBytes)

        var stepLines: [String] = []
        for (index, step) in plan.steps.enumerated() {
            let key = step.id.lowercased()
            let summary = step.summary ?? control.manualStepCompletions[key]?.summary ?? control.manualStepCompletions[step.id]?.summary
            if let compact = summary.flatMap(compactStepSummary) {
                stepLines.append("\(index + 1). \(step.title): \(compact)")
            } else {
                stepLines.append("\(index + 1). \(step.title)")
            }
        }
        let uiFiles = Array(uiChangedFiles(in: plan).prefix(12))
        var promptParts: [String] = [
            "Use the `feature-video-guide` skill to record a short user-facing walkthrough video for the completed feature plan \"\(plan.title)\".",
            "Completed plan steps:\n" + stepLines.joined(separator: "\n"),
        ]
        if !uiFiles.isEmpty {
            promptParts.append("Changed UI files:\n" + uiFiles.map { "- \($0)" }.joined(separator: "\n"))
        }
        promptParts.append("""
        Requirements:
        1. Follow the `feature-video-guide` skill to capture the key user scenarios and visible UI states in a single concise video (MP4/MOV).
        2. Write a clear user-facing final summary explaining what shipped, the main user scenarios, and how to start using it.
        3. Call `complete_handoff_step` with that user-facing summary and include the saved video file path on a `Deliverables:` line so Switchboard surfaces it in Overview.
        """)
        let prompt = HandoffPlan.truncateUTF8(promptParts.joined(separator: "\n\n"), maxBytes: HandoffPlan.maximumPromptBytes)
        let criteria = "Video guide saved on disk and listed on a `Deliverables:` line in `complete_handoff_step`, along with a readable user-facing summary."

        return HandoffPlanStep(
            title: title,
            targetProjectID: projectID,
            targetProjectName: projectName,
            prompt: prompt,
            useWorktree: false,
            acceptanceCriteria: criteria,
            skipVerifyBuild: true
        )
    }

    private static func containsUIFeatureSignal(_ lower: String) -> Bool {
        uiFeatureSignals.contains { lower.contains($0) }
    }

    private static func compactStepSummary(_ raw: String) -> String? {
        let collapsed = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? ""
        guard !collapsed.isEmpty else { return nil }
        let stripped = collapsed.replacingOccurrences(of: #"^[#*\-•\s]+"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else { return nil }
        if stripped.count <= maxStepSummaryChars { return stripped }
        return String(stripped.prefix(maxStepSummaryChars - 1)) + "…"
    }
}
