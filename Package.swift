// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ContextDesk",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "ContextDesk", targets: ["ContextDeskMain"]),
        .executable(name: "context-probe", targets: ["ContextProbe"])
    ],
    dependencies: [.package(url: "https://github.com/dduan/TOMLDecoder.git", exact: "0.4.5")],
    targets: [
        .target(name: "AgentContract"),
        // Vendored from github.com/DPostnik/fringe Packages/FringeProtocol; protocol version pinned by FringeProtocol.version.
        .target(name: "FringeProtocol"),
        .systemLibrary(name: "CSQLite"),
        .target(name: "ContextCore", dependencies: ["AgentContract", "CSQLite", "TOMLDecoder"]),
        .target(name: "ClaudeAdapter", dependencies: ["AgentContract", "ContextCore"]),
        .target(name: "CodexAdapter", dependencies: ["AgentContract", "ContextCore"]),
        // Generic Agent Client Protocol v1 client (Gemini CLI first); imported only by the app's AgentIntegrationFactory.
        .target(name: "ACPAdapter", dependencies: ["AgentContract", "ContextCore"]),
        .target(name: "ContextTranscript", dependencies: ["ContextCore"]),
        .target(name: "ContextDesk", dependencies: ["ContextCore", "ContextTranscript", "CodexAdapter", "ClaudeAdapter", "ACPAdapter", "FringeProtocol"]),
        .executableTarget(name: "ContextDeskMain", dependencies: ["ContextDesk"]),
        .executableTarget(name: "ContextProbe", dependencies: ["ContextCore", "CodexAdapter"]),
        .target(name: "TestSupport", dependencies: ["AgentContract", "ContextCore", "CodexAdapter"], path: "Tests/TestSupport"),
        .testTarget(name: "ContextCoreTests", dependencies: ["AgentContract", "ContextCore", "CodexAdapter", "ClaudeAdapter", "ACPAdapter", "ContextTranscript", "FringeProtocol", "TestSupport"]),
        .testTarget(name: "ContextDeskTests", dependencies: ["AgentContract", "ContextCore", "CodexAdapter", "ClaudeAdapter", "ACPAdapter", "ContextTranscript", "ContextDesk", "FringeProtocol", "TestSupport"])
    ]
)
