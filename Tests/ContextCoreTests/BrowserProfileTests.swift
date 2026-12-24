import CryptoKit
import Foundation
import Testing
import AgentContract
import CodexAdapter
@testable import ContextCore

private struct ProfileFixture {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("profiles-" + UUID().uuidString)
    var store: BrowserProfileStore { .init(root: root) }
    let a = AgentSessionReference(connection: .originalCodex, nativeID: "a")
    let b = AgentSessionReference(connection: .originalCodex, nativeID: "b")
    func start(_ session: AgentSessionReference) throws -> BrowserProfileGrant {
        let grant = try store.prepareNew(project: root.path, connection: session.connection)
        try store.acknowledge(grant, session: session)
        return grant
    }
    func cleanup() { try? FileManager.default.removeItem(at: root) }
}

@Test func reusableProfilesPreserveDirectoryAndRejectOldOwnerAcrossRestart() throws {
    let f = ProfileFixture(); defer { f.cleanup() }
    let first = try f.start(f.a)
    try f.store.rename(session: f.a, name: "Work")
    let path = f.store.environment(first.environment).appendingPathComponent("testing-profile")
    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
    try Data("fixture site state".utf8).write(to: path.appendingPathComponent("fixture"))
    #expect(throws: BrowserProfileError.busy) {
        try f.store.prepareNew(project: f.root.path, connection: .originalCodex, selection: .init(id: first.environment), verifyClosed: { _ in })
    }
    try f.store.release(session: f.a, verifyClosed: { #expect($0 == f.store.environment(first.environment)) })
    let reloaded = BrowserProfileStore(root: f.root)
    let next = try reloaded.prepareNew(project: f.root.path, connection: .originalCodex, selection: .init(id: first.environment), verifyClosed: { _ in })
    #expect(next.environment == first.environment && next.generation != first.generation)
    #expect(throws: BrowserProfileError.released) { try reloaded.validate(first, environment: first.environment) }
    #expect(throws: BrowserProfileError.released) { try reloaded.validate(next, environment: next.environment) }
    try reloaded.acknowledge(next, session: f.b)
    try reloaded.validate(next, environment: next.environment)
    #expect(throws: BrowserProfileError.released) { try reloaded.prepare(session: f.a, project: f.root.path) }
    #expect(try Data(contentsOf: path.appendingPathComponent("fixture")) == Data("fixture site state".utf8))
}

@Test func profileBindingMigrationIsConnectionScopedAndPreservesLegacyDirectory() throws {
    let f = ProfileFixture(); defer { f.cleanup() }
    let legacy = try BrowserEnvironmentStore.environment(session: f.a.nativeID, root: f.root)
    let first = try f.store.prepare(session: f.a, project: f.root.path)
    #expect(first.environment == legacy)
    try f.store.acknowledge(first, session: f.a)
    let other = AgentSessionReference(connection: .init(agent: .codex, id: UUID()), nativeID: f.a.nativeID)
    let second = try f.store.prepare(session: other, project: f.root.path)
    #expect(second.environment != legacy)
    #expect(BrowserProfileStore.key(f.a) != BrowserProfileStore.key(other))
    #expect(try BrowserEnvironmentStore.existingEnvironment(session: f.a.nativeID, root: f.root)?.lastPathComponent == legacy.uuidString.lowercased())
    #expect(throws: BrowserProfileError.scope) { try f.store.prepare(session: f.a, project: f.root.appendingPathComponent("another-project").path) }
}

@Test func memoizedProfileKeyKeepsPersistedFormat() throws {
    let session = AgentSessionReference(connection: .init(agent: .codex, id: UUID()), nativeID: "memo-" + UUID().uuidString)
    let data = try JSONEncoder().encode([session.connection.agent.rawValue, session.connection.id.uuidString.lowercased(), session.nativeID])
    let expected = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    #expect(BrowserProfileStore.key(session) == expected)
    #expect(BrowserProfileStore.key(session) == expected)
    #expect(BrowserProfileStore.key(.init(connection: session.connection, nativeID: session.nativeID + "x")) != expected)
}

@Test func profileChangeRequiresClosedChromeAndAcknowledgementBeforeDispatch() throws {
    let f = ProfileFixture(); defer { f.cleanup() }
    let first = try f.start(f.a)
    #expect(throws: BrowserProfileError.closeFirst) {
        try f.store.select(nil, session: f.a, project: f.root.path) { _ in throw BrowserProfileError.closeFirst }
    }
    #expect(try f.store.ownedGrant(session: f.a) == first)
    try f.store.select(nil, session: f.a, project: f.root.path, verifyClosed: { _ in })
    #expect(throws: BrowserProfileError.released) { try f.store.validate(first, environment: first.environment) }
    let next = try f.store.prepare(session: f.a, project: f.root.path)
    #expect(next.environment != first.environment)
    #expect(throws: BrowserProfileError.uncertain) { try f.store.prepare(session: f.a, project: f.root.path) }
    #expect(throws: BrowserProfileError.released) { try f.store.validate(next, environment: next.environment) }
    try f.store.acknowledge(next, session: f.a)
    #expect(try f.store.prepare(session: f.a, project: f.root.path) == next)
    #expect(throws: BrowserProfileError.uncertain) { try f.store.acknowledge(first, session: f.a) }
}

@Test func profileLocksAndUncertaintyNeverAffectIndependentProfile() throws {
    let f = ProfileFixture(); defer { f.cleanup() }
    let a = try f.start(f.a), b = try f.start(f.b)
    let held = try BrowserProfileFileLock(directory: f.store.environment(a.environment), name: "operation.lock")
    #expect(throws: BrowserProfileError.busy) { try f.store.humanControl(session: f.a, take: true) }
    try f.store.humanControl(session: f.b, take: true)
    #expect(try f.store.current(session: f.b)?.state == .human)
    held.release()
    let fence = f.store.environment(a.environment).appendingPathComponent("executor-in-flight.json")
    try Data("{}".utf8).write(to: fence)
    #expect(throws: BrowserProfileError.uncertain) { try f.store.humanControl(session: f.a, take: true) }
    try f.store.validate(a, environment: a.environment)
    #expect(throws: BrowserProfileError.released) { try f.store.validate(b, environment: b.environment, allowHuman: true) }
}

@Test func humanControlRotatesLeaseAndReturnRequiresExplicitActivation() throws {
    let f = ProfileFixture(); defer { f.cleanup() }
    let first = try f.start(f.a)
    try f.store.humanControl(session: f.a, take: true)
    let human = try f.store.ownedGrant(session: f.a, allowHuman: true)
    #expect(human.generation != first.generation)
    #expect(throws: BrowserProfileError.released) { try f.store.validate(human, environment: human.environment) }
    try f.store.validate(human, environment: human.environment, allowHuman: true)
    try f.store.humanControl(session: f.a, take: false)
    let returned = try f.store.prepare(session: f.a, project: f.root.path)
    try f.store.acknowledge(returned, session: f.a)
    #expect(returned.generation != human.generation)
    try f.store.validate(returned, environment: returned.environment)
}

@Test func profileCatalogCorruptionAndForeignScopeFailClosed() throws {
    let f = ProfileFixture(); defer { f.cleanup() }
    let first = try f.start(f.a)
    try f.store.rename(session: f.a, name: "Work")
    try f.store.release(session: f.a, verifyClosed: { _ in })
    #expect(try f.store.profiles(project: f.root.appendingPathComponent("other").path, connection: .originalCodex).isEmpty)
    #expect(throws: BrowserProfileError.scope) {
        try f.store.select(first.environment, session: .init(connection: .init(agent: .claudeCode, id: UUID()), nativeID: "a"), project: f.root.path, verifyClosed: { _ in })
    }
    try Data("{broken}".utf8).write(to: f.root.appendingPathComponent("profiles.json"))
    #expect(throws: BrowserProfileError.storage) { try f.store.prepare(session: f.a, project: f.root.path) }
    #expect(throws: BrowserProfileError.storage) { try f.store.validate(nil, environment: first.environment) }
}

@Test func browserProfileErrorsHavePairedLocalizedRecovery() {
    for error in BrowserProfileError.allCases {
        #expect(!error.message(language: .russian).isEmpty)
        #expect(!error.message(language: .english).isEmpty)
        #expect(error.message(language: .russian) != error.message(language: .english))
    }
}

@Test func browserProfileSelectionRejectsUnsupportedProvidersAndScheduledJobs() {
    let context = AgentContext(connection: .originalCodex, accountRevision: UUID())
    func descriptor(_ capabilities: Set<AgentCapability>) -> AgentDescriptor {
        .init(context: context, identityMode: .appOwnedHome, capabilities: capabilities, permissions: .codexProjectPolicy, routes: [.direct])
    }
    func request(_ kind: AgentExecutionRequest.Kind) -> AgentExecutionRequest {
        .init(conversation: .init(), kind: kind, prompt: "", projectPath: "/tmp", permissions: .workspaceWrite(root: "/tmp", network: false, approval: .ask),
              model: .init(context: context, model: ""), route: .direct, browserProfile: .init(id: UUID()))
    }
    #expect(descriptor([.interactiveSessions]).validate(request(.interactive)) == .unsupported(.browserProfiles))
    #expect(descriptor([.interactiveSessions, .browserProfiles]).validate(request(.interactive)) == nil)
    #expect(descriptor([.scheduledExecution, .browserProfiles]).validate(request(.scheduled)) == .invalidInput)
}

@Test func runningBrowsersReportOnlyVerifiedChromeForTestingOfBoundSessions() throws {
    let f = ProfileFixture(); defer { f.cleanup() }
    let first = try f.start(f.a), second = try f.start(f.b)
    let chrome = f.root.appendingPathComponent("chrome-for-testing/154/chrome-mac-arm64/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing").path
    func record(_ grant: BrowserProfileGrant, pid: Int, executable: String) throws {
        let directory = f.store.environment(grant.environment)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["pid": pid, "executable": executable])
            .write(to: directory.appendingPathComponent("testing-chrome-owner.json"))
    }
    try record(first, pid: 101, executable: chrome)
    try record(second, pid: 202, executable: chrome)
    // PID 202 now belongs to another program: it is not reported as this chat's browser.
    let paths: [Int32: String] = [101: chrome, 202: "/bin/sleep"]
    #expect(f.store.runningBrowsers { paths[$0] } == [BrowserProfileStore.key(f.a): 101])
    try record(second, pid: 202, executable: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
    #expect(f.store.runningBrowsers { _ in "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" }.isEmpty)
    #expect(BrowserProfileStore.executablePath(getpid()) != nil)
}

@Test func catalogIsReusedWhileProfilesFileKeepsItsModificationTimeAndSize() throws {
    let f = ProfileFixture(); defer { f.cleanup() }
    _ = try f.start(f.a)
    try f.store.rename(session: f.a, name: "Work")
    let file = f.root.appendingPathComponent("profiles.json")
    let fixed = Date(timeIntervalSince1970: 1_700_000_000)
    try FileManager.default.setAttributes([.modificationDate: fixed], ofItemAtPath: file.path)
    #expect(try f.store.current(session: f.a)?.name == "Work")
    // Same size and mtime: the parsed catalog is reused and a byte-level edit stays invisible.
    let bytes = try Data(contentsOf: file)
    let edited = Data(String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "\"Work\"", with: "\"Wonk\"").utf8)
    #expect(edited.count == bytes.count && edited != bytes)
    try edited.write(to: file)
    try FileManager.default.setAttributes([.modificationDate: fixed], ofItemAtPath: file.path)
    #expect(try f.store.current(session: f.a)?.name == "Work")
    // A new mtime is read again; a change through the store is visible at once.
    try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
    #expect(try f.store.current(session: f.a)?.name == "Wonk")
    try f.store.rename(session: f.a, name: "Home")
    #expect(try f.store.current(session: f.a)?.name == "Home")
    #expect(try BrowserProfileStore(root: f.root).current(session: f.a)?.name == "Home")
}

@Test func unchangedCatalogIsNotRewritten() throws {
    let f = ProfileFixture(); defer { f.cleanup() }
    let grant = try f.start(f.a)
    let path = f.root.appendingPathComponent("profiles.json")
    func identity() throws -> (inode: Int, modified: Date?) {
        let attributes = try FileManager.default.attributesOfItem(atPath: path.path)
        return ((attributes[.systemFileNumber] as? NSNumber)?.intValue ?? -1, attributes[.modificationDate] as? Date)
    }
    let before = try identity()
    // A repeated acknowledgement (every CLI start) leaves the catalog as it was: no atomic replace, no fsync.
    try f.store.acknowledge(grant, session: f.a)
    #expect(try identity() == before)
    // A real change is still written.
    try f.store.rename(session: f.a, name: "Work")
    #expect(try identity().inode != before.inode)
    #expect(try f.store.current(session: f.a)?.name == "Work")
}


@Test func sweepPrunesOldAndExcessInactiveEnvironmentsWhileProtectingActiveNamedAndLive() throws {
    let f = ProfileFixture(); defer { f.cleanup() }
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let cachesRoot = f.root.appendingPathComponent("test-caches/browser", isDirectory: true)
    let legacyCaches = f.root.appendingPathComponent("test-caches/Context Desk", isDirectory: true)
    try FileManager.default.createDirectory(at: legacyCaches, withIntermediateDirectories: true)

    func setAge(_ env: UUID, daysAgo: Double) throws {
        let dir = f.store.environment(env)
        let date = now.addingTimeInterval(-daysAgo * 86_400)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("testing-profile/Default", isDirectory: true), withIntermediateDirectories: true)
        for rel in ["", "operation.lock", "testing-profile", "testing-profile/Default"] {
            let p = rel.isEmpty ? dir.path : dir.appendingPathComponent(rel).path
            if FileManager.default.fileExists(atPath: p) {
                try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: p)
            }
        }
    }

    // 1. Active chat session (old mtime, must be protected).
    let activeGrant = try f.start(f.a)
    try setAge(activeGrant.environment, daysAgo: 30)

    // 2. Named profile (archived/inactive session, old mtime, must be protected).
    let namedSession = AgentSessionReference(connection: .originalCodex, nativeID: "named-thread")
    let namedGrant = try f.start(namedSession)
    try f.store.rename(session: namedSession, name: "Reusable")
    try setAge(namedGrant.environment, daysAgo: 45)

    // 3. Live Chrome session (inactive, old mtime, must be protected).
    let liveSession = AgentSessionReference(connection: .originalCodex, nativeID: "live-thread")
    let liveGrant = try f.start(liveSession)
    let chromePath = f.root.appendingPathComponent("chrome-for-testing/135/chrome-mac-arm64/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing").path
    try JSONSerialization.data(withJSONObject: ["pid": 555, "executable": chromePath])
        .write(to: f.store.environment(liveGrant.environment).appendingPathComponent("testing-chrome-owner.json"))
    try setAge(liveGrant.environment, daysAgo: 40)

    // 4. Three inactive unnamed sessions: 2 recent (LRU cap = 1 keeps only the newest), 1 expired (20 days old).
    let recentKeep = AgentSessionReference(connection: .originalCodex, nativeID: "recent-keep")
    let recentKeepGrant = try f.start(recentKeep)
    try setAge(recentKeepGrant.environment, daysAgo: 1)

    let recentEvict = AgentSessionReference(connection: .originalCodex, nativeID: "recent-evict")
    let recentEvictGrant = try f.start(recentEvict)
    try setAge(recentEvictGrant.environment, daysAgo: 3)

    let expired = AgentSessionReference(connection: .originalCodex, nativeID: "expired-thread")
    let expiredGrant = try f.start(expired)
    try setAge(expiredGrant.environment, daysAgo: 20)

    // Create matching cache mirrors + one orphaned cache mirror.
    let orphanCacheID = UUID().uuidString.lowercased()
    for id in [recentEvictGrant.environment.uuidString.lowercased(), expiredGrant.environment.uuidString.lowercased(), orphanCacheID] {
        try FileManager.default.createDirectory(at: cachesRoot.appendingPathComponent("environments/\(id)", isDirectory: true), withIntermediateDirectories: true)
    }

    // Add transient Chrome bloat to the kept active profile.
    let bloatDir = f.store.environment(activeGrant.environment).appendingPathComponent("testing-profile/BrowserMetrics", isDirectory: true)
    try FileManager.default.createDirectory(at: bloatDir, withIntermediateDirectories: true)
    let cookiesFile = f.store.environment(activeGrant.environment).appendingPathComponent("testing-profile/Default/Cookies")
    try Data("cookies".utf8).write(to: cookiesFile)

    let result = f.store.sweep(
        activeSessionKeys: [BrowserProfileStore.key(f.a)],
        retention: 14 * 86_400,
        maxInactiveEnvironments: 1,
        cachesRoot: cachesRoot,
        legacyCachesRoot: legacyCaches,
        now: now,
        executablePath: { $0 == 555 ? chromePath : nil }
    )

    #expect(result.prunedEnvironments == 2)
    #expect(result.prunedCaches == 3)
    #expect(result.trimmedProfiles == 1)
    #expect(result.removedLegacyCaches == true)

    // Protected environments survive.
    #expect(FileManager.default.fileExists(atPath: f.store.environment(activeGrant.environment).path))
    #expect(FileManager.default.fileExists(atPath: f.store.environment(namedGrant.environment).path))
    #expect(FileManager.default.fileExists(atPath: f.store.environment(liveGrant.environment).path))
    #expect(FileManager.default.fileExists(atPath: f.store.environment(recentKeepGrant.environment).path))

    // Evicted and expired environments + their caches + legacy cache are removed.
    #expect(!FileManager.default.fileExists(atPath: f.store.environment(recentEvictGrant.environment).path))
    #expect(!FileManager.default.fileExists(atPath: f.store.environment(expiredGrant.environment).path))
    #expect(!FileManager.default.fileExists(atPath: cachesRoot.appendingPathComponent("environments/\(orphanCacheID)").path))
    #expect(!FileManager.default.fileExists(atPath: legacyCaches.path))

    // Transient bloat was trimmed while Cookies stayed intact.
    #expect(!FileManager.default.fileExists(atPath: bloatDir.path))
    #expect(FileManager.default.fileExists(atPath: cookiesFile.path))

    // Catalog stays consistent after pruning.
    #expect(try f.store.current(session: f.a)?.id == activeGrant.environment)
    #expect(try f.store.current(session: recentEvict) == nil)
    #expect(try f.store.current(session: expired) == nil)
}

@Test func pruneDeletedSessionRemovesUnnamedClosedEnvironmentAndReleasesNamedProfile() throws {
    let f = ProfileFixture(); defer { f.cleanup() }
    let cachesRoot = f.root.appendingPathComponent("test-caches/browser", isDirectory: true)

    let unnamedGrant = try f.start(f.a)
    let unnamedID = unnamedGrant.environment.uuidString.lowercased()
    let unnamedCache = cachesRoot.appendingPathComponent("environments/\(unnamedID)", isDirectory: true)
    try FileManager.default.createDirectory(at: unnamedCache, withIntermediateDirectories: true)

    let namedGrant = try f.start(f.b)
    try f.store.rename(session: f.b, name: "KeepMe")

    #expect(f.store.pruneDeletedSession(f.a, cachesRoot: cachesRoot, executablePath: { _ in nil }))
    #expect(!FileManager.default.fileExists(atPath: f.store.environment(unnamedGrant.environment).path))
    #expect(!FileManager.default.fileExists(atPath: unnamedCache.path))
    #expect(try f.store.current(session: f.a) == nil)

    #expect(f.store.pruneDeletedSession(f.b, cachesRoot: cachesRoot, executablePath: { _ in nil }))
    #expect(FileManager.default.fileExists(atPath: f.store.environment(namedGrant.environment).path))
    let namedProfiles = try f.store.profiles(project: f.root.path, connection: .originalCodex)
    #expect(namedProfiles.count == 1)
    #expect(namedProfiles[0].owner == nil)
    #expect(namedProfiles[0].state == .available)
}

/// Runs a check before each removal, while the sweep must still hold its locks.
private final class ProbingFileManager: FileManager, @unchecked Sendable {
    var beforeRemoval: (URL) -> Void = { _ in }
    override func removeItem(at url: URL) throws { beforeRemoval(url); try super.removeItem(at: url) }
}
private func isLocked(_ file: URL) -> Bool {
    let descriptor = open(file.path, O_RDWR | O_CLOEXEC)
    guard descriptor >= 0 else { return false }
    defer { close(descriptor) }
    guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { return errno == EWOULDBLOCK }
    flock(descriptor, LOCK_UN)
    return false
}

@Test func sweepHoldsBothLocksOfEveryEnvironmentUntilItIsRemoved() throws {
    let f = ProfileFixture(); defer { f.cleanup() }
    let environments = [f.store.environment(try f.start(f.a).environment), f.store.environment(try f.start(f.b).environment)]
    // A runtime that has not started yet leaves no executor.lock; the sweep must still shut it out.
    #expect(environments.allSatisfy { !FileManager.default.fileExists(atPath: $0.appendingPathComponent("executor.lock").path) })
    let files = ProbingFileManager()
    var removed: [URL] = []
    files.beforeRemoval = { url in
        guard let index = environments.firstIndex(where: { $0.path == url.path }) else { return }
        // Locks of both environments are held from the first removal on, and the catalog no longer lists them.
        for environment in environments where !removed.contains(environment) {
            #expect(isLocked(environment.appendingPathComponent("operation.lock")) && isLocked(environment.appendingPathComponent("executor.lock")))
        }
        #expect((try? f.store.current(session: f.a)) == .some(nil) && (try? f.store.current(session: f.b)) == .some(nil))
        removed.append(environments[index])
    }
    let result = f.store.sweep(activeSessionKeys: [], maxInactiveEnvironments: 0, cachesRoot: nil, legacyCachesRoot: nil,
                               executablePath: { _ in nil }, fileManager: files)
    #expect(result.prunedEnvironments == 2 && removed.count == 2)
}

@Test func sweepKeepsAnEnvironmentWhoseExecutorIsRunning() throws {
    let f = ProfileFixture(); defer { f.cleanup() }
    let busy = try f.start(f.a), idle = try f.start(f.b)
    let lock = try BrowserProfileFileLock(directory: f.store.environment(busy.environment), name: "executor.lock")
    let result = f.store.sweep(activeSessionKeys: [], maxInactiveEnvironments: 0, cachesRoot: nil, legacyCachesRoot: nil, executablePath: { _ in nil })
    #expect(result.prunedEnvironments == 1)
    #expect(FileManager.default.fileExists(atPath: f.store.environment(busy.environment).path))
    #expect(!FileManager.default.fileExists(atPath: f.store.environment(idle.environment).path))
    #expect(try f.store.current(session: f.a)?.id == busy.environment)
    #expect(!isLocked(f.store.environment(busy.environment).appendingPathComponent("operation.lock")))
    lock.release()
}

@Test func oneSweepHoldsTheLocksOfALimitedNumberOfEnvironments() throws {
    let f = ProfileFixture(); defer { f.cleanup() }
    let ids = (0..<66).map { _ in UUID() }
    for (index, id) in ids.enumerated() {
        try FileManager.default.createDirectory(at: f.store.environment(id), withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -Double(index) * 60)], ofItemAtPath: f.store.environment(id).path)
    }
    func sweep() -> Int {
        f.store.sweep(activeSessionKeys: [], maxInactiveEnvironments: 0, cachesRoot: nil, legacyCachesRoot: nil, executablePath: { _ in nil }).prunedEnvironments
    }
    #expect(sweep() == 64)
    #expect(ids.prefix(2).allSatisfy { FileManager.default.fileExists(atPath: f.store.environment($0).path) })
    #expect(sweep() == 2)
}
