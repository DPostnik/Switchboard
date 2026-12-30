import BridgeCore
import DirectRemote
import Foundation
import SwitchboardShared
import Testing

@Suite struct DirectRemoteTests {
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        var entries: [String] { lock.withLock { stored } }
        func add(_ entry: String) { lock.withLock { stored.append(entry) } }
    }

    @Test func shutdownRunsEachHandlerOnceNewestFirst() {
        let lifecycle = DirectRemoteLifecycle(), log = Log()
        lifecycle.onShutdown { log.add("server") }
        lifecycle.onShutdown { log.add("serve child") }
        #expect(log.entries.isEmpty)
        lifecycle.shutdown()
        lifecycle.shutdown()
        #expect(log.entries == ["serve child", "server"])
        // A start that loses the race with quitting is stopped at once.
        lifecycle.onShutdown { log.add("late") }
        #expect(log.entries.last == "late")
    }

    /// `scripts/direct-pair-code.sh` writes and reads these exact keys.
    @Test func adminMessagesMatchThePairingScript() throws {
        let request = try JSONDecoder().decode(DirectAdminRequest.self, from: Data(#"{"action":"mint_pair_code"}"#.utf8))
        #expect(request.action == DirectAdminRequest.mintPairCode)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        #expect(String(decoding: try encoder.encode(DirectAdminResponse(pairCode: "ABCD1234")), as: UTF8.self) == #"{"ok":true,"pairCode":"ABCD1234"}"#)
        #expect(String(decoding: try encoder.encode(DirectAdminResponse(error: "disabled")), as: UTF8.self) == #"{"error":"disabled","ok":false}"#)
    }

    @Test func theBridgeSpeaksTheSharedProtocolVersion() {
        #expect(BridgeVersionInfo(version: "1.0.0", build: "1").protocolVersion == DirectRemoteProtocol.protocolVersion)
    }
}
