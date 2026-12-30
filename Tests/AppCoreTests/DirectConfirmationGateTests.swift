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
        func list(_ path: String?, projects: Set<String> = []) -> Result<DirectFolderListResponse, FolderRefusal> {
            ProtectedFolderPolicy.listSubdirectories(at: path, existingProjectPaths: projects, home: url, dataRoots: [data], sandboxRoot: sandbox)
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
        #expect(refusal(home.list("~/Work/file.txt")) == .notDirectory && refusal(home.list("~/none")) == .notFound)
        #expect(try home.list("/tmp").get().parentPath == nil, "The disk root is not listed")
    }
}
