@testable import AppCore
import Foundation
import Testing

@Suite struct DirectConfirmationGateTests {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var date = Date(timeIntervalSince1970: 1_800_000_000)
        var now: Date { lock.withLock { date } }
        func advance(_ seconds: TimeInterval) { lock.withLock { date += seconds } }
    }
    private func refusal<T>(_ result: Result<T, DirectConfirmationRefusal>) -> DirectConfirmationRefusal? {
        if case .failure(let refusal) = result { refusal } else { nil }
    }
    private func refusal<T>(_ result: Result<T, FolderRefusal>) -> FolderRefusal? {
        if case .failure(let refusal) = result { refusal } else { nil }
    }

    @Test(.tags(.critical)) func aTokenWorksOnceForItsSessionActionAndTarget() {
        let gate = DirectConfirmationGate(), session = UUID()
        let token = gate.issue(sessionID: session, action: "add_project", target: "/a").token
        #expect(token.count == 43 && token.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
        #expect(gate.issue(sessionID: session, action: "add_project", target: "/a").token != token)
        func use(_ token: String?, _ origin: DangerousActionOrigin, _ action: String = "add_project", _ target: String = "/a") -> DirectConfirmationRefusal? {
            refusal(gate.consume(token: token, origin: origin, action: action, target: target))
        }
        // The cloud is refused whatever it sends.
        #expect(use(token, .supabase) == .supabaseOrigin && use(nil, .supabase) == .supabaseOrigin)
        #expect(use(nil, .direct(sessionID: session)) == .missingToken && use(" \n", .direct(sessionID: session)) == .missingToken)
        #expect(use("unknown", .direct(sessionID: session)) == .mismatched)
        #expect(use(token, .direct(sessionID: UUID())) == .mismatched)
        #expect(use(token, .direct(sessionID: session), "delete_project") == .mismatched)
        #expect(use(token, .direct(sessionID: session), "add_project", "/b") == .mismatched)
        // None of the refusals used it up.
        #expect(use(token, .direct(sessionID: session)) == nil)
        #expect(use(token, .direct(sessionID: session)) == .reusedToken)
        #expect(use(token, .supabase) == .supabaseOrigin)
    }

    @Test(.tags(.critical)) func aTokenExpiresAndOldOnesAreForgotten() {
        let clock = Clock(), gate = DirectConfirmationGate(now: { clock.now }), session = UUID()
        let last = gate.issue(sessionID: session, action: "a", target: "t"), late = gate.issue(sessionID: session, action: "a", target: "t")
        #expect(last.expiresAt == clock.now.addingTimeInterval(60))
        clock.advance(60)
        #expect(refusal(gate.consume(token: last.token, origin: .direct(sessionID: session), action: "a", target: "t")) == nil)
        clock.advance(0.5)
        #expect(refusal(gate.consume(token: late.token, origin: .direct(sessionID: session), action: "a", target: "t")) == .expiredToken)
        for _ in 0..<256 { _ = gate.issue(sessionID: session, action: "a", target: "t") }
        #expect(refusal(gate.consume(token: last.token, origin: .direct(sessionID: session), action: "a", target: "t")) == .mismatched, "Forgotten, but never valid again")
    }

    @Test func refusalsAreLocalized() {
        for item in DirectConfirmationRefusal.allCases { #expect(item.localizedMessage(language: .russian) != item.localizedMessage(language: .english)) }
        for item in FolderRefusal.allCases { #expect(item.localizedMessage(language: .russian) != item.localizedMessage(language: .english)) }
    }

    // MARK: project access

    @Test(.tags(.critical)) func onlyARoleThatAddsNoRightIsNarrower() {
        let ids = AgentRoleID.order
        var narrower: [String: [String]] = [:]
        for from in ids {
            narrower[from] = ids.filter { ProjectAccessChangePolicy.isStrictlyNarrowerRole(from: AgentRoleCatalog.preset(from), to: AgentRoleCatalog.preset($0)) }
        }
        #expect(narrower == [AgentRoleID.fullOperator: [AgentRoleID.reader, AgentRoleID.editor, AgentRoleID.developer, AgentRoleID.routineOperator],
                             AgentRoleID.developer: [AgentRoleID.editor], AgentRoleID.editor: [], AgentRoleID.reader: [], AgentRoleID.routineOperator: []])
        var custom = AgentRoleCatalog.preset(AgentRoleID.editor)
        custom.builtin = false
        #expect(!ProjectAccessChangePolicy.isStrictlyNarrowerRole(from: AgentRoleCatalog.preset(AgentRoleID.fullOperator), to: custom))
        custom.id = "own"
        #expect(!ProjectAccessChangePolicy.isStrictlyNarrowerRole(from: custom, to: AgentRoleCatalog.preset(AgentRoleID.reader)))
    }

    @Test(.tags(.critical)) func everyDimensionCanMakeARoleWider() {
        let base = AgentRoleCatalog.preset(AgentRoleID.developer)
        func isNarrower(from change: (inout AgentRole) -> Void = { _ in }, to widen: (inout AgentRole) -> Void) -> Bool {
            var old = base, new = base
            old.profile.filesystem = .readOnly; old.profile.network = false; old.profile.webSearch = false; old.profile.shell = .off
            old.profile.projectWrites = .ask; old.profile.browser = .off; old.profile.connectors = .off; old.profile.cookieImport = .none
            old.profile.approvals = .blocked; old.profile.developmentEnvFiles = nil; old.profile.subagentRole = nil; old.acceptsExtraRoots = false
            change(&old)
            new.id = AgentRoleID.editor; new.profile = old.profile; new.acceptsExtraRoots = old.acceptsExtraRoots
            widen(&new)
            return ProjectAccessChangePolicy.isStrictlyNarrowerRole(from: old, to: new)
        }
        #expect(isNarrower { _ in })
        let widenings: [(String, (inout AgentRole) -> Void)] = [
            ("filesystem", { $0.profile.filesystem = .project(extraRoots: []) }), ("extra roots", { $0.acceptsExtraRoots = true }),
            ("network", { $0.profile.network = true }), ("web search", { $0.profile.webSearch = true }), ("shell", { $0.profile.shell = .sandboxed }),
            ("writes", { $0.profile.projectWrites = .silent }), ("browser", { $0.profile.browser = .app }), ("connectors", { $0.profile.connectors = .read }),
            ("cookies", { $0.profile.cookieImport = .sites(["a.com"]) }), ("approvals", { $0.profile.approvals = .ask }), ("audit", { $0.profile.audit = true }),
            (".env", { $0.profile.developmentEnvFiles = true }), ("scratch", { $0.profile.scratch = "research" }), ("subagents", { $0.profile.subagentRole = "reader" })
        ]
        for (name, widen) in widenings { #expect(!isNarrower(to: widen), "\(name)") }
        #expect(!isNarrower(from: { $0.profile.shell = .on }, to: { $0.profile.commandInspection = .init() }))
        #expect(!isNarrower(from: { $0.profile.cookieImport = .sites(["a.com"]) }, to: { $0.profile.cookieImport = .sites(["a.com", "b.com"]) }))
    }

    @Test func aProjectTargetHasOneText() {
        let target = DirectProjectActionTarget(project: "P", path: "/a/b", writable: true)
        #expect(target.target == #"{"path":"/a/b","project":"P","writable":true}"#)
        #expect(DirectProjectActionTarget(#"{ "writable": true, "project": "P", "path": "\/a\/b" }"#) == target)
        #expect(DirectProjectActionTarget("P") == nil && DirectProjectActionTarget(#"{"path":"/a"}"#) == nil)
    }

    @Test(.tags(.critical)) func aManualLiveCheckIsConfirmedOnceAndOnlyDirectly() {
        let target = DirectConfirmManualLiveTarget(kind: .installedUnpublished, confirmDigest: "d")
        #expect(target.target == #"{"confirmDigest":"d","kind":"installed_unpublished"}"#)
        #expect(DirectConfirmManualLiveTarget(#"{ "kind": "installed_unpublished", "confirmDigest": "d" }"#) == target)
        #expect(DirectConfirmManualLiveTarget(#"{"kind":"other","confirmDigest":"d"}"#) == nil && DirectConfirmManualLiveTarget(#"{"kind":"awaiting_manual_live","confirmDigest":"d"}"#) == nil)

        let gate = DirectConfirmationGate(), session = UUID(), action = DirectDangerousAction.confirmManualLive.rawValue
        let token = gate.issue(sessionID: session, action: action, target: target.target).token
        func use(_ origin: DangerousActionOrigin, _ target: DirectConfirmManualLiveTarget) -> DirectConfirmationRefusal? {
            refusal(gate.consume(token: token, origin: origin, action: action, target: target.target))
        }
        #expect(use(.supabase, target) == .supabaseOrigin)
        #expect(use(.direct(sessionID: session), .init(kind: .installedUnpublished, confirmDigest: "other")) == .mismatched)
        #expect(use(.direct(sessionID: session), .init(kind: .installedUnpublished, confirmDigest: "e")) == .mismatched)
        #expect(use(.direct(sessionID: session), target) == nil)
        #expect(use(.direct(sessionID: session), target) == .reusedToken)
    }

    @Test(.tags(.critical)) func aSettingsRequestIsConfirmedOnceAndOnlyDirectly() {
        let target = DirectSettingsProposalTarget(chat: "c", handle: "H", digest: "d")
        #expect(target.target == #"{"chat":"c","digest":"d","handle":"H"}"#)
        #expect(DirectSettingsProposalTarget(#"{ "handle": "H", "digest": "d", "chat": "c" }"#) == target)
        #expect(DirectSettingsProposalTarget("H") == nil && DirectSettingsProposalTarget(#"{"chat":"c","handle":"H"}"#) == nil)

        let gate = DirectConfirmationGate(), session = UUID(), action = DirectDangerousAction.applySettingsProposal.rawValue
        #expect(action == "apply_settings_proposal")
        let token = gate.issue(sessionID: session, action: action, target: target.target).token
        func use(_ origin: DangerousActionOrigin, _ target: DirectSettingsProposalTarget) -> DirectConfirmationRefusal? {
            refusal(gate.consume(token: token, origin: origin, action: action, target: target.target))
        }
        #expect(use(.supabase, target) == .supabaseOrigin)
        #expect(use(.direct(sessionID: UUID()), target) == .mismatched)
        #expect(use(.direct(sessionID: session), .init(chat: "c", handle: "H", digest: "other")) == .mismatched)
        #expect(use(.direct(sessionID: session), .init(chat: "c", handle: "other", digest: "d")) == .mismatched)
        #expect(use(.direct(sessionID: session), .init(chat: "other", handle: "H", digest: "d")) == .mismatched)
        #expect(use(.direct(sessionID: session), target) == nil)
        #expect(use(.direct(sessionID: session), target) == .reusedToken)
    }

    @Test func assistantTargetsHaveOneText() {
        #expect(DirectAssistantModeTarget(mode: "shadow").target == #"{"mode":"shadow"}"#)
        let live = DirectAssistantModeTarget(mode: "live", earlyLive: true)
        #expect(live.target == #"{"earlyLive":true,"mode":"live"}"# && DirectAssistantModeTarget(#"{ "mode": "live", "earlyLive": true }"#) == live)
        #expect(DirectAssistantModeTarget("live") == nil && DirectAssistantModeTarget(#"{"earlyLive":true}"#) == nil)
        let redo = DirectAssistantRedoTarget(decisionID: "I", expectedDigest: "d", feedback: "a/b")
        #expect(redo.target == #"{"decisionID":"I","expectedDigest":"d","feedback":"a/b"}"# && DirectAssistantRedoTarget(redo.target) == redo)
        #expect(DirectAssistantRedoTarget(#"{"decisionID":"I","expectedDigest":"d"}"#) == nil)
    }

    @Test(.tags(.critical)) func assistantActionsAreConfirmedOnceAndOnlyDirectly() {
        func project(_ value: String) -> String { DirectProjectActionTarget(project: "P", value: value).target }
        func redo(_ digest: String, _ feedback: String) -> String { DirectAssistantRedoTarget(decisionID: "I", expectedDigest: digest, feedback: feedback).target }
        // The confirmed target, and others that the same token must not open.
        let cases: [(DirectDangerousAction, String, [String])] = [
            (.setAssistantMode, DirectAssistantModeTarget(mode: "live").target, [DirectAssistantModeTarget(mode: "live", earlyLive: true).target, DirectAssistantModeTarget(mode: "shadow").target]),
            (.setOfflineBacklogWorker, project("false"), [project("true"), DirectProjectActionTarget(project: "Q", value: "false").target]),
            (.assistantRedoDecision, redo("d", "f"), [redo("e", "f"), redo("d", "g")]),
            (.runNeedsNetworkStandard, project("run"), [project("other")])
        ]
        for (action, target, others) in cases {
            let gate = DirectConfirmationGate(), session = UUID(), token = gate.issue(sessionID: session, action: action.rawValue, target: target).token
            func use(_ origin: DangerousActionOrigin, _ target: String, _ name: String? = nil, token used: String? = nil) -> DirectConfirmationRefusal? {
                refusal(gate.consume(token: used ?? token, origin: origin, action: name ?? action.rawValue, target: target))
            }
            #expect(use(.supabase, target) == .supabaseOrigin, "\(action)")
            #expect(use(.direct(sessionID: UUID()), target) == .mismatched, "\(action)")
            #expect(use(.direct(sessionID: session), target, DirectDangerousAction.addProject.rawValue) == .mismatched, "\(action)")
            for other in others { #expect(use(.direct(sessionID: session), other) == .mismatched, "\(action) \(other)") }
            #expect(use(.direct(sessionID: session), target) == nil, "\(action)")
            #expect(use(.direct(sessionID: session), target) == .reusedToken, "\(action)")
        }
    }

    // MARK: folders

    /// In `/tmp`, because the usual temporary folder is inside `/var`, which is protected.
    private struct Home {
        let url = URL(fileURLWithPath: "/tmp/direct-gate-" + UUID().uuidString)
        var data: String { url.path + "/Library/Application Support/Data" }
        var sandbox: String { url.path + "/Library/Application Support/Data-sandbox" }
        init() throws {
            for folder in ["Work/app/src", "Work/.hidden", "Library/Application Support/Data/claude", "Library/Application Support/Data-sandbox/state", "Library/Keychains",
                           ".ssh/keys", ".aws", ".gnupg", ".config/gh", ".kube", ".docker", ".claude/projects", ".codex", ".gemini"] {
                try FileManager.default.createDirectory(at: url.appendingPathComponent(folder), withIntermediateDirectories: true)
            }
            try Data("secret".utf8).write(to: url.appendingPathComponent("Work/file.txt"))
            for (link, target) in ["Work/keys": ".ssh", "Work/linked": "Work/app"] {
                try FileManager.default.createSymbolicLink(at: url.appendingPathComponent(link), withDestinationURL: url.appendingPathComponent(target))
            }
        }
        func validate(_ path: String, exists: Bool = true) -> Result<String, FolderRefusal> {
            ProtectedFolderPolicy.validateProjectFolder(path, home: url, dataRoots: [data], sandboxRoot: sandbox, requireExistingDirectory: exists)
        }
        func list(_ path: String?, projects: Set<String> = [], allowProjects: Bool = false) -> Result<DirectFolderListResponse, FolderRefusal> {
            ProtectedFolderPolicy.listSubdirectories(at: path, existingProjectPaths: projects, allowExistingProjects: allowProjects, home: url, dataRoots: [data], sandboxRoot: sandbox)
        }
        func canBrowse(_ path: String) -> Bool { ProtectedFolderPolicy.canBrowseDirectory(path, home: url, dataRoots: [data], sandboxRoot: sandbox) }
        func remove() { try? FileManager.default.removeItem(at: url) }
    }

    @Test(.tags(.critical)) func protectedFoldersCannotBecomeProjects() throws {
        let home = try Home()
        defer { home.remove() }
        let inside = [home.data, home.data + "/claude", home.sandbox, home.sandbox + "/state"]
            + ["/.ssh", "/.ssh/keys", "/.SSH", "/.aws", "/.gnupg", "/.config/gh", "/.kube", "/.docker", "/Library/Keychains", "/.claude", "/.claude/projects", "/.codex", "/.gemini",
               "/Work/keys", "/Work/keys/keys", "/Work/../.ssh"].map { home.url.path + $0 }
            + ["/", "/System", "/System/Library", "/Library", "/etc", "/private/etc", "/usr", "/usr/local", "/bin", "/sbin", "/var", "/private/var/log", "/dev", "/Volumes", "/private"]
        for path in inside {
            #expect(refusal(home.validate(path)) == .protected, "\(path)")
            #expect(!home.canBrowse(path), "\(path)")
            #expect(refusal(home.list(path)) == .protected, "\(path)")
        }
        for path in ["~", home.url.path, home.url.path + "/", "/tmp"] {
            #expect(refusal(home.validate(path)) == .home, "\(path)")
            #expect(home.canBrowse(path), "\(path)")
        }
        // A project there would contain protected folders.
        for path in ["~/Library", "~/Library/Application Support", "~/.config"] { #expect(refusal(home.validate(path)) == .protected, "\(path)") }
        #expect(FolderRefusal.home.errorCode == "protected_folder" && FolderRefusal.protected.errorCode == "protected_folder")
    }

    @Test func ordinaryFoldersAreResolvedAndMustExist() throws {
        let home = try Home()
        defer { home.remove() }
        let app = home.url.path + "/Work/app"
        for path in ["~/Work/app", app, app + "/", home.url.path + "/Work/linked", home.url.path + "/work/APP", "/private" + app] {
            #expect(try home.validate(path).get() == app, "\(path)")
        }
        #expect(refusal(home.validate("~/Work/file.txt")) == .notDirectory)
        #expect(refusal(home.validate("~/Work/missing")) == .notFound)
        #expect(try home.validate("~/Work/missing", exists: false).get() == home.url.path + "/Work/missing")
        for path in ["", "Work/app", "../app", "/tmp/a\nb", "/tmp/a\0b"] { #expect(refusal(home.validate(path)) == .invalidPath, "\(path)") }
    }

    @Test(.tags(.critical)) func aListingHasOnlyOpenFolders() throws {
        let home = try Home()
        defer { home.remove() }
        for name in ["beta", "Alpha"] { try FileManager.default.createDirectory(at: home.url.appendingPathComponent("Work/" + name), withIntermediateDirectories: true) }
        let app = home.url.path + "/Work/app"
        let work = try home.list("~/Work", projects: [app]).get()
        #expect(work.entries.map(\.name) == ["Alpha", "app", "beta", "linked"])
        #expect(work.entries.map(\.canSelect) == [true, false, true, false] && work.entries.map(\.isAlreadyProject) == [false, true, false, true])
        #expect(work.entries.last?.path == app, "A link shows where it leads")
        #expect(work.canSelectCurrent && work.currentRefusalReason == nil && work.parentPath == home.url.path && work.homePath == home.url.path)
        let text = String(decoding: try DirectRemoteProtocol.encoder().encode(work), as: UTF8.self)
        for word in ["file.txt", "secret", "keys", ".hidden"] { #expect(!text.contains(word), "\(word)") }

        let top = try home.list(nil).get()
        #expect(top.path == home.url.path && !top.canSelectCurrent && top.currentRefusalReason != nil)
        #expect(top.entries.map(\.name) == ["Library", "Work"] && top.entries.map(\.canSelect) == [false, true])
        #expect(try home.list("~/Library").get().entries.map(\.name) == ["Application Support"])
        #expect(try home.list("~/Library/Application Support").get().entries.isEmpty)
        let project = try home.list(app, projects: [app]).get()
        #expect(!project.canSelectCurrent && project.currentRefusalReason == ProtectedFolderPolicy.alreadyProjectMessage())
        let forFolder = try home.list("~/Work", projects: [app], allowProjects: true).get()
        #expect(forFolder.entries.allSatisfy(\.canSelect) && forFolder.entries.map(\.isAlreadyProject) == [false, true, false, true])
        #expect(try home.list(app, projects: [app], allowProjects: true).get().canSelectCurrent)
        #expect(try home.list(nil, allowProjects: true).get().entries.map(\.canSelect) == [false, true], "The other rules stay")
        #expect(try !home.list(nil, allowProjects: true).get().canSelectCurrent && refusal(home.list("~/.ssh", allowProjects: true)) == .protected)
        #expect(refusal(home.list("~/Work/file.txt")) == .notDirectory && refusal(home.list("~/none")) == .notFound)
        #expect(try home.list("/tmp").get().parentPath == nil, "The disk root is not listed")
    }
}
