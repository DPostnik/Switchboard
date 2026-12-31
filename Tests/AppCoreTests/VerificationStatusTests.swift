import Foundation
import Testing
import AppCore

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

@Test func verificationProjectionDecodesTrainsAndToleratesUnknownStates() throws {
    let train = #"{"id":"train-1","state":"awaiting_restart","base_head_sha":"b","verified_head_sha":"b","batch_id":"batch-1","task_ids":["a","b"],"survivor_task_ids":["a","b"],"culprit_task_ids":[],"leader_requester":{"claudeSession":"s1"},"leader_pid":42,"deadline_at":5.5,"attempts":1,"infra_retries":0,"participant_confirmations":{"{\"claudeSession\":\"s1\"}":{"at":7,"checks":["ok"],"verified_by":"a","pid":3}},"future":[1]}"#
    let odd = #"{"id":"train-2","state":"teleporting","base_head_sha":"b","task_ids":["c"]}"#
    let slot = #"{"slot_id":"s","generation":1,"batch_id":"batch-1","holder_title":"Train","stage":"awaiting_restart","acquired_at":1,"stage_updated_at":1,"slot_kind":"train","participant_requesters":[{"claudeSession":"s1"},{"codexThread":"t2"}],"train_id":"train-1","train_leader":{"claudeSession":"s1"},"reclaim_reason":"leader_dead"}"#
    let tasks = #"[{"id":"a","status":"awaiting_live","batch_id":"batch-1","commit_message":"Fix","touched_targets":["AppCore"],"train_eligible":true,"skip_count":2,"eligible_wait_seconds":3.5,"wake_sent_at":9,"train_id":"train-1"},{"id":"z","status":"levitating"}]"#
    let status = try VerificationStatus.decode(Data(#"{"schemaVersion":1,"tasks":\#(tasks),"release_slot":\#(slot),"active_train":\#(train),"train_runs":[\#(train),\#(odd)],"base_health":{"head_sha":"b","status":"broken","checked_at":1,"detail":"x"}}"#.utf8))
    let active = try #require(status.active_train), task = try #require(status.tasks.first)
    #expect(active.leader_requester == ["claudeSession": "s1"] && active.leader_pid == 42 && active.deadline_at == 5.5)
    #expect(active.participant_confirmations?.values.first?.at == 7 && active.participant_confirmations?.values.first?.checks == ["ok"])
    #expect(status.train_runs?.map(\.state) == ["awaiting_restart", "teleporting"] && status.base_health?.status == "broken")
    #expect(status.release_slot?.slot_kind == "train" && status.release_slot?.participant_requesters?.count == 2 && status.release_slot?.train_id == "train-1" && status.release_slot?.reclaim_reason == "leader_dead")
    #expect(task.train_id == "train-1" && task.train_eligible == true && task.skip_count == 2 && task.touched_targets == ["AppCore"] && task.wake_sent_at == 9)
    // The projection of the queue before trains.
    let old = try VerificationStatus.decode(Data(#"{"schemaVersion":1,"tasks":[{"id":"a","status":"queued"}]}"#.utf8))
    #expect(old.active_train == nil && old.train_runs == nil && old.base_health == nil && old.tasks[0].train_id == nil)
}

@Test func verificationTrainTextsSpeakBothLanguages() throws {
    func train(_ count: Int, _ state: String) throws -> VerificationStatus.TrainRun {
        let ids = (0..<count).map { "\"t\($0)\"" }.joined(separator: ",")
        return try JSONDecoder().decode(VerificationStatus.TrainRun.self, from: Data(#"{"id":"x","state":"\#(state)","base_head_sha":"b","task_ids":[\#(ids)]}"#.utf8))
    }
    for (count, words) in [(1, "1 задача"), (2, "2 задачи"), (5, "5 задач"), (11, "11 задач"), (21, "21 задача")] {
        let line = VerificationStatus.trainSummaryLine(try train(count, "running"), language: .russian)
        #expect(line == "Пачка: \(words) · " + VerificationStatus.trainStateTitle("running", language: .russian))
    }
    #expect(VerificationStatus.trainSummaryLine(try train(1, "running"), language: .english).hasPrefix("Batch: 1 task · "))
    #expect(VerificationStatus.trainSummaryLine(try train(3, "running"), language: .english).hasPrefix("Batch: 3 tasks · "))
    let states = ["collecting", "pre_check", "running", "flake_check", "isolating", "base_health_check", "recombining", "infra_requeue", "verified", "awaiting_install", "awaiting_restart", "post_restart_soak",
                  "publishing", "published", "failed", "base_broken", "reverted", "escalated", "cancelled", "teleporting"]
    for state in states {
        let (ru, en) = (VerificationStatus.trainStateTitle(state, language: .russian), VerificationStatus.trainStateTitle(state, language: .english))
        #expect(!ru.isEmpty && !en.isEmpty && ru != en, "\(state)")
    }
    for status in ["batch_conflict", "base_broken", "stale", "reverted", "escalated", "legacy_build_running", "levitating"] {
        #expect(VerificationStatus.title(status, language: .russian) != VerificationStatus.title(status, language: .english), "\(status)")
    }
}

@Test func aSlotThatWaitsForTheRestartExpiresOnlyAtTheCap() throws {
    func slot(_ stage: String, paused: String) throws -> VerificationStatus.ReleaseSlot {
        try JSONDecoder().decode(VerificationStatus.ReleaseSlot.self, from: Data(#"{"slot_id":"s","generation":1,"holder_title":"T","stage":"\#(stage)","acquired_at":0,"stage_updated_at":1000,"expires_at":1900,"restart_paused_at":\#(paused)}"#.utf8))
    }
    let waiting = try slot("awaiting_restart", paused: "1000"), cap = 1000 + 45 * 60.0
    #expect(!waiting.isExpired(at: Date(timeIntervalSince1970: cap - 1)) && waiting.isExpired(at: Date(timeIntervalSince1970: cap)))
    #expect(waiting.remainingSeconds(at: Date(timeIntervalSince1970: 1900)) == 30 * 60)
    for other in [try slot("awaiting_restart", paused: "null"), try slot("publishing", paused: "1000")] {
        #expect(other.isExpired(at: Date(timeIntervalSince1970: 1900)))
    }
    #expect(VerificationStatus.title("stale_restart_wait", language: .english) == "The restart did not come in time, submit it again")
    #expect(VerificationStatus.title("stale_restart_wait", language: .russian) == "Не дождалось перезапуска, нужна новая заявка")
}
