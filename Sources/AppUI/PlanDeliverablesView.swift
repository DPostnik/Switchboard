import AppKit
import QuickLookThumbnailing
import SwiftUI
import AppCore
import AppTranscript

/// Displays user-facing media and document deliverables (videos, images, audio, reports) as interactive chips with
/// inline previews for images and videos, one-click opening, and Finder/copy actions.
struct PlanDeliverablesStrip: View {
    let deliverables: [HandoffPlanDeliverable]
    let projectPath: String?
    var compact = false
    /// Shows a Dismiss button after the files.
    var onDismiss: (() -> Void)?

    private var imageGallery: [URL] {
        deliverables.compactMap { item in
            let url = item.url
            return TranscriptImagePaths.isImage(url) ? url : nil
        }
    }

    var body: some View {
        if !deliverables.isEmpty {
            WrapLayout(spacing: .ui(6)) {
                ForEach(deliverables) { item in
                    PlanDeliverableChip(
                        deliverable: item,
                        projectPath: projectPath,
                        gallery: imageGallery,
                        compact: compact
                    )
                }
                if let onDismiss {
                    Button(L10n.text("Скрыть", "Dismiss"), action: onDismiss)
                        .buttonStyle(AppButtonStyle(kind: .text, compact: true)).fixedSize()
                        .help(L10n.text("Убрать материалы плана из списка. Файлы останутся на диске.", "Remove the plan's deliverables from the list. The files stay on disk."))
                        .accessibilityLabel(L10n.text("Скрыть материалы плана", "Dismiss plan deliverables"))
                }
            }
        }
    }
}

private struct PlanDeliverableChip: View {
    let deliverable: HandoffPlanDeliverable
    let projectPath: String?
    let gallery: [URL]
    let compact: Bool

    @State private var thumbnail: NSImage?

    private var exists: Bool {
        HandoffPlanDeliverables.defaultIsFile(deliverable.path)
    }

    private var relativePath: String {
        deliverable.displayPath(relativeTo: projectPath)
    }

    private var symbolName: String {
        switch deliverable.kind {
        case .video: "film"
        case .image: "photo"
        case .audio: "waveform"
        case .document: "doc.text"
        }
    }

    private var kindLabel: String {
        switch deliverable.kind {
        case .video: L10n.text("Видео", "Video")
        case .image: L10n.text("Изображение", "Image")
        case .audio: L10n.text("Аудио", "Audio")
        case .document: L10n.text("Документ", "Document")
        }
    }

    private var tooltip: String {
        var lines = [relativePath]
        if let stepTitle = deliverable.stepTitle, !stepTitle.isEmpty {
            lines.append(stepTitle)
        }
        if exists {
            lines.append(L10n.text("Нажми, чтобы открыть (\(kindLabel.lowercased()))", "Click to open (\(kindLabel.lowercased()))"))
        } else {
            lines.append(L10n.text("Файл не найден на диске", "File not found on disk"))
        }
        return lines.joined(separator: "\n")
    }

    var body: some View {
        Button { openDeliverable() } label: {
            HStack(spacing: .ui(6)) {
                previewBadge
                Text(verbatim: deliverable.fileName)
                    .font(.ui(compact ? .caption2 : .caption).weight(.medium))
                    .foregroundStyle(exists ? AppPalette.ink : AppPalette.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !compact && exists {
                    Image(systemName: "arrow.up.forward")
                        .font(.ui(size: 9, weight: .semibold))
                        .foregroundStyle(AppPalette.muted)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, .ui(compact ? 6 : 8))
            .padding(.vertical, .ui(compact ? 3 : 4))
            .background(exists ? AppPalette.surface : AppPalette.subtle, in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(AppPalette.border, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(PointerButtonStyle(base: .plain))
        .disabled(!exists)
        .fixedSize(horizontal: false, vertical: true)
        .help(tooltip)
        .accessibilityLabel("\(kindLabel): \(deliverable.fileName)")
        .contextMenu {
            if exists {
                Button(L10n.text("Открыть", "Open")) { openDeliverable() }
                Button(L10n.text("Открыть в программе по умолчанию", "Open in default app")) {
                    NSWorkspace.shared.open(deliverable.url)
                }
                Button(L10n.text("Показать в Finder", "Show in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([deliverable.url])
                }
                Divider()
            }
            Button(L10n.text("Скопировать путь", "Copy path")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(deliverable.path, forType: .string)
            }
        }
        .task(id: deliverable.path) {
            guard exists, deliverable.kind == .video || deliverable.kind == .image else { return }
            thumbnail = await PlanDeliverableThumbnails.shared.thumbnail(for: deliverable.url, size: compact ? 20 : 28)
        }
    }

    @ViewBuilder private var previewBadge: some View {
        let thumbHeight: CGFloat = .ui(compact ? 16 : 22)
        let thumbWidth: CGFloat = deliverable.kind == .video ? .ui(compact ? 24 : 34) : thumbHeight
        if let thumbnail {
            ZStack {
                Image(nsImage: thumbnail)
                    .resizable()
                    .scaledToFill()
                    .frame(width: thumbWidth, height: thumbHeight)
                    .clipped()
                if deliverable.kind == .video {
                    Image(systemName: "play.fill")
                        .font(.system(size: compact ? 7 : 9, weight: .bold))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.65), radius: 1.5, x: 0, y: 0.5)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .accessibilityHidden(true)
        } else {
            Image(systemName: symbolName)
                .font(.ui(compact ? .caption2 : .caption))
                .foregroundStyle(exists ? AppPalette.accentDeep : AppPalette.muted)
                .accessibilityHidden(true)
        }
    }

    private func openDeliverable() {
        guard exists else { return }
        let url = deliverable.url
        if TranscriptImagePaths.isImage(url) {
            ImageViewerState.shared.show(url, gallery: gallery.isEmpty ? [url] : gallery)
        } else {
            NSWorkspace.shared.open(url)
        }
    }
}

/// Lightweight in-memory Quick Look thumbnail cache for plan deliverables (videos and images).
@MainActor private final class PlanDeliverableThumbnails {
    static let shared = PlanDeliverableThumbnails()
    private var cache: [String: NSImage] = [:]
    private static let maxEntries = 64

    func thumbnail(for url: URL, size: CGFloat) async -> NSImage? {
        let key = "\(url.path)#\(Int(size))"
        if let cached = cache[key] { return cached }
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let request = QLThumbnailGenerator.Request(
            fileAt: url,
            size: CGSize(width: size * 1.6, height: size),
            scale: scale,
            representationTypes: .thumbnail
        )
        let image: NSImage? = await withCheckedContinuation { continuation in
            QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { representation, _ in
                continuation.resume(returning: representation?.nsImage)
            }
        }
        if let image {
            if cache.count >= Self.maxEntries { cache.removeAll() }
            cache[key] = image
        }
        return image
    }
}

@MainActor extension WorkspaceModel {
    /// Returns user-facing deliverables for one step of a handoff plan.
    func handoffPlanStepDeliverables(for step: HandoffPlanStep, in plan: HandoffPlan) -> [HandoffPlanDeliverable] {
        HandoffPlanDeliverables.stepDeliverables(
            for: step,
            in: plan,
            control: handoffPlanControl(for: plan.id),
            projectPath: project(step.targetProjectID)?.path
        )
    }

    /// Returns all unique user-facing deliverables across a handoff plan.
    func handoffPlanDeliverables(for plan: HandoffPlan) -> [HandoffPlanDeliverable] {
        HandoffPlanDeliverables.planDeliverables(
            for: plan,
            control: handoffPlanControl(for: plan.id),
            projectPath: { self.project($0)?.path }
        )
    }

    /// Returns all unique user-facing deliverables for a plan ID, if the plan is loaded.
    func handoffPlanDeliverables(forPlanID planID: String?) -> [HandoffPlanDeliverable] {
        guard let planID, let plan = handoffPlan(id: planID) else { return [] }
        return handoffPlanDeliverables(for: plan)
    }

    /// Returns the persisted user-facing final summary for a finished plan, or synthesizes a deterministic fallback.
    func handoffPlanFinalSummary(for plan: HandoffPlan) -> String? {
        let control = handoffPlanControl(for: plan.id)
        guard !control.isWithdrawn, control.finishedAt != nil || plan.isFinished(control: control) else { return nil }
        if let stored = control.finalSummary, !stored.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return stored
        }
        let deliverables = handoffPlanDeliverables(for: plan)
        let projectPath = primaryDeliverableProjectID(for: plan).flatMap { project($0)?.path }
        return HandoffPlanCompletion.buildFinalSummary(
            plan: plan,
            control: control,
            deliverables: deliverables,
            projectPath: projectPath
        )
    }

    /// True when a finished UI feature plan still lacks a video guide step and a video deliverable.
    func handoffPlanNeedsVideoGuide(for plan: HandoffPlan) -> Bool {
        HandoffPlanCompletion.needsVideoGuide(
            plan: plan,
            control: handoffPlanControl(for: plan.id),
            deliverables: handoffPlanDeliverables(for: plan)
        )
    }

    /// True when the loaded plan with `planID` is a finished UI feature plan missing a video guide.
    func handoffPlanNeedsVideoGuide(forPlanID planID: String?) -> Bool {
        guard let planID, let plan = handoffPlan(id: planID) else { return false }
        return handoffPlanNeedsVideoGuide(for: plan)
    }

    /// Collects user-facing deliverables from completed steps of a finished plan (including step chat transcripts
    /// before they are auto-archived), persists them on `HandoffPlanControl`, and tells about them in Overview once.
    /// A plan that finished more than `surfaceMaxAge` ago is only marked as told.
    func collectAndSurfacePlanDeliverables(for plan: HandoffPlan, now: Date = Date()) async {
        let planKey = plan.id.lowercased()
        let control = handoffPlanControl(for: planKey)
        guard !control.isWithdrawn else { return }

        var newlyCollected: [String: [HandoffPlanDeliverable]] = [:]
        for step in plan.steps {
            let stepKey = step.id.lowercased()
            let isSkipped = control.skippedStepIDs.contains(stepKey) || control.skippedStepIDs.contains(step.id)
            let isCompleted = step.status == .completed
                || control.manualStepCompletions[stepKey] != nil
                || control.manualStepCompletions[step.id] != nil
            guard !isSkipped, isCompleted else { continue }
            guard control.stepDeliverables[stepKey] == nil && control.stepDeliverables[step.id] == nil else { continue }

            let stepChat = stepChat(step, of: plan)
            var baseDirectories: [URL] = []
            if let chatID = stepChat?.id, let workDir = workingDirectory(forChat: chatID) {
                baseDirectories.append(URL(fileURLWithPath: workDir, isDirectory: true))
            }
            if let projectPath = project(step.targetProjectID)?.path {
                let url = URL(fileURLWithPath: projectPath, isDirectory: true)
                if !baseDirectories.contains(where: { $0.standardizedFileURL.path == url.standardizedFileURL.path }) {
                    baseDirectories.append(url)
                }
            }

            let manualSummary = control.manualStepCompletions[stepKey]?.summary ?? control.manualStepCompletions[step.id]?.summary
            var texts = [
                step.summary,
                step.nextStepNotes,
                manualSummary,
                stepChat?.currentTurnCheck?.summary,
                stepChat?.recap,
            ].compactMap(\.self)
            if let chatID = stepChat?.id {
                texts.append(contentsOf: await assistantDeliverableTexts(forChatID: chatID))
            }

            let found = HandoffPlanDeliverables.extract(
                texts: texts,
                changedFiles: step.changedFiles ?? [],
                baseDirectories: baseDirectories,
                planDocumentPath: plan.documentPath,
                stepID: stepKey,
                stepTitle: step.title
            )
            newlyCollected[stepKey] = found
        }

        if !newlyCollected.isEmpty {
            mutateHandoffPlanControl(for: planKey) { current in
                for (stepKey, items) in newlyCollected {
                    current.stepDeliverables[stepKey] = items
                }
            }
            persist()
        }

        // Every pass visits every finished plan: one that is summarized and told about must not scan its step texts again.
        let updatedControl = handoffPlanControl(for: planKey)
        let canSurface = updatedControl.deliverablesSurfacedAt == nil && updatedControl.deliverablesDismissedAt == nil
        guard updatedControl.finalSummary == nil || canSurface else { return }

        let deliverables = handoffPlanDeliverables(for: plan)
        let primaryProjectID = primaryDeliverableProjectID(for: plan)
        let primaryProjectPath = primaryProjectID.flatMap { project($0)?.path }
        let summary: String
        if let stored = updatedControl.finalSummary {
            summary = stored
        } else {
            summary = HandoffPlanCompletion.buildFinalSummary(
                plan: plan,
                control: updatedControl,
                deliverables: deliverables,
                projectPath: primaryProjectPath
            )
            mutateHandoffPlanControl(for: planKey) { $0.finalSummary = summary }
            persist()
        }

        guard canSurface else { return }
        let controlForSurfacing = handoffPlanControl(for: planKey)
        let stepDates = plan.steps.compactMap { step in
            step.completedAt ?? (controlForSurfacing.manualStepCompletions[step.id.lowercased()] ?? controlForSurfacing.manualStepCompletions[step.id])?.completedAt
        }
        let finishedAt = controlForSurfacing.finishedAt ?? stepDates.max() ?? plan.updatedAt
        guard now.timeIntervalSince(finishedAt) <= HandoffPlanDeliverables.surfaceMaxAge else {
            mutateHandoffPlanControl(for: planKey) { $0.deliverablesSurfacedAt = now }
            persist()
            return
        }

        guard !deliverables.isEmpty
            || controlForSurfacing.coordinatorDigestEligible != true
            || !state.isCoordinatorAutonomyEnabled
            || HandoffPlanCompletion.needsVideoGuide(plan: plan, control: controlForSurfacing, deliverables: deliverables)
        else { return }

        let sourceChatID = deliverables.reversed().lazy.compactMap { item -> String? in
            guard let stepID = item.stepID, let step = plan.step(id: stepID) else { return nil }
            return self.stepChat(step, of: plan)?.id
        }.first ?? plan.steps.reversed().lazy.compactMap { self.stepChat($0, of: plan)?.id }.first

        let hasIssues = plan.completedCount(control: controlForSurfacing) < plan.steps.count
        let event: OverviewAutonomyEvent
        if !deliverables.isEmpty {
            event = OverviewAutonomyEvent(
                episodeKey: Self.deliverablesEpisodeKey(planKey),
                kind: .deliverables,
                tone: hasIssues ? .warning : .success,
                title: L10n.text("Материалы плана: \(plan.title)", "Plan deliverables: \(plan.title)"),
                detail: summary,
                projectID: primaryProjectID,
                chatID: sourceChatID,
                planID: planKey,
                needsAttention: false,
                createdAt: now,
                updatedAt: now
            )
        } else {
            event = OverviewAutonomyEvent(
                episodeKey: "digest:plan:\(planKey)",
                kind: .digest,
                tone: hasIssues ? .warning : .success,
                title: L10n.text("Готово: \(plan.title)", "Finished: \(plan.title)"),
                detail: summary,
                projectID: primaryProjectID,
                chatID: sourceChatID,
                planID: planKey,
                needsAttention: false,
                createdAt: now,
                updatedAt: now
            )
        }
        if await autonomyIntake.recordOverviewEvent(event) != nil {
            mutateHandoffPlanControl(for: planKey) { $0.deliverablesSurfacedAt = now }
            persist()
            AppLog.lifecycle.notice("Surfaced completion summary and \(deliverables.count, privacy: .public) deliverable(s) in Overview for plan \(planKey, privacy: .public)")
        }
    }

    static func deliverablesEpisodeKey(_ planID: String) -> String { "plan-deliverables:\(planID.lowercased())" }

    /// Hides the plan's deliverables everywhere for good; the files stay on disk.
    func dismissPlanDeliverables(planID: String) {
        mutateHandoffPlanControl(for: planID) { $0.deliverablesDismissedAt = Date() }
        persist()
        autonomyIntake.dismissOverviewEvent(episodeKey: Self.deliverablesEpisodeKey(planID))
    }

    /// Dismisses the plans of these deliverables events, and an event without a plan by itself.
    func dismissDeliverablesEvents(_ events: [OverviewAutonomyEvent]) {
        for event in events where event.kind == .deliverables {
            if let planID = event.planID { dismissPlanDeliverables(planID: planID) }
            autonomyIntake.dismissOverviewEvent(id: event.id)
        }
    }

    private func primaryDeliverableProjectID(for plan: HandoffPlan) -> UUID? {
        let valid = plan.steps.map(\.targetProjectID).filter { project($0)?.isRemoved == false }
        let counts = Dictionary(valid.map { ($0, 1) }, uniquingKeysWith: +)
        let most = counts.values.max()
        return valid.last { counts[$0] == most } ?? plan.steps.first?.targetProjectID
    }

    private func assistantDeliverableTexts(forChatID chatID: String) async -> [String] {
        if chatID == self.chatID, !transcript.items.isEmpty {
            return Array(transcript.items.filter { $0.kind == "assistant" && !$0.text.isEmpty }.suffix(3).map(\.text))
        }
        guard let loaded = try? await store.loadTranscript(conversationID: chatID)?.items else { return [] }
        return Array(loaded.filter { $0.kind == .assistant && !$0.text.isEmpty }.suffix(3).map(\.text))
    }
}
