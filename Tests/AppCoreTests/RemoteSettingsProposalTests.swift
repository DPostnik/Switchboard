import Foundation
import Testing
import AgentContract
@testable import AppCore

private func remoteProposalFixture() -> (SavedState, SettingsProposal) {
    var state = SavedState()
    var project = Project(path: "/Users/fixture/app")
    project.accessPresets = []
    state.projects = [project]
    state.chats = [Chat(id: "origin", projectID: project.id, title: "Work", model: "fixture")]
    var change = SettingsProposal.Change(project: project.path)
    change.addPresets = ["swift"]
    return (state, SettingsProposal(chat: "origin", reason: "Build", changes: [change]))
}

@Test func settingsRequestsRequirePublishedExactContentAndSingleUse() throws {
    let (state, proposal) = remoteProposalFixture()
    let review = SettingsProposalReview(id: "request.json", proposal: proposal, state: state)
    var requests = RemoteSettingsProposals()
    requests.refresh([review], state: state)
    let shared: Set<String> = [state.projects[0].id.uuidString]
    #expect(requests.approvals(chat: "other", sharedProjects: shared).isEmpty)
    #expect(requests.approvals(chat: "origin", sharedProjects: []).isEmpty)
    let card = try #require(requests.approvals(chat: "origin", sharedProjects: shared).first)
    #expect(card.projectSettings == true && card.canAllow)
    requests.refresh([review], state: state)
    #expect(requests.approvals(chat: "origin", sharedProjects: shared).first?.id == card.id)
    #expect(requests.take(handle: card.id, chat: "other", allow: true, sharedProjects: shared, allowBoundary: true) == nil)
    #expect(requests.take(handle: card.id, chat: "origin", allow: true, sharedProjects: [], allowBoundary: true) == nil)
    #expect(requests.take(handle: card.id, chat: "origin", allow: true, sharedProjects: shared, allowBoundary: true) == review)
    #expect(requests.take(handle: card.id, chat: "origin", allow: true, sharedProjects: shared, allowBoundary: true) == nil)
}

@Test func settingsRequestsExpireAfterFileOrProjectChangesAndRestart() throws {
    var (state, proposal) = remoteProposalFixture()
    let shared: Set<String> = [state.projects[0].id.uuidString]
    var requests = RemoteSettingsProposals()
    func review() -> SettingsProposalReview { .init(id: "same.json", proposal: proposal, state: state) }
    requests.refresh([review()], state: state)
    let first = try #require(requests.approvals(chat: "origin", sharedProjects: shared).first)
    proposal.changes[0].addPresets = ["apple-signing"]
    requests.refresh([review()], state: state)
    #expect(requests.take(handle: first.id, chat: "origin", allow: true, sharedProjects: shared, allowBoundary: true) == nil)
    let second = try #require(requests.approvals(chat: "origin", sharedProjects: shared).first)
    state.projects[0].extraRoots = [.init(path: "/tmp/other", writable: false)]
    requests.refresh([review()], state: state)
    #expect(requests.take(handle: second.id, chat: "origin", allow: false, sharedProjects: shared) == nil)
    let third = try #require(requests.approvals(chat: "origin", sharedProjects: shared).first)
    var restarted = RemoteSettingsProposals()
    restarted.refresh([review()], state: state)
    #expect(restarted.take(handle: third.id, chat: "origin", allow: true, sharedProjects: shared, allowBoundary: true) == nil)
    requests.refresh([], state: state)
    #expect(requests.take(handle: third.id, chat: "origin", allow: true, sharedProjects: shared, allowBoundary: true) == nil)
}

@Test func settingsRequestsNeverPublishHiddenProjectsOrApproveIncompleteDetails() throws {
    var (state, proposal) = remoteProposalFixture()
    let shared: Set<String> = [state.projects[0].id.uuidString]
    let hidden = Project(path: "/Users/fixture/private")
    state.projects.append(hidden)
    var change = SettingsProposal.Change(project: hidden.path); change.sandbox = false
    proposal.changes.append(change)
    var requests = RemoteSettingsProposals()
    requests.refresh([.init(id: "multi.json", proposal: proposal, state: state)], state: state)
    #expect(requests.approvals(chat: "origin", sharedProjects: shared).isEmpty)
    proposal.changes.removeLast()
    proposal.changes[0].addPresets = ["swift", "unknown"]
    requests.refresh([.init(id: "partial.json", proposal: proposal, state: state)], state: state)
    let partial = try #require(requests.approvals(chat: "origin", sharedProjects: shared).first)
    #expect(!partial.canAllow)
    #expect(requests.take(handle: partial.id, chat: "origin", allow: true, sharedProjects: shared, allowBoundary: true) == nil)
    #expect(requests.take(handle: partial.id, chat: "origin", allow: false, sharedProjects: shared) != nil)
    proposal.changes[0].addPresets = ["swift"]
    proposal.changes[0].addCommands = (0..<200).map { "echo \($0) " + String(repeating: "x", count: 180) }
    requests.refresh([.init(id: "long.json", proposal: proposal, state: state)], state: state)
    let long = try #require(requests.approvals(chat: "origin", sharedProjects: shared).first)
    #expect(!long.canAllow && long.details.count == RemoteApproval.detailsLimit)
    #expect(requests.take(handle: long.id, chat: "origin", allow: true, sharedProjects: shared, allowBoundary: true) == nil)
}

@Test func settingsRequestCopyStatesPersistentScopeInBothLanguagesAndKeepsOldProtocol() throws {
    let (state, proposal) = remoteProposalFixture()
    let review = SettingsProposalReview(id: "p.json", proposal: proposal, state: state)
    #expect(review.remoteDetails(language: .russian).contains("постоянное изменение"))
    #expect(review.remoteDetails(language: .english).contains("permanently changes"))
    #expect(review.remoteDetails(language: .english).contains("+ Access set: swift"))
    let old = try JSONDecoder().decode(RemoteApproval.self, from: Data(#"{"id":"old","details":"command","canAllow":true}"#.utf8))
    #expect(old.projectSettings == nil && old.canAllow)
}

@Test func mobileSettingsReviewIncludesKeychainSecretsAndRemovalsInBothLanguages() {
    var (state, proposal) = remoteProposalFixture()
    state.projects[0].keychainItems = [.init(service: "old-service", account: "old-account")]
    proposal.changes[0].addKeychainItems = [.init(service: "new-service", account: "new-account")]
    proposal.changes[0].removeKeychainItems = [.init(service: "old-service", account: "old-account")]
    let review = SettingsProposalReview(id: "keys.json", proposal: proposal, state: state)
    for language in [AppLanguage.russian, .english] {
        let details = review.remoteDetails(language: language)
        #expect(details.contains(KeychainItemRule.addLine(.init(service: "new-service", account: "new-account"), language: language)))
        #expect(details.contains(KeychainItemRule.removeLine(.init(service: "old-service", account: "old-account"), language: language)))
    }
}

@Test func mobileSettingsHandlesExpireWhenBoundaryReviewChanges() throws {
    let (state, proposal) = remoteProposalFixture()
    let review = SettingsProposalReview(id: "commands.json", proposal: proposal, state: state)
    let shared: Set<String> = [state.projects[0].id.uuidString]
    var requests = RemoteSettingsProposals()
    requests.refresh([review], state: state)
    let first = try #require(requests.approvals(chat: "origin", sharedProjects: shared).first)
    let note = SettingsProposalBoundaryNote(projectID: state.projects[0].id, command: "fixture", provider: "Codex", effect: .noExtraAccess(set: nil))
    requests.refresh([review], state: state, boundaryNotes: { _ in [note] })
    #expect(requests.take(handle: first.id, chat: "origin", allow: true, sharedProjects: shared, allowBoundary: true) == nil)
    let updated = try #require(requests.approvals(chat: "origin", sharedProjects: shared).first)
    #expect(updated.details.contains(note.text()))
}

@Test func mobileSettingsDecisionMatchesDatabaseUUIDCasingAndConsumesOnce() throws {
    let (state, proposal) = remoteProposalFixture()
    let review = SettingsProposalReview(id: "uuid.json", proposal: proposal, state: state)
    let shared: Set<String> = [state.projects[0].id.uuidString]
    for allow in [true, false] {
        var requests = RemoteSettingsProposals()
        requests.refresh([review], state: state)
        let card = try #require(requests.approvals(chat: "origin", sharedProjects: shared).first)
        // PostgreSQL uuid output uses lower-case hex, while Foundation uuidString uses upper-case.
        let databaseHandle = card.id.lowercased()
        #expect(requests.take(handle: "invalid", chat: "origin", allow: allow, sharedProjects: shared, allowBoundary: true) == nil)
        #expect(requests.take(handle: databaseHandle, chat: "origin", allow: allow, sharedProjects: shared, allowBoundary: true) == review)
        #expect(requests.take(handle: card.id.uppercased(), chat: "origin", allow: allow, sharedProjects: shared, allowBoundary: true) == nil)
    }
}

@Test func proposalsByChatMatchesTheRequestingChatOfEachReview() {
    let project = UUID()
    func chat(_ id: String, session: String? = nil) -> Chat {
        var chat = Chat(id: id, projectID: project, title: id, model: "")
        if let session { chat.nativeSession = AgentSessionReference(connection: .appClaude, nativeID: session) }
        return chat
    }
    var archived = chat("archived", session: "shared"); archived.archived = true
    var record = chat("record", session: "run"); record.scheduledRecord = UUID()
    // "shared" is the session of an archived chat, then of "first", then the ID of a later chat.
    let chats = [archived, record, chat("first", session: "shared"), chat("shared", session: "late"), chat("second", session: "shared")]
    let labels: [String?] = ["shared", "first", "late", "second", "archived", "record", "run", "unknown", "", nil, "shared"]
    let reviews = labels.enumerated().map {
        SettingsProposalReview(id: "\($0.offset).json", proposal: .init(chat: $0.element, changes: []), state: SavedState())
    }
    var expected: [String: [SettingsProposalReview]] = [:]
    for review in reviews { if let chat = review.requestingChat(in: chats) { expected[chat.id, default: []].append(review) } }
    let grouped = SettingsProposalReview.proposalsByChat(reviews, in: chats)
    #expect(grouped == expected)
    #expect(grouped["first"]?.map(\.id) == ["0.json", "1.json", "10.json"] && Set(grouped.keys) == ["first", "shared", "second"])
    #expect(SettingsProposalReview.proposalsByChat([], in: chats).isEmpty)
}

@Test func sshTargetsAreAddedOnlyOnTheMacAndRemovedAnywhereWithoutTheKeyName() throws {
    var (state, proposal) = remoteProposalFixture()
    let old = AgentPermissionProfile.SSHTarget(host: "old.example.com", user: "ci", keyName: "secret_old_key")
    let new = AgentPermissionProfile.SSHTarget(host: "new.example.com", user: "ci", keyName: "secret_new_key", port: 2222)
    state.projects[0].sshTargets = [old]
    let shared: Set<String> = [state.projects[0].id.uuidString]
    func card(add: [AgentPermissionProfile.SSHTarget]?, remove: [AgentPermissionProfile.SSHTarget]?) throws -> (SettingsProposalReview, RemoteSettingsProposals, RemoteApproval) {
        proposal.changes[0].addPresets = nil
        proposal.changes[0].addSSHTargets = add; proposal.changes[0].removeSSHTargets = remove
        let review = SettingsProposalReview(id: "ssh.json", proposal: proposal, state: state)
        var requests = RemoteSettingsProposals()
        requests.refresh([review], state: state)
        let approval = try #require(requests.approvals(chat: "origin", sharedProjects: shared).first)
        return (review, requests, approval)
    }
    var (review, requests, approval) = try card(add: [new], remove: [old])
    #expect(approval.canAllow && review.skipped.isEmpty)
    for language in [AppLanguage.russian, .english] {
        let details = review.remoteDetails(language: language)
        #expect(details.contains("ci@new.example.com:2222") && details.contains("ci@old.example.com"))
        #expect(details.contains(SSHTargetRule.remoteExecutionWarning(language: language)))
        #expect(!details.contains("secret_"))
    }
    #expect(requests.take(handle: approval.id, chat: "origin", allow: true, sharedProjects: shared, allowBoundary: true) == review)

    (review, requests, approval) = try card(add: nil, remove: [old])
    #expect(approval.canAllow)
    for language in [AppLanguage.russian, .english] {
        let details = review.remoteDetails(language: language)
        #expect(!details.contains(SSHTargetRule.remoteExecutionWarning(language: language)) && !details.contains("secret_"))
    }
    #expect(requests.take(handle: approval.id, chat: "origin", allow: true, sharedProjects: shared) == review)

    // A refused target names its key nowhere either.
    var otherKey = old; otherKey.keyName = "secret_other_key"
    var badKey = new; badKey.keyName = "secret_bad/key"
    proposal.changes[0].addSSHTargets = [otherKey, badKey]; proposal.changes[0].removeSSHTargets = nil
    review = SettingsProposalReview(id: "ssh.json", proposal: proposal, state: state)
    #expect(review.projects.isEmpty && review.skipped.count == 2 && !review.skipped.joined().contains("secret_"))
}

@Test func appWideRequestsNeedTheSharedProjectOfTheirChatAndExpireWithTheAppSettings() throws {
    var (state, _) = remoteProposalFixture()
    let shared: Set<String> = [state.projects[0].id.uuidString]
    var proposal = SettingsProposal(chat: "origin", changes: [])
    proposal.autonomyEnabled = true
    let review = SettingsProposalReview(id: "app.json", proposal: proposal, state: state, turnProgressAutoSummary: false)
    var requests = RemoteSettingsProposals()
    requests.refresh([review], state: state, turnProgressAutoSummary: false)
    #expect(requests.approvals(chat: "origin", sharedProjects: []).isEmpty)
    let card = try #require(requests.approvals(chat: "origin", sharedProjects: shared).first)
    #expect(card.canAllow)
    #expect(requests.take(handle: card.id, chat: "origin", allow: true, sharedProjects: [], allowBoundary: true) == nil)
    // Same review, another app setting.
    state.codingWorker = .init(enabled: false)
    requests.refresh([review], state: state, turnProgressAutoSummary: false)
    #expect(requests.take(handle: card.id, chat: "origin", allow: true, sharedProjects: shared, allowBoundary: true) == nil)
    let second = try #require(requests.approvals(chat: "origin", sharedProjects: shared).first)
    requests.refresh([review], state: state, turnProgressAutoSummary: true)
    #expect(requests.take(handle: second.id, chat: "origin", allow: true, sharedProjects: shared, allowBoundary: true) == nil)
    let third = try #require(requests.approvals(chat: "origin", sharedProjects: shared).first)
    #expect(requests.take(handle: third.id, chat: "origin", allow: true, sharedProjects: shared, allowBoundary: true) == review)
}

@Test func onlyTheCoordinatorPublishesRequestsForOtherSharedProjects() throws {
    var (state, _) = remoteProposalFixture()
    let other = Project(path: "/Users/fixture/other")
    state.projects.append(other)
    var change = SettingsProposal.Change(project: other.path); change.chatRole = AgentRoleID.developer
    let review = SettingsProposalReview(id: "other.json", proposal: .init(chat: "origin", changes: [change]), state: state)
    let home = state.projects[0].id.uuidString, both: Set<String> = [home, other.id.uuidString]
    var requests = RemoteSettingsProposals()
    requests.refresh([review], state: state)
    #expect(requests.approvals(chat: "origin", sharedProjects: both).isEmpty)
    state.chats[0].coordinator = true
    requests.refresh([review], state: state)
    #expect(requests.approvals(chat: "origin", sharedProjects: [home]).isEmpty)
    #expect(requests.approvals(chat: "origin", sharedProjects: [other.id.uuidString]).isEmpty)
    let card = try #require(requests.approvals(chat: "origin", sharedProjects: both).first)
    #expect(card.canAllow)
    #expect(requests.take(handle: card.id, chat: "origin", allow: true, sharedProjects: both, allowBoundary: true) == review)
}

@Test func remoteDetailsShowNewSettingsBeforeAndAfterInBothLanguages() {
    var (state, proposal) = remoteProposalFixture()
    state.autonomySelfHealingMode = .live
    proposal.autonomySelfHealing = "off"
    proposal.changes[0].autonomyMode = "branchOnly"
    proposal.changes[0].addAllowedDomains = ["example.com"]
    let review = SettingsProposalReview(id: "new.json", proposal: proposal, state: state)
    let english = review.remoteDetails(language: .english), russian = review.remoteDetails(language: .russian)
    #expect(english.contains("App settings, for all projects\n+ App self-healing: diagnosis and repairs → off"))
    #expect(english.contains("! Project autonomy: off → work in separate branches") && english.contains("! Allowed domains: any (network not limited) → example.com"))
    #expect(english.contains("+ Access set: swift") && !english.contains("Access set: Swift"))
    #expect(russian.contains("Настройки приложения, для всех проектов\n+ Самовосстановление приложения: диагностика и исправления → выключено"))
    #expect(russian.contains("! Автономия проекта: выключено → работа в отдельных ветках"))
    proposal.changes = []
    let app = SettingsProposalReview(id: "app.json", proposal: proposal, state: state)
    #expect(app.remoteDetails(language: .english).hasPrefix("App settings change\n") && app.remoteDetails(language: .russian).hasPrefix("Изменение настроек приложения\n"))
}

@Test(.tags(.critical)) func aRequestThatWidensAccessNeedsAConfirmedApprovalAndStaysUntilThen() throws {
    var (state, proposal) = remoteProposalFixture()
    state.projects[0].accessPresets = ["node"]
    let shared: Set<String> = [state.projects[0].id.uuidString]
    func publish(add: [String]?, remove: [String]?) throws -> (SettingsProposalReview, RemoteSettingsProposals, RemoteSettingsProposalPayload) {
        proposal.changes[0].addPresets = add; proposal.changes[0].removePresets = remove
        let review = SettingsProposalReview(id: "risk.json", proposal: proposal, state: state)
        var requests = RemoteSettingsProposals()
        requests.refresh([review], state: state)
        #expect(requests.entry(handle: UUID().uuidString, chat: "origin", sharedProjects: shared) == nil)
        let card = try #require(requests.approvals(chat: "origin", sharedProjects: shared).first), payload = try #require(card.settingsProposal)
        #expect(card.canAllow && card.projectSettings == true && payload.handle == card.id && payload.reason == "Build" && payload.skipped == nil)
        #expect(payload.items == review.diffItems().map(RemoteSettingsProposalItem.init) && payload.digest.count == 64)
        #expect(try JSONDecoder().decode(RemoteApproval.self, from: JSONEncoder().encode(card)) == card)
        return (review, requests, payload)
    }

    var (review, requests, payload) = try publish(add: ["swift"], remove: nil)
    #expect(payload.risk == "boundary" && payload.directRequired)
    #expect(payload.items.map(\.field) == ["presets"] && payload.items[0].scope == "project" && payload.items[0].risk == "boundary")
    #expect(payload.items[0].projectID == state.projects[0].id.uuidString && payload.items[0].projectName == state.projects[0].name)
    func take(_ allow: Bool, boundary: Bool = false, digest: String? = nil) -> SettingsProposalReview? {
        requests.take(handle: payload.handle.lowercased(), chat: "origin", allow: allow, sharedProjects: shared, allowBoundary: boundary, expectedDigest: digest)
    }
    #expect(take(true) == nil && take(true, digest: payload.digest) == nil)
    #expect(take(true, boundary: true, digest: String(repeating: "0", count: 64)) == nil)
    let entry = try #require(requests.entry(handle: payload.handle.lowercased(), chat: "origin", sharedProjects: shared), "Refusals keep the request")
    #expect(entry.review == review && entry.digest == payload.digest && entry.canAllow)
    #expect(requests.entry(handle: payload.handle, chat: "other", sharedProjects: shared) == nil)
    #expect(requests.entry(handle: payload.handle, chat: "origin", sharedProjects: []) == nil)
    #expect(take(true, boundary: true, digest: payload.digest.uppercased()) == review)
    #expect(take(true, boundary: true, digest: payload.digest) == nil && take(false) == nil)

    (review, requests, payload) = try publish(add: ["swift"], remove: nil)
    #expect(take(false) == review)
    (review, requests, payload) = try publish(add: nil, remove: ["node"])
    #expect(payload.risk == "safe" && !payload.directRequired)
    #expect(take(true) == review && take(true) == nil)
    (review, requests, payload) = try publish(add: nil, remove: ["node"])
    #expect(take(false) == review)
    (review, requests, payload) = try publish(add: nil, remove: ["node"])
    #expect(take(true, boundary: true, digest: payload.digest) == review)
}

@Test(.tags(.critical)) func theDigestNamesExactlyTheReviewedRequestWithoutSSHKeyNames() throws {
    var (state, proposal) = remoteProposalFixture()
    let shared: Set<String> = [state.projects[0].id.uuidString]
    state.projects[0].chatModels = ["codex": .init(model: "a"), "claudeCode": .init(model: "b"), "antigravity": .init(model: "c")]
    state.projects[0].sshTargets = [.init(host: "h.example.com", user: "ci", keyName: "secret_one")]
    func payload(notes: [SettingsProposalBoundaryNote] = []) throws -> RemoteSettingsProposalPayload {
        var requests = RemoteSettingsProposals()
        requests.refresh([.init(id: "d.json", proposal: proposal, state: state)], state: state, boundaryNotes: { _ in notes })
        return try #require(requests.approvals(chat: "origin", sharedProjects: shared).first?.settingsProposal)
    }
    let first = try payload()
    #expect(try payload().digest == first.digest && payload().handle != first.handle)
    state.projects[0].sshTargets?[0].keyName = "secret_two"
    #expect(try payload().digest == first.digest)
    var seen: Set = [first.digest]
    func changed(_ digest: String) -> Bool { seen.insert(digest).inserted }
    #expect(try changed(payload(notes: [.init(projectID: state.projects[0].id, command: "x", provider: "Codex", effect: .noExtraAccess(set: nil))]).digest))
    proposal.reason = "Other"
    #expect(try changed(payload().digest))
    proposal.changes[0].addPresets = ["swift", "node"]
    #expect(try changed(payload().digest))
    state.projects[0].extraRoots = [.init(path: "/tmp/other", writable: false)]
    #expect(try changed(payload().digest))
    state.codingWorker = .init(enabled: false)
    #expect(try changed(payload().digest))

    // Skipped parts and a request that is too long block the approval.
    proposal.changes[0].addPresets = ["swift", "unknown"]
    #expect(try payload().skipped?.count == 1)
    proposal.changes[0].addPresets = nil
    proposal.changes[0].addCommands = (0..<200).map { "echo \($0) " + String(repeating: "x", count: 180) }
    let long = try payload()
    #expect(!long.items.isEmpty && long.items.count < 200)
}

@Test func theConfirmationShowsEveryChangeInBothLanguagesWithoutTheKeyName() {
    var (state, proposal) = remoteProposalFixture()
    state.autonomySelfHealingMode = .off
    proposal.autonomySelfHealing = "live"
    proposal.changes[0].addSSHTargets = [.init(host: "new.example.com", user: "ci", keyName: "secret_key")]
    let review = SettingsProposalReview(id: "c.json", proposal: proposal, state: state)
    let note = SettingsProposalBoundaryNote(projectID: state.projects[0].id, command: "fixture", provider: "Codex", effect: .noExtraAccess(set: nil))
    for (language, reason) in [(AppLanguage.russian, "Причина: Build"), (.english, "Reason: Build")] {
        let details = review.confirmationDetails(language: language, boundaryNotes: [note])
        #expect(details.first == reason && details.contains(note.text(language: language)))
        for item in review.diffItems(language: language) { #expect(details.contains("\(item.label): \(item.before) → \(item.after)")) }
        #expect(details.contains(SSHTargetRule.remoteExecutionWarning(language: language)) && !details.joined().contains("secret_"))
        #expect(review.remoteDetails(language: language).contains(review.remoteEffect(language: language)))
    }
}
