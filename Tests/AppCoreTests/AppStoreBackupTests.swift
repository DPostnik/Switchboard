import CSQLite
import Foundation
import Testing
@testable import AppCore

struct AppStoreBackupTests {
    private func withStore(_ body: (AppStore, _ file: URL, _ folder: URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("metadata.sqlite"), store = AppStore(file: file)
        var state = try await store.load()
        state.chats.append(Chat(id: "chat", projectID: UUID(), title: "Title", model: "model"))
        try await store.save(state)
        try await body(store, file, root.appendingPathComponent("snapshot"))
    }
    private func names(_ folder: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }

    @Test func theCopyIsCompletePrivateAndReplacesAnOlderOne() async throws {
        try await withStore { store, _, folder in
            let copy = folder.appendingPathComponent("metadata.sqlite")
            try await store.backupForRestart(to: copy)
            var state = try await store.load()
            state.chats[0].title = "Changed"
            try await store.save(state)
            try await store.backupForRestart(to: copy)
            #expect(names(folder) == ["metadata.sqlite"])
            #expect(try FileManager.default.attributesOfItem(atPath: copy.path)[.posixPermissions] as? Int == 0o600)
            #expect(try await AppStore(file: copy).load().chats.map(\.title) == ["Changed"])
            // The store keeps working on its own file.
            #expect(try await store.load().chats.map(\.title) == ["Changed"])
        }
    }

    @Test func aReaderThatBlocksTheCheckpointLosesNothing() async throws {
        try await withStore { store, file, folder in
            var handle: OpaquePointer?
            #expect(sqlite3_open(file.path, &handle) == SQLITE_OK)
            defer { sqlite3_close(handle) }
            #expect(sqlite3_exec(handle, "BEGIN; SELECT count(*) FROM state", nil, nil, nil) == SQLITE_OK)
            var state = try await store.load()
            state.chats[0].title = "Only in the log"
            try await store.save(state)
            let copy = folder.appendingPathComponent("metadata.sqlite")
            try await store.backupForRestart(to: copy)
            #expect(try await AppStore(file: copy).load().chats.map(\.title) == ["Only in the log"])
        }
    }

    @Test func aTimeoutLeavesNoFileAndKeepsTheEarlierCopy() async throws {
        try await withStore { store, _, folder in
            let copy = folder.appendingPathComponent("metadata.sqlite")
            await #expect(throws: ClientFailure.self) { try await store.backupForRestart(to: copy, timeout: .zero) }
            #expect(names(folder).isEmpty)
            try await store.backupForRestart(to: copy)
            let bytes = try Data(contentsOf: copy)
            await #expect(throws: ClientFailure.self) { try await store.backupForRestart(to: copy, timeout: .zero) }
            #expect(try names(folder) == ["metadata.sqlite"] && Data(contentsOf: copy) == bytes)
        }
    }

    @Test func tooLittleOrUnknownFreeSpaceStopsTheCopy() async throws {
        try await withStore { store, _, folder in
            let copy = folder.appendingPathComponent("metadata.sqlite"), reserve: Int64 = 512 * 1024 * 1024
            // The reserve alone is not enough: the database needs three times its size on top.
            for free in [nil, 0, reserve] as [Int64?] {
                await #expect(throws: ClientFailure.self) { try await store.backupForRestart(to: copy, availableSpace: { _ in free }) }
            }
            await #expect(throws: ClientFailure.self) {
                try await store.backupForRestart(to: copy, minimumFreeBytes: 4 * reserve, availableSpace: { _ in 4 * reserve - 1 })
            }
            #expect(names(folder).isEmpty)
            try await store.backupForRestart(to: copy, minimumFreeBytes: 4 * reserve, availableSpace: { _ in 4 * reserve })
            #expect(names(folder) == ["metadata.sqlite"])
        }
    }
}
