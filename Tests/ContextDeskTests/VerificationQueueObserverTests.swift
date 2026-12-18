import Darwin
import Foundation
import Testing
import ContextCore
@testable import ContextDesk

private func decodeStatus(_ json: String) throws -> VerificationStatus {
    try VerificationStatus.decode(Data(json.utf8))
}

@Test func verificationPolicyWakesFirstValidSameProjectChatOnce() throws {
    let entry1 = "11111111-1111-1111-1111-111111111111"
    let entry2 = "22222222-2222-2222-2222-222222222222"
    let status = try decodeStatus("""
    {
      "schemaVersion": 1,
      "tasks": [],
      "slot_generation": 2,
      "release_slot": null,
      "waitlist": [
        {"id": "\(entry1)", "kind": "live", "requester": {"claudeSession": "archived"}, "title": "Archived", "queued_at": 10, "attempts": 0, "status": "waiting"},
        {"id": "\(entry2)", "kind": "live", "requester": {"antigravityConversation": "live-2"}, "title": "Live 2", "queued_at": 20, "attempts": 0, "status": "waiting"}
      ]
    }
    """)
    let decision1 = VerificationQueuePolicy.evaluate(
        projectID: "proj-1",
        status: status,
        hostState: VerificationHostProjectState(),
        now: 1000,
        restartRequested: false,
        executorLocked: false,
        buildingFreeSince: nil,
        resolveChat: { req in
            req["antigravityConversation"] == "live-2" ? (chatID: "chat-2", isBusy: false, isAvailable: true) : nil
        },
        hasQueuedLocalID: { _ in false }
    )
    #expect(decision1.wakes.count == 1)
    #expect(decision1.wakes.first?.chatID == "chat-2")
    #expect(decision1.wakes.first?.entryID == entry2)
    #expect(decision1.updatedState.removedWaitlistIds == [entry1])
    #expect(decision1.updatedState.reservedWaitlist?.entry_id == entry2)

    // Evaluating again within claim window does not double-wake.
    let decision2 = VerificationQueuePolicy.evaluate(
        projectID: "proj-1",
        status: status,
        hostState: decision1.updatedState,
        now: 1030,
        restartRequested: false,
        executorLocked: false,
        buildingFreeSince: nil,
        resolveChat: { req in
            req["antigravityConversation"] == "live-2" ? (chatID: "chat-2", isBusy: false, isAvailable: true) : nil
        },
        hasQueuedLocalID: { _ in false }
    )
    #expect(decision2.wakes.isEmpty)
}

@Test func verificationPolicyBlocksWakesWhenRestartPending() throws {
    let entry1 = "11111111-1111-1111-1111-111111111111"
    let status = try decodeStatus("""
    {
      "schemaVersion": 1,
      "tasks": [],
      "slot_generation": 2,
      "release_slot": null,
      "waitlist": [
        {"id": "\(entry1)", "kind": "live", "requester": {"antigravityConversation": "live-1"}, "title": "Live 1", "queued_at": 10, "attempts": 0, "status": "waiting"}
      ]
    }
    """)
    let decision = VerificationQueuePolicy.evaluate(
        projectID: "proj-1",
        status: status,
        hostState: VerificationHostProjectState(),
        now: 1000,
        restartRequested: true,
        executorLocked: false,
        buildingFreeSince: nil,
        resolveChat: { _ in (chatID: "chat-1", isBusy: false, isAvailable: true) },
        hasQueuedLocalID: { _ in false }
    )
    #expect(decision.wakes.isEmpty)
}

@Test func verificationPolicyDemotesUnresponsiveHeadAndAdvancesToNext() throws {
    let entry1 = "11111111-1111-1111-1111-111111111111"
    let entry2 = "22222222-2222-2222-2222-222222222222"
    let status = try decodeStatus("""
    {
      "schemaVersion": 1,
      "tasks": [],
      "slot_generation": 3,
      "release_slot": null,
      "waitlist": [
        {"id": "\(entry1)", "kind": "live", "requester": {"antigravityConversation": "c1"}, "title": "C1", "queued_at": 10, "attempts": 0, "status": "waiting"},
        {"id": "\(entry2)", "kind": "live", "requester": {"antigravityConversation": "c2"}, "title": "C2", "queued_at": 20, "attempts": 0, "status": "waiting"}
      ]
    }
    """)
    let resolve: ([String: String]) -> (chatID: String, isBusy: Bool, isAvailable: Bool)? = { req in
        if req["antigravityConversation"] == "c1" { return ("chat-1", true, true) }
        if req["antigravityConversation"] == "c2" { return ("chat-2", false, true) }
        return nil
    }
    let d1 = VerificationQueuePolicy.evaluate(
        projectID: "proj-1", status: status, hostState: VerificationHostProjectState(),
        now: 1000, restartRequested: false, executorLocked: false, buildingFreeSince: nil,
        resolveChat: resolve, hasQueuedLocalID: { _ in false }
    )
    #expect(d1.wakes.map(\.chatID) == ["chat-1"])

    // Busy head gets up to 5 minutes; at +4 min it still holds the line.
    let d2 = VerificationQueuePolicy.evaluate(
        projectID: "proj-1", status: status, hostState: d1.updatedState,
        now: 1000 + 4 * 60, restartRequested: false, executorLocked: false, buildingFreeSince: nil,
        resolveChat: resolve, hasQueuedLocalID: { _ in false }
    )
    #expect(d2.wakes.isEmpty)

    // At +5 min busy head is demoted and chat-2 is woken.
    let d3 = VerificationQueuePolicy.evaluate(
        projectID: "proj-1", status: status, hostState: d2.updatedState,
        now: 1000 + 5 * 60 + 1, restartRequested: false, executorLocked: false, buildingFreeSince: nil,
        resolveChat: resolve, hasQueuedLocalID: { _ in false }
    )
    #expect(d3.updatedState.demotedWaitlistIds.contains(where: { $0.id == entry1 && $0.generation == 3 }))
    #expect(d3.wakes.map(\.chatID) == ["chat-2"])
}

@Test func verificationPolicyDetectsCrashedBuildingExecutorAndWakesNext() throws {
    let slotID = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
    let entry1 = "11111111-1111-1111-1111-111111111111"
    let status = try decodeStatus("""
    {
      "schemaVersion": 1,
      "tasks": [],
      "slot_generation": 5,
      "release_slot": {
        "slot_id": "\(slotID)",
        "generation": 5,
        "holder_requester": {"antigravityConversation": "dead"},
        "holder_title": "Crashed",
        "batch_id": "b1",
        "reserved_entry_id": null,
        "stage": "building",
        "acquired_at": 900,
        "stage_updated_at": 900,
        "expires_at": null,
        "expired": false
      },
      "waitlist": [
        {"id": "\(entry1)", "kind": "live", "requester": {"antigravityConversation": "next"}, "title": "Next", "queued_at": 950, "attempts": 0, "status": "waiting"}
      ]
    }
    """)
    let d1 = VerificationQueuePolicy.evaluate(
        projectID: "proj-1", status: status, hostState: VerificationHostProjectState(),
        now: 1015, restartRequested: false, executorLocked: false, buildingFreeSince: 1000,
        resolveChat: { req in req["antigravityConversation"] == "next" ? ("chat-next", false, true) : nil },
        hasQueuedLocalID: { _ in false }
    )
    #expect(d1.updatedState.forceReleasedSlots.contains(where: { $0.slot_id == slotID && $0.reason == "crashed_executor" }))
    #expect(d1.wakes.map(\.chatID) == ["chat-next"])
}

@Test func verificationQueueIOProbesExecutorLockAccurately() throws {
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent("verif-io-\(UUID().uuidString)")
    let dir = temp.appendingPathComponent(".build/verification", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temp) }
    let lockURL = dir.appendingPathComponent("executor.lock")
    FileManager.default.createFile(atPath: lockURL.path, contents: Data())

    #expect(VerificationQueueIO.probeExecutorLocked(projectPath: temp.path) == false)
    let fd = open(lockURL.path, O_RDWR)
    #expect(fd >= 0)
    #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
    #expect(VerificationQueueIO.probeExecutorLocked(projectPath: temp.path) == true)
    _ = flock(fd, LOCK_UN)
    close(fd)
    #expect(VerificationQueueIO.probeExecutorLocked(projectPath: temp.path) == false)
}
