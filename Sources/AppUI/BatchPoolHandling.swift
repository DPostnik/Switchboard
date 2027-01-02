import AppCore
import Foundation

/// One `park_branch` call, written by `ChatDirectoryRuntime/batch_pool.py`. It never names a commit or a folder: the app finds both.
struct BatchPoolRequest: Codable, Equatable, Sendable {
    static let currentVersion = 1
    static let maximumFileBytes = 16_384
    var version = currentVersion
    var id: String
    var sourceChatID: String
    var title: String
    var needsManualLive: Bool?
    var verifyHint: String?
    /// Unix time after which the tool no longer waits for the answer.
    var expiresAt: Double
}

struct BatchPoolReply: Codable, Equatable, Sendable {
    enum Status: String, Codable, Sendable {
        case parked
        /// The commit is already in the pool or released.
        case unchanged
        /// Nothing was done; `message` has the reason.
        case refused
    }
    var version = BatchPoolRequest.currentVersion
    var id: String
    var status: Status
    var message: String
    var entryID: String?
    var poolStatus: String?
    var pinnedHeadSHA: String?
    var baseSHA: String?
    var needsManualLive: Bool?
    var superseded: Int?
}

/// Owner-only folder with the `park_branch` requests and the app's answers, outside every agent sandbox.
enum BatchPoolInbox {
    static var directory: URL { Locations.root.appendingPathComponent("batch-pool-requests", isDirectory: true) }
    private static let requestSuffix = ".request.json", replySuffix = ".response.json"
    /// The tool removes the answer it reads; an answer nobody waited for goes after this time.
    private static let replyRetention: TimeInterval = 3600

    /// Takes the waiting requests. Each file is removed before its request is acted on, so a request never runs twice.
    static func take(directory: URL, now: Date = Date(), manager: FileManager = .default) -> [BatchPoolRequest] {
        Perf.recordMainThreadIO("BatchPoolInbox.take")
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        guard (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink != true,
              let entries = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) else { return [] }
        var requests: [BatchPoolRequest] = []
        for file in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let values = try? file.resourceValues(forKeys: keys), values.isSymbolicLink != true, values.isRegularFile == true else { continue }
            let name = file.lastPathComponent
            if name.hasSuffix(replySuffix) {
                if now.timeIntervalSince(values.contentModificationDate ?? now) > replyRetention { try? manager.removeItem(at: file) }
                continue
            }
            guard name.hasSuffix(requestSuffix) else { continue }
            let data = (values.fileSize ?? .max) <= BatchPoolRequest.maximumFileBytes ? try? Data(contentsOf: file) : nil
            guard (try? manager.removeItem(at: file)) != nil, let data, let request = try? JSONDecoder().decode(BatchPoolRequest.self, from: data),
                  request.version == BatchPoolRequest.currentVersion, HandoffProposalInbox.isValidID(request.id),
                  name == request.id + requestSuffix, request.expiresAt > now.timeIntervalSince1970 else { continue }
            requests.append(request)
        }
        return requests
    }

    static func answer(_ reply: BatchPoolReply, directory: URL, manager: FileManager = .default) throws {
        guard HandoffProposalInbox.isValidID(reply.id) else { throw CocoaError(.fileWriteInvalidFileName) }
        let file = directory.appendingPathComponent(reply.id + replySuffix)
        try JSONEncoder().encode(reply).write(to: file, options: .atomic)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

/// What the app itself reads from the worktree of a chat before its branch goes into the pool.
struct BatchPoolCandidate: Equatable, Sendable {
    let headSHA: String, baseSHA: String
    let patchID: String?
    /// Every file that the commits touch, also one that a later commit takes back.
    let files: [String]

    enum Refusal: Error, Equatable {
        case notALinkedWorktree, dirty([String]), noBase, nothingToPark, headMoved, unreadable
        case changelog, environmentFile(String), docs(String), symlink(String), submodule(String)

        var message: String {
            switch self {
            case .notALinkedWorktree: L10n.text("Ветку можно передать только из отдельного worktree этого проекта.", "Only a branch in a linked worktree of this project can be parked.")
            case .dirty(let files): L10n.text("В worktree есть незакоммиченные изменения: ", "The worktree has uncommitted changes: ") + files.prefix(5).joined(separator: ", ")
            case .noBase: L10n.text("Не найден общий коммит с main.", "No common commit with main was found.")
            case .nothingToPark: L10n.text("В ветке нет изменений относительно main.", "The branch has no changes against main.")
            case .headMoved: L10n.text("Ветка изменилась во время проверки. Повторите вызов.", "The branch changed during the check. Call again.")
            case .unreadable: L10n.text("Git не смог прочитать изменения ветки.", "Git could not read the changes of the branch.")
            case .changelog: L10n.text("Уберите из коммитов правку CHANGELOG.md и добавьте файл в changelog.d/.", "Remove the CHANGELOG.md edit from the commits and add a file to changelog.d/.")
            case .environmentFile(let path): L10n.text("Коммиты содержат файл .env: ", "The commits contain an .env file: ") + path
            case .docs(let path): L10n.text("Коммиты содержат файл из docs/: ", "The commits contain a file of docs/: ") + path
            case .symlink(let path): L10n.text("Коммиты содержат символическую ссылку: ", "The commits contain a symbolic link: ") + path
            case .submodule(let path): L10n.text("Коммиты содержат подмодуль: ", "The commits contain a submodule: ") + path
            }
        }
    }

    static func read(worktree: String, projectPath: String) async throws(Refusal) -> Self {
        func resolved(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path }
        let project = resolved(projectPath)
        guard let main = ChatDirectory.worktreeMainRoot(for: worktree).map(resolved),
              project == main || project.hasPrefix(main + "/") || ChatDirectory.worktreeMainRoot(for: projectPath).map(resolved) == main else { throw .notALinkedWorktree }
        let head = try await commit(["rev-parse", "--verify", "HEAD^{commit}"], in: worktree)
        let status = try await git(["status", "--porcelain=v1", "-z", "--untracked-files=normal", "--ignore-submodules=none", "--no-renames"], in: worktree)
        guard status.isEmpty else { throw .dirty(status.split(separator: 0).map { String(decoding: $0.dropFirst(3), as: UTF8.self) }) }
        let base: String
        if let remote = try? await commit(["merge-base", head, "refs/remotes/origin/main"], in: worktree) { base = remote }
        else if let local = try? await commit(["merge-base", head, "refs/heads/main"], in: worktree) { base = local }
        else { throw .noBase }
        let candidate = try await inspect(head: head, base: base, in: worktree)
        guard try await commit(["rev-parse", "--verify", "HEAD^{commit}"], in: worktree) == head else { throw .headMoved }
        return candidate
    }

    private static func git(_ arguments: [String], in folder: String, input: Data? = nil) async throws(Refusal) -> Data {
        do { return try await AutonomyGit.run(arguments, in: folder, input: input, timeout: 5) } catch { throw .unreadable }
    }
    static func commit(_ arguments: [String], in folder: String) async throws(Refusal) -> String {
        let sha = String(decoding: try await git(arguments, in: folder), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard RunningBuild.isCommitID(sha) else { throw .unreadable }
        return sha
    }
    /// What the commits from `base` to `head` change. The release asks again with the real `main` as the base.
    static func inspect(head: String, base: String, in folder: String) async throws(Refusal) -> Self {
        let raw = ["--raw", "-z", "--no-renames", "--no-ext-diff", "--no-textconv", "--no-relative", "--ignore-submodules=none"]
        let result = try files(inRaw: await git(["diff"] + raw + [base, head, "--"], in: folder))
        guard !result.isEmpty else { throw .nothingToPark }
        // The commits are published one by one, so a file that a later commit removes would still get into the history.
        let history = try files(inRaw: await git(["log", "--no-merges", "--no-show-signature", "--format="] + raw + ["\(base)..\(head)", "--"], in: folder))
        let patchID: String?
        if let patch = try? await AutonomyGit.patch(from: base, to: head, in: folder), let id = try? await git(["patch-id", "--stable"], in: folder, input: patch) {
            patchID = String(decoding: id, as: UTF8.self).split(separator: " ").first.map(String.init)
        } else { patchID = nil }
        return Self(headSHA: head, baseSHA: base, patchID: patchID, files: Set(result + history).sorted())
    }

    /// Reads `--raw --no-renames -z`: `:<old mode> <new mode> <old id> <new id> <status>`, NUL, path, NUL. Refuses the first file that may not be parked.
    static func files(inRaw data: Data) throws(Refusal) -> [String] {
        // `git log` puts an empty field between two commits.
        let fields = data.split(separator: 0)
        guard fields.count.isMultiple(of: 2) else { throw .unreadable }
        var files: [String] = []
        for index in stride(from: 0, to: fields.count, by: 2) {
            let header = String(decoding: fields[index], as: UTF8.self).trimmingCharacters(in: .newlines).split(separator: " ")
            guard header.count == 5, header[0].first == ":", ["A", "D", "M", "T"].contains(header[4]),
                  let path = String(data: Data(fields[index + 1]), encoding: .utf8) else { throw .unreadable }
            // The file system of the Mac ignores case.
            let parts = path.lowercased().split(separator: "/"), modes = [header[0].dropFirst(), header[1]]
            if parts == ["changelog.md"] { throw .changelog }
            if parts.first == "docs" { throw .docs(path) }
            if parts.contains(where: { $0.hasPrefix(".env") }) { throw .environmentFile(path) }
            if modes.contains("160000") || parts.last == ".gitmodules" { throw .submodule(path) }
            if modes.contains("120000") { throw .symlink(path) }
            files.append(path)
        }
        return files
    }

    /// Enforcement and provider files always get a live check of the user, whatever the agent asked for; so does everything without a readable list.
    func needsManualLive(_ protectedPaths: AutonomyProtectedPaths?) -> Bool {
        guard let protectedPaths else { return true }
        return AutonomyPathZonePolicy.classify(files, protectedPaths: protectedPaths).highestZone != .green
    }
}

extension WorkspaceModel {
    func startBatchPoolWatcher() {
        batchPoolWatcher?.cancel()
        batchPoolWatcher = Self.watchWrites(to: batchPoolDirectory) { [weak self] in self?.processBatchPoolRequests() }
    }

    func processBatchPoolRequests() {
        guard !shuttingDown else { return }
        let directory = batchPoolDirectory
        for request in BatchPoolInbox.take(directory: directory) {
            Task {
                let reply = await answerBatchPoolRequest(request)
                AppLog.lifecycle.notice("Branch parking asked by \(request.sourceChatID, privacy: .public): \(reply.status.rawValue, privacy: .public), \(reply.pinnedHeadSHA ?? "-", privacy: .public)")
                do { try BatchPoolInbox.answer(reply, directory: directory) }
                catch { AppLog.lifecycle.error("Branch parking answer not saved: \(error.localizedDescription, privacy: .public)") }
            }
        }
    }

    /// `park_branch`: pins the commit that the app finds in the chat's own worktree. Nothing is built, installed or published here.
    func answerBatchPoolRequest(_ request: BatchPoolRequest) async -> BatchPoolReply {
        func refused(_ message: String) -> BatchPoolReply { .init(id: request.id, status: .refused, message: message) }
        let notAllowed = L10n.text("Этот чат не может передать ветку в пул выпуска.", "This chat cannot park a branch in the release pool.")
        if let chat = chat(request.sourceChatID), chat.isBatchIntegrator { return await batchReleases.integrator.answer(request, notAllowed: notAllowed) }
        guard let source = batchPoolSource(request.sourceChatID) else { return refused(notAllowed) }
        let candidate: BatchPoolCandidate
        do { candidate = try await .read(worktree: source.worktree, projectPath: source.projectPath) } catch { return refused(error.message) }
        // The role, the slot or the project may have changed meanwhile.
        guard batchPoolSource(request.sourceChatID) == source else { return refused(notAllowed) }
        let protectedPaths = project(source.projectID).flatMap { try? autonomyBacklogExecutor.protectedList($0) }
        let entry = BatchPoolEntry(projectID: source.projectID, ownerID: source.ownerID, sourceKind: SlotOwnerID.planID(of: source.ownerID) == nil ? .interactiveChat : .handoffPlan,
                                   pinnedHeadSHA: candidate.headSHA, baseSHA: candidate.baseSHA, patchID: candidate.patchID, title: request.title,
                                   needsManualLive: candidate.needsManualLive(protectedPaths) || request.needsManualLive == true,
                                   verifyHint: request.verifyHint, fastLane: !candidate.files.contains(where: RunningBuild.isAppCode))
        guard !entry.title.isEmpty else { return refused(L10n.text("Нужен заголовок.", "A title is required.")) }
        func accepted(_ status: BatchPoolReply.Status, _ entry: BatchPoolEntry, superseded: Int, _ message: String) -> BatchPoolReply {
            .init(id: request.id, status: status, message: message, entryID: entry.entryID.uuidString, poolStatus: entry.status.rawValue,
                  pinnedHeadSHA: entry.pinnedHeadSHA, baseSHA: entry.baseSHA, needsManualLive: entry.needsManualLive, superseded: superseded)
        }
        switch await autonomyIntake.commit({ try await $0.parkBatchPoolEntry(entry) }) {
        case .parked(let entry, let superseded)?:
            await autonomyIntake.refresh()
            publishCoordinatorState()
            batchReleases.reconcile()
            return accepted(.parked, entry, superseded: superseded.count, L10n.text("Ветка в пуле выпуска.", "The branch is in the release pool."))
        case .unchanged(let entry)?:
            return accepted(.unchanged, entry, superseded: 0, L10n.text("Этот коммит уже передан.", "This commit is already parked."))
        case .refusedReverted?:
            return refused(L10n.text("Этот коммит уже откатывали. Исправьте его и передайте новый.", "This commit was reverted after a release. Fix it and park a new one."))
        case nil:
            return refused(L10n.text("Не удалось записать пул выпуска.", "Could not write the release pool."))
        }
    }

    private struct BatchPoolSource: Equatable { let projectID: UUID, projectPath: String, worktree: String, ownerID: String }

    /// The gate of `--batch-pool`, checked again when the request arrives. Nil when the chat may not park.
    private func batchPoolSource(_ chatID: String) -> BatchPoolSource? {
        guard !shuttingDown, let chat = chat(chatID), !chat.isArchived, !chat.isScheduledRecord, !chat.isWakeupAudit, chat.chatSearch != true,
              chat.autonomyBacklogItemKey == nil, !chat.isBatchIntegrator, !jobLedger.runs.contains(where: { $0.threadID == chat.id && $0.status.active }),
              let project = project(chat.projectID), !project.isRemoved,
              ChatDirectory.batchPoolAllowed(roleID: chat.resolvedRole(in: project, catalog: roleCatalog).id, coordinator: chat.isCoordinator),
              ChatDirectory.supportsVerifyBuild(projectPath: project.path),
              // The slot belongs to another chat now.
              chat.worktree?.poolDetached != true else { return nil }
        let owner = chat.worktree?.poolOwnerID.flatMap { SlotOwnerID.planID(of: $0) }.map(SlotOwnerID.plan) ?? SlotOwnerID.chat(chat.id)
        return .init(projectID: project.id, projectPath: project.path, worktree: chat.worktree?.path ?? project.path, ownerID: owner)
    }
}

// MARK: - After the release

extension WorkspaceModel {
    /// The chats that work on a parked branch, the latest last.
    private func poolChats(of ownerID: String) -> [Chat] {
        if let id = SlotOwnerID.chatID(of: ownerID) { return chat(id).map { $0.isArchived ? [] : [$0] } ?? [] }
        return state.chats.filter { !$0.isArchived && $0.worktree?.poolOwnerID == ownerID }.sorted { $0.updated < $1.updated }
    }
    func isPoolAuthorWorking(_ entry: BatchPoolEntry) -> Bool { poolChats(of: entry.ownerID).contains { runs[$0.id]?.running == true } }
    /// The chat that `wakePoolAuthor` tells.
    func poolAuthorChatID(for entry: BatchPoolEntry) -> String? { poolChats(of: entry.ownerID).last?.id }
    /// Tells the chat of a branch why it was not released. The message has the user's role, so the output of a test never travels: only the app's own
    /// codes, the plain identifiers of `AutonomyStackFailure` and the path of the redacted log. False when no chat can take it.
    func wakePoolAuthor(_ entry: BatchPoolEntry, code: String, failure: AutonomyStackFailure? = nil, logPath: String? = nil) -> Bool {
        guard let chat = poolChats(of: entry.ownerID).last else { return false }
        let next = code == BatchReleaseCoordinator.slotDisplacedExhaustedCode ? "Other builds kept taking the release slot, so the commit itself is not at fault. Wait until the verification queue is free"
            : entry.status == .conflict || code.hasSuffix("conflict") ? "Rebase the branch on origin/main, run the affected tests" : "Find the cause, commit a fix, run the affected tests"
        var details = ""
        if let failure {
            func list(_ names: [String]) -> String { names.map { "\"\($0)\"" }.joined(separator: ", ") }
            details += " Stage: \(failure.stage.rawValue)."
            if !failure.failedTests.isEmpty { details += " Failing tests: \(list(failure.failedTests))." }
            else if !failure.compileLocations.isEmpty { details += " Compile errors at: \(list(failure.compileLocations))." }
        }
        if let logPath { details += " Redacted log: \(logPath)." }
        return queueContinuation(chat.id, text: "Switchboard release pool: commit \(entry.pinnedHeadSHA.prefix(12)) was not released. Code: \(code). \(next), then call park_branch again. The pool does not take the same commit back after a revert." + details,
                                 localID: "batch-pool-wake:\(entry.entryID.uuidString):\(code)")
    }
    func poolEntryShipped(_ entry: BatchPoolEntry, commit: String) {
        if let id = poolChats(of: entry.ownerID).last?.id { Task { await rebaseIdleWarmSlot(chatID: id, pinnedHeadSHA: entry.pinnedHeadSHA, onto: commit) } }
        for (planID, control) in state.handoffPlanControls ?? [:] where control.pausedReason == .awaitingBatchPublish {
            // The plan is judged anew: another commit may still be in the pool.
            if resumeHandoffPlanAutoAdvance(planID: planID) {
                autonomyIntake.resolveOverviewEvent(episodeKey: Self.batchPublishEpisodePrefix + planID)
                Task { await continueHandoffPlanAfterWait(planID) }
            }
        }
        planQueue.reconcile()
    }

    /// Puts the work after a released commit on top of the release, so that its next parking has only the new changes. Runs only in a clean
    /// folder without a turn; a message that arrives meanwhile waits. A conflict leaves everything as it was.
    func rebaseIdleWarmSlot(chatID: String, pinnedHeadSHA: String, onto commit: String) async {
        func isIdle() -> Bool { isChatIdleForAutoAdvance(chatID) && !pending.contains { $0.threadID == chatID } }
        guard isIdle(), let worktree = chat(chatID)?.worktree, let owner = worktree.poolOwnerID, worktree.poolDetached != true,
              poolChats(of: owner).allSatisfy({ isChatIdleForAutoAdvance($0.id) }) else { return }
        let folder = worktree.path, branch = worktree.branch
        await warmSlotOperation(chatID) { [self] in
            guard isIdle(), chat(chatID)?.worktree?.path == folder, chat(chatID)?.worktree?.poolDetached != true,
                  (try? await AutonomyGit.text(["symbolic-ref", "--short", "-q", "HEAD"], in: folder)) == branch,
                  (try? await AutonomyGit.run(["status", "--porcelain", "--untracked-files=normal"], in: folder))?.isEmpty == true,
                  await worktrees.isAncestor(pinnedHeadSHA, of: "HEAD", in: folder) == true,
                  await worktrees.isAncestor(commit, of: "HEAD", in: folder) == false, isIdle() else { return }
            let identity = await AutonomyBacklogExecutor.identity(in: folder) ?? [:]
            do {
                _ = try await AutonomyGit.run(["rebase", "--no-autostash", "--no-gpg-sign", "--onto", commit, pinnedHeadSHA], in: folder, environment: identity)
                AppLog.lifecycle.notice("Warm slot of chat \(chatID, privacy: .public) is on the released commit \(commit, privacy: .public)")
            } catch {
                _ = try? await AutonomyGit.run(["rebase", "--abort"], in: folder)
                AppLog.lifecycle.notice("Warm slot of chat \(chatID, privacy: .public) keeps its base: \((error as? AutonomyVerificationFailure)?.code ?? "failed", privacy: .public)")
            }
        }
    }

    /// The user settled an event on the Mac or the Web. The banner of the release pool tells about the same failure, so it closes too.
    func resolveAutonomyOverviewEvent(_ event: OverviewAutonomyEvent) {
        autonomyIntake.resolveOverviewEvent(id: event.id)
        if event.kind == .batchFailure { batchReleases.acknowledgeFailures(toldBy: event.episodeKey) }
        if let id = event.projectID, event.episodeKey == AutonomyBacklogExecutor.environmentPauseEpisode(id) { autonomyBacklogExecutor.resumeAfterEnvironmentFailurePause(projectID: id) }
    }
    /// "Build batch" (`BatchReleaseCoordinator.flushNow`).
    func flushBatchPool(projectPath: String, expectedPoolDigest: String) async -> BatchReleaseCoordinator.FlushResult {
        await batchReleases.flushNow(projectPath: projectPath, expectedPoolDigest: expectedPoolDigest)
    }
    var batchPoolStatus: BatchPoolStatusSnapshot { batchReleases.statusSnapshot() }

    enum BatchPoolDelivery: Equatable { case shipped, waiting }
    /// Where the release pool has the commit of `ref`. A release gives it a new hash, so no ancestor check finds it on `main`.
    func batchPoolDelivery(of ref: String, projectID: UUID, path: String) async -> BatchPoolDelivery? {
        guard let commit = try? await AutonomyGit.text(["rev-parse", "--verify", "--end-of-options", ref + "^{commit}"], in: path) else { return nil }
        let ledger = autonomyIntake.ledger
        if (try? await ledger.batchPoolShippedSHA(projectID: projectID, pinnedHeadSHA: commit)) ?? nil != nil { return .shipped }
        let waits = (try? await ledger.batchPoolEntries(projectID: projectID))?.contains {
            $0.pinnedHeadSHA == commit && ($0.status == .ready || $0.status == .waitingForQueue || $0.status.isIntegrating || $0.awaitsIntegrator)
        }
        return waits == true ? .waiting : nil
    }
    private static let batchPublishEpisodePrefix = "plan-batch-publish:"
    /// Plans outside the queue that waited too long for a release go to the user, until the plan goes on or ends.
    func settleBatchPublishWaits(limit: TimeInterval, now: Date) async {
        for event in autonomyIntake.openOverviewEvents where event.episodeKey.hasPrefix(Self.batchPublishEpisodePrefix) {
            guard let planID = event.planID, handoffPlanControl(for: planID).pausedReason != .unmergedWorktreeCommits else { continue }
            autonomyIntake.resolveOverviewEvent(id: event.id)
        }
        for (planID, control) in state.handoffPlanControls ?? [:] where control.pausedReason == .awaitingBatchPublish && control.queueState == nil {
            guard let since = control.awaitingBatchPublishSince, now.timeIntervalSince(since) >= limit else { continue }
            pauseHandoffPlanAutoAdvance(planID: planID, reason: .unmergedWorktreeCommits)
            let plan = handoffPlan(id: planID), step = plan.flatMap { remainingStepsForAutoAdvanceReview(plan: $0).first ?? $0.steps.first }
            _ = await autonomyIntake.recordOverviewEvent(.init(
                episodeKey: Self.batchPublishEpisodePrefix + planID, kind: .batchFailure, tone: .warning, title: L10n.text("План ждёт выпуска больше часа", "A plan has waited for the release for over an hour"),
                detail: HandoffPlanPauseReason.awaitingBatchPublish.localizedDescription(), projectID: step?.targetProjectID, chatID: nil, planID: planID, needsAttention: true, createdAt: now))
        }
    }
}
