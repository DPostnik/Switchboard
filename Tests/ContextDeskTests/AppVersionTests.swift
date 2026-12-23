import Foundation
import Testing
import ContextCore
@testable import ContextDesk

@Suite struct AppVersionTests {
    @Test func readsTheBundleIdentityAndTheBuildRecord() {
        let app = AppVersion(info: ["CFBundleShortVersionString": "1.0.0", "CFBundleVersion": "263"],
                             record: ["commit": "47b3984", "dirty": false, "builtAt": "2026-10-31T14:28:20.323830+00:00"])
        #expect(app.label == "1.0.0 (263)")
        #expect(app.commit == "47b3984")
        #expect(!app.dirty)
        #expect(app.builtAt == Date(timeIntervalSince1970: 1_793_456_900))
        #expect(app.report(language: .english).hasPrefix("Switchboard 1.0.0 (263), 47b3984, Oct 31, 2026"))
        // ICU separates "2026" and "г." with a narrow no-break space; compare the stable parts only.
        #expect(app.report(language: .russian).hasPrefix("Switchboard 1.0.0 (263), 47b3984, 31 окт"))
        #expect(app.report(language: .russian).contains("2026"))
    }

    @Test func fallsBackWithoutARecordAndMarksDirtyBuilds() {
        let bare = AppVersion(info: [:], record: [:])
        #expect(bare.label == "dev (0)")
        #expect(bare.commit == nil)
        #expect(bare.builtAt == nil)
        #expect(bare.report(language: .english) == "Switchboard dev (0)")
        let dirty = AppVersion(info: ["CFBundleShortVersionString": "1.0.0", "CFBundleVersion": "264"],
                               record: ["commit": "abc1234", "dirty": true, "builtAt": "not a date"])
        #expect(dirty.builtAt == nil)
        #expect(dirty.report(language: .english) == "Switchboard 1.0.0 (264), abc1234+")
    }

    @Test func carriesCommitAndBuildTimeToTheWeb() {
        let app = AppVersion(info: ["CFBundleShortVersionString": "1.0.0", "CFBundleVersion": "264"],
                             record: ["commit": "abc1234", "dirty": true, "builtAt": "2026-10-31T14:28:20.323830+00:00"])
        #expect(app.remote == RemoteAppVersion(label: "1.0.0 (264)", commit: "abc1234+", builtAt: "2026-10-31T14:28:20Z"))
        #expect(RestartContinuation.message.contains(AppVersion.current.label))
    }

    @Test func readsTheStagedBuildAndItsReplacementAtTheSamePath() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let bundle = root.appendingPathComponent("Switchboard.app")
        #expect(AppVersion.pending(for: bundle) == nil)
        let contents = AppRestartController.pendingBundleURL(for: bundle).appendingPathComponent("Contents")
        for folder in ["MacOS", "Resources"] {
            try FileManager.default.createDirectory(at: contents.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        // Only the executable bit is checked; nothing runs this file.
        #expect(FileManager.default.createFile(atPath: contents.appendingPathComponent("MacOS/Switchboard").path, contents: Data(),
                                               attributes: [.posixPermissions: 0o755]))
        for build in ["264", "265"] {
            let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": "1.0.0", "CFBundleVersion": build],
                                                          format: .xml, options: 0)
            try info.write(to: contents.appendingPathComponent("Info.plist"))
            try Data(#"{"commit": "c\#(build)", "dirty": false}"#.utf8).write(to: contents.appendingPathComponent("Resources/build-info.json"))
            #expect(AppVersion.pending(for: bundle)?.summary() == "1.0.0 (\(build)), c\(build)")
        }
    }

    @Test func theRunningBundleReportsItsVersion() {
        // Under the test runner the bundle has no Info.plist of its own; the fallbacks must hold.
        let app = AppVersion(bundle: .main)
        #expect(!app.version.isEmpty)
        #expect(!app.build.isEmpty)
    }
}
