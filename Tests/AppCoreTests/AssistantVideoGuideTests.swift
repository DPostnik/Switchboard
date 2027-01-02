@testable import AppCore
import Foundation
import Testing

@Suite struct AssistantVideoGuideTests {
    private typealias Runner = AssistantVideoGuideRunner
    private typealias Policy = AssistantVideoGuidePolicy
    private let now = Date(), project = UUID()
    private static let good = #"{"streams":[{"codec_type":"video","codec_name":"h264","pix_fmt":"yuv420p"}],"format":{"format_name":"mov,mp4,m4a,3gp,3g2,mj2","duration":"12.5"}}"#

    /// A data folder and the folder of a worker.
    private final class Place: Sendable {
        let root = FileManager.default.temporaryDirectory.appending(path: "AssistantVideoGuideTests-\(UUID().uuidString)")
        var data: URL { root.appending(path: "data") }
        var work: URL { root.appending(path: "work") }
        var guides: URL { Runner.directory(dataRoot: data) }
        init() throws { for folder in [data, work] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) } }
        deinit { try? FileManager.default.removeItem(at: root) }

        func video(_ name: String = "guide.mp4") throws { try (Data([0, 0, 0, 24]) + Data("ftypisom".utf8) + Data(repeating: 1, count: 100)).write(to: work.appending(path: name)) }
        func runner(_ report: String = good) -> Runner { Runner(dataRoot: data) { _ in try AssistantVideoGuideProbe(json: Data(report.utf8)) } }
        var names: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: guides.path)) ?? []).sorted() }
        var videos: [String] { names.filter { $0.hasSuffix(".mp4") } }
    }
    private func publish(_ runner: Runner, _ place: Place, _ output: String = "guide.mp4", at date: Date? = nil) async throws -> AssistantVideoGuideArtifact {
        try await runner.publish(output: output, in: place.work, projectID: project, episodeKey: "episode", shippedSHA: "abc1234", now: date ?? now)
    }

    // MARK: recap

    @Test func theRecapHasAtMostThreeRedactedLines() {
        let secret = "ghp_" + String(repeating: "a", count: 36)
        let bullets = AssistantFeatureRecap.bullets(changelog: "# Title\n- One `/api/v1/x`\n  - nested\n- One `/api/v1/x`\n* Two \(secret) in ~/notes/a.txt\n- \u{7}\n- \(String(repeating: "b", count: 500))\n- Four", title: "T")
        #expect(bullets.count == 3 && bullets[0] == "One `/api/v1/x`" && bullets[1] == "Two [REDACTED] in …" && bullets[2].count == AssistantFeatureRecap.maximumLength)
        for path in ["/Users/me/a b", "/private/var/x", "file:///tmp/x", "/tmp/x"] { #expect(AssistantFeatureRecap.clean("See " + path)?.hasPrefix("See …") == true, "\(path)") }

        #expect(AssistantFeatureRecap.bullets(changelog: nil, title: "T") == ["T"] && AssistantFeatureRecap.bullets(changelog: "text", title: " ").isEmpty)
        let files = ["Web/src/a.ts", "Web/src/b.ts", "Sources/AppUI/c.swift", "README.md"]
        #expect(AssistantFeatureRecap.bullets(changelog: "", changedFiles: files, title: "T", language: .english) == ["T", "Files changed: 4 (Sources/AppUI, Web/src)"])
        #expect(AssistantFeatureRecap.bullets(changelog: "", changedFiles: files, title: "T", language: .russian)[1].hasPrefix("Изменено файлов: 4"))
        #expect(AssistantFeatureRecap.addedItems(patch: "+++ b/CHANGELOG.md\n+- New\n-- Old\n+text\n - same") == "- New")
    }

    @Test func aPublishedCommitGivesTheLinesItAddsToTheChangelog() async throws {
        let place = try Place(), git = GitRunner(timeout: 30, environment: ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]), reader = AssistantFeatureRecapReader()
        func commit(_ files: [String: String]) async throws -> String {
            for (name, text) in files { try Data(text.utf8).write(to: place.work.appending(path: name)) }
            for arguments in [["add", "-A"], ["-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "commit", "-qm", "c"]] {
                try #require(try await git.run(arguments, in: place.work.path).succeeded)
            }
            return try await git.run(["rev-parse", "HEAD"], in: place.work.path).text.trimmingCharacters(in: .newlines)
        }
        try #require(try await git.run(["init", "-q"], in: place.work.path).succeeded)
        _ = try await commit(["CHANGELOG.md": "- Old\n"])
        let listed = try await commit(["CHANGELOG.md": "- New\n- Old\n"]), silent = try await commit(["a.txt": "a"])
        func bullets(_ commit: String?) async -> [String] { await reader.bullets(commit: commit, repository: place.work.path, text: "- From the text", title: "T") }
        #expect(await bullets(listed) == ["New"])
        let other = await bullets(silent)
        #expect(other.count == 2 && other[0] == "T" && other[1].contains("1"))
        #expect(await bullets(nil) == ["From the text"])
        #expect(await bullets("--output=x") == ["From the text"])
        #expect(await bullets(String(repeating: "0", count: 40)) == ["T"])
    }

    // MARK: videos

    @Test(.tags(.critical)) func aCheckedVideoIsCopiedAndNamedInTheManifest() async throws {
        let place = try Place(), runner = place.runner()
        try place.video()
        #expect(runner.artifacts(now: now).isEmpty && runner.allowsAnother(now: now) && place.names.isEmpty)
        let artifact = try await publish(runner, place)
        #expect(place.names == [artifact.id + ".mp4", "manifest.json"].sorted() && runner.artifacts(now: now).map(\.id) == [artifact.id] && artifact.byteCount == 112)
        let mode = try FileManager.default.attributesOfItem(atPath: place.guides.path + "/" + artifact.id + ".mp4")[.posixPermissions] as? Int
        #expect(mode == 0o600)

        func item(_ key: String, _ commit: String?, project: UUID) -> AssistantBriefingShippedItem {
            .init(episodeKey: key, sourceKind: .batchPool, projectID: project.uuidString, projectName: "P", title: "T", shippedSHA: commit, timestamp: now)
        }
        #expect(artifact.explains(item("episode", nil, project: project)) && artifact.explains(item("x", "abc1234", project: project)))
        #expect(!artifact.explains(item("x", nil, project: project)) && !artifact.explains(item("episode", "abc1234", project: UUID())))

        // A file that is gone is not offered.
        try FileManager.default.removeItem(at: place.guides.appending(path: artifact.id + ".mp4"))
        #expect(runner.artifacts(now: now).isEmpty)
    }

    @Test(.tags(.critical)) func aDayHasTwoVideos() async throws {
        let place = try Place(), runner = place.runner()
        try place.video()
        for _ in 0..<2 { _ = try await publish(runner, place) }
        #expect(!runner.allowsAnother(now: now))
        // Deleting the files gives no new ones.
        for name in place.videos { try FileManager.default.removeItem(at: place.guides.appending(path: name)) }
        await #expect(throws: Runner.Failure.dailyLimit) { try await publish(runner, place) }
        // Nor does a clock that went back.
        await #expect(throws: Runner.Failure.dailyLimit) { try await publish(runner, place, at: now.addingTimeInterval(-5 * 86_400)) }
        _ = try await publish(runner, place, at: now.addingTimeInterval(86_401))

        // Without a readable manifest the number is not known.
        try Data("broken".utf8).write(to: place.guides.appending(path: "manifest.json"))
        #expect(!runner.allowsAnother(now: now.addingTimeInterval(9 * 86_400)) && runner.artifacts(now: now).isEmpty)
    }

    @Test(.tags(.critical)) func videosFinishedTogetherKeepTheDailyLimit() async throws {
        let place = try Place(), runner = place.runner()
        try place.video()
        let published = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<6 { group.addTask { (try? await publish(runner, place)) != nil } }
            return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
        }
        #expect(published == 2 && place.videos.count == 2 && place.names.count == 3)
    }

    @Test(.tags(.critical)) func onlyARegularFileOfTheWorkerIsTaken() async throws {
        let place = try Place(), runner = place.runner(), files = FileManager.default
        try place.video("real.mp4")
        try files.createDirectory(at: place.work.appending(path: "folder.mp4"), withIntermediateDirectories: true)
        try files.createSymbolicLink(atPath: place.work.path + "/link.mp4", withDestinationPath: "real.mp4")
        try files.createSymbolicLink(atPath: place.work.path + "/up", withDestinationPath: place.work.path)
        try #require(mkfifo(place.work.path + "/pipe.mp4", 0o600) == 0)
        try place.video("other.mov")
        for name in ["link.mp4", "up/real.mp4", "folder.mp4", "pipe.mp4", "missing.mp4", "other.mov", "../work/real.mp4", "./real.mp4", place.work.path + "/real.mp4", ""] {
            await #expect(throws: Runner.Failure.invalidPath, "\(name)") { try await publish(runner, place, name) }
        }
        // A link in the place of the folder for the videos.
        try? files.removeItem(at: place.guides)
        try files.createSymbolicLink(at: place.guides, withDestinationURL: place.work)
        await #expect(throws: Runner.Failure.self) { try await publish(runner, place, "real.mp4") }
        #expect(!files.fileExists(atPath: place.work.path + "/manifest.json"))
    }

    @Test(.tags(.critical)) func aLargeOrWrongVideoIsRefusedAndLeavesNothing() async throws {
        let place = try Place()
        try place.video()
        let file = try FileHandle(forWritingTo: place.work.appending(path: "guide.mp4"))
        try file.truncate(atOffset: UInt64(Policy.maximumBytes) + 1)
        await #expect(throws: Runner.Failure.tooLarge) { try await publish(place.runner(), place) }
        try file.truncate(atOffset: UInt64(Policy.maximumBytes))
        try file.close()
        _ = try await publish(place.runner(), place, at: now.addingTimeInterval(-2 * 86_400))
        let kept = place.names

        try Data("#EXTM3U\nfile:///etc/hosts\n".utf8).write(to: place.work.appending(path: "list.mp4"))
        await #expect(throws: Runner.Failure.notVideo) { try await publish(place.runner(), place, "list.mp4") }
        try place.video()
        for (old, new) in [("h264", "hevc"), ("yuv420p", "yuv444p"), ("mov,mp4,m4a,3gp,3g2,mj2", "matroska,webm"), ("12.5", "0"), ("12.5", "N/A"), (#""video""#, #""audio""#),
                           (#"[{"#, #"[{"codec_type":"data"},{"#), (#"[{"#, #"[{"codec_type":"video","codec_name":"h264","pix_fmt":"yuv420p"},{"#)] {
            let report = Self.good.replacingOccurrences(of: old, with: new)
            try #require(report != Self.good)
            await #expect(throws: Runner.Failure.notVideo, "\(new)") { try await publish(place.runner(report), place) }
        }
        let failing = Runner(dataRoot: place.data) { _ in throw Runner.Failure.probeUnavailable }
        await #expect(throws: Runner.Failure.probeUnavailable) { try await publish(failing, place) }
        #expect(place.names == kept)
    }

    /// The real program, where it is installed: a file with the right first bytes alone is no video.
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/ffprobe"))) func ffprobeRefusesAFileWithoutStreams() async throws {
        let place = try Place()
        try place.video()
        await #expect(throws: Runner.Failure.notVideo) { try await publish(Runner(dataRoot: place.data), place) }
        #expect(place.videos.isEmpty)
    }

    @Test(.tags(.critical)) func videosLeaveAfterThirtyDaysAndBeyondTwenty() async throws {
        let place = try Place(), runner = place.runner()
        try place.video()
        // One each day, the oldest first.
        var ids: [String] = []
        for day in (0..<22).reversed() { ids.append(try await publish(runner, place, at: now.addingTimeInterval(-Double(day) * 86_400 - 1)).id) }
        #expect(runner.artifacts(now: now).map(\.id) == Array(ids.reversed().prefix(20)) && Set(place.videos) == Set(ids.suffix(20).map { $0 + ".mp4" }))

        let later = now.addingTimeInterval(20 * 86_400)
        #expect(runner.artifacts(now: later).map(\.id) == Array(ids.reversed().prefix(10)))
        #expect(Set(place.videos) == Set(ids.suffix(10).map { $0 + ".mp4" }))

        // Files that no entry names go too, but not at once, and never what a link leads to.
        try Data("x".utf8).write(to: place.guides.appending(path: "orphan.mp4"))
        try FileManager.default.createSymbolicLink(at: place.guides.appending(path: "link.mp4"), withDestinationURL: place.work.appending(path: "guide.mp4"))
        try runner.prune(now: now)
        #expect(place.videos.contains("orphan.mp4"))
        try runner.prune(now: now.addingTimeInterval(60 * 86_400))
        #expect(place.names == ["manifest.json"] && FileManager.default.fileExists(atPath: place.work.path + "/guide.mp4"))
    }

    @Test func onlyPlainNamesAreFileNames() {
        #expect(Policy.fileName(id: "a-1") == "a-1.mp4" && Policy.fileName(id: UUID().uuidString.lowercased()) != nil)
        for id in ["", "-a", "A", "a.b", "a/b", "..", "a\n", "é", String(repeating: "a", count: 65)] { #expect(Policy.fileName(id: id) == nil, "\(id)") }
    }

    @Test(.tags(.critical)) func onlyTheVideoWorkerGetsTheSkill() {
        let resources = URL(fileURLWithPath: "/tmp/Resources")
        #expect(Runner.skillDirectory(for: AgentRoleID.autonomyVideoGuideWorker, bundleResourceURL: resources)?.path == "/tmp/Resources/Skills/feature-video-guide")
        #expect(Runner.skillDirectory(for: AgentRoleID.autonomyVideoGuideWorker, bundleResourceURL: nil) == nil)
        for id in (AgentRoleCatalog.presets + AgentRoleCatalog.internalRoles).map(\.id) + ["custom", "", "autonomy-video-guide-worker-v2"] where id != AgentRoleID.autonomyVideoGuideWorker {
            #expect(Runner.skillDirectory(for: id, bundleResourceURL: resources) == nil, "\(id)")
        }
        #expect(Runner.skillDirectory(for: nil, bundleResourceURL: resources) == nil)
    }
}
