import Foundation
import Testing
@testable import AppCore
@testable import AppUI

@Suite struct AutonomyBacklogCloneTests {
    enum Packages: CaseIterable { case installed, otherLockfile, missing, link }

    private static func write(_ text: String, _ path: String) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }
    private static func read(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }

    @Test(arguments: Packages.allCases) func aCheckoutGetsOnlyTheWebPackagesOfItsOwnLockfile(_ packages: Packages) async throws {
        let manager = FileManager.default, root = manager.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("backlog-clone-\(UUID().uuidString)").path
        defer { try? manager.removeItem(atPath: root) }
        let repository = root + "/Shop", clone = root + "/backlog-1", modules = repository + "/Web/node_modules", file = "/Web/node_modules/pkg/index.js"
        try Self.write("node_modules\n", repository + "/Web/.gitignore")
        try Self.write("lock 1", repository + "/Web/package-lock.json")
        _ = try await AutonomyGit.run(["init", "-q", "-b", "main"], in: repository)
        _ = try await AutonomyGit.run(["add", "-A"], in: repository)
        _ = try await AutonomyGit.run(["-c", "user.name=T", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "base"], in: repository)
        let base = try await AutonomyGit.text(["rev-parse", "HEAD"], in: repository)
        switch packages {
        case .installed: try Self.write("v1", repository + file)
        case .otherLockfile:
            try Self.write("v1", repository + file)
            try Self.write("lock 2", repository + "/Web/package-lock.json")
        case .missing: break
        case .link:
            try Self.write("v1", root + "/real/pkg/index.js")
            try manager.createSymbolicLink(atPath: modules, withDestinationPath: root + "/real")
        }

        try await AutonomyBacklogClone.create(at: clone, branch: "work", repository: repository, baseSHA: base)
        #expect(AutonomyBacklogClone.tampering(in: clone) == nil)
        #expect(try await AutonomyGit.text(["status", "--porcelain"], in: clone).isEmpty)
        guard packages == .installed else {
            #expect(try manager.contentsOfDirectory(atPath: clone + "/Web").sorted() == [".gitignore", "package-lock.json"])
            return
        }
        let stamp = try #require(Self.read(clone + "/Web/node_modules/" + WorktreeSlotPool.stampName))
        #expect(Self.read(clone + file) == "v1" && stamp.count == 64 && !manager.fileExists(atPath: modules + "/" + WorktreeSlotPool.stampName))
        // Neither side sees the other one's changes.
        try Self.write("worker", clone + file)
        #expect(Self.read(repository + file) == "v1")
        try Self.write("v2", repository + file)
        #expect(Self.read(clone + file) == "worker")
    }
}
