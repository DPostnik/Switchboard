import Foundation
import Testing
@testable import AppCore

struct AutonomyWatchdogTests {
    private let nonce = "0A1B2C3D-0000-4000-8000-000000000001"
    private let manager = FileManager.default
    private func withWatchdog(_ body: (AutonomyWatchdog, URL) async throws -> Void) async throws {
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        try await body(AutonomyWatchdog(folder: root.appendingPathComponent("watchdog")), root)
    }
    private func write(_ file: URL, _ text: String = "x") throws {
        try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }
    private func mode(_ file: URL) throws -> Int? { try manager.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int }
    private func request(_ root: URL) -> AutonomyWatchdog.Request {
        .init(bootNonce: nonce, oldPID: 42, bundle: root.appendingPathComponent("Switchboard.app"), backupBundle: root.appendingPathComponent("old.app"),
              quarantineFolder: root.appendingPathComponent("bad"), dataFolder: root, bundleSHA256: "hash", signature: .init(teamID: "TEAM", cdHash: "cd"))
    }

    @Test func onlyTheInstalledBytesAreLaunched() async throws {
        try await withWatchdog { watchdog, root in
            let bundled = root.appendingPathComponent("bundled.sh")
            try write(bundled, "script")
            let hash = try watchdog.install(from: bundled)
            #expect(try watchdog.install(from: bundled) == hash)
            #expect(try mode(watchdog.installedScript) == 0o500 && mode(watchdog.folder) == 0o700)
            var submitted: [String] = []
            try watchdog.launch(request(root), expectedSHA256: hash) { submitted = $0 }
            let run = watchdog.runScript(nonce)
            #expect(submitted.prefix(8) == ["submit", "-l", "local.daniil.switchboard.watchdog." + nonce, "--", "/bin/sh", run.path, "--protocol-version", "1"])
            #expect(try String(contentsOf: run, encoding: .utf8) == "script" && mode(run) == 0o500)
            // A nonce is used once.
            #expect(throws: (any Error).self) { try watchdog.launch(request(root), expectedSHA256: hash) { _ in } }
            #expect(manager.fileExists(atPath: run.path))
        }
    }

    @Test func aChangedOrUnsafeScriptIsRefused() async throws {
        try await withWatchdog { watchdog, root in
            let bundled = root.appendingPathComponent("bundled.sh"), script = watchdog.installedScript
            try write(bundled, "script")
            func launch(_ hash: String) throws { try watchdog.launch(request(root), expectedSHA256: hash) { _ in Issue.record("launched") } }
            #expect(throws: AutonomyWatchdog.Failure.scriptMissing) { try launch("") }
            #expect(throws: AutonomyWatchdog.Failure.scriptMissing) { try watchdog.install(from: nil) }
            let hash = try watchdog.install(from: bundled)
            #expect(throws: AutonomyWatchdog.Failure.scriptChanged) { try launch(String(repeating: "0", count: 64)) }
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            #expect(throws: AutonomyWatchdog.Failure.scriptUnsafe) { try launch(hash) }
            try manager.removeItem(at: script)
            try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: bundled.path)
            try manager.createSymbolicLink(at: script, withDestinationURL: bundled)
            #expect(throws: AutonomyWatchdog.Failure.scriptUnsafe) { try launch(hash) }
            #expect(!manager.fileExists(atPath: watchdog.runScript(nonce).path))
            #expect(throws: AutonomyWatchdog.Failure.invalidNonce) { try watchdog.prepareRun("../x", expectedSHA256: hash) }
        }
    }

    @Test func theBundleHashMatchesTheScript() async throws {
        try await withWatchdog { _, root in
            // The same tree and value are in scripts/test-watchdog.py.
            let bundle = root.appendingPathComponent("a.app"), tool = bundle.appendingPathComponent("Contents/MacOS/Tool")
            try write(tool, "tool")
            try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
            try manager.createDirectory(at: bundle.appendingPathComponent("Contents/Empty"), withIntermediateDirectories: true)
            let text = bundle.path + "/Contents/\u{C4}.txt"
            let descriptor = open(text, O_WRONLY | O_CREAT, 0o644)
            #expect(Darwin.write(descriptor, "text", 4) == 4)
            close(descriptor)
            try manager.createSymbolicLink(atPath: bundle.path + "/Contents/Current", withDestinationPath: "MacOS/Tool")
            let hash = try AutonomyWatchdog.bundleSHA256(at: bundle)
            #expect(hash == "916b4c72002496355134cd51046aa038905b9432e489eef56ab2714dfb431bfa")
            try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: tool.path)
            #expect(try AutonomyWatchdog.bundleSHA256(at: bundle) != hash)
            #expect(throws: AutonomyWatchdog.Failure.unreadableBundle) { try AutonomyWatchdog.bundleSHA256(at: root.appendingPathComponent("none.app")) }
        }
    }

    @Test func onlyATeamSignatureIsRead() {
        let hash = String(repeating: "ab", count: 20)
        #expect(AutonomyWatchdog.CodeSignature(codesignOutput: "CandidateCDHash sha256=1\nCDHash=\(hash)\nTeamIdentifier=ABCDE12345\n")
            == .init(teamID: "ABCDE12345", cdHash: hash))
        #expect(AutonomyWatchdog.CodeSignature(codesignOutput: "CDHash=\(hash)\nTeamIdentifier=not set\n") == nil)
        #expect(AutonomyWatchdog.CodeSignature(codesignOutput: "TeamIdentifier=ABCDE12345\n") == nil)
    }

    @Test func aSnapshotIsCompleteOrAbsent() async throws {
        try await withWatchdog { watchdog, root in
            let store = AppStore(file: root.appendingPathComponent("metadata.sqlite"))
            try await store.save(try await store.load())
            try write(root.appendingPathComponent("scheduled-jobs.json"), "jobs")
            let snapshot = try await watchdog.takeSnapshot(nonce, store: store, dataFolder: root)
            #expect(try manager.contentsOfDirectory(atPath: snapshot.path).sorted() == ["complete.json", "metadata.sqlite", "scheduled-jobs.json"])
            #expect(try mode(snapshot) == 0o700 && mode(snapshot.appendingPathComponent("scheduled-jobs.json")) == 0o600)
            let other = nonce.replacingOccurrences(of: "0001", with: "0002")
            try manager.createDirectory(at: root.appendingPathComponent("verification-host-state.json"), withIntermediateDirectories: true)
            await #expect(throws: (any Error).self) { try await watchdog.takeSnapshot(other, store: store, dataFolder: root) }
            #expect(!manager.fileExists(atPath: watchdog.snapshot(other).path))
        }
    }

    @Test func aStartIsRecognizedAndMarked() async throws {
        try await withWatchdog { watchdog, _ in
            func boot(_ nonce: String, _ attempt: String) -> AutonomyWatchdog.Boot? {
                .init(arguments: ["app", "--watchdog-boot-nonce", nonce, "--watchdog-attempt", attempt])
            }
            #expect(boot("../x", "1") == nil && boot(nonce, "3") == nil && AutonomyWatchdog.Boot(arguments: ["app", "--watchdog-boot-nonce"]) == nil)
            let second = try #require(boot(nonce, "2"))
            try manager.createDirectory(at: watchdog.folder, withIntermediateDirectories: true)
            try watchdog.markStarted(second); try watchdog.markHealthy(second); try watchdog.markCleanQuit(second)
            #expect(try manager.contentsOfDirectory(atPath: watchdog.folder.path).sorted()
                == ["boot-pid-\(nonce)-attempt-2", "clean-quit-\(nonce)", "health-\(nonce)-attempt-2.json"])
        }
    }

    @Test func theReportStaysUntilRemoved() async throws {
        try await withWatchdog { watchdog, _ in
            #expect(watchdog.report() == nil)
            try write(watchdog.reportFile, #"{"boot_nonce": "n", "failed_state_dir": null, "ips": "Switchboard-1.ips", "reason": "crash_loop", "timestamp": 5}"#)
            let report = try #require(watchdog.report())
            #expect(report.reason == .crashLoop && report.reason.isFailedStart && report.failedStateDir == nil && report.ips == "Switchboard-1.ips")
            #expect(watchdog.report() == report)
            watchdog.removeReport()
            #expect(watchdog.report() == nil)
        }
    }

    @Test func aCrashReportIsRedactedAndNeverFollowsALink() async throws {
        try await withWatchdog { _, root in
            let secret = "ghp_" + String(repeating: "a", count: 36)
            try write(root.appendingPathComponent("Switchboard-1.ips"), "crash \(secret)\n")
            #expect(AutonomyWatchdog.crashReport(named: "Switchboard-1.ips", in: root) == "crash [REDACTED]\n")
            try manager.createSymbolicLink(atPath: root.path + "/Switchboard-2.ips", withDestinationPath: "Switchboard-1.ips")
            for name in ["Switchboard-2.ips", "Other.ips", "Switchboard/../Switchboard-1.ips", "Switchboard-3.ips"] {
                #expect(AutonomyWatchdog.crashReport(named: name, in: root) == nil, "\(name)")
            }
            // The size limit cuts the token; its first characters must not stay.
            let filler = String(repeating: "x", count: AutonomyWatchdog.crashReportBytes - 11)
            try write(root.appendingPathComponent("Switchboard-4.ips"), filler + "\n" + secret)
            #expect(AutonomyWatchdog.crashReport(named: "Switchboard-4.ips", in: root) == filler + "\n")
        }
    }

    @Test func oldRestartsAreSweptButUnfinishedOnesStay() async throws {
        try await withWatchdog { watchdog, root in
            let replaced = root.appendingPathComponent("replaced"), quarantined = root.appendingPathComponent("quarantined")
            let nonces = (1...5).map { "0A1B2C3D-0000-4000-8000-00000000000\($0)" }
            for (index, nonce) in nonces.enumerated() {
                try write(watchdog.snapshot(nonce).appendingPathComponent("complete.json"))
                try write(replaced.appendingPathComponent("Switchboard-\(nonce).app/x"))
                try write(watchdog.journal(nonce), #"{"phase": "\#(index == 0 ? "launching" : "healthy")"}"#)
                try write(watchdog.folder.appendingPathComponent("health-\(nonce)-attempt-1.json"))
            }
            // A build that another tool put there.
            try write(replaced.appendingPathComponent("Switchboard-1798148040-60225.app/x"))
            func left(_ folder: URL, _ prefix: String) throws -> [String] {
                try manager.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix(prefix) }.sorted()
            }
            watchdog.sweep(replaced: replaced, quarantined: quarantined)
            #expect(try left(watchdog.folder, "snapshot-") == [0, 3, 4].map { "snapshot-" + nonces[$0] })
            #expect(try left(replaced, "Switchboard-0") == [0, 2, 3, 4].map { "Switchboard-\(nonces[$0]).app" })
            #expect(try left(watchdog.folder, "journal-").count == 5)

            watchdog.sweep(replaced: replaced, quarantined: quarantined, keeping: [nonces[4]], now: Date().addingTimeInterval(8 * 86_400))
            #expect(try left(watchdog.folder, "snapshot-") == [0, 4].map { "snapshot-" + nonces[$0] })
            #expect(try left(replaced, "Switchboard-") == [0, 4].map { "Switchboard-\(nonces[$0]).app" } + ["Switchboard-1798148040-60225.app"])
            #expect(try left(watchdog.folder, "health-") == [0, 4].map { "health-\(nonces[$0])-attempt-1.json" })
        }
    }
}
