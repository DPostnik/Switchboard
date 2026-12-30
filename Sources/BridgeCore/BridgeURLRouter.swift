import Foundation
import SwitchboardShared

public enum BridgeURLAction: Equatable, Sendable {
    /// The server resolves the chat; a link never names a host, a folder or a command.
    case terminal(chat: String)
    /// Only a proposal: the user must confirm it. `code` is normalized.
    case pair(BridgeServerAddress, code: String)
    case wake
}

public enum BridgeURLError: Error, Equatable, Sendable { case invalid, notPaired }

/// Reads `switchboard://` links. Any page can open one, so everything it does not know is refused:
/// `switchboard://terminal?chat=<UUID>`, `switchboard://pair?host=<address>&code=<code>` and `switchboard://wake`.
public enum BridgeURLRouter {
    private static let maxLength = 2048

    public static func action(for url: URL, isPaired: Bool) throws(BridgeURLError) -> BridgeURLAction {
        let text = url.absoluteString
        guard text.utf8.count <= maxLength, let parts = URLComponents(string: text), parts.scheme?.lowercased() == "switchboard",
              parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil, ["", "/"].contains(parts.path) else { throw .invalid }
        let items = parts.queryItems ?? []
        let values = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
        guard values.count == items.count, !values.values.contains(where: DirectRemoteProtocol.hasControlCharacters) else { throw .invalid }
        switch parts.host?.lowercased() {
        case "terminal":
            guard Set(values.keys) == ["chat"], let chat = values["chat"], UUID(uuidString: chat) != nil else { throw .invalid }
            guard isPaired else { throw .notPaired }
            return .terminal(chat: chat)
        case "pair":
            guard Set(values.keys) == ["host", "code"], let address = values["host"].flatMap(BridgeServerAddress.init),
                  let code = values["code"].map(DirectPairCode.normalized), DirectPairCode.isValid(code) else { throw .invalid }
            return .pair(address, code: code)
        case "wake":
            guard values.isEmpty else { throw .invalid }
            guard isPaired else { throw .notPaired }
            return .wake
        default: throw .invalid
        }
    }
}

/// Links that this Mac opens for a browser.
public enum BridgeLinks {
    /// A page of a forwarded port. `path` comes from a message, so it must not change the host.
    public static func preview(localPort: UInt16, path: String?) -> URL? {
        let path = path ?? "/"
        guard path.hasPrefix("/"), let url = URL(string: "http://localhost:\(localPort)" + path), url.host == "localhost", url.port == Int(localPort) else { return nil }
        return url
    }

    /// The editor's own Remote-SSH link. With a line it opens a file, without one a folder.
    public static func editor(_ editor: DirectRemoteEditor, ssh: DirectSSHTarget, path: String, line: Int?, col: Int?) -> URL? {
        guard path.hasPrefix("/"), SSHTerminalLauncher.isValid(ssh), !DirectRemoteProtocol.hasControlCharacters(path) else { return nil }
        let place = "\(ssh.user)@\(ssh.host)\(path)" + [line, line == nil ? nil : col].compactMap { $0.map { ":\($0)" } }.joined()
        var link = URLComponents()
        link.scheme = editor.rawValue
        switch editor {
        case .vscode, .cursor: link.host = "vscode-remote"; link.path = "/ssh-remote+" + place
        case .zed: link.host = "ssh"; link.path = "/" + place
        }
        return link.url
    }
}
