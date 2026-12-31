import Foundation

/// All agents write the same zsh startup files when a process starts (`ExternalSandboxPlan.materialize`,
/// `AgentZshEnvironment.materialize`). Two atomic writes of one file at once can fail with EPERM, and the process then
/// does not start, so every start takes its turn here.
public enum SandboxSharedFiles {
    private static let lock = NSLock()
    public static func write(_ body: () throws -> Void) throws { try lock.withLock(body) }
}
