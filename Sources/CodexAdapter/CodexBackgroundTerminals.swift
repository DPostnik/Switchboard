import Foundation
import AgentContract
import AppCore

struct CodexBackgroundTerminal: Equatable {
    let processID: String
    let task: AgentBackgroundTask

    init?(_ raw: JSONValue, previous: [Self], now: Date) {
        guard let item = raw["itemId"].string, !item.isEmpty,
              let process = raw["processId"].string, !process.isEmpty,
              let command = raw["command"].string, !command.isEmpty else { return nil }
        let id = "codex-terminal:" + item
        let known = previous.first { $0.task.id == id && $0.processID == process }?.task
        processID = process
        task = .init(id: id, kind: .shell, title: command, command: command, startedAt: known?.startedAt ?? now, hasOutput: false,
                     // The list names running commands only; it says nothing about their progress.
                     lastActivityAt: known?.lastActivityAt, hasProgressTelemetry: false)
    }
}

extension CodexClient {
    func observeBackgroundTerminals(method: String, params: JSONValue) async {
        guard ["turn/started", "turn/completed", "thread/closed"].contains(method),
              let thread = params["threadId"].string else { return }
        let session = AgentSessionReference(connection: .originalCodex, nativeID: thread)
        guard knownSessions.contains(session) else { return }
        if method == "thread/closed" {
            clearBackgroundTerminals(session)
            return
        }
        guard let turn = params["turn"]["id"].string else { return }
        if method == "turn/started" { terminalTurns[session] = turn }
        else if terminalTurns[session] == turn { terminalTurns[session] = nil }
        await watchBackgroundTerminals(session)
    }

    func watchBackgroundTerminals(_ session: AgentSessionReference) async {
        let epoch = interactionEpoch
        let version = await transport.serverUserAgent.flatMap(CodexProtocolCompatibility.version(userAgent:))
        guard interactionEpoch == epoch, terminalWatches[session] == nil,
              ["0.160.0", "0.167.0", "0.169.0", "0.172.0"].contains(version ?? "") else { return }
        terminalWatches[session] = Task { [weak self] in
            while !Task.isCancelled {
                guard await self?.pollBackgroundTerminals(session) == true else { return }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func pollBackgroundTerminals(_ session: AgentSessionReference) async -> Bool {
        let previous = backgroundTerminals[session] ?? []
        let terminals = try? await listBackgroundTerminals(session, previous: previous)
        guard !Task.isCancelled else { return false }
        if let terminals { publishBackgroundTerminals(terminals, session: session) }
        if terminalTurns[session] != nil || backgroundTerminals[session] != nil { return true }
        terminalWatches[session] = nil
        return false
    }

    private func listBackgroundTerminals(_ session: AgentSessionReference, previous: [CodexBackgroundTerminal]) async throws -> [CodexBackgroundTerminal] {
        var params: [String: JSONValue] = ["threadId": .string(session.nativeID)]
        var cursors = Set<String>(), seen = Set<String>()
        var terminals: [CodexBackgroundTerminal] = []
        let now = Date()
        while true {
            try Task.checkCancellation()
            let page = try await transport.request("thread/backgroundTerminals/list", params: .object(params), timeout: 5)
            guard case .array(let rows) = page["data"] else { throw ConversationIdentity.unavailable }
            for row in rows {
                guard let terminal = CodexBackgroundTerminal(row, previous: previous, now: now),
                      seen.insert(terminal.task.id).inserted else { continue }
                terminals.append(terminal)
            }
            guard let cursor = page["nextCursor"].string else { return terminals }
            guard cursors.insert(cursor).inserted else { throw ConversationIdentity.unavailable }
            params["cursor"] = .string(cursor)
        }
    }

    private func publishBackgroundTerminals(_ terminals: [CodexBackgroundTerminal], session: AgentSessionReference) {
        let previous = backgroundTerminals[session] ?? []
        guard terminals != previous else { return }
        // A terminal can also leave the list because the model stopped it.
        if !Set(previous.map(\.task.id)).isSubset(of: terminals.map(\.task.id)) { Task { [transport] in await transport.stopAbandonedCommands() } }
        backgroundTerminals[session] = terminals.isEmpty ? nil : terminals
        eventSink.yield(.init(session: session, payload: .backgroundTasks(terminals.map(\.task))))
    }

    func clearBackgroundTerminals(_ session: AgentSessionReference) {
        terminalWatches.removeValue(forKey: session)?.cancel()
        terminalTurns[session] = nil
        publishBackgroundTerminals([], session: session)
    }

    /// The process ID comes from a fresh list on the same thread, never from a caller or the transcript.
    func stopBackgroundTerminals(_ task: String?, session: AgentSessionReference) async throws -> Bool {
        let selected = (backgroundTerminals[session] ?? []).filter { task == nil || $0.task.id == task }
        guard !selected.isEmpty else { return task?.hasPrefix("codex-terminal:") == true }
        let epoch = interactionEpoch
        let current = try await listBackgroundTerminals(session, previous: selected)
        guard epoch == interactionEpoch else { throw ConversationIdentity.unavailable }
        let targets = selected.filter { selection in
            current.contains { $0.task.id == selection.task.id && $0.processID == selection.processID }
        }
        for target in targets {
            guard epoch == interactionEpoch, backgroundTerminals[session]?.contains(target) == true else { continue }
            let response = try await transport.request("thread/backgroundTerminals/terminate", params: .object([
                "threadId": .string(session.nativeID), "processId": .string(target.processID)
            ]))
            guard response["terminated"].bool != nil else { throw ConversationIdentity.unavailable }
        }
        if !targets.isEmpty { await transport.stopAbandonedCommands() }
        return task != nil
    }
}
