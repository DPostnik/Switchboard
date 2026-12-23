import Foundation
import Testing
import ContextCore

@Test func verificationProjectionRejectsUnknownSchemaAndPreservesTaskData() throws {
    let data = Data(#"{"schemaVersion":1,"tasks":[{"id":"task-a","title":"User title","status":"awaiting_live","blocker":"fixture"}]}"#.utf8)
    let status = try VerificationStatus.decode(data)
    #expect(status.tasks.first?.title == "User title")
    #expect(status.tasks.first?.blocker == "fixture")
    #expect(throws: VerificationStatus.StatusError.self) {
        try VerificationStatus.decode(Data(#"{"schemaVersion":2,"tasks":[]}"#.utf8))
    }
    #expect(VerificationStatus.title("awaiting_live", language: .english) == "App verification needed")
    #expect(VerificationStatus.title("awaiting_live", language: .russian) == "Нужна проверка в приложении")
    #expect(VerificationStatus.title("future", language: .english) == "Unknown status")
}

@Test func verificationProjectionBoundsUntrustedDurations() throws {
    let status = try VerificationStatus.decode(Data(#"{"schemaVersion":1,"tasks":[],"batches":[{"id":"extreme","status":"running","created_at":-1e308,"started_at":1e308,"finished_at":1e308}]}"#.utf8))
    #expect(status.batches?.first?.waitingSeconds == 0)
    #expect(status.batches?.first?.runningSeconds == 0)
}

@Test func verificationProjectionDecodesReleaseSlotAndWaitlistAndLocalizesStages() throws {
    let json = """
    {
      "schemaVersion": 1,
      "tasks": [],
      "slot_generation": 4,
      "release_slot": {
        "slot_id": "11111111-1111-1111-1111-111111111111",
        "generation": 4,
        "holder_requester": {"antigravityConversation": "conv-1"},
        "holder_title": "Voice input",
        "batch_id": "batch-1",
        "reserved_entry_id": null,
        "stage": "awaiting_restart",
        "acquired_at": 1000.0,
        "stage_updated_at": 1050.0,
        "expires_at": 1950.0,
        "expired": false
      },
      "waitlist": [
        {
          "id": "22222222-2222-2222-2222-222222222222",
          "kind": "live",
          "requester": {"claudeSession": "sess-2"},
          "title": "Archive fix",
          "queued_at": 1060.0,
          "attempts": 0,
          "status": "waiting"
        }
      ]
    }
    """
    let status = try VerificationStatus.decode(Data(json.utf8))
    #expect(status.slot_generation == 4)
    #expect(status.release_slot?.stage == "awaiting_restart")
    #expect(status.release_slot?.isExpired(at: Date(timeIntervalSince1970: 1500)) == false)
    #expect(status.release_slot?.isExpired(at: Date(timeIntervalSince1970: 2000)) == true)
    #expect(status.release_slot?.remainingSeconds(at: Date(timeIntervalSince1970: 1900)) == 50)
    #expect(status.waitlist?.count == 1)
    #expect(VerificationStatus.isValidUUID("22222222-2222-2222-2222-222222222222") == true)
    #expect(VerificationStatus.isValidUUID("not-a-uuid") == false)
    #expect(VerificationStatus.stageTitle("awaiting_restart", language: .english) == "Awaiting restart and live check")
    #expect(VerificationStatus.stageTitle("awaiting_restart", language: .russian) == "Ожидает перезапуска и проверки")
    #expect(VerificationStatus.waitlistStatusTitle("missed", language: .english) == "Missed wake-up")
    #expect(VerificationStatus.waitlistStatusTitle("missed", language: .russian) == "Не ответил на пробуждение")
    #expect(VerificationStatus.isActiveTaskStatus("queued") == true)
    #expect(VerificationStatus.isActiveTaskStatus("running") == true)
    #expect(VerificationStatus.isActiveTaskStatus("awaiting_live") == false)
    #expect(VerificationStatus.isActiveTaskStatus("verified") == false)
    #expect(VerificationStatus.isActiveTaskStatus("published") == false)
    #expect(VerificationStatus.isActiveTaskStatus("failed") == false)
    #expect(VerificationStatus.isActiveTaskStatus("cancelled") == false)

    let queueJSON = """
    {
      "schemaVersion": 1,
      "release_slot": {
        "slot_id": "11111111-1111-1111-1111-111111111111",
        "generation": 2,
        "holder_requester": null,
        "holder_title": "Current",
        "batch_id": "current-batch",
        "reserved_entry_id": null,
        "stage": "awaiting_restart",
        "acquired_at": 1000,
        "stage_updated_at": 1000,
        "expires_at": 1900,
        "expired": false
      },
      "tasks": [
        {"id": "old-awaiting", "title": "Old", "status": "awaiting_live", "blocker": null, "batch_id": "old-batch"},
        {"id": "old-verified", "title": "Verified", "status": "verified", "blocker": null, "batch_id": "old-batch-2"},
        {"id": "cur-awaiting", "title": "Current", "status": "awaiting_live", "blocker": null, "batch_id": "current-batch"},
        {"id": "cur-running", "title": "Running", "status": "running", "blocker": null, "batch_id": "run-batch"}
      ]
    }
    """
    let queueStatus = try VerificationStatus.decode(Data(queueJSON.utf8))
    #expect(queueStatus.activeQueueTasks().map(\.id) == ["cur-running", "cur-awaiting"])
    #expect(queueStatus.activeQueueTasks(forceReleasedSlotIDs: ["11111111-1111-1111-1111-111111111111"]).map(\.id) == ["cur-running"])
}

@Test func verificationSummaryNamesTheBuildAndCountsWhatWaits() throws {
    let slot = #"{"slot_id":"s","generation":1,"holder_title":"Voice input","batch_id":"b1","stage":"awaiting_restart","acquired_at":1,"stage_updated_at":1}"#
    let tasks = #"[{"id":"a","status":"awaiting_live","batch_id":"b1"},{"id":"old","status":"awaiting_live","batch_id":"b0"},{"id":"q","status":"queued"},{"id":"r","title":"Fix","status":"running"},{"id":"p","status":"published"}]"#
    let waitlist = #"[{"id":"w1","kind":"release","requester":{},"title":"Next","queued_at":1,"attempts":0,"status":"waiting"},{"id":"w2","kind":"release","requester":{},"title":"Gone","queued_at":1,"attempts":0,"status":"waiting"}]"#
    let status = try VerificationStatus.decode(Data(#"{"schemaVersion":1,"tasks":\#(tasks),"release_slot":\#(slot),"waitlist":\#(waitlist)}"#.utf8))
    let summary = status.summary(removedWaitlistIDs: ["w2"], language: .english)
    #expect(summary.current?.title == "Voice input" && summary.current?.stage == "Awaiting restart and live check")
    #expect(summary.waiting == 2 && summary.needsLiveCheck == 1 && !summary.isIdle)
    // A slot the user released no longer counts; the running task is what builds.
    let released = status.summary(forceReleasedSlotIDs: ["s"], language: .english)
    #expect(released.current?.title == "Fix" && released.needsLiveCheck == 0)
    #expect(try VerificationStatus.decode(Data(#"{"schemaVersion":1,"tasks":[{"id":"p","status":"published"}]}"#.utf8)).summary().isIdle)
}
