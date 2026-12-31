import Darwin
import Foundation
import Testing
import TestSupport
@testable import AppCore

/// A stand-in `rclone`: `drive/` beside it is the storage, `trash/` its trash, `calls.jsonl` the calls it got.
struct FakeRclone {
    let folder: URL, executable: URL
    var drive: URL { folder.appendingPathComponent("drive", isDirectory: true) }

    init(in root: URL) throws {
        folder = root.appendingPathComponent("fake-rclone", isDirectory: true)
        executable = folder.appendingPathComponent("rclone")
        for name in ["drive", "trash"] {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let script = #"""
        #!\#(fixturePython)
        import hashlib, json, os, pathlib, shutil, sys, time
        home = pathlib.Path(__file__).resolve().parent
        args = sys.argv[1:]
        with open(home / 'calls.jsonl', 'a') as log: log.write(json.dumps({'args': args, 'env': dict(os.environ)}) + '\n')
        if (home / 'hang').exists():
            (home / 'pid.tmp').write_text(str(os.getpid())); os.replace(home / 'pid.tmp', home / 'pid')
            time.sleep(60)
        if (home / 'output').exists():
            print((home / 'output').read_text()); sys.exit(0)
        if (home / 'fail').exists():
            status, message = (home / 'fail').read_text().split(' ', 1)
            print(message, file=sys.stderr); sys.exit(int(status))
        def local(path): return pathlib.Path(path) if path.startswith('/') else home / 'drive' / path.split(':', 1)[1]
        def entry(file):
            data = file.read_bytes()
            digest = 'corrupt' if (home / 'corrupt').exists() else hashlib.md5(data).hexdigest()
            return {'Path': file.name, 'Name': file.name, 'Size': len(data), 'IsDir': False, 'ID': 'x', 'Hashes': {'md5': digest}}
        def missing(status): print('ERROR : not found', file=sys.stderr); sys.exit(status)
        if args[:2] == ['config', 'create']:
            # Like rclone: the remote is written anew, and saved before the sign-in ends.
            values = dict(item.split('=', 1) for item in args[4:] if '=' in item and not item.startswith('--'))
            text = '[' + args[2] + ']\ntype = ' + args[3] + '\n' + ''.join(f'{key} = {value}\n' for key, value in values.items())
            config = pathlib.Path(args[args.index('--config') + 1])
            config.write_text(text)
            if (home / 'hang-sign-in').exists():
                (home / 'pid.tmp').write_text(str(os.getpid())); os.replace(home / 'pid.tmp', home / 'pid'); time.sleep(60)
            if (home / 'no-token').exists(): sys.exit(0)
            config.write_text(text + 'token = {"access_token":"t"}\n'); os.chmod(config, 0o644)
        elif args[0] == 'lsjson':
            path = local(args[1])
            if not path.exists(): missing(3)
            if '--stat' in args: print(json.dumps(entry(path)))
            else: print(json.dumps([entry(file) for file in sorted(path.iterdir()) if file.is_file()]))
        elif args[0] == 'copyto':
            source, target = [local(path) for path in args[2:4]]
            if not source.exists(): missing(4)
            target.parent.mkdir(parents=True, exist_ok=True); shutil.copyfile(source, target)
        elif args[0] == 'deletefile':
            path = local(args[1])
            if not path.exists(): missing(4)
            os.replace(path, home / 'trash' / path.name)
        else: sys.exit(2)
        """#
        try Data(script.utf8).write(to: executable)
        try installFixtureExecutable(at: executable)
    }

    func set(_ name: String, _ text: String = "") throws { try Data(text.utf8).write(to: folder.appendingPathComponent(name)) }
    func clear(_ name: String) throws { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
    func add(_ path: String, _ data: Data = Data("old".utf8)) throws {
        let file = drive.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
    }
    func names(_ path: String) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: drive.path + "/" + path)) ?? []).sorted() }
    var trashed: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path + "/trash")) ?? []).sorted() }

    struct Call: Decodable { let args: [String], env: [String: String] }
    func calls() throws -> [Call] {
        guard let text = try? String(contentsOf: folder.appendingPathComponent("calls.jsonl"), encoding: .utf8) else { return [] }
        return try text.split(separator: "\n").map { try JSONDecoder().decode(Call.self, from: Data($0.utf8)) }
    }
}

struct RcloneGoogleDriveTransportTests {
    private func withFake(_ body: (URL, FakeRclone) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rclone-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await body(root, try FakeRclone(in: root))
    }
    private func transport(_ root: URL, _ fake: FakeRclone, timeout: TimeInterval = 60) throws -> RcloneGoogleDriveTransport {
        try RcloneGoogleDriveTransport(config: .default, dataRoot: root, executables: [root.appendingPathComponent("missing"), fake.executable],
                                       metadataTimeout: timeout, transferTimeout: timeout)
    }

    @Test func objectsRoundTripThroughTheIsolatedSettings() async throws {
        try await withFake { root, fake in
            let drive = try transport(root, fake), data = Data("sealed".utf8), key = "backups/a.enc"
            #expect(try await drive.listObjects(prefix: "backups/") == [])
            try await drive.putObject(data, key: key)
            try await drive.verifyObject(key, matches: data)
            #expect(try await drive.getObject(key) == data)
            let listed = try await drive.listObjects(prefix: "backups/")
            #expect(listed.map(\.key) == [key] && listed.first?.size == 6 && listed.first?.md5?.count == 32)
            #expect(fake.names("Switchboard/backups") == ["a.enc"])
            try await drive.trashObject(key)
            #expect(fake.names("Switchboard/backups") == [] && fake.trashed == ["a.enc"])
            try await drive.testConnection(prefix: "backups/")
            #expect(fake.names("Switchboard/backups") == [] && fake.trashed.count == 2)

            let config = root.appendingPathComponent("rclone.conf").path, calls = try fake.calls()
            #expect(Set(calls.map { $0.args[0] }) == ["lsjson", "copyto", "deletefile"])
            for call in calls {
                let flag = try #require(call.args.firstIndex(of: "--config"))
                #expect(call.args[flag + 1] == config && call.env["RCLONE_CONFIG"] == config)
                #expect(call.env.keys.filter { $0.hasPrefix("RCLONE_") } == ["RCLONE_CONFIG"])
                #expect(!call.args.contains("--drive-use-trash=false"))
                #expect(call.args[0] != "copyto" || call.args.contains("--checksum"))
                #expect(call.args[0] != "deletefile" || call.args.contains("--drive-use-trash=true"))
            }
            #expect(try FileManager.default.attributesOfItem(atPath: config)[.posixPermissions] as? Int == 0o600)
        }
    }

    @Test func theSettingsFileIsClosedToOthersAndNeverALink() async throws {
        try await withFake { root, fake in
            let drive = try transport(root, fake), config = root.appendingPathComponent("rclone.conf")
            try Data("[switchboard-gdrive]\ntype = drive\n".utf8).write(to: config)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: config.path)
            _ = try await drive.listObjects(prefix: "backups/")
            #expect(try FileManager.default.attributesOfItem(atPath: config.path)[.posixPermissions] as? Int == 0o600)
            #expect(try String(contentsOf: config, encoding: .utf8).hasPrefix("[switchboard-gdrive]"))
            #expect(RcloneGoogleDriveTransport.isConfigured(remoteName: "switchboard-gdrive", dataRoot: root))
            #expect(!RcloneGoogleDriveTransport.isConfigured(remoteName: "other", dataRoot: root))

            let own = root.appendingPathComponent("own.conf"), before = try fake.calls().count
            try FileManager.default.moveItem(at: config, to: own)
            try FileManager.default.createSymbolicLink(at: config, withDestinationURL: own)
            await #expect(throws: SQLiteBackupError.remote(.authRequired)) { try await drive.listObjects(prefix: "backups/") }
            #expect(try fake.calls().count == before)
        }
    }

    @Test func aWrongChecksumAMissingFileAndForeignOutputFail() async throws {
        try await withFake { root, fake in
            let drive = try transport(root, fake), data = Data("sealed".utf8)
            try await drive.putObject(data, key: "backups/a")
            await #expect(throws: SQLiteBackupError.remote(.checksumMismatch)) { try await drive.verifyObject("backups/a", matches: Data("other!".utf8)) }
            await #expect(throws: SQLiteBackupError.remote(.checksumMismatch)) { try await drive.verifyObject("backups/none", matches: data) }
            await #expect(throws: SQLiteBackupError.rclone(4)) { try await drive.getObject("backups/none") }
            try fake.set("corrupt")
            await #expect(throws: SQLiteBackupError.remote(.checksumMismatch)) { try await drive.verifyObject("backups/a", matches: data) }
            for output in ["", "null", "{}", #"[{"Path":"a"}]"#, #"[{"Path":"../a","Size":1,"IsDir":false}]"#, #"[{"Path":"a","Size":1,"IsDir":true}]"#] {
                try fake.set("output", output)
                await #expect(throws: SQLiteBackupError.response, "\(output)") { try await drive.listObjects(prefix: "backups/") }
            }
            let before = try fake.calls().count
            for key in ["", "/a", "../a", "a/../b", "a//b", "a\nb"] {
                await #expect(throws: SQLiteBackupError.response, "\(key)") { try await drive.trashObject(key) }
            }
            #expect(try fake.calls().count == before)
        }
    }

    @Test func failuresGetTheirCode() async throws {
        try await withFake { root, fake in
            #expect(throws: SQLiteBackupError.remote(.rcloneNotInstalled)) {
                try RcloneGoogleDriveTransport(config: .default, dataRoot: root, executables: [root.appendingPathComponent("missing")])
            }
            let drive = try transport(root, fake)
            let cases: [(String, SQLiteBackupError)] = [
                ("1 Failed to create file system: didn't find section in config file", .remote(.authRequired)),
                ("1 couldn't fetch token: invalid_grant: maybe token expired?", .remote(.authRequired)),
                ("1 couldn't fetch token: Post \"https://oauth2.googleapis.com/token\": dial tcp: lookup: no such host", .remote(.network)),
                ("1 googleapi: Error 403: The user's Drive storage quota has been exceeded., storageQuotaExceeded", .remote(.quotaExceeded)),
                ("1 Failed to copyto: corrupted on transfer: md5 hashes differ", .remote(.checksumMismatch)),
                ("5 something temporary", .remote(.network)),
                ("1 secret /Users/someone", .rclone(1)),
            ]
            for (failure, expected) in cases {
                try fake.set("fail", failure)
                await #expect(throws: expected, "\(failure)") { try await drive.listObjects(prefix: "backups/") }
            }
            #expect(!SQLiteBackupError.rclone(1).localizedDescription.contains("someone"))
            #expect(BackupRemoteErrorCode.allCases.map(\.rawValue) == ["auth_required", "network", "quota_exceeded", "rclone_not_installed", "checksum_mismatch", "keychain_unavailable"])
            #expect(BackupRemoteErrorCode(SQLiteBackupError.keychain(-25308)) == .keychainUnavailable)
        }
    }

    private func connect(_ root: URL, _ fake: FakeRclone, id: String = "", secret: String = "", timeout: TimeInterval = 60) async throws {
        try await RcloneGoogleDriveTransport.connectInteractive(remoteName: "switchboard-gdrive", dataRoot: root, clientID: id, clientSecret: secret,
                                                                executables: [fake.executable], timeout: timeout)
    }

    @Test func theSignInUsesOnlyTheIsolatedSettings() async throws {
        try await withFake { root, fake in
            let config = root.appendingPathComponent("rclone.conf")
            await #expect(throws: SQLiteBackupError.remote(.rcloneNotInstalled)) {
                try await RcloneGoogleDriveTransport.connectInteractive(remoteName: "switchboard-gdrive", dataRoot: root, executables: [])
            }
            #expect(!RcloneGoogleDriveTransport.isInstalled(executables: []) && RcloneGoogleDriveTransport.isInstalled(executables: [fake.executable]))
            #expect(!FileManager.default.fileExists(atPath: config.path))

            try await connect(root, fake)
            #expect(RcloneGoogleDriveTransport.isConfigured(remoteName: "switchboard-gdrive", dataRoot: root))
            #expect(try FileManager.default.attributesOfItem(atPath: config.path)[.posixPermissions] as? Int == 0o600)
            try await connect(root, fake, id: " own-id ", secret: "own-secret")
            // The saved client stays when the fields are empty.
            try await connect(root, fake)
            let calls = try fake.calls(), start = ["config", "create", "switchboard-gdrive", "drive", "scope=drive", "config_is_local=true"]
            let own = start + ["client_id=own-id", "client_secret=own-secret", "--config"]
            #expect(calls.map { Array($0.args.prefix(9)) } == [start + ["config_shared_client_id=true", "--config", config.path], own, own])
            for call in calls {
                #expect(call.args.contains("--ask-password=false") && call.env["RCLONE_CONFIG"] == config.path && call.env["PATH"] == "/usr/bin:/bin:/usr/sbin:/sbin")
                #expect(call.env.keys.filter { $0.hasPrefix("RCLONE_") } == ["RCLONE_CONFIG"])
            }
        }
    }

    @Test func aFailedSignInKeepsThePreviousOne() async throws {
        try await withFake { root, fake in
            let config = root.appendingPathComponent("rclone.conf"), previous = "[switchboard-gdrive]\ntype = drive\ntoken = old\n"
            try Data(previous.utf8).write(to: config)
            func isUntouched() throws -> Bool { try String(contentsOf: config, encoding: .utf8) == previous }

            // rclone can end with success and no sign-in.
            try fake.set("no-token")
            await #expect(throws: SQLiteBackupError.remote(.authRequired)) { try await connect(root, fake) }
            #expect(try isUntouched())
            try fake.set("hang-sign-in")
            await #expect(throws: SQLiteBackupError.remote(.network)) { try await connect(root, fake, timeout: 0.5) }
            #expect(try isUntouched())

            let pidFile = fake.folder.appendingPathComponent("pid")
            try? FileManager.default.removeItem(at: pidFile)
            let task = Task { try await connect(root, fake) }
            for _ in 0..<1200 where !FileManager.default.fileExists(atPath: pidFile.path) { try await Task.sleep(for: .milliseconds(25)) }
            let child = try #require(Int32(String(contentsOf: pidFile, encoding: .utf8)))
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(kill(child, 0) == -1 && errno == ESRCH)
            #expect(try isUntouched())

            let own = root.appendingPathComponent("own.conf"), before = try fake.calls().count
            try FileManager.default.moveItem(at: config, to: own)
            try FileManager.default.createSymbolicLink(at: config, withDestinationURL: own)
            await #expect(throws: SQLiteBackupError.remote(.authRequired)) { try await connect(root, fake) }
            try FileManager.default.removeItem(at: config)
            try FileManager.default.linkItem(at: own, to: config)
            await #expect(throws: SQLiteBackupError.remote(.authRequired)) { try await connect(root, fake) }
            #expect(try fake.calls().count == before && isUntouched())
        }
    }

    @Test func aTimeoutAndACancellationEndTheProcess() async throws {
        try await withFake { root, fake in
            let pidFile = fake.folder.appendingPathComponent("pid")
            func pid() async throws -> Int32 {
                for _ in 0..<1200 {
                    if let text = try? String(contentsOf: pidFile, encoding: .utf8) { return try #require(Int32(text)) }
                    try await Task.sleep(for: .milliseconds(25))
                }
                throw CancellationError()
            }
            try fake.set("hang")
            await #expect(throws: SQLiteBackupError.remote(.network)) { try await transport(root, fake, timeout: 0.2).listObjects(prefix: "backups/") }

            try? FileManager.default.removeItem(at: pidFile)
            let drive = try transport(root, fake)
            let task = Task { try await drive.listObjects(prefix: "backups/") }
            let child = try await pid()
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(kill(child, 0) == -1 && errno == ESRCH)
        }
    }
}
