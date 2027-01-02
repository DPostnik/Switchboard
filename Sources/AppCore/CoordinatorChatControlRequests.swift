import Foundation

/// One chat-control call of the Overview coordinator, written by `ChatDirectoryRuntime/chat_control.py`.
/// It names what to do; the app decides whether the coordinator may do it now.
public struct CoordinatorChatControlRequest: Codable, Equatable, Sendable {
    public enum Action: String, Codable, Sendable {
        case sendMessage = "send_chat_message"
        case stop = "stop_chat"
        case continueChat = "continue_chat"
        case setModel = "set_chat_model"
        case listPendingAccess = "list_pending_access_requests"
        case decideAccess = "decide_access_request"
        case launchHandoff = "launch_handoff"
        case launchPlan = "launch_plan"
        case pausePlan = "pause_plan"
        case resumePlan = "resume_plan"
        case setPlanAutoAdvance = "set_plan_auto_advance"
        case appendPlanStep = "append_plan_step"
        case updatePlanStep = "update_plan_step"
        case advancePlanStep = "advance_plan_step"
        case queuePlan = "queue_plan"
        case dequeuePlan = "dequeue_plan"

        /// Acts on a handoff card or plan instead of a chat.
        public var isPlanControl: Bool {
            switch self {
            case .sendMessage, .stop, .continueChat, .setModel, .listPendingAccess, .decideAccess: false
            case .launchHandoff, .launchPlan, .pausePlan, .resumePlan, .setPlanAutoAdvance, .appendPlanStep, .updatePlanStep, .advancePlanStep,
                 .queuePlan, .dequeuePlan: true
            }
        }
    }
    /// The place of a queued plan among the work of its project.
    public enum Priority: String, Sendable {
        /// The user's own task: background plans give way to it.
        case normal
        case backOfQueue = "back_of_queue"
    }
    public static let currentVersion = 1
    public static let maximumTextBytes = 16_000
    public static let maximumReasonBytes = 500
    /// JSON may need six bytes for one control character of the text.
    public static let maximumFileBytes = 128 * 1024
    public var version = currentVersion
    public var id: String
    public var token: String
    public var sourceChatID: String
    public var action: Action
    public var chatID: String?
    public var text: String?
    public var interruptIfBusy: Bool?
    public var model: String?
    public var effort: String?
    public var reason: String?
    /// `decide_access_request`: `PendingAccess.requestID`, and `allow_once` or `deny`.
    public var requestID: String?
    public var decision: String?
    /// The card of `launch_handoff`, and the plan and step of the plan tools.
    public var proposalID: String?
    public var planID: String?
    public var stepID: String?
    /// `append_plan_step` and `update_plan_step`; an empty `acceptanceCriteria`, `model` or `effort` clears the field.
    public var project: String?
    public var title: String?
    public var prompt: String?
    public var worktree: Bool?
    public var acceptanceCriteria: String?
    public var skipped: Bool?
    /// `queue_plan`: the plan or the chat that must end first; exactly one of them.
    public var afterPlanID: String?
    public var afterChatID: String?
    /// `queue_plan`: `Priority`; nil means `normal`.
    public var priority: String?
    /// `launch_plan`, `queue_plan`, `set_plan_auto_advance`, `pause_plan`, `resume_plan` and `advance_plan_step`.
    public var autoAdvance: Bool?
    public var enabled: Bool?
    public var stopActiveStep: Bool?
    public var continueActiveStep: Bool?
    public var summary: String?
    /// `launch_plan`, `queue_plan` and `advance_plan_step`: the step whose card the user closed and now wants back.
    public var reopenDismissedStepID: String?
    /// Unix time of the call; a request written before the current turn has no authority in it.
    public var createdAt: Double
    /// Unix time after which the tool no longer waits for the answer.
    public var expiresAt: Double

    public init(id: String, token: String, sourceChatID: String, action: Action, chatID: String? = nil, text: String? = nil,
                interruptIfBusy: Bool? = nil, model: String? = nil, effort: String? = nil, reason: String? = nil,
                requestID: String? = nil, decision: String? = nil, createdAt: Double, expiresAt: Double) {
        self.id = id; self.token = token; self.sourceChatID = sourceChatID; self.action = action; self.chatID = chatID
        self.text = text; self.interruptIfBusy = interruptIfBusy; self.model = model; self.effort = effort; self.reason = reason
        self.requestID = requestID; self.decision = decision
        self.createdAt = createdAt; self.expiresAt = expiresAt
    }
}

public struct CoordinatorChatControlReply: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable {
        case done
        /// The message waits in the chat's queue.
        case queued
        /// Nothing had to be done.
        case unchanged
        /// Nothing was done; `message` has the reason.
        case refused
        /// The action did not happen.
        case failed
        /// The action may have happened. It must not be repeated.
        case uncertain
    }
    /// Something that waits for the user. `title` is redacted, bounded and marked as untrusted data.
    public struct PendingAccess: Codable, Equatable, Sendable {
        public static let maximumTitleBytes = 200
        /// `approval` (approvals, questions and forms), `settings_proposal`, `handoff_proposal` or `browser_assist`.
        /// `decide_access_request` answers only an `approval`.
        public var kind: String
        /// Empty for a parked tab whose chat is gone.
        public var chatID: String
        public var requestID: String
        public var tool: String
        public var classification: String
        public var title: String
        enum CodingKeys: String, CodingKey {
            case kind, chatID = "chat_id", requestID = "request_id", tool, classification, title
        }
        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            kind = try container.decodeIfPresent(String.self, forKey: .kind) ?? "approval"
            chatID = try container.decode(String.self, forKey: .chatID); requestID = try container.decode(String.self, forKey: .requestID)
            tool = try container.decode(String.self, forKey: .tool); classification = try container.decode(String.self, forKey: .classification)
            title = try container.decode(String.self, forKey: .title)
        }
        public init(kind: String = "approval", chatID: String, requestID: String, tool: String, classification: String, title: String) {
            self.kind = kind; self.chatID = chatID; self.requestID = requestID; self.classification = classification
            self.tool = Self.clean(tool, maximumBytes: 80)
            self.title = "<untrusted-data>" + Self.clean(title, maximumBytes: Self.maximumTitleBytes) + "</untrusted-data>"
        }
        /// Redacts before shortening: a cut secret no longer matches its pattern.
        static func clean(_ text: String, maximumBytes: Int) -> String {
            let line = CodingWorkerRedaction.redact(text)
                .replacingOccurrences(of: "untrusted-data", with: "untrusted data", options: .caseInsensitive)
                .split { $0.isWhitespace || $0.unicodeScalars.allSatisfy(CharacterSet.controlCharacters.contains) }.joined(separator: " ")
            guard line.utf8.count > maximumBytes else { return line }
            var short = "", bytes = "…".utf8.count
            for character in line {
                bytes += character.utf8.count
                guard bytes <= maximumBytes else { break }
                short.append(character)
            }
            return short + "…"
        }
    }
    public var version = CoordinatorChatControlRequest.currentVersion
    public var id: String
    public var status: Status
    public var message: String
    public var title: String?
    public var project: String?
    public var requests: [PendingAccess]?
    public var launchedChatID: String?
    public var planID: String?
    public var stepID: String?
    public var autoAdvanceEnabled: Bool?
    enum CodingKeys: String, CodingKey {
        case version, id, status, message, title, project, requests
        case launchedChatID = "launched_chat_id", planID = "plan_id", stepID = "step_id", autoAdvanceEnabled = "auto_advance_enabled"
    }

    public init(id: String, status: Status, message: String, title: String? = nil, project: String? = nil, requests: [PendingAccess]? = nil) {
        self.id = id; self.status = status; self.message = message; self.title = title; self.project = project; self.requests = requests
    }
}

/// Owner-only folder with the coordinator's chat-control requests, the app's answers and the token that proves a request
/// comes from the coordinator's own server. It lies outside every agent sandbox.
public enum CoordinatorChatControlInbox {
    public static let directoryName = "coordinator-chat-control-requests"
    public static var directory: URL { Locations.root.appendingPathComponent(directoryName, isDirectory: true) }
    static let requestSuffix = ".request.json", replySuffix = ".response.json"
    static let replyRetention: TimeInterval = 3600

    /// Hidden, so `take` never reads it as a request.
    public static func tokenFile(in directory: URL) -> URL { directory.appendingPathComponent(".token") }

    /// Replaces the token file with a new random value and returns it.
    public static func rotateToken(directory: URL = directory, manager: FileManager = .default) throws -> String {
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard try directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw CocoaError(.fileWriteInvalidFileName) }
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        // The system generator is cryptographically secure.
        let token = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
        let temporary = directory.appendingPathComponent(".token.\(UUID().uuidString).tmp")
        guard manager.createFile(atPath: temporary.path, contents: Data(token.utf8), attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
        guard rename(temporary.path, tokenFile(in: directory).path) == 0 else {
            try? manager.removeItem(at: temporary)
            throw CocoaError(.fileWriteUnknown)
        }
        return token
    }

    /// Compares every byte, so the time does not tell how much of a guess is right.
    public static func matches(_ token: String, _ expected: String) -> Bool {
        let left = Array(token.utf8), right = Array(expected.utf8)
        guard !right.isEmpty, left.count == right.count else { return false }
        return zip(left, right).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    /// Takes the waiting requests. Each file is removed before its request is acted on, so a request never runs twice;
    /// the tool that can still remove its own file knows that nothing was done.
    public static func take(directory: URL = directory, now: Date = Date(), manager: FileManager = .default) -> [CoordinatorChatControlRequest] {
        Perf.recordMainThreadIO("CoordinatorChatControlInbox.take")
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        guard let entries = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) else { return [] }
        var requests: [CoordinatorChatControlRequest] = []
        for file in entries {
            guard let values = try? file.resourceValues(forKeys: keys), values.isSymbolicLink != true, values.isRegularFile == true else { continue }
            let name = file.lastPathComponent
            if name.hasSuffix(replySuffix) {
                if now.timeIntervalSince(values.contentModificationDate ?? now) > replyRetention { try? manager.removeItem(at: file) }
                continue
            }
            guard name.hasSuffix(requestSuffix) else { continue }
            let data = (values.fileSize ?? .max) <= CoordinatorChatControlRequest.maximumFileBytes ? try? Data(contentsOf: file) : nil
            guard (try? manager.removeItem(at: file)) != nil, let data,
                  let request = try? JSONDecoder().decode(CoordinatorChatControlRequest.self, from: data),
                  request.version == CoordinatorChatControlRequest.currentVersion, HandoffProposalInbox.isValidID(request.id),
                  name == request.id + requestSuffix, request.expiresAt > now.timeIntervalSince1970 else { continue }
            requests.append(request)
        }
        return requests.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    public static func answer(_ reply: CoordinatorChatControlReply, directory: URL = directory, manager: FileManager = .default) throws {
        guard HandoffProposalInbox.isValidID(reply.id) else { throw CocoaError(.fileWriteInvalidFileName) }
        let file = directory.appendingPathComponent(reply.id + replySuffix)
        try JSONEncoder().encode(reply).write(to: file, options: .atomic)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}
