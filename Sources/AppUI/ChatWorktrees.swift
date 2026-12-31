import AppKit
import SwiftUI
import os
import AppCore

private let worktreeLog = Logger(subsystem: AppLog.subsystem, category: "worktrees")

/// Where a project's next new chat works. Without a choice of the user it is `effectiveNewChatWorkspace(for:)`.
enum NewChatWorkspace: Hashable {
    case projectFolder
    /// A worktree is created, or a warm slot taken, when the first message is sent.
    case newWorktree
    /// A worktree picked from the repository, or one already created for a send that did not go out.
    case worktree(ChatWorktree)
}

enum WorktreeText {
    static let symbol = "square.on.square"

    static func choice(_ workspace: NewChatWorkspace, language: AppLanguage = L10n.language) -> String {
        switch workspace {
        case .projectFolder: return L10n.text("В папке проекта", "In project folder", language: language)
        case .newWorktree: return L10n.text("В новой копии (worktree)", "In a new worktree", language: language)
        case .worktree(let worktree): return name(worktree)
        }
    }

    static func name(_ worktree: ChatWorktree) -> String {
        worktree.branch ?? URL(fileURLWithPath: worktree.path).lastPathComponent
    }

    static func tooltip(_ worktree: ChatWorktree, language: AppLanguage = L10n.language) -> String {
        L10n.text("Чат работает в своей копии репозитория (worktree): \(worktree.path)",
                  "This chat works in its own worktree: \(worktree.path)", language: language)
    }
}

@MainActor extension WorkspaceModel {
    /// The chat's working folder by ID: `Chat.workingDirectory(in:)` for that chat; nil when the chat or its
    /// project is gone, or when its warm slot was given back: the folder may belong to another chat now.
    func workingDirectory(forChat id: String) -> String? {
        guard let chat = chat(id), chat.worktree?.poolDetached != true, let project = project(chat.projectID) else { return nil }
        return chat.workingDirectory(in: project)
    }

    /// The selected chat's folder, or the selected project's folder for a new chat.
    var selectedWorkingDirectory: String? {
        chatID.flatMap(workingDirectory(forChat:)) ?? selectedProject?.path
    }

    /// Folders whose git status the window shows: the sidebar's projects and the worktrees of their active chats.
    var trackedGitPaths: [String] {
        let projects = state.visibleProjects
        let ids = Set(projects.map(\.id))
        let worktrees = state.chats.compactMap { chat in
            !chat.isArchived && ids.contains(chat.projectID) && chat.worktree?.poolDetached != true ? chat.worktree?.workingDirectory : nil
        }
        return projects.map(\.path) + worktrees
    }

    /// The user's choice, else a warm slot in a project with a verification queue (Switchboard) and the project folder elsewhere.
    func effectiveNewChatWorkspace(for project: Project) -> NewChatWorkspace {
        newChatWorkspaces[project.id] ?? (ChatDirectory.supportsVerifyBuild(projectPath: project.path) ? .newWorktree : .projectFolder)
    }

    /// The worktree for a new chat's first message: created now when "new worktree" is chosen (once; a send that
    /// fails afterwards reuses it), the picked one, or nil for the project folder. A git failure is shown and
    /// returns `.failed`, so the message is not sent.
    func worktreeForNewChat(_ project: Project) async -> (worktree: ChatWorktree?, failed: Bool) {
        switch effectiveNewChatWorkspace(for: project) {
        case .projectFolder: return (nil, false)
        case .worktree(let worktree): return (worktree, false)
        case .newWorktree:
            creatingWorktree = true
            defer { creatingWorktree = false }
            let engine = worktrees, path = project.path
            let outcome: Result<ChatWorktree, any Error>
            if ChatDirectory.supportsVerifyBuild(projectPath: path) {
                outcome = await warmSlotOperation(Self.pendingWarmSlotID(project.id)) { [self] in
                    let pool = warmSlotPool, limits = warmSlotLimits, owner = SlotOwnerID.chat(Self.pendingWarmSlotID(project.id))
                    return await Task.detached {
                        try await pool.acquire(projectPath: path, ownerID: owner, maxSlots: limits.slots, minFreeDiskGB: limits.freeDiskGB)
                    }.result
                }
            } else {
                outcome = await Task.detached { try await engine.create(projectPath: path) }.result
            }
            switch outcome {
            case .success(let created):
                worktreeLog.info("Created worktree \(created.path, privacy: .public) on \(created.branch ?? "-", privacy: .public)")
                newChatWorkspaces[project.id] = .worktree(created)
                return (created, false)
            case .failure(let failure):
                self.error = L10n.text("Не удалось создать worktree: ", "Could not create the worktree: ") + failure.localizedDescription
                return (nil, true)
            }
        }
    }

    /// The new chat took its worktree: the next new chat in the project starts in the project folder again.
    func consumeNewChatWorktree(_ worktree: ChatWorktree, project: UUID) {
        if case .worktree(let pending) = newChatWorkspaces[project], pending == worktree { newChatWorkspaces[project] = nil }
    }

    /// Existing worktrees of the project's repository for the composer's choice; empty outside a repository.
    func existingWorktrees(_ project: Project) async -> [ChatWorktree] {
        let engine = worktrees, path = project.path
        let listed = await Task.detached { () async -> [ChatWorktree] in (try? await engine.list(projectPath: path)) ?? [] }.value
        let used = Set(state.chats.compactMap { $0.worktree?.path })
        return listed.filter { !used.contains($0.path) && !GitWorktrees.isPoolSlot($0.path) }
    }

    /// Renames an app-created worktree branch to the chat title's slug, once, after the title exists and while the
    /// chat is idle; a running turn defers it to the turn's end.
    func settleWorktreeBranch(_ id: String) {
        guard let index = chatIndex(id), let worktree = state.chats[index].worktree,
              worktree.existing != true, worktree.branchSettled != true, worktree.poolDetached != true, !isBusy(threadID: id), !isSending(threadID: id) else { return }
        let title = state.chats[index].title
        guard !AppLanguage.allCases.contains(where: { ChatTitle.placeholder(language: $0) == title }) else { return }
        state.chats[index].worktree?.branchSettled = true
        persist()
        let engine = worktrees
        Task {
            let (settled, problem) = await Task.detached { await engine.settleBranch(worktree, title: title) }.value
            if let problem { worktreeLog.error("Worktree branch kept for chat \(id, privacy: .public): \(problem, privacy: .public)") }
            guard let index = chatIndex(id), state.chats[index].worktree?.path == worktree.path,
                  state.chats[index].worktree?.branch != settled.branch else { return }
            state.chats[index].worktree?.branch = settled.branch
            persist()
            gitStatus.refresh(worktree.workingDirectory)
        }
    }

    // MARK: Warm slots

    var warmSlotPool: WorktreeSlotPool { WorktreeSlotPool(worktrees: worktrees, stateRoot: warmSlotStateRoot, freeDiskGB: warmSlotFreeDiskGB) }

    /// Agents may write to `host-resources.json`, so the disk minimum never goes below the one of this Mac.
    private var warmSlotLimits: (slots: Int, freeDiskGB: Int) {
        (hostResources.maxWarmWorktreeSlots, max(hostResources.minFreeDiskGB, hostResourceProvider.hardwareProfile().tier.defaultMinFreeDiskGB))
    }

    /// Stands for the project's next new chat until that exists. The same after a restart, so a slot taken for a message that
    /// was never sent is used again.
    static func pendingWarmSlotID(_ project: UUID) -> String { "pending-" + project.uuidString }

    /// One slot operation at a time for each chat: a message that arrives while its slot is given back waits and takes one again.
    private func warmSlotOperation<Value: Sendable>(_ id: String, _ body: @escaping @MainActor () async -> Value) async -> Value {
        while let running = warmSlotWork[id] { await running.value }
        let work = Task { await body() }
        // The entry goes before anyone who waits for it continues.
        warmSlotWork[id] = Task { _ = await work.value; warmSlotWork[id] = nil }
        return await work.value
    }

    /// The slot taken for a new chat belongs to it from here on; any other worktree stays as it is.
    func claimWarmSlot(_ worktree: ChatWorktree, forChat id: String) throws -> ChatWorktree {
        guard let owner = worktree.poolOwnerID else { return worktree }
        var claimed = worktree
        claimed.poolOwnerID = SlotOwnerID.chat(id)
        try warmSlotPool.transfer(slotPath: worktree.path, from: owner, to: SlotOwnerID.chat(id))
        return claimed
    }

    private func holdsWarmSlot(_ chat: Chat) -> Bool {
        chat.worktree.map { $0.poolOwnerID == SlotOwnerID.chat(chat.id) && $0.poolDetached != true } == true
    }

    /// No turn, delivery, approval, background task, coding worker, cross-review or release slot of the chat needs its folder.
    private func canDetachWarmSlot(_ id: String) -> Bool {
        !isChatBusy(id) && !pending.contains { $0.threadID == id } && archiveBlockReason(id) == nil
    }

    /// Gives back the slot of a chat without running work; the chat keeps its branch. A plan's slot stays with the plan.
    /// Uncommitted changes go to a rescue ref, or keep the slot with `onlyIfClean`.
    func releaseWarmSlot(forChat id: String, onlyIfClean: Bool = false) async {
        guard let chat = chat(id), holdsWarmSlot(chat) else { return }
        await warmSlotOperation(id) { [self] in await detachWarmSlot(id, onlyIfClean: onlyIfClean) }
    }

    private func detachWarmSlot(_ id: String, onlyIfClean: Bool) async {
        guard canDetachWarmSlot(id), let chat = chat(id), holdsWarmSlot(chat), let project = project(chat.projectID) else { return }
        // An idle agent process still runs in the folder.
        if !hasNoEngineSession(id), let client = try? clientForChat(id) { await client.releaseIdleWorkers() }
        guard canDetachWarmSlot(id), let index = chatIndex(id) else { return }
        loadedThreads.remove(id)
        // Saved before the slot is free: after a crash in between the chat takes its own slot again and never shares one.
        state.chats[index].worktree?.poolDetached = true
        func keepSlot(_ error: any Error) {
            if let index = chatIndex(id) { state.chats[index].worktree?.poolDetached = nil }
            persist()
            worktreeLog.error("Warm slot of chat \(id, privacy: .public) kept: \(error.localizedDescription, privacy: .public)")
        }
        do { try await store.save(state) } catch { return keepSlot(error) }
        let pool = warmSlotPool, path = project.path
        do {
            let release = try await Task.detached { try await pool.release(projectPath: path, ownerID: SlotOwnerID.chat(id), onlyIfClean: onlyIfClean) }.value
            guard let index = chatIndex(id) else { return }
            if let release {
                if let branch = release.branch { state.chats[index].worktree?.branch = branch }
                let kept = release.rescueRef.map { "; uncommitted changes are in \($0)" } ?? ""
                ChatEventLog.append(chat: id, kind: "worktree", text: "Released warm slot \(release.slotIndex)\(kept)")
                worktreeLog.notice("Chat \(id, privacy: .public) released warm slot \(release.slotIndex, privacy: .public)\(kept, privacy: .public)")
            } else if onlyIfClean { state.chats[index].worktree?.poolDetached = nil }
            persist()
        } catch { keepSlot(error) }
    }

    /// Gives a chat whose slot was given back a checkout of its branch again, before anything runs in it. False, with `error`
    /// set, when that failed; the chat then stays detached.
    @discardableResult func reacquireWarmSlotIfNeeded(forChat id: String) async -> Bool {
        while let running = warmSlotWork[id] ?? chat(id)?.worktree?.poolOwnerID.flatMap({ warmSlotWork[$0] }) { await running.value }
        guard chat(id)?.worktree?.poolDetached == true else { return true }
        let failure = await warmSlotOperation(id) { [self] () -> String? in
            do { try await attachWarmSlot(id); return nil } catch { return error.localizedDescription }
        }
        guard let failure else { return true }
        worktreeLog.error("No worktree for chat \(id, privacy: .public): \(failure, privacy: .public)")
        error = L10n.text("Не удалось вернуть рабочую копию чата: ", "Could not bring back the chat's working copy: ") + failure
        return false
    }

    private func attachWarmSlot(_ id: String) async throws {
        guard let chat = chat(id), let old = chat.worktree, old.poolDetached == true, let project = project(chat.projectID) else { return }
        guard let branch = old.branch else {
            throw GitWorktrees.Failure(L10n.text("ветка чата неизвестна", "the chat's branch is unknown"))
        }
        let pool = warmSlotPool, limits = warmSlotLimits, path = project.path, owner = SlotOwnerID.chat(id)
        var next = try await Task.detached {
            try await pool.reacquire(projectPath: path, ownerID: owner, branch: branch, preferredSlotIndex: old.poolSlotIndex,
                                     maxSlots: limits.slots, minFreeDiskGB: limits.freeDiskGB).worktree
        }.value
        next.branchSettled = old.branchSettled
        do {
            // The agent's session names its folder, so it starts again in the new one.
            if next.workingDirectory != old.workingDirectory, !hasNoEngineSession(id) {
                try await clientForChat(id).relocate(sessionForChat(id), to: next.workingDirectory)
            }
            guard let index = chatIndex(id) else { throw CancellationError() }
            loadedThreads.remove(id)
            state.chats[index].worktree = next
            state.chats[index].worktreeMissing = nil
        } catch {
            if next.poolSlotIndex == nil { _ = await worktrees.remove(next, projectPath: path) }
            else { _ = try? await pool.release(projectPath: path, ownerID: owner) }
            throw error
        }
        persist()
        gitStatus.refresh(next.workingDirectory)
        worktreeLog.notice("Chat \(id, privacy: .public) works in \(next.path, privacy: .public) again")
    }

    /// The periodic pass: gives back the slots of chats whose work was published and that were idle since, and slots left
    /// without a chat by a crash or a failed release.
    func releaseIdleShippedWarmSlots(now: Date = Date()) async {
        // Without the saved chats every slot would look abandoned.
        guard !shuttingDown, !state.chats.isEmpty else { return }
        let pool = warmSlotPool
        for project in state.projects where ChatDirectory.supportsVerifyBuild(projectPath: project.path) {
            let path = project.path
            for chat in state.chats where chat.projectID == project.id && holdsWarmSlot(chat) {
                if chat.isArchived { await releaseWarmSlot(forChat: chat.id); continue }
                guard let shipped = publicationDate(of: chat, projectPath: path) else { continue }
                do { try await Task.detached { try await pool.markShipped(projectPath: path, ownerID: SlotOwnerID.chat(chat.id), at: shipped) }.value }
                catch { worktreeLog.error("Publication of chat \(chat.id, privacy: .public) not noted: \(error.localizedDescription, privacy: .public)") }
            }
            guard let leases = try? await Task.detached(operation: { try await pool.leases(projectPath: path) }).value,
                  let eligible = try? await Task.detached(operation: { try await pool.eligibleIdleShippedReleases(projectPath: path, now: now) }).value else { continue }
            for lease in eligible {
                guard let id = SlotOwnerID.chatID(of: lease.ownerID), let index = chatIndex(id), holdsWarmSlot(state.chats[index]) else { continue }
                state.chats[index].worktree?.shippedAt = lease.shippedAt
                guard now.timeIntervalSince(state.chats[index].autoArchiveClockStart) >= WorktreeSlotPool.shippedIdleInterval, queue(for: id).isEmpty else { continue }
                await releaseWarmSlot(forChat: id, onlyIfClean: true)
            }
            for planID in leases.compactMap({ SlotOwnerID.planID(of: $0.ownerID) }) { await releasePlanWarmSlot(ifEnded: planID) }
            for lease in leases where isAbandoned(lease) {
                guard let id = SlotOwnerID.chatID(of: lease.ownerID), warmSlotWork[id] == nil else { continue }
                await warmSlotOperation(id) { [self] in
                    guard isAbandoned(lease) else { return }
                    do { _ = try await Task.detached { try await pool.release(projectPath: path, ownerID: lease.ownerID) }.value }
                    catch { worktreeLog.error("Abandoned slot \(lease.path, privacy: .public) kept: \(error.localizedDescription, privacy: .public)") }
                }
            }
        }
    }

    // MARK: Plan branches

    /// The plan's steps share one branch and checkout. Only a project with a verification queue can deliver that branch; in any
    /// other project the steps work as in a `perStep` plan.
    func usesPlanBranch(_ plan: HandoffPlan) -> Bool {
        guard plan.effectiveDeliveryPolicy == .planBranch, let project = plan.steps.first.flatMap({ project($0.targetProjectID) }) else { return false }
        return ChatDirectory.supportsVerifyBuild(projectPath: project.path)
    }

    /// Whether the user can switch the plan between one branch and `perStep` now.
    func canChoosePlanBranch(_ plan: HandoffPlan) -> Bool {
        let control = handoffPlanControl(for: plan.id)
        guard !control.isWithdrawn, !plan.isFinished(control: control) else { return false }
        var candidate = plan
        candidate.deliveryPolicy = .planBranch
        return usesPlanBranch(candidate)
    }

    /// The checkout of the plan's branch for its next step: the one of the step before as it is, else the branch in a slot again,
    /// else a new branch from `baseRef`. With all slots taken it is a worktree of its own, also kept for the whole plan.
    func planWorktree(for planID: String, project: Project, baseRef: String?) async throws -> ChatWorktree {
        let owner = SlotOwnerID.plan(planID.lowercased())
        return try await warmSlotOperation(owner) { [self] () -> Result<ChatWorktree, any Error> in
            guard let plan = HandoffPlanStore.load(id: planID, projects: state.projects, directory: handoffPlansDirectory) else {
                return .failure(GitWorktrees.Failure(L10n.text("план не найден", "the plan was not found")))
            }
            let pool = warmSlotPool, limits = warmSlotLimits, path = project.path
            do {
                var worktree = try await Task.detached { try await Self.checkOutPlanBranch(plan, owner: owner, projectPath: path, baseRef: baseRef, pool: pool, limits: limits) }.value
                // The branch belongs to the plan, so no chat renames it after its own title.
                worktree.branchSettled = true
                if plan.planBranch != worktree.branch || plan.planWorktreePath != worktree.path {
                    replaceHandoffPlan(try HandoffPlanStore.updatePlanWorktreeLocked(planID: plan.id, branch: worktree.branch, path: worktree.path, directory: handoffPlansDirectory))
                }
                return .success(worktree)
            } catch { return .failure(error) }
        }.get()
    }

    nonisolated private static func checkOutPlanBranch(_ plan: HandoffPlan, owner: String, projectPath: String, baseRef: String?, pool: WorktreeSlotPool,
                                                       limits: (slots: Int, freeDiskGB: Int)) async throws -> ChatWorktree {
        // The plan's ID makes the name unique, so a launch that a crash interrupted finds its branch again.
        let branch = plan.planBranch ?? GitWorktrees.branchPrefix + ["plan", GitWorktrees.slug(plan.title, limit: 24), String(plan.id.prefix(8))].filter { !$0.isEmpty }.joined(separator: "-")
        if let folder = plan.planWorktreePath, var current = try await pool.worktrees.list(projectPath: projectPath).first(where: { $0.path == folder && $0.branch == branch }) {
            current.existing = nil
            guard let slot = GitWorktrees.poolSlotIndex(for: folder) else { return current }
            // A slot that was given back may belong to someone else now.
            if try await pool.leases(projectPath: projectPath).contains(where: { $0.ownerID == owner && $0.path == folder }) {
                current.poolSlotIndex = slot; current.poolOwnerID = owner
                return current
            }
        }
        if await pool.worktrees.verifyRef("refs/heads/" + branch, in: projectPath) != nil {
            return try await pool.reacquire(projectPath: projectPath, ownerID: owner, branch: branch, preferredSlotIndex: plan.planWorktreePath.flatMap(GitWorktrees.poolSlotIndex),
                                            maxSlots: limits.slots, minFreeDiskGB: limits.freeDiskGB).worktree
        }
        return try await pool.acquire(projectPath: projectPath, ownerID: owner, branch: branch, baseRef: baseRef, maxSlots: limits.slots, minFreeDiskGB: limits.freeDiskGB)
    }

    /// Gives back the slot of a finished, cancelled, closed or replaced plan once none of its chats needs the folder; the periodic
    /// pass tries again. The plan and its chats keep the branch: a message to one of them, or a restored plan, takes a slot again.
    func releasePlanWarmSlot(ifEnded planID: String) async {
        guard idleChatsOfEndedPlan(planID) != nil else { return }
        await warmSlotOperation(SlotOwnerID.plan(planID.lowercased())) { [self] in await detachPlanWarmSlot(planID) }
    }

    /// The chats that still work in the plan's slot; nil while the plan goes on or one of them needs the folder.
    private func idleChatsOfEndedPlan(_ planID: String) -> [String]? {
        guard !shuttingDown, let plan = handoffPlan(id: planID) else { return nil }
        let control = handoffPlanControl(for: planID), owner = SlotOwnerID.plan(planID.lowercased())
        guard control.isWithdrawn || control.finishedAt != nil || plan.isFinished(control: control),
              !control.stepLaunchStates.values.contains(where: { $0 == .preparing || $0 == .launching }) else { return nil }
        let ids = state.chats.filter { $0.worktree?.poolOwnerID == owner && $0.worktree?.poolDetached != true }.map(\.id)
        return ids.allSatisfy(canDetachWarmSlot) ? ids : nil
    }

    private func detachPlanWarmSlot(_ planID: String) async {
        guard let project = handoffPlan(id: planID)?.steps.first.flatMap({ project($0.targetProjectID) }),
              ChatDirectory.supportsVerifyBuild(projectPath: project.path) else { return }
        // Idle agent processes still run in the folder.
        for id in idleChatsOfEndedPlan(planID) ?? [] where !hasNoEngineSession(id) {
            if let client = try? clientForChat(id) { await client.releaseIdleWorkers() }
        }
        guard let ids = idleChatsOfEndedPlan(planID) else { return }
        func setDetached(_ detached: Bool?, branch: String? = nil) {
            for index in ids.compactMap(chatIndex) {
                state.chats[index].worktree?.poolDetached = detached
                if let branch { state.chats[index].worktree?.branch = branch }
            }
        }
        for id in ids { loadedThreads.remove(id) }
        // Saved before the slot is free, as for a chat's own slot.
        setDetached(true)
        let pool = warmSlotPool, path = project.path, owner = SlotOwnerID.plan(planID.lowercased())
        do {
            try await store.save(state)
            guard let release = try await Task.detached(operation: { try await pool.release(projectPath: path, ownerID: owner) }).value else { return }
            if let branch = release.branch { setDetached(true, branch: branch) }
            persist()
            let kept = release.rescueRef.map { "; uncommitted changes are in \($0)" } ?? ""
            worktreeLog.notice("Plan \(planID, privacy: .public) released warm slot \(release.slotIndex, privacy: .public)\(kept, privacy: .public)")
        } catch {
            setDetached(nil)
            persist()
            worktreeLog.error("Warm slot of plan \(planID, privacy: .public) kept: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// The chat of the slot is gone or gave it back already, or no next new chat waits for it.
    private func isAbandoned(_ lease: WorktreeSlotPool.Lease) -> Bool {
        guard let id = SlotOwnerID.chatID(of: lease.ownerID) else { return false }
        if let chat = chat(id) { return chat.worktree?.poolDetached == true }
        return !newChatWorkspaces.values.contains { if case .worktree(let next) = $0 { next.poolOwnerID == lease.ownerID } else { false } }
    }

    /// When the verification queue last published work of this chat.
    private func publicationDate(of chat: Chat, projectPath: String) -> Date? {
        guard let status = verificationObserver.snapshots[projectPath]?.status else { return nil }
        let batches = Set(status.tasks.filter { $0.status == "published" && VerificationQueueObserver.requester($0.requester, matches: chat) }.compactMap(\.batch_id))
        return (status.batches ?? []).filter { batches.contains($0.id) }.compactMap(\.finished_at).max().map(Date.init(timeIntervalSince1970:))
    }

    func revealWorktree(_ worktree: ChatWorktree) {
        if FileManager.default.fileExists(atPath: worktree.path) {
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: worktree.path)
        } else {
            error = L10n.text("Папка worktree не найдена: \(worktree.path)", "The worktree folder was not found: \(worktree.path)")
        }
    }
}

/// For a new chat in a git project: work in the project folder, a new worktree or an existing one.
struct NewChatWorkspaceChip: View {
    @ObservedObject var model: WorkspaceModel
    let project: Project
    @State private var existing: [ChatWorktree] = []

    var body: some View {
        let selection = model.effectiveNewChatWorkspace(for: project)
        QuietFooterMenu(title: WorktreeText.choice(selection), systemImage: selection == .projectFolder ? "folder" : WorktreeText.symbol) {
            option(.projectFolder)
            option(.newWorktree)
            if case .worktree(let pending) = selection, !existing.contains(pending) { option(.worktree(pending)) }
            if !existing.isEmpty {
                Menu(L10n.text("Существующий worktree", "Existing worktree")) {
                    ForEach(existing, id: \.path) { worktree in option(.worktree(worktree)).help(worktree.path) }
                }
            }
        }
        .disabled(model.sending || model.creatingWorktree)
        .help(L10n.text("Где будет работать новый чат. Новая копия (worktree) создаётся в ~/.switchboard/worktrees на отдельной ветке switchboard/… от текущей ветки проекта, когда уйдёт первое сообщение.",
                        "Where the new chat works. A new worktree is created in ~/.switchboard/worktrees on its own switchboard/… branch from the project's current branch when the first message is sent."))
        .task(id: project.path) { existing = await model.existingWorktrees(project) }
    }

    private func option(_ workspace: NewChatWorkspace) -> some View {
        Toggle(WorktreeText.choice(workspace), isOn: Binding(
            get: { model.effectiveNewChatWorkspace(for: project) == workspace },
            set: { if $0 { model.newChatWorkspaces[project.id] = workspace } }))
    }
}
