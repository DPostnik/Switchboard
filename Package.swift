// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "WorkspaceApp",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "WorkspaceApp", targets: ["AppMain"]),
        .executable(name: "SwitchboardBridge", targets: ["BridgeApp"])
    ],
    dependencies: [.package(url: "https://github.com/dduan/TOMLDecoder.git", exact: "0.4.5")],
    targets: [
        .target(name: "AgentContract"),
        // Vendored from github.com/DPostnik/fringe Packages/FringeProtocol; protocol version pinned by FringeProtocol.version.
        .target(name: "FringeProtocol"),
        .systemLibrary(name: "CSQLite"),
        // Foundation only: the MacBook bridge links it without AppCore and SQLite.
        .target(name: "SwitchboardShared"),
        .target(name: "AppCore", dependencies: ["AgentContract", "CSQLite", "SwitchboardShared"]),
        .target(name: "ClaudeAdapter", dependencies: ["AgentContract", "AppCore"]),
        .target(name: "CodexAdapter", dependencies: ["AgentContract", "AppCore"]),
        // Generic Agent Client Protocol v1 client (Gemini CLI first); imported only by the app's AgentIntegrationFactory.
        .target(name: "ACPAdapter", dependencies: ["AgentContract", "AppCore"]),
        .target(name: "AppTranscript", dependencies: ["AppCore"]),
        .target(name: "DirectRemote", dependencies: ["SwitchboardShared", "AppCore", "AgentContract"]),
        .target(name: "AppUI", dependencies: ["AppCore", "AppTranscript", "CodexAdapter", "ClaudeAdapter", "ACPAdapter", "FringeProtocol", "DirectRemote"]),
        .executableTarget(name: "AppMain", dependencies: ["AppUI"]),
        .target(name: "BridgeCore", dependencies: ["SwitchboardShared"]),
        .executableTarget(name: "BridgeApp", dependencies: ["BridgeCore", "SwitchboardShared"]),
        .target(name: "TestSupport", dependencies: ["AgentContract", "AppCore", "CodexAdapter"], path: "Tests/TestSupport"),
        .testTarget(name: "AppCoreTests", dependencies: ["AgentContract", "AppCore", "CodexAdapter", "ClaudeAdapter", "ACPAdapter", "AppTranscript", "FringeProtocol", "TOMLDecoder", "TestSupport", "SwitchboardShared", "DirectRemote", "BridgeCore"]),
        .testTarget(name: "AppUITests", dependencies: ["AgentContract", "AppCore", "CodexAdapter", "ClaudeAdapter", "ACPAdapter", "AppTranscript", "AppUI", "FringeProtocol", "TestSupport", "SwitchboardShared", "DirectRemote", "BridgeCore"])
    ]
)
