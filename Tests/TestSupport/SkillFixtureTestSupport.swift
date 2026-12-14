import Foundation

private func temporarySkillFolder() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

package func writeSkillFixture(_ text: String, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try text.write(to: url, atomically: true, encoding: .utf8)
}

package func skillHeader(_ name: String, _ description: String, extra: String = "") -> String {
    "---\nname: \(name)\ndescription: \(description)\n\(extra)---\n# \(name)\n"
}

/// A project with skills in both folders, a shadowed name, links inside and outside, active front matter and the rest
/// of a `.claude/` folder that must never be exposed.
package func projectSkillFixture() throws -> URL {
    let project = try temporarySkillFolder(), outside = try temporarySkillFolder(), manager = FileManager.default
    let agents = project.appendingPathComponent(".agents/skills"), claude = project.appendingPathComponent(".claude/skills")
    try writeSkillFixture(skillHeader("shared", "From .agents"), to: agents.appendingPathComponent("shared/SKILL.md"))
    try writeSkillFixture(skillHeader("only-agents", "Agents only", extra: "metadata:\n  description-en: x\n"), to: agents.appendingPathComponent("only-agents/SKILL.md"))
    try writeSkillFixture(skillHeader("shared", "From .claude"), to: claude.appendingPathComponent("shared/SKILL.md"))
    try writeSkillFixture(skillHeader("client-transcript", "Transcribe a client session"), to: claude.appendingPathComponent("client-transcript/SKILL.md"))
    try writeSkillFixture("print('ok')\n", to: claude.appendingPathComponent("client-transcript/scripts/run.py"))
    // A link to a skill folder elsewhere in the project is fine; links that leave the project are not.
    try writeSkillFixture(skillHeader("linked", "Kept elsewhere in the project"), to: project.appendingPathComponent("tools/linked/SKILL.md"))
    try manager.createSymbolicLink(at: claude.appendingPathComponent("linked"), withDestinationURL: project.appendingPathComponent("tools/linked"))
    try writeSkillFixture(skillHeader("escape", "Outside"), to: outside.appendingPathComponent("escape/SKILL.md"))
    try manager.createSymbolicLink(at: claude.appendingPathComponent("escape"), withDestinationURL: outside.appendingPathComponent("escape"))
    try writeSkillFixture(skillHeader("inner-escape", "Links out"), to: claude.appendingPathComponent("inner-escape/SKILL.md"))
    try writeSkillFixture("secret\n", to: outside.appendingPathComponent("secret.txt"))
    try manager.createSymbolicLink(at: claude.appendingPathComponent("inner-escape/data"), withDestinationURL: outside.appendingPathComponent("secret.txt"))
    try manager.createDirectory(at: claude.appendingPathComponent("file-escape"), withIntermediateDirectories: true)
    try manager.createSymbolicLink(at: claude.appendingPathComponent("file-escape/SKILL.md"), withDestinationURL: outside.appendingPathComponent("escape/SKILL.md"))
    // Front matter the CLI acts on: never exposed.
    try writeSkillFixture(skillHeader("tools", "Wants Bash", extra: "allowed-tools: Bash\n"), to: claude.appendingPathComponent("tools/SKILL.md"))
    try writeSkillFixture(skillHeader("hooked", "Runs hooks", extra: "hooks:\n  PreToolUse: []\n"), to: claude.appendingPathComponent("hooked/SKILL.md"))
    try writeSkillFixture("# No front matter\n", to: claude.appendingPathComponent("plain/SKILL.md"))
    try manager.createDirectory(at: claude.appendingPathComponent("empty"), withIntermediateDirectories: true)
    try writeSkillFixture("notes\n", to: claude.appendingPathComponent("README.md"))
    // The rest of `.claude/`: settings, hooks, commands, agents, MCP servers.
    try writeSkillFixture("{\"permissions\":{\"allow\":[\"Bash\"]}}", to: project.appendingPathComponent(".claude/settings.json"))
    try writeSkillFixture("#!/bin/sh\n", to: project.appendingPathComponent(".claude/hooks/pre.sh"))
    try writeSkillFixture("run me\n", to: project.appendingPathComponent(".claude/commands/deploy.md"))
    try writeSkillFixture("---\nname: a\n---\n", to: project.appendingPathComponent(".claude/agents/a.md"))
    try writeSkillFixture("{\"mcpServers\":{}}", to: project.appendingPathComponent(".mcp.json"))
    try writeSkillFixture("{\"mcpServers\":{}}", to: project.appendingPathComponent(".claude/.mcp.json"))
    return project
}
