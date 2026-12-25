import Foundation
import Testing
import AgentContract
import AppCore
@testable import AppUI

@MainActor @Suite struct RunningBuildMonitorTests {
    /// A project whose `build/Switchboard.app` is the running app, with one chat.
    @MainActor private final class Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("running-build-\(UUID().uuidString)").resolvingSymlinksInPath()
        /// A linked worktree outside the main checkout.
        let worktree = FileManager.default.temporaryDirectory.appendingPathComponent("running-build-worktree-\(UUID().uuidString)").resolvingSymlinksInPath()
        let model: WorkspaceModel
        let chat: Chat
        /// The time that the monitor sees.
        var now = Date()
        var observer: VerificationQueueObserver!
        var bundle: URL { root.appendingPathComponent("build/Switchboard.app") }

        init() async throws {
            for folder in ["Sources", "build/Switchboard.app/Contents/Resources"] {
                try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
            }
            // Known to the app but not connected, so a queued message stays in the queue.
            let home = root.appendingPathComponent("build/claude")
            model = WorkspaceModel(
                agents: [AgentRegistration(profile: AgentIntegrationFactory.claudeProfile,
                                           integration: PlanModelTestAgent(connection: .appClaude, models: [], failConnect: true),
                                           home: home, generationHome: home, generationExecutable: nil)],
                store: AppStore(file: root.appendingPathComponent("build/metadata.sqlite")),
                capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("build/ledger.sqlite")),
                summaryResources: nil,
                summaryHome: home,
                jobStore: JobStore(file: root.appendingPathComponent("build/jobs.json"))
            )
            let project = Project(path: root.path)
            var chat = Chat(session: .init(connection: .appClaude, nativeID: "s1"), projectID: project.id, title: "Chat", model: "")
            chat.roleID = AgentRoleID.developer
            self.chat = chat
            await model.boot()
            await model.launchConnectTask?.value
            model.state.projects = [project]
            model.state.chats = [chat]
            model.hostBundle = (bundle, bundle.appendingPathComponent("Contents/MacOS/Switchboard"))
            try await git("init", "-q", "-b", "main")
            let commit = try await self.commit("Sources/a.swift", "1")
            try install(commit: commit)
            start()
            #expect(model.chatIsAvailable(chat.id)) // Otherwise the tests for silence prove nothing.
        }
        deinit {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: worktree)
        }
        /// Adds the worktree as a project of its own, with one chat.
        func addWorktreeChat() async throws -> Chat {
            try await git("worktree", "add", "-q", "-b", "feature", worktree.path)
            let project = Project(path: worktree.path)
            var chat = Chat(session: .init(connection: .appClaude, nativeID: "s2"), projectID: project.id, title: "Worktree", model: "")
            chat.roleID = AgentRoleID.developer
            model.state.projects.append(project)
            model.state.chats.append(chat)
            #expect(model.chatIsAvailable(chat.id))
            return chat
        }
        /// Commits to `main` and leaves only `packed-refs`, without a loose ref file.
        func commitAndPack(_ file: String, _ text: String) async throws -> String {
            let commit = try await commit(file, text)
            try await git("pack-refs", "--all")
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(".git/refs/heads/main").path))
            return commit
        }

        /// Starts the check as the app does at launch, with the bundle on disk as the running build.
        func start() {
            observer?.stop()
            observer = VerificationQueueObserver(hostStateURL: root.appendingPathComponent("build/host-state.json"),
                                                 runningBuild: RunningBuildMonitor(running: AppVersion(appBundle: bundle)!, now: { [unowned self] in self.now }))
            observer.start(model: model)
        }
        @discardableResult func git(_ arguments: String...) async throws -> String {
            let result = try await GitRunner().run(["-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false",
                                                    "-c", "core.hooksPath=/dev/null"] + arguments, in: root.path)
            #expect(result.succeeded, "\(arguments): \(result.errors)")
            return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func commit(_ file: String, _ text: String) async throws -> String {
            try Data(text.utf8).write(to: root.appendingPathComponent(file))
            try await git("add", file)
            try await git("commit", "-q", "-m", file)
            return try await git("rev-parse", "HEAD")
        }
        func install(commit: String, dirty: Bool = false, builtAt: Date? = nil) throws {
            let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": "1.0.0", "CFBundleVersion": "1"],
                                                          format: .xml, options: 0)
            try info.write(to: bundle.appendingPathComponent("Contents/Info.plist"))
            let built = builtAt.map { #", "builtAt": "\#(ISO8601DateFormatter().string(from: $0))""# } ?? ""
            try Data(#"{"commit": "\#(commit)", "dirty": \#(dirty)\#(built)}"#.utf8)
                .write(to: bundle.appendingPathComponent("Contents/Resources/build-info.json"))
        }
        /// A turn of the chat that commits to `main` directly.
        func turn(committing file: String, _ text: String, stopped: Bool = false) async throws -> String {
            model.runs[chat.id, default: ChatRunState()].running = true
            await observer.reconcileAllAsync()
            let commit = try await commit(file, text)
            await observer.reconcileAllAsync()
            #expect(messages.isEmpty) // Not while the turn runs.
            model.runs[chat.id, default: ChatRunState()].running = false
            observer.turnEnded(in: chat.id, stopped: stopped)
            await observer.reconcileAllAsync()
            return commit
        }
        var messages: [QueuedMessage] { model.queuedMessages }
    }

    @Test func wakesTheChatOnceAndClearsAfterTheNewBuildStarts() async throws {
        let app = try await Fixture()
        await app.observer.reconcileAllAsync()
        #expect(app.observer.runningBuild.comparison == .current)

        let commit = try await app.turn(committing: "Sources/a.swift", "2")
        #expect(app.observer.runningBuild.comparison == .behind([commit]))
        #expect(app.messages.map(\.threadID) == [app.chat.id])
        #expect(app.messages.first?.text == RunningBuildWake.message(commit: commit))

        // Neither later passes nor an app restart onto the old build repeat it.
        app.model.state.queuedMessages = []
        await app.observer.reconcileAllAsync()
        app.start()
        await app.observer.reconcileAllAsync()
        #expect(app.observer.runningBuild.comparison == .behind([commit]))
        #expect(app.messages.isEmpty)

        try app.install(commit: commit)
        app.start()
        await app.observer.reconcileAllAsync()
        #expect(app.observer.runningBuild.comparison == .current)
        app.observer.stop()
    }

    @Test func staysSilentWhenNothingIsMissingOrTheBuildIsUnknown() async throws {
        let app = try await Fixture()
        await app.observer.reconcileAllAsync()
        _ = try await app.turn(committing: "notes.md", "docs")
        #expect(app.observer.runningBuild.comparison == .current)
        #expect(app.messages.isEmpty)

        try app.install(commit: try await app.git("rev-parse", "HEAD"), dirty: true)
        app.start()
        await app.observer.reconcileAllAsync()
        _ = try await app.turn(committing: "Sources/a.swift", "2")
        #expect(app.observer.runningBuild.comparison == .unknown)
        #expect(app.messages.isEmpty)
        app.observer.stop()
    }

    @Test func aStoppedTurnOrAnInstalledBuildGetsNoMessage() async throws {
        let stopped = try await Fixture()
        await stopped.observer.reconcileAllAsync()
        let commit = try await stopped.turn(committing: "Sources/a.swift", "2", stopped: true)
        #expect(stopped.observer.runningBuild.comparison == .behind([commit]))
        #expect(stopped.messages.isEmpty)
        stopped.observer.stop()

        let installed = try await Fixture()
        await installed.observer.reconcileAllAsync()
        installed.model.runs[installed.chat.id, default: ChatRunState()].running = true
        await installed.observer.reconcileAllAsync()
        let built = try await installed.commit("Sources/a.swift", "2")
        try installed.install(commit: built)
        installed.model.runs[installed.chat.id, default: ChatRunState()].running = false
        installed.observer.turnEnded(in: installed.chat.id, stopped: false)
        await installed.observer.reconcileAllAsync()
        #expect(installed.observer.runningBuild.comparison == .behind([built]))
        #expect(installed.messages.isEmpty)
        installed.observer.stop()
    }

    @Test func aChatInALinkedWorktreeIsWokenAfterADirectCommitToPackedRefs() async throws {
        let app = try await Fixture()
        let chat = try await app.addWorktreeChat()
        try await app.git("pack-refs", "--all")
        await app.observer.reconcileAllAsync()
        #expect(app.observer.runningBuild.comparison == .current)

        let commit = try await app.commitAndPack("Sources/a.swift", "2")
        app.observer.turnEnded(in: chat.id, stopped: false) // The only trace of the turn.
        await app.observer.reconcileAllAsync()
        #expect(app.observer.runningBuild.comparison == .behind([commit]))
        #expect(app.messages.map(\.threadID) == [chat.id])
        #expect(app.messages.first?.text == RunningBuildWake.message(commit: commit))
        app.observer.stop()
    }

    @Test func aChatInALinkedWorktreeIsWokenForItsQueueTask() async throws {
        let app = try await Fixture()
        let chat = try await app.addWorktreeChat()
        try await app.git("pack-refs", "--all")
        await app.observer.reconcileAllAsync()

        let commit = try await app.commitAndPack("Sources/a.swift", "2")
        let queue = app.root.appendingPathComponent(".build/verification")
        try FileManager.default.createDirectory(at: queue, withIntermediateDirectories: true)
        try Data(#"{"schemaVersion":1,"tasks":[{"id":"t","status":"published","requester":{"claudeSession":"s2"},"commit":"\#(commit)"}]}"#.utf8)
            .write(to: queue.appendingPathComponent("status.json"))
        // Another chat worked at that time; the record decides.
        app.observer.turnEnded(in: app.chat.id, stopped: false)
        await app.observer.reconcileAllAsync()
        #expect(app.observer.runningBuild.comparison == .behind([commit]))
        #expect(app.messages.map(\.threadID) == [chat.id])
        app.observer.stop()
    }

    @Test func installingASnapshotThenPublishingItIsCurrentAfterTheRestart() async throws {
        let app = try await Fixture()
        try await app.git("pack-refs", "--all")
        await app.observer.reconcileAllAsync()
        try await app.git("switch", "-q", "-c", "snapshot")
        let snapshot = try await app.commit("Sources/a.swift", "2")
        try await app.git("switch", "-q", "main")
        try app.install(commit: snapshot)

        let published = try await app.commitAndPack("Sources/a.swift", "2")
        app.observer.turnEnded(in: app.chat.id, stopped: false)
        await app.observer.reconcileAllAsync()
        #expect(app.observer.runningBuild.comparison == .behind([published]))
        #expect(app.messages.isEmpty)

        app.start()
        await app.observer.reconcileAllAsync()
        #expect(app.observer.runningBuild.comparison == .current)
        #expect(app.messages.isEmpty)
        app.observer.stop()
    }

    /// The commit is dated 2001, so its own date would make every bundle look newer.
    @Test(arguments: [(-60.0, true), (60.0, false), (nil, true)] as [(Double?, Bool)])
    func aDirtyBundleCountsOnlyWhenBuiltAfterTheCommitWasSeen(offset: Double?, wakes: Bool) async throws {
        let app = try await Fixture()
        await app.observer.reconcileAllAsync()
        let base = try await app.git("rev-parse", "HEAD")
        _ = try await app.commit("Sources/a.swift", "2")
        try await app.git("commit", "-q", "--amend", "--no-edit", "--date=2001-01-01T00:00:00Z")
        try await app.git("rebase", "-q", "--force-rebase", "--committer-date-is-author-date", base)
        let commit = try await app.git("rev-parse", "main")
        #expect(try await app.git("show", "-s", "--format=%ct", commit) == "978307200")
        try app.install(commit: base, dirty: true, builtAt: offset.map { app.now.addingTimeInterval($0) })

        app.observer.turnEnded(in: app.chat.id, stopped: false)
        await app.observer.reconcileAllAsync()
        #expect(app.observer.runningBuild.comparison == .behind([commit]))
        #expect(app.messages.map(\.threadID) == (wakes ? [app.chat.id] : []))
        app.observer.stop()
    }

    @Test func theFirstLookAtMainWakesNobody() async throws {
        let app = try await Fixture()
        await app.observer.reconcileAllAsync()
        app.observer.stop()
        try FileManager.default.removeItem(at: app.root.appendingPathComponent("build/host-state.json"))
        let base = try await app.git("rev-parse", "HEAD")
        let commit = try await app.commit("Sources/a.swift", "2")
        app.start()
        try app.install(commit: base, dirty: true, builtAt: app.now.addingTimeInterval(-60))
        app.observer.turnEnded(in: app.chat.id, stopped: false)
        await app.observer.reconcileAllAsync()
        await app.observer.reconcileAllAsync()
        #expect(app.observer.runningBuild.comparison == .behind([commit]))
        #expect(app.messages.isEmpty)
        app.observer.stop()
    }

    @Test func queueWorkOfTheChatIsRecognized() throws {
        let chat = Chat(session: .init(connection: .appClaude, nativeID: "s1"), projectID: UUID(), title: "Chat", model: "")
        func inQueue(_ body: String) throws -> Bool {
            let status = try VerificationStatus.decode(Data(#"{"schemaVersion":1,\#(body)}"#.utf8))
            return RunningBuildMonitor.isInQueue(chat.id, status: status, chats: [chat], now: Date(timeIntervalSince1970: 100))
        }
        func task(_ status: String, _ requester: String) -> String {
            #""tasks":[{"id":"t","status":"\#(status)","requester":{"claudeSession":"\#(requester)"}}]"#
        }
        #expect(try inQueue(task("running", "s1")))
        #expect(try !inQueue(task("running", "s2")))
        #expect(try !inQueue(task("published", "s1")))
        func slot(expires: Int) -> String {
            #""tasks":[],"release_slot":{"slot_id":"x","generation":1,"holder_requester":{"claudeSession":"s1"},"holder_title":"T","stage":"awaiting_restart","acquired_at":1,"stage_updated_at":1,"expires_at":\#(expires)}"#
        }
        #expect(try inQueue(slot(expires: 200)))
        #expect(try !inQueue(slot(expires: 50)))
        #expect(try inQueue(#""tasks":[],"waitlist":[{"id":"w","kind":"live","requester":{"claudeSession":"s1"},"title":"T","queued_at":1,"attempts":0,"status":"waiting"}]"#))
    }

    @Test func copyIsFixedAndBilingual() {
        #expect(RunningBuildText.line(.behind(["a"]), language: .english) == "Behind main by 1 commit")
        #expect(RunningBuildText.line(.behind(["a", "b"]), language: .english) == "Behind main by 2 commits")
        #expect(RunningBuildText.line(.behind(["a", "b"]), language: .russian) == "Отстаёт от main, коммитов: 2")
        #expect(RunningBuildText.line(.current) == nil)
        #expect(RunningBuildText.line(.unknown, language: .russian) == "Сверка с main: неизвестно")
        let message = RunningBuildWake.message(commit: String(repeating: "ab", count: 20))
        #expect(message.contains("`abababab`") && message.contains("request_app_restart"))
    }
}
