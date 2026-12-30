import BridgeCore
import Foundation
import SwitchboardShared
import Testing
import TestSupport

@Suite struct BridgeURLRouterTests {
    private static let chat = "0a1b2c3d-0000-4000-8000-00000000000f"

    private func route(_ text: String, isPaired: Bool = true) throws -> BridgeURLAction {
        try BridgeURLRouter.action(for: try #require(URL(string: text)), isPaired: isPaired)
    }

    @Test func knownLinks() throws {
        // The ID stays as written: the Mac Studio compares it as text.
        #expect(try route("switchboard://terminal?chat=\(Self.chat)") == .terminal(chat: Self.chat))
        #expect(try route("SWITCHBOARD://wake") == .wake)
        let address = try #require(BridgeServerAddress("studio.test.ts.net:8443"))
        // Pairing is only a proposal, also on a paired Mac.
        for isPaired in [true, false] {
            #expect(try route("switchboard://pair?host=studio.test.ts.net:8443&code=abcd-efgo", isPaired: isPaired) == .pair(address, code: "ABCDEFG0"))
        }
    }

    @Test(.tags(.critical)) func onlyAPairedBridgeActs() {
        for link in ["switchboard://terminal?chat=\(Self.chat)", "switchboard://wake"] {
            #expect(throws: BridgeURLError.notPaired) { try route(link, isPaired: false) }
        }
    }

    @Test(.tags(.critical), arguments: [
        "https://terminal?chat=\(chat)", "switchboard:terminal?chat=\(chat)", "switchboard://", "switchboard://run?cmd=ls", "switchboard://chat?id=\(chat)",
        "switchboard://terminal", "switchboard://terminal?chat=", "switchboard://terminal?chat=web%3Aa", "switchboard://terminal?chat=\(chat)%0A",
        "switchboard://terminal?chat=\(chat)&cwd=/tmp", "switchboard://terminal?chat=\(chat)&host=evil", "switchboard://terminal?chat=\(chat)&cmd=ls",
        "switchboard://terminal?chat=\(chat)&chat=\(chat)", "switchboard://terminal/x?chat=\(chat)", "switchboard://me@terminal?chat=\(chat)",
        "switchboard://terminal:22?chat=\(chat)", "switchboard://terminal?chat=\(chat)#x",
        "switchboard://pair?host=studio.ts.net", "switchboard://pair?code=ABCDEFGH", "switchboard://pair?host=studio.ts.net&code=ABCDEFG",
        "switchboard://pair?host=studio.ts.net&code=ABCDEFGU", "switchboard://pair?host=http://studio.ts.net&code=ABCDEFGH",
        "switchboard://pair?host=a%20b&code=ABCDEFGH", "switchboard://pair?host=studio.ts.net%00&code=ABCDEFGH",
        "switchboard://pair?host=me@studio.ts.net&code=ABCDEFGH", "switchboard://pair?host=studio.ts.net&code=ABCDEFGH&confirm=no", "switchboard://wake?x=1"
    ])
    func otherLinksAreRefused(_ link: String) {
        #expect(throws: BridgeURLError.invalid) { try route(link) }
    }

    @Test func previewLinksStayOnThisMac() {
        #expect(BridgeLinks.preview(localPort: 43000, path: nil)?.absoluteString == "http://localhost:43000/")
        #expect(BridgeLinks.preview(localPort: 3000, path: "/a?b=c#d")?.absoluteString == "http://localhost:3000/a?b=c#d")
        #expect(BridgeLinks.preview(localPort: 3000, path: "//evil.example/")?.host == "localhost")
        #expect(BridgeLinks.preview(localPort: 3000, path: "@evil.example/") == nil)
    }

    @Test func editorLinks() {
        let ssh = DirectSSHTarget(host: "studio.ts.net", user: "me", hostPublicKey: nil)
        func link(_ editor: DirectRemoteEditor, _ path: String, _ line: Int? = nil, _ col: Int? = nil) -> String? {
            BridgeLinks.editor(editor, ssh: ssh, path: path, line: line, col: col)?.absoluteString
        }
        #expect(link(.vscode, "/p/a b#?.ts", 12, 3) == "vscode://vscode-remote/ssh-remote+me@studio.ts.net/p/a%20b%23%3F.ts:12:3")
        #expect(link(.cursor, "/p") == "cursor://vscode-remote/ssh-remote+me@studio.ts.net/p")
        #expect(link(.zed, "/p/a.ts", 1) == "zed://ssh/me@studio.ts.net/p/a.ts:1")
        #expect(link(.vscode, "p") == nil)
        #expect(link(.vscode, "/p\n") == nil)
        #expect(BridgeLinks.editor(.vscode, ssh: DirectSSHTarget(host: "a/b", user: "me", hostPublicKey: nil), path: "/p", line: nil, col: nil) == nil)
    }
}
