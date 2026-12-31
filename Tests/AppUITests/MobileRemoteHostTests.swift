import AgentContract
import Foundation
import Testing
@testable import AppCore
@testable import AppUI

/// `RoleAddOn.ssh` outside the user's own click on the Mac: the web client, project settings and role changes only take it away.
@Suite @MainActor struct MobileRemoteHostTests {
    private let ssh = RoleAddOn.ssh.rawValue, mail = RoleAddOn.mail.rawValue
    private let target = AgentPermissionProfile.SSHTarget(host: "build.example.com", user: "ci", keyName: "id_ed25519")

    /// The working chat "t" as Developer in a project with one target, under a boundary.
    private func withSSHChat(_ body: (WorkspaceModel, Project) async throws -> Void) async throws {
        try await withWorkingChat { model, _, _, project in
            model.coordinatorAutomation.boundaryOverride = { _ in true }
            model.state.projects[0].sshTargets = [target]
            model.state.chats[0].roleID = AgentRoleID.developer
            model.chatID = "t"
            try await body(model, model.state.projects[0])
        }
    }
    private func configure(_ model: WorkspaceModel, _ project: Project, _ change: (inout RemoteChatOptions) -> Void) async throws {
        let settings = try #require(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first?.settings)
        var options = settings.options
        change(&options)
        #expect(try await model.executeRemote(.configure(owner: UUID().uuidString, device: UUID().uuidString, project: project.id.uuidString,
                                                         chat: "t", options: options, expected: settings)) == "submitted")
    }

    @Test func theWebNeverTurnsOnSSHButMayTurnItOff() async throws {
        try await withSSHChat { model, project in
            await #expect(throws: RemoteFailure.self) { try await configure(model, project) { $0.addOns = [ssh] } }
            let new = RemoteCommand.newChat(owner: UUID().uuidString, device: UUID().uuidString, project: project.id.uuidString, text: "SSH",
                                            options: RemoteChatOptions(model: "fixture-model", addOns: [ssh]))
            await #expect(throws: RemoteFailure.self) { try await model.executeRemote(new) }
            #expect(model.state.chats.count == 1 && model.state.chats[0].roleAddOns == nil)

            model.toggleAddOn(.ssh)
            #expect(model.state.chats[0].roleAddOns == [ssh] && model.currentAddOns == [.ssh])
            // A change of another add-on keeps the user's choice.
            try await configure(model, project) { $0.addOns = [mail, ssh] }
            #expect(model.state.chats[0].roleAddOns == [mail, ssh])
            try await configure(model, project) { $0.addOns = [mail] }
            #expect(model.state.chats[0].roleAddOns == [mail])
        }
    }

    @Test func aRemoteRoleWithoutACommandLineTakesSSHOff() async throws {
        try await withSSHChat { model, project in
            model.toggleAddOn(.ssh)
            try await configure(model, project) { $0 = RemoteChatOptions(model: $0.model, role: AgentRoleID.reader) }
            #expect(model.state.chats[0].roleID == AgentRoleID.reader && model.state.chats[0].roleAddOns == [])
        }
    }

    @Test func sshNeedsItsPrerequisitesToTurnOnAndNothingToTurnOff() async throws {
        try await withSSHChat { model, _ in
            for role in [AgentRoleID.reader, AgentRoleID.fullOperator] {
                model.selectRole(role)
                model.toggleAddOn(.ssh)
                #expect(!model.canEnableSSHAddOn && !model.isSSHAddOnOn, "\(role)")
            }
            model.selectRole(AgentRoleID.developer)
            #expect(model.canEnableSSHAddOn)
            model.state.chats[0].handoffParentChatID = "parent"
            model.toggleAddOn(.ssh)
            #expect(!model.canEnableSSHAddOn && !model.isSSHAddOnOn)
            // A stored choice that no longer applies still turns off.
            model.state.chats[0].roleAddOns = [ssh]
            #expect(model.isSSHAddOnOn && model.currentAddOns.isEmpty)
            model.toggleAddOn(.ssh)
            #expect(model.state.chats[0].roleAddOns == [])
        }
    }

    @Test func sshNeedsTheRealBoundary() async throws {
        try await withSSHChat { model, _ in
            model.coordinatorAutomation.boundaryOverride = { _ in false }
            model.toggleAddOn(.ssh)
            #expect(!model.canEnableSSHAddOn && model.state.chats[0].roleAddOns == nil)
        }
    }

    enum Loss: CaseIterable { case role, sandbox, targets, projectRole }
    @Test(arguments: Loss.allCases) func losingAPrerequisiteTakesSSHOffForGood(_ loss: Loss) async throws {
        try await withSSHChat { model, project in
            @MainActor func update(chatRole: String? = nil, sandbox: Bool? = nil, targets: [AgentPermissionProfile.SSHTarget]? = nil) {
                model.updateProjectRoles(project.id, chatRole: chatRole, jobRole: nil, extraRoots: nil, cookieSites: nil,
                                         sandbox: sandbox.map { ($0, [], []) }, sshTargets: targets)
            }
            update(chatRole: AgentRoleID.developer)
            if loss == .projectRole { model.selectRole(nil) }
            model.toggleAddOn(.mail); model.toggleAddOn(.ssh)
            model.chatID = nil
            model.toggleAddOn(.ssh)
            #expect(model.state.chats[0].roleAddOns == [mail, ssh] && model.newChatAddOns[project.id] == [.ssh])

            switch loss {
            case .role:
                model.selectRole(AgentRoleID.reader)
                model.chatID = "t"; model.selectRole(AgentRoleID.reader)
                model.selectRole(AgentRoleID.developer)
                model.chatID = nil; model.selectRole(nil)
            case .sandbox: update(sandbox: false); update(sandbox: true)
            case .targets: update(targets: []); update(targets: [target])
            case .projectRole: update(chatRole: AgentRoleID.reader); update(chatRole: AgentRoleID.developer)
            }
            #expect(model.state.chats[0].roleAddOns == [mail] && model.newChatAddOns[project.id] == [])
        }
    }

    @Test func projectDefaultsNeverHoldSSH() async throws {
        try await withSSHChat { model, project in
            model.updateProjectRoles(project.id, chatRole: nil, jobRole: nil, extraRoots: nil, cookieSites: nil, chatAddOns: [.mail, .ssh],
                                     sshTargets: [target, target, .init(host: "bad host", user: "ci", keyName: "id_ed25519")])
            let saved = model.state.projects[0]
            #expect(saved.chatRoleAddOns == [mail] && saved.sshTargets == [target])
            #expect(saved.grantOrigins?[GrantOrigin.sshTargetKey(target)] == nil, "the target was there before")
            #expect(WorkspaceModel.projectAddOns(saved) == [.mail])
        }
    }
}
