import Foundation
import ContextCore

/// App-owned lifecycle, reconciliation, recovery, and fallback controls for multi-step `/handoff-plan` workflows.
/// In Stages 1a/1b, `plan.json` is written only by `ChatDirectoryRuntime/server.py` (except 30-day retention under
/// `flock`); Swift owns `SavedState.handoffPlanControls` and deterministic proposal cards in `handoff-proposals/`.
@MainActor extension DeskModel {
    func handoffPlanControl(for planID: String) -> HandoffPlanControl {
        let key = planID.lowercased()
        return state.handoffPlanControls?[key] ?? state.handoffPlanControls?[planID] ?? HandoffPlanControl()
    }

    func mutateHandoffPlanControl(for planID: String, _ body: (inout HandoffPlanControl) -> Void) {
        let key = planID.lowercased()
        var controls = state.handoffPlanControls ?? [:]
        var control = controls[key] ?? controls.removeValue(forKey: planID) ?? HandoffPlanControl()
        body(&control)
        controls[key] = control
        state.handoffPlanControls = controls
    }

    /// Startup recovery: `.preparing` never created a session and resets safely to nil;
    /// `.launching` may have created a session before a crash and becomes `.uncertain`.
    func recoverHandoffPlanLaunchStatesOnLaunch() {
        guard var controls = state.handoffPlanControls, !controls.isEmpty else { return }
        var changed = false
        for (planID, var control) in controls {
            for (stepID, launchState) in control.stepLaunchStates {
                switch launchState {
                case .preparing:
                    control.stepLaunchStates.removeValue(forKey: stepID)
                    changed = true
                case .launching:
                    control.stepLaunchStates[stepID] = .uncertain
                    changed = true
                case .launched, .uncertain:
                    break
                }
            }
            controls[planID] = control
        }
        if changed {
            state.handoffPlanControls = controls
            persist()
        }
    }

    func refreshHandoffPlansAsync() async {
        let projects = state.projects
        let directory = handoffPlansDirectory
        let loaded = await Task.detached(priority: .utility) {
            HandoffPlanStore.loadAll(projects: projects, directory: directory)
        }.value
        applyHandoffPlans(loaded)
    }

    func refreshHandoffPlans() {
        applyHandoffPlans(HandoffPlanStore.loadAll(projects: state.projects, directory: handoffPlansDirectory))
    }

    private func applyHandoffPlans(_ loaded: [HandoffPlan]) {
        handoffPlansLoaded = true
        if loaded != handoffPlans {
            handoffPlans = loaded
        }
        reconcileHandoffPlanProposals(plans: loaded)
    }

    /// Deterministic reconciliation pass:
    /// 1. Removes orphaned plan-step proposal files for steps already launched/launching/uncertain/cancelled/skipped/dismissed.
    /// 2. Restores missing deterministic proposal files for `staged` steps (e.g. after a crash between plan and card write).
    func reconcileHandoffPlanProposals(plans: [HandoffPlan]) {
        let plansByID = Dictionary(uniqueKeysWithValues: plans.map { ($0.id.lowercased(), $0) })
        let activeChats = Dictionary(uniqueKeysWithValues: state.chats.filter { !$0.isArchived && !$0.isScheduledRecord }.map { ($0.id, $0) })
        let launchedRefs: Set<HandoffPlanRef> = Set(state.chats.compactMap(\.handoffPlanRef))
        var proposalsChanged = false

        // 1. Clean up orphaned plan-step proposals.
        let currentProposals = HandoffProposalInbox.load(state: state, directory: handoffProposalDirectory)
        for proposal in currentProposals where proposal.isPlanStep {
            guard let planID = proposal.planID?.lowercased(), let stepID = proposal.stepID?.lowercased() else { continue }
            guard let plan = plansByID[planID], let step = plan.step(id: stepID) else {
                if HandoffProposalInbox.remove(proposal.id, directory: handoffProposalDirectory) { proposalsChanged = true }
                continue
            }
            let control = handoffPlanControl(for: planID)
            let launchState = control.stepLaunchStates[stepID]
            let alreadyLaunched = launchedRefs.contains(HandoffPlanRef(planID: planID, stepID: stepID))
                || launchState == .launching || launchState == .launched || launchState == .uncertain
            let invalidated = control.cancelledAt != nil
                || control.dismissedStepIDs.contains(stepID)
                || control.skippedStepIDs.contains(stepID)
                || step.status == .completed
                || control.manualStepCompletions[stepID] != nil
                || alreadyLaunched
            if invalidated {
                if HandoffProposalInbox.remove(proposal.id, directory: handoffProposalDirectory) { proposalsChanged = true }
            }
        }

        // 2. Restore missing deterministic card for any staged, unlaunched, undismissed step.
        let existingIDs = Set(HandoffProposalInbox.load(state: state, directory: handoffProposalDirectory).map(\.id))
        for plan in plans {
            let planID = plan.id.lowercased()
            let control = handoffPlanControl(for: planID)
            guard control.cancelledAt == nil else { continue }
            for (index, step) in plan.steps.enumerated() {
                let stepID = step.id.lowercased()
                guard step.status == .staged else { continue }
                guard !control.dismissedStepIDs.contains(stepID),
                      !control.skippedStepIDs.contains(stepID),
                      control.manualStepCompletions[stepID] == nil,
                      control.stepLaunchStates[stepID] == nil,
                      !launchedRefs.contains(HandoffPlanRef(planID: planID, stepID: stepID)) else { continue }
                let detID = HandoffPlan.deterministicProposalID(planID: planID, stepID: stepID)
                guard !existingIDs.contains(detID) else { continue }
                guard let hostChatID = preferredStagingChatID(for: plan, beforeIndex: index, activeChats: activeChats) else { continue }
                let proposal = HandoffProposal(
                    id: detID,
                    sourceChatID: hostChatID,
                    targetProjectID: step.targetProjectID,
                    targetProjectName: step.targetProjectName,
                    title: String(step.title.prefix(HandoffProposal.maximumTitleLength)),
                    prompt: step.prompt,
                    useWorktree: step.useWorktree,
                    createdAt: plan.updatedAt,
                    planID: planID,
                    stepID: stepID,
                    stepPosition: index + 1,
                    totalSteps: plan.steps.count
                )
                if (try? HandoffProposalInbox.write(proposal, directory: handoffProposalDirectory)) != nil {
                    proposalsChanged = true
                }
            }
        }

        if proposalsChanged {
            refreshHandoffProposals()
        }
    }

    private func preferredStagingChatID(for plan: HandoffPlan, beforeIndex index: Int, activeChats: [String: Chat]) -> String? {
        if index > 0 {
            let previous = plan.steps[index - 1]
            if let completedBy = previous.completedByChatID, activeChats[completedBy] != nil {
                return completedBy
            }
            let control = handoffPlanControl(for: plan.id)
            if let prevChatID = control.stepChatIDs[previous.id.lowercased()], activeChats[prevChatID] != nil {
                return prevChatID
            }
        }
        if activeChats[plan.sourceChatID] != nil {
            return plan.sourceChatID
        }
        return nil
    }

    func handoffPlan(id: String) -> HandoffPlan? {
        let key = id.lowercased()
        return handoffPlans.first { $0.id.lowercased() == key }
    }

    /// Plans visible in `chat`: the plan this chat executes (`handoffPlanRef`), plus plans created from this chat (`sourceChatID`).
    func handoffPlans(forChat chat: Chat) -> [HandoffPlan] {
        var result: [HandoffPlan] = []
        if let ref = chat.handoffPlanRef, let plan = handoffPlan(id: ref.planID) {
            result.append(plan)
        }
        for plan in handoffPlans where plan.sourceChatID == chat.id {
            if !result.contains(where: { $0.id == plan.id }) {
                result.append(plan)
            }
        }
        return result
    }

    /// True when `chat` belongs to an active (non-cancelled, non-finished) handoff plan so auto-archive preserves it.
    func isChatInActiveHandoffPlan(_ chat: Chat) -> Bool {
        guard let ref = chat.handoffPlanRef, let plan = handoffPlan(id: ref.planID) else { return false }
        let control = handoffPlanControl(for: plan.id)
        return !plan.isFinished(control: control)
    }

    func dismissHandoffPlanStep(planID: String, stepID: String) {
        let planKey = planID.lowercased()
        let stepKey = stepID.lowercased()
        let detID = HandoffPlan.deterministicProposalID(planID: planKey, stepID: stepKey)
        HandoffProposalInbox.remove(detID, directory: handoffProposalDirectory)
        mutateHandoffPlanControl(for: planKey) { control in
            control.dismissedStepIDs.insert(stepKey)
        }
        persist()
        refreshHandoffProposals()
    }

    @discardableResult
    func restoreHandoffPlanStep(planID: String, stepID: String, sourceChatID: String? = nil) -> Bool {
        let planKey = planID.lowercased()
        let stepKey = stepID.lowercased()
        guard let plan = handoffPlan(id: planKey) ?? HandoffPlanStore.load(id: planKey, projects: state.projects, directory: handoffPlansDirectory),
              let index = plan.stepIndex(id: stepKey) else { return false }
        let step = plan.steps[index]
        let control = handoffPlanControl(for: planKey)
        guard control.cancelledAt == nil,
              control.stepLaunchStates[stepKey] == nil,
              !state.chats.contains(where: { $0.handoffPlanRef == HandoffPlanRef(planID: planKey, stepID: stepKey) }) else {
            return false
        }
        let activeChats = Dictionary(uniqueKeysWithValues: state.chats.filter { !$0.isArchived && !$0.isScheduledRecord }.map { ($0.id, $0) })
        let hostChatID = (sourceChatID.flatMap { activeChats[$0] != nil ? $0 : nil })
            ?? preferredStagingChatID(for: plan, beforeIndex: index, activeChats: activeChats)
        guard let hostChatID else { return false }

        mutateHandoffPlanControl(for: planKey) { $0.dismissedStepIDs.remove(stepKey) }
        persist()

        let proposal = HandoffProposal(
            id: HandoffPlan.deterministicProposalID(planID: planKey, stepID: stepKey),
            sourceChatID: hostChatID,
            targetProjectID: step.targetProjectID,
            targetProjectName: step.targetProjectName,
            title: String(step.title.prefix(HandoffProposal.maximumTitleLength)),
            prompt: step.prompt,
            useWorktree: step.useWorktree,
            createdAt: Date(),
            planID: planKey,
            stepID: stepKey,
            stepPosition: index + 1,
            totalSteps: plan.steps.count
        )
        do {
            try HandoffProposalInbox.write(proposal, directory: handoffProposalDirectory)
            refreshHandoffProposals()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func cancelHandoffPlan(_ planID: String) {
        let planKey = planID.lowercased()
        mutateHandoffPlanControl(for: planKey) { control in
            control.cancelledAt = Date()
        }
        for proposal in handoffProposals where proposal.planID?.lowercased() == planKey {
            HandoffProposalInbox.remove(proposal.id, directory: handoffProposalDirectory)
        }
        if let plan = handoffPlan(id: planKey) {
            for step in plan.steps {
                let detID = HandoffPlan.deterministicProposalID(planID: planKey, stepID: step.id)
                HandoffProposalInbox.remove(detID, directory: handoffProposalDirectory)
            }
        }
        persist()
        refreshHandoffProposals()
    }

    /// Manual fallback: marks `currentStepID` completed in `SavedState.handoffPlanControls.manualStepCompletions`
    /// (without mutating `plan.json`) and stages the deterministic card for the next pending step.
    /// Works both from the step chat and from the creator chat even when the step chat is archived or deleted.
    @discardableResult
    func stageNextHandoffPlanStep(planID: String, currentStepID: String, summary: String? = nil, sourceChatID: String? = nil) -> HandoffProposal? {
        let planKey = planID.lowercased()
        let stepKey = currentStepID.lowercased()
        guard let plan = handoffPlan(id: planKey) ?? HandoffPlanStore.load(id: planKey, projects: state.projects, directory: handoffPlansDirectory),
              plan.step(id: stepKey) != nil else { return nil }
        let existingControl = handoffPlanControl(for: planKey)
        guard existingControl.cancelledAt == nil else { return nil }

        mutateHandoffPlanControl(for: planKey) { control in
            if control.manualStepCompletions[stepKey] == nil {
                control.manualStepCompletions[stepKey] = HandoffPlanManualCompletion(summary: summary, completedAt: Date())
            }
        }
        let updatedControl = handoffPlanControl(for: planKey)
        guard let nextStep = plan.nextPendingStep(after: stepKey, control: updatedControl),
              let nextIndex = plan.stepIndex(id: nextStep.id) else {
            mutateHandoffPlanControl(for: planKey) { $0.finishedAt = $0.finishedAt ?? Date() }
            persist()
            refreshHandoffProposals()
            return nil
        }
        let nextKey = nextStep.id.lowercased()
        guard updatedControl.stepLaunchStates[nextKey] == nil,
              !state.chats.contains(where: { $0.handoffPlanRef == HandoffPlanRef(planID: planKey, stepID: nextKey) }) else {
            persist()
            refreshHandoffProposals()
            return nil
        }
        let activeChats = Dictionary(uniqueKeysWithValues: state.chats.filter { !$0.isArchived && !$0.isScheduledRecord }.map { ($0.id, $0) })
        let hostChatID = (sourceChatID.flatMap { activeChats[$0] != nil ? $0 : nil })
            ?? (activeChats[plan.sourceChatID] != nil ? plan.sourceChatID : nil)
            ?? preferredStagingChatID(for: plan, beforeIndex: nextIndex, activeChats: activeChats)
        guard let hostChatID else {
            persist()
            return nil
        }
        mutateHandoffPlanControl(for: planKey) { $0.dismissedStepIDs.remove(nextKey) }
        persist()

        let proposal = HandoffProposal(
            id: HandoffPlan.deterministicProposalID(planID: planKey, stepID: nextKey),
            sourceChatID: hostChatID,
            targetProjectID: nextStep.targetProjectID,
            targetProjectName: nextStep.targetProjectName,
            title: String(nextStep.title.prefix(HandoffProposal.maximumTitleLength)),
            prompt: nextStep.prompt,
            useWorktree: nextStep.useWorktree,
            createdAt: Date(),
            planID: planKey,
            stepID: nextKey,
            stepPosition: nextIndex + 1,
            totalSteps: plan.steps.count
        )
        do {
            try HandoffProposalInbox.write(proposal, directory: handoffProposalDirectory)
            refreshHandoffProposals()
            return proposal
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    /// UI recovery for `.uncertain` step when no chat was recorded: clears `.uncertain -> nil` and restages the step card.
    @discardableResult
    func resetAndRestageUncertainHandoffPlanStep(planID: String, stepID: String, sourceChatID: String? = nil) -> Bool {
        let planKey = planID.lowercased()
        let stepKey = stepID.lowercased()
        let control = handoffPlanControl(for: planKey)
        guard control.stepLaunchStates[stepKey] == .uncertain,
              control.stepChatIDs[stepKey] == nil,
              !state.chats.contains(where: { $0.handoffPlanRef == HandoffPlanRef(planID: planKey, stepID: stepKey) }) else {
            return false
        }
        mutateHandoffPlanControl(for: planKey) {
            $0.stepLaunchStates.removeValue(forKey: stepKey)
            $0.dismissedStepIDs.remove(stepKey)
        }
        persist()
        return restoreHandoffPlanStep(planID: planKey, stepID: stepKey, sourceChatID: sourceChatID)
    }

    /// 30-day retention sweep: removes expired completed/cancelled plan files under `flock`, then prunes `SavedState`.
    func sweepExpiredHandoffPlans(now: Date = Date()) async {
        let controls = state.handoffPlanControls ?? [:]
        let chats = state.chats
        let directory = handoffPlansDirectory
        let removed = await Task.detached(priority: .utility) {
            HandoffPlanStore.sweepExpiredPlans(controls: controls, activeChats: chats, now: now, directory: directory)
        }.value
        guard !removed.isEmpty else { return }
        if var current = state.handoffPlanControls {
            for id in removed {
                current.removeValue(forKey: id)
            }
            state.handoffPlanControls = current
            persist()
        }
        await refreshHandoffPlansAsync()
    }

    /// Resolves the previous completed step's worktree branch (if it targeted the same project) and checks
    /// whether its commits are already merged into the target project's `HEAD`.
    func previousWorktreeInfoForPlanStep(
        plan: HandoffPlan,
        stepID: String,
        targetProject: Project
    ) async -> (branch: String?, commitRef: String?, unmergedIntoHead: Bool) {
        guard let index = plan.stepIndex(id: stepID), index > 0 else { return (nil, nil, false) }
        let control = handoffPlanControl(for: plan.id)
        for prevIndex in stride(from: index - 1, through: 0, by: -1) {
            let prev = plan.steps[prevIndex]
            let prevKey = prev.id.lowercased()
            let completed = prev.status == .completed || control.manualStepCompletions[prevKey] != nil
            guard completed else { continue }
            guard prev.targetProjectID == targetProject.id else { return (nil, nil, false) }
            let prevChatID = control.stepChatIDs[prevKey] ?? prev.completedByChatID
            let prevChat = prevChatID.flatMap { id in state.chats.first(where: { $0.id == id }) }
            let branch = prevChat?.worktree?.branch
            let ref = prev.commitSHA ?? branch
            guard let branch, !branch.isEmpty else { return (nil, prev.commitSHA, false) }
            let engine = worktrees
            let projectPath = targetProject.path
            let checkRef = ref ?? branch
            let isMerged = await Task.detached(priority: .utility) {
                await engine.isAncestor(checkRef, of: "HEAD", in: projectPath)
            }.value
            return (branch, checkRef, isMerged == false)
        }
        return (nil, nil, false)
    }
}
