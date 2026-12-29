import Foundation

public struct AgentConnectionConfiguration: Sendable {
    public let executable: URL?
    public let home: URL
    public let resources: URL?
    public let browserEnabled: Bool
    /// Lets interactive chats with the My Chrome add-on drive the user's own Chrome through the Switchboard extension.
    public let userChromeEnabled: Bool
    public init(executable: URL? = nil, home: URL, resources: URL? = nil, browserEnabled: Bool = false,
                userChromeEnabled: Bool = false) {
        self.executable = executable; self.home = home; self.resources = resources
        self.browserEnabled = browserEnabled; self.userChromeEnabled = userChromeEnabled
    }
}

public struct AgentSummaryFragment: Codable, Sendable {
    public let reference: String
    public let kind: String
    public let text: String
    public init(reference: String, kind: String, text: String) { self.reference = reference; self.kind = kind; self.text = text }
}

public struct AgentSummarySource: Sendable {
    public let digest: String
    public let fragments: [AgentSummaryFragment]
    public let turnDates: [String: Double]
    public let omittedDetails: Bool
    public init(digest: String, fragments: [AgentSummaryFragment], turnDates: [String: Double], omittedDetails: Bool) {
        self.digest = digest; self.fragments = fragments; self.turnDates = turnDates; self.omittedDetails = omittedDetails
    }
}

/// Read-only project inspection for an isolated generation. An adapter grants it only inside the external boundary and
/// otherwise runs the generation without tools.
public struct AgentReadOnlyProjectAccess: Sendable {
    public let projectDirectory: URL
    /// `ChatDirectoryRuntime/server.py` and its arguments, exposing `list_backlog` only; nil attaches no MCP server.
    public let backlogServerArguments: [String]?
    public let maxTurns: Int
    public init(projectDirectory: URL, backlogServerArguments: [String]? = nil, maxTurns: Int = 15) {
        self.projectDirectory = projectDirectory; self.backlogServerArguments = backlogServerArguments; self.maxTurns = maxTurns
    }
}

public struct AgentGenerationEnvironment: Sendable {
    public let executable: URL?
    public let home: URL
    public let workspace: URL
    public let recipeDirectory: URL?
    /// Only `.planReviewV1` uses it; every other recipe stays without tools.
    public let readOnlyProject: AgentReadOnlyProjectAccess?
    /// App bundle resources (`SandboxRuntime` for the external boundary).
    public let resources: URL?
    public init(executable: URL?, home: URL, workspace: URL, recipeDirectory: URL? = nil,
                readOnlyProject: AgentReadOnlyProjectAccess? = nil, resources: URL? = nil) {
        self.executable = executable; self.home = home; self.workspace = workspace; self.recipeDirectory = recipeDirectory
        self.readOnlyProject = readOnlyProject; self.resources = resources
    }
}
