import Foundation
import Testing
import AppCore

@Suite struct HandoffParallelEditConflictTests {
    private let project = UUID()
    private let now = Date(timeIntervalSince1970: 1_000)

    private func chat(_ id: String, configure: (inout Chat) -> Void = { _ in }) -> Chat {
        var chat = Chat(id: id, projectID: project, title: "Title \(id)", model: "")
        configure(&chat)
        return chat
    }

    private func slot(expiresAt: Double? = 2_000) throws -> VerificationStatus.ReleaseSlot {
        let expires = expiresAt.map { "\($0)" } ?? "null"
        let json = """
        {"slot_id":"slot-1","generation":2,"holder_requester":{"claudeSession":"s"},"holder_title":"Queue fix",
         "stage":"building","acquired_at":900,"stage_updated_at":900,"expires_at":\(expires)}
        """
        return try JSONDecoder().decode(VerificationStatus.ReleaseSlot.self, from: Data(json.utf8))
    }

    private func detect(_ chats: [Chat] = [], busy: Set<String> = [], useWorktree: Bool = false,
                        slot: VerificationStatus.ReleaseSlot? = nil, holder: String? = nil,
                        forceReleased: Set<String> = []) -> HandoffParallelEditConflict? {
        .detect(projectID: project, sourceChatID: "source", useWorktree: useWorktree, chats: chats, busyChatIDs: busy,
                releaseSlot: slot, slotHolderChatID: holder, forceReleasedSlotIDs: forceReleased, now: now)
    }

    @Test func worktreeSuppressesEveryConflict() throws {
        #expect(detect([chat("busy")], busy: ["busy"], useWorktree: true, slot: try slot()) == nil)
    }

    @Test func onlyOtherBusyChatsInTheProjectFolderCount() {
        let chats = [
            chat("busy"), chat("idle"), chat("source"),
            chat("worktree") { $0.worktree = ChatWorktree(path: "/tmp/wt", branch: "topic") },
            chat("coordinator") { $0.coordinator = true },
            chat("archived") { $0.archived = true },
            chat("scheduled") { $0.scheduledRecord = UUID() },
            chat("elsewhere") { $0.projectID = UUID() },
        ]
        let busy = Set(chats.map(\.id)).subtracting(["idle"])
        #expect(detect(chats, busy: busy)?.busyChatTitles == ["Title busy"])
        #expect(detect(chats, busy: busy.subtracting(["busy"])) == nil)
    }

    @Test func releaseSlotCountsWhileActiveAndHeldByAnotherChat() throws {
        let active = try slot()
        #expect(detect(slot: active)?.releaseSlot == active)
        #expect(detect(slot: active, holder: "other")?.releaseSlot == active)
        #expect(detect(slot: try slot(expiresAt: nil)) != nil)
        #expect(detect(slot: active, holder: "source") == nil)
        #expect(detect(slot: try slot(expiresAt: 1_000)) == nil)
        #expect(detect(slot: active, forceReleased: ["slot-1"]) == nil)
    }

    @Test func combinedWarningNamesChatsHolderAndStageInBothLanguages() throws {
        let conflict = try #require(detect([chat("a"), chat("b")], busy: ["a", "b"], slot: try slot()))
        #expect(conflict.localizedWarning(language: .russian)
            == "В папке проекта сейчас работают другие чаты: «Title a», «Title b». Слот релиза занят: «Queue fix» (Идёт сборка и тесты). Параллельные правки могут конфликтовать.")
        #expect(conflict.localizedWarning(language: .english)
            == "Other chats are working in the project folder now: “Title a”, “Title b”. The release slot is held by “Queue fix” (Building and testing). Parallel edits may conflict.")
    }
}
