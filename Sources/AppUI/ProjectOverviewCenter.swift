import Foundation
import Observation
import AppCore

/// What the Overview page shows from one project's data file.
struct ProjectOverviewSnapshot: Equatable, Sendable {
    /// The last good data; kept when a newer file cannot be read.
    var overview: ProjectOverview?
    var failure: ProjectOverviewFile.Failure?
    /// The cards that have not expired.
    var cards: [ProjectOverview.Card] = []
    var stale = false

    init(overview: ProjectOverview?, failure: ProjectOverviewFile.Failure?, now: Date) {
        self.overview = overview; self.failure = failure
        cards = overview?.activeCards(at: now) ?? []
        stale = overview?.isStale(at: now) ?? false
    }

    /// When this snapshot changes by itself: a card expires or the data becomes out of date.
    func nextChange(after now: Date) -> Date? {
        (cards.compactMap(\.expiresAt) + [stale ? nil : overview?.generatedAt.addingTimeInterval(ProjectOverview.staleAfter)].compactMap { $0 })
            .filter { $0 > now }.min()
    }
}

/// Reads the data files of projects with the Overview module, off the main thread, and watches their folders.
@MainActor @Observable final class ProjectOverviewCenter {
    private(set) var snapshots: [UUID: ProjectOverviewSnapshot] = [:]
    @ObservationIgnored private weak var model: WorkspaceModel?
    @ObservationIgnored private let reader = ProjectOverviewReader()
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var refreshing = false
    @ObservationIgnored private var refreshAgain = false
    /// A file rewritten in place changes no folder entry, so a slow poll backs up the watcher.
    private static let pollInterval: TimeInterval = 30

    func start(model: WorkspaceModel) {
        self.model = model
        Task { await refresh() }
    }

    func refresh(now: Date? = nil) async {
        guard !refreshing else { refreshAgain = true; return }
        refreshing = true
        defer { refreshing = false }
        repeat {
            refreshAgain = false
            guard let model else { return }
            let results = await reader.read(Self.sources(model.state.projects)) { [weak self] in
                Task { @MainActor in await self?.refresh() }
            }
            let now = now ?? Date()
            // A module switched off while the files were read must not come back.
            let current = Set(Self.sources(model.state.projects))
            let next = Dictionary(uniqueKeysWithValues: results.filter { current.contains($0.source) }.map {
                ($0.source.id, ProjectOverviewSnapshot(overview: $0.overview, failure: $0.failure, now: now))
            })
            if next != snapshots {
                snapshots = next
                model.refreshDockBadge()
                await model.linkAttentionToCards()
            }
            model.overviewActions.reconcile()
            schedule(now: now)
        } while refreshAgain
    }

    /// Returns after a read that began after this call, so a file written before it is taken into account.
    func reread() async {
        while refreshing { try? await Task.sleep(for: .milliseconds(20)) }
        await refresh()
    }

    private func schedule(now: Date) {
        timer?.cancel(); timer = nil
        guard !snapshots.isEmpty else { return }
        let next = snapshots.values.compactMap { $0.nextChange(after: now) }.min().map { $0.timeIntervalSince(now) } ?? Self.pollInterval
        let delay = min(Self.pollInterval, max(1, next))
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            // `refresh` replaces the timer, so it must not run inside the task that `schedule` cancels.
            Task { await self?.refresh() }
        }
    }

    private static func sources(_ projects: [Project]) -> [ProjectOverviewReader.Source] {
        projects.compactMap { project in
            guard let module = project.overview, module.enabled else { return nil }
            return .init(id: project.id, project: project.path, file: module.resolvedDataFile)
        }
    }
}

/// Keeps the last good data, the file fingerprint and the folder watcher of each source.
actor ProjectOverviewReader {
    struct Source: Hashable, Sendable {
        let id: UUID
        let project: String
        let file: String
    }
    struct Output: Sendable {
        let source: Source
        let overview: ProjectOverview?
        let failure: ProjectOverviewFile.Failure?
    }
    private struct Entry {
        var overview: ProjectOverview?
        var failure: ProjectOverviewFile.Failure?
        var fingerprint: ProjectOverviewFile.Fingerprint?
        var watcher: (inode: UInt64, source: any DispatchSourceFileSystemObject)?
    }
    private var entries: [Source: Entry] = [:]

    deinit { for entry in entries.values { entry.watcher?.source.cancel() } }

    func read(_ sources: [Source], onChange: @escaping @Sendable () -> Void) -> [Output] {
        for source in entries.keys where !sources.contains(source) {
            entries.removeValue(forKey: source)?.watcher?.source.cancel()
        }
        return sources.map { source in
            var entry = entries[source] ?? Entry()
            update(&entry, source, onChange: onChange)
            entries[source] = entry
            return Output(source: source, overview: entry.overview, failure: entry.failure)
        }
    }

    private func update(_ entry: inout Entry, _ source: Source, onChange: @escaping @Sendable () -> Void) {
        do throws(ProjectOverviewFile.Failure) {
            let folder = try ProjectOverviewFile.openFolder(project: source.project, file: source.file)
            // The watcher starts before the read, so a file replaced in between is noticed.
            let watched = watch(folder, &entry, onChange: onChange)
            defer { if !watched { close(folder) } }
            guard let (fingerprint, result) = try ProjectOverviewFile.read(folder: folder, file: source.file, known: entry.fingerprint) else { return }
            entry.fingerprint = fingerprint
            switch result {
            case .success(let overview): entry.overview = overview; entry.failure = nil
            case .failure(let failure):
                entry.failure = failure
                // A newer format replaces the blocks; any other failure keeps the last good data.
                if failure == .invalid(.unsupportedVersion) { entry.overview = nil }
            }
        } catch {
            entry.failure = error
            entry.fingerprint = nil
        }
    }

    /// True when a new watcher took over the descriptor and closes it.
    private func watch(_ folder: Int32, _ entry: inout Entry, onChange: @escaping @Sendable () -> Void) -> Bool {
        var info = stat()
        guard fstat(folder, &info) == 0 else { return false }
        if entry.watcher?.inode == UInt64(info.st_ino) { return false }
        entry.watcher?.source.cancel()
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: folder, eventMask: [.write, .rename, .delete], queue: .global(qos: .utility))
        source.setEventHandler(handler: onChange)
        source.setCancelHandler { close(folder) }
        source.resume()
        entry.watcher = (UInt64(info.st_ino), source)
        return true
    }
}
