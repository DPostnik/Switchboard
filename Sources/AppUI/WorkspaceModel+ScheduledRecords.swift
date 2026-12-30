import Foundation
import AppCore
import AppTranscript
import AgentContract

// MARK: - Claude scheduled run records

/// Claude scheduled runs execute through the external print runner, which has no app-owned engine session.
/// Each run is shown as a read-only sidebar chat backed only by local history; it never dispatches,
/// resumes or retries anything, and a missing (deleted) record never affects the run's ledger entry.
@MainActor extension WorkspaceModel {
    static var scheduledRecordReadOnly: String {
        L10n.text("Это запись запуска задания Claude. Она только для чтения: чтобы продолжить, начни новый чат.",
                  "This is a record of a Claude scheduled run. It is read-only: start a new chat to follow up.")
    }
    static var scheduledRecordFollowUpNotice: String {
        L10n.text("Запись запуска задания Claude. Ответ откроет новый чат с результатом этого запуска в контексте; сама запись не меняется.",
                  "A Claude scheduled run record. Replying opens a new chat with this run's result as context; the record itself stays unchanged.")
    }
    func isScheduledRecord(_ id: String) -> Bool { chat(id)?.isScheduledRecord == true }
    func hasNoEngineSession(_ id: String) -> Bool { chat(id)?.hasNoEngineSession == true }

    /// Creates the run's chat, then durably marks the run as running with the link. A record that cannot be saved
    /// is reported but does not block the run; the ledger write still gates dispatch.
    func attachScheduledRecord(_ run: JobRun, job: ManagedJob, prompt: String, project: Project) async throws {
        try Task.checkCancellation()
        guard !schedulerStopping else { throw CancellationError() }
        var thread: String?
        do { thread = try await createScheduledRecord(run, job: job, prompt: prompt, project: project) }
        catch {
            self.error = L10n.text("Не удалось создать чат запуска задания: ", "Could not create the scheduled run chat: ") + error.localizedDescription
        }
        jobLedger = try await jobStore.attach(run.id, thread: thread)
    }

    private func createScheduledRecord(_ run: JobRun, job: ManagedJob, prompt: String, project: Project) async throws -> String {
        if let existing = state.chats.first(where: { $0.scheduledRecord == run.id }) { return existing.id }
        // The record belongs to the job's agent; print runs exist only for Claude jobs.
        guard let connection = connection(for: job.engine) else { throw ConversationIdentity.unavailable }
        let session = AgentSessionReference(connection: connection, nativeID: "scheduled-" + run.id.uuidString.lowercased())
        guard !state.chats.contains(where: { $0.nativeSession == session }) else { throw ConversationIdentity.invalidStorage }
        var chat = Chat(session: session, projectID: project.id, title: run.name, model: job.model)
        chat.effort = job.effort; chat.route = .direct; chat.scheduledRecord = run.id; chat.scheduledJobID = run.jobID
        let role = job.role(project: project, catalog: roleCatalog)
        chat.accessMode = role.legacyAccessMode; chat.roleID = role.id; chat.inheritsProjectAccess = false
        state.chats.append(chat)
        do { try await store.save(state) }
        catch { state.chats.removeAll { $0.id == chat.id }; throw error }
        let turn = run.id.uuidString
        var user = TranscriptItem(id: "user:" + turn, kind: "user", text: prompt, createdAt: run.started); user.turnID = turn
        try await store.saveTranscript(LocalHistory.snapshot(conversation: chat.conversationID, source: session, items: [user]))
        runs[chat.id, default: ChatRunState()].running = true
        runs[chat.id, default: ChatRunState()].turnID = turn
        runs[chat.id, default: ChatRunState()].queuePaused = true
        if chatID == chat.id { items = [user] }
        return chat.id
    }

    /// Appends the confirmed outcome to the run's chat. Runs whose chat was deleted are left untouched.
    func finishScheduledRecord(_ id: UUID, status: JobRunStatus, output: String) async {
        guard let index = state.chats.firstIndex(where: { $0.scheduledRecord == id }) else { return }
        let chat = state.chats[index]
        runs[chat.id, default: ChatRunState()].running = false
        runs[chat.id, default: ChatRunState()].turnID = nil
        runs[chat.id, default: ChatRunState()].stopRequested = false
        guard let session = chat.nativeSession else { return }
        let turn = id.uuidString
        do {
            var entries = try await store.loadTranscript(conversationID: chat.id).map(LocalHistory.items) ?? []
            let started = jobLedger.runs.first { $0.id == id }?.started
            let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                let completedAt = Date()
                var answer = TranscriptItem(id: "assistant:" + turn, kind: "assistant", text: text,
                                            timing: ResponseTiming(startedAt: started, completedAt: completedAt),
                                            createdAt: completedAt)
                answer.turnID = turn; answer.agentName = agentName(session.connection)
                TranscriptItem.merge(answer, into: &entries)
            }
            if status != .completed {
                var note = TranscriptItem(id: "status:" + turn, kind: "activity", text: status.title)
                note.turnID = turn; note.agentName = agentName(session.connection)
                TranscriptItem.merge(note, into: &entries)
            }
            let snapshot = try LocalHistory.snapshot(conversation: chat.conversationID, source: session, items: entries, completeness: .complete)
            try await store.saveTranscript(snapshot)
            if chatID == chat.id && !loadingChat { items = LocalHistory.items(snapshot) }
        } catch { self.error = error.localizedDescription }
        state.chats[index].updated = Date()
        let title = status == .completed ? L10n.text("Ответ готов", "Response ready")
            : status == .interrupted ? L10n.text("Ответ остановлен", "Response stopped") : L10n.text("Ошибка в разговоре", "Conversation error")
        let completionID = "turn:" + chat.id + ":" + turn
        recordUnreadCompletion(threadID: chat.id, completionID: completionID)
        postNotice(threadID: chat.id, title: title, identifier: completionID, completionID: completionID)
        mobileRemote.postPush(thread: chat.id, id: completionID,
            subject: status == .completed ? .turnReady : status == .interrupted ? .turnStopped : .turnFailed,
            text: self.chat(chat.id)?.recap)
    }
}
