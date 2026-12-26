import Foundation
import AgentContract
import AppCore

// The ACP v1 subset this adapter reads and writes, written against the pinned schema release
// (`ACPProtocolSurface.schemaVersion`, agent-client-protocol schema/v1 1.29.1, wire `protocolVersion` 1).
// Decoding is lenient where the schema says `x-deserialize-default-on-error`: a malformed optional field reads as absent.
// Enumerations stay strings because the schema keeps them open; unknown values are data, never a decoding failure.

extension KeyedDecodingContainer {
    func lenient<T: Decodable>(_ type: T.Type, _ key: Key) -> T? { (try? decodeIfPresent(T.self, forKey: key)) ?? nil }
}

protocol ACPJSONDecodable {
    init?(json: JSONValue)
}

private func exactInt(_ value: JSONValue) -> Int? {
    guard case .number(let n) = value, n.isFinite, n.rounded(.towardZero) == n,
          n >= Double(Int.min), n < Double(Int.max) else { return nil }
    return Int(n)
}

private func strictOptional<T>(_ object: [String: JSONValue], _ key: String, _ parse: (JSONValue) -> T?) -> (valid: Bool, value: T?) {
    guard let raw = object[key], raw != .null else { return (true, nil) }
    guard let parsed = parse(raw) else { return (false, nil) }
    return (true, parsed)
}

enum ACPCodec {
    static func decode<T: ACPJSONDecodable>(_ type: T.Type, from value: JSONValue) throws -> T {
        guard let decoded = T(json: value) else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Invalid \(type) JSON"))
        }
        return decoded
    }
    static func encode<T: Encodable>(_ value: T) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))
    }
}

/// An object whose presence is the information (capability markers such as `sessionCapabilities.resume: {}`).
struct ACPMarker: Codable, Equatable, Sendable, ACPJSONDecodable {
    init() {}
    init?(json: JSONValue) {
        guard case .object = json else { return nil }
    }
    init(from decoder: any Decoder) throws {
        guard case .object = try JSONValue(from: decoder) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "capability marker is not an object"))
        }
    }
    func encode(to encoder: any Encoder) throws { var c = encoder.singleValueContainer(); try c.encode([String: String]()) }
}

struct ACPImplementation: Codable, Equatable, Sendable, ACPJSONDecodable {
    var name: String
    var title: String?
    var version: String
    init(name: String, title: String? = nil, version: String) {
        self.name = name; self.title = title; self.version = version
    }
    init?(json: JSONValue) {
        guard case .object(let o) = json,
              let name = o["name"]?.string,
              let version = o["version"]?.string else { return nil }
        let title = strictOptional(o, "title", \.string)
        guard title.valid else { return nil }
        self.init(name: name, title: title.value, version: version)
    }
}

// MARK: initialize

struct ACPClientCapabilities: Codable, Equatable, Sendable {
    struct FileSystem: Codable, Equatable, Sendable { var readTextFile = false; var writeTextFile = false }
    struct Auth: Codable, Equatable, Sendable { var terminal = false }
    struct Elicitation: Codable, Equatable, Sendable {
        var form: ACPMarker? = ACPMarker()
        var url: ACPMarker? = ACPMarker()
    }
    var fs = FileSystem()
    var terminal = false
    var auth = Auth()
    var elicitation = Elicitation()
    /// What this client implements: no client file system, no terminals, no terminal sign-in and
    /// no boolean config options (all absent or false), plus interactive form/URL elicitation.
    static let honest = Self()
}

struct ACPInitializeRequest: Codable, Sendable {
    var protocolVersion: Int
    var clientCapabilities: ACPClientCapabilities
    var clientInfo: ACPImplementation
}

struct ACPAgentCapabilities: Decodable, Equatable, Sendable, ACPJSONDecodable {
    struct Session: Decodable, Equatable, Sendable, ACPJSONDecodable {
        var list: ACPMarker?, resume: ACPMarker?, close: ACPMarker?, delete: ACPMarker?, additionalDirectories: ACPMarker?
        enum CodingKeys: String, CodingKey { case list, resume, close, delete, additionalDirectories }
        init() {}
        init?(json: JSONValue) {
            guard case .object(let o) = json else { return nil }
            list = o["list"].flatMap(ACPMarker.init(json:))
            resume = o["resume"].flatMap(ACPMarker.init(json:))
            close = o["close"].flatMap(ACPMarker.init(json:))
            delete = o["delete"].flatMap(ACPMarker.init(json:))
            additionalDirectories = o["additionalDirectories"].flatMap(ACPMarker.init(json:))
        }
        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            list = c.lenient(ACPMarker.self, .list); resume = c.lenient(ACPMarker.self, .resume)
            close = c.lenient(ACPMarker.self, .close); delete = c.lenient(ACPMarker.self, .delete)
            additionalDirectories = c.lenient(ACPMarker.self, .additionalDirectories)
        }
    }
    struct Prompt: Decodable, Equatable, Sendable, ACPJSONDecodable {
        var image = false, audio = false, embeddedContext = false
        enum CodingKeys: String, CodingKey { case image, audio, embeddedContext }
        init() {}
        init?(json: JSONValue) {
            guard case .object(let o) = json else { return nil }
            image = o["image"]?.bool ?? false
            audio = o["audio"]?.bool ?? false
            embeddedContext = o["embeddedContext"]?.bool ?? false
        }
        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            image = c.lenient(Bool.self, .image) ?? false; audio = c.lenient(Bool.self, .audio) ?? false
            embeddedContext = c.lenient(Bool.self, .embeddedContext) ?? false
        }
    }
    struct Auth: Decodable, Equatable, Sendable, ACPJSONDecodable {
        var logout: ACPMarker?
        enum CodingKeys: String, CodingKey { case logout }
        init() {}
        init?(json: JSONValue) {
            guard case .object(let o) = json else { return nil }
            logout = o["logout"].flatMap(ACPMarker.init(json:))
        }
        init(from decoder: any Decoder) throws { logout = try decoder.container(keyedBy: CodingKeys.self).lenient(ACPMarker.self, .logout) }
    }
    var loadSession = false
    var promptCapabilities = Prompt()
    var sessionCapabilities = Session()
    var auth = Auth()
    /// Antigravity 1.5.26 advertises `_meta.antigravity.systemPrompt.append: true` when `session/new`, `session/resume`
    /// and `session/load` accept appended system instructions via `_meta.antigravity.systemPrompt.append`.
    var supportsAntigravitySystemPromptAppend = false
    enum CodingKeys: String, CodingKey { case loadSession, promptCapabilities, sessionCapabilities, auth, meta = "_meta" }
    init() {}
    init?(json: JSONValue) {
        guard case .object(let o) = json else { return nil }
        loadSession = o["loadSession"]?.bool ?? false
        promptCapabilities = o["promptCapabilities"].flatMap(Prompt.init(json:)) ?? Prompt()
        sessionCapabilities = o["sessionCapabilities"].flatMap(Session.init(json:)) ?? Session()
        auth = o["auth"].flatMap(Auth.init(json:)) ?? Auth()
        supportsAntigravitySystemPromptAppend = o["_meta"]?["antigravity"]["systemPrompt"]["append"].bool == true
    }
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        loadSession = c.lenient(Bool.self, .loadSession) ?? false
        promptCapabilities = c.lenient(Prompt.self, .promptCapabilities) ?? Prompt()
        sessionCapabilities = c.lenient(Session.self, .sessionCapabilities) ?? Session()
        auth = c.lenient(Auth.self, .auth) ?? Auth()
        let meta = c.lenient(JSONValue.self, .meta)
        supportsAntigravitySystemPromptAppend = meta?["antigravity"]["systemPrompt"]["append"].bool == true
    }
}

struct ACPAuthMethod: Decodable, Equatable, Sendable, ACPJSONDecodable {
    var id: String
    var name: String
    var description: String?
    /// Absent or "agent": the agent runs the flow inside `authenticate`. "terminal": the client must run the agent in a terminal.
    var type: String?
    var isAgentFlow: Bool { type == nil || type == "agent" }
    init(id: String, name: String, description: String? = nil, type: String? = nil) {
        self.id = id; self.name = name; self.description = description; self.type = type
    }
    init?(json: JSONValue) {
        guard case .object(let o) = json,
              let id = o["id"]?.string,
              let name = o["name"]?.string else { return nil }
        let description = strictOptional(o, "description", \.string)
        let type = strictOptional(o, "type", \.string)
        guard description.valid, type.valid else { return nil }
        self.init(id: id, name: name, description: description.value, type: type.value)
    }
}

struct ACPInitializeResponse: Decodable, Equatable, Sendable, ACPJSONDecodable {
    var protocolVersion: Int
    var agentCapabilities: ACPAgentCapabilities
    var authMethods: [ACPAuthMethod]
    var agentInfo: ACPImplementation?
    enum CodingKeys: String, CodingKey { case protocolVersion, agentCapabilities, authMethods, agentInfo }
    init?(json: JSONValue) {
        guard case .object(let o) = json,
              let protocolVersion = o["protocolVersion"].flatMap(exactInt) else { return nil }
        self.protocolVersion = protocolVersion
        agentCapabilities = o["agentCapabilities"].flatMap(ACPAgentCapabilities.init(json:)) ?? ACPAgentCapabilities()
        authMethods = (o["authMethods"]?.array ?? []).compactMap(ACPAuthMethod.init(json:))
        agentInfo = o["agentInfo"].flatMap(ACPImplementation.init(json:))
    }
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        protocolVersion = try c.decode(Int.self, forKey: .protocolVersion)
        agentCapabilities = c.lenient(ACPAgentCapabilities.self, .agentCapabilities) ?? ACPAgentCapabilities()
        // Invalid entries are skipped, as the schema says (`x-deserialize-skip-invalid-items`).
        authMethods = (c.lenient([JSONValue].self, .authMethods) ?? []).compactMap(ACPAuthMethod.init(json:))
        agentInfo = c.lenient(ACPImplementation.self, .agentInfo)
    }
}

// MARK: sessions

enum ACPMCPServer: Encodable, Equatable, Sendable {
    struct EnvVariable: Encodable, Equatable, Sendable {
        var name: String
        var value: String
    }
    struct Header: Encodable, Equatable, Sendable {
        var name: String
        var value: String
    }
    case stdio(name: String, command: String, args: [String], env: [EnvVariable] = [])
    case http(name: String, url: String, headers: [Header] = [])

    var name: String {
        switch self {
        case .stdio(let name, _, _, _), .http(let name, _, _): name
        }
    }

    private enum CodingKeys: String, CodingKey { case type, name, command, args, env, url, headers }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .stdio(name, command, args, env):
            try container.encode(name, forKey: .name)
            try container.encode(command, forKey: .command)
            try container.encode(args, forKey: .args)
            try container.encode(env, forKey: .env)
        case let .http(name, url, headers):
            try container.encode("http", forKey: .type)
            try container.encode(name, forKey: .name)
            try container.encode(url, forKey: .url)
            try container.encode(headers, forKey: .headers)
        }
    }
}

struct ACPSessionRequest: Encodable, Sendable {
    /// Present for session/load and session/resume, absent for session/new.
    var sessionId: String?
    var cwd: String
    /// App-owned MCP servers attached to this session (channel 3).
    var mcpServers: [ACPMCPServer] = []
    /// Optional ACP `_meta` payload (e.g. Antigravity's `_meta.antigravity.systemPrompt.append`).
    var meta: JSONValue? = nil
    enum CodingKeys: String, CodingKey { case sessionId, cwd, mcpServers, meta = "_meta" }

    static func antigravitySystemPromptMeta(_ text: String?) -> JSONValue? {
        guard let text, !text.isEmpty else { return nil }
        return .object(["antigravity": .object(["systemPrompt": .object(["append": .string(text)])])])
    }
}

struct ACPConfigOption: Codable, Equatable, Sendable, ACPJSONDecodable {
    struct Choice: Codable, Equatable, Sendable, ACPJSONDecodable {
        var value: String; var name: String; var description: String?
        init(value: String, name: String, description: String? = nil) {
            self.value = value; self.name = name; self.description = description
        }
        init?(json: JSONValue) {
            guard case .object(let o) = json,
                  let value = o["value"]?.string,
                  let name = o["name"]?.string else { return nil }
            let description = strictOptional(o, "description", \.string)
            guard description.valid else { return nil }
            self.init(value: value, name: name, description: description.value)
        }
    }
    var id: String
    var name: String
    var category: String?
    /// "select" or "boolean"; other values are kept but never set by this client.
    var type: String
    var currentValue: JSONValue
    /// Select choices, flattened from groups.
    var options: [Choice]
    enum CodingKeys: String, CodingKey { case id, name, category, type, currentValue, options }
    init(id: String, name: String, category: String?, type: String, currentValue: JSONValue, options: [Choice]) {
        self.id = id; self.name = name; self.category = category; self.type = type; self.currentValue = currentValue; self.options = options
    }
    init?(json: JSONValue) {
        guard case .object(let o) = json,
              let id = o["id"]?.string,
              let name = o["name"]?.string,
              let type = o["type"]?.string else { return nil }
        self.id = id
        self.name = name
        self.category = o["category"]?.string
        self.type = type
        self.currentValue = o["currentValue"] ?? .null
        self.options = (o["options"]?.array ?? []).flatMap { entry -> [Choice] in
            if entry["group"] != .null { return entry["options"].array.compactMap(Choice.init(json:)) }
            return Choice(json: entry).map { [$0] } ?? []
        }
    }
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        category = c.lenient(String.self, .category)
        type = try c.decode(String.self, forKey: .type)
        currentValue = c.lenient(JSONValue.self, .currentValue) ?? .null
        options = (c.lenient([JSONValue].self, .options) ?? []).flatMap { entry -> [Choice] in
            if entry["group"] != .null { return entry["options"].array.compactMap(Choice.init(json:)) }
            return Choice(json: entry).map { [$0] } ?? []
        }
    }
    static func list(_ value: JSONValue) -> [Self]? {
        guard case .array(let entries) = value else { return nil }
        return entries.compactMap(Self.init(json:))
    }
    /// A session's config options from a `session/new`, `session/load` or `session/resume` response.
    static func session(_ response: JSONValue) -> [Self]? {
        list(response["configOptions"])
    }

    /// The contract's form: categories and select choices as named values, a boolean's value as "true" or "false".
    var contract: AgentConfigOption? {
        let kind: AgentConfigOption.Kind
        switch type {
        case "select": kind = .select(options.map { .init(id: $0.value, name: $0.name, description: $0.description) })
        case "boolean": kind = .boolean
        default: return nil
        }
        let category: AgentConfigOption.Category = switch self.category {
        case "mode": .mode
        case "model": .model
        case "model_config": .modelConfig
        case "thought_level": .thoughtLevel
        default: .other
        }
        let current: String = switch currentValue {
        case .string(let value): value
        case .bool(let value): value ? "true" : "false"
        default: ""
        }
        return AgentConfigOption(id: id, name: name, category: category, kind: kind, current: current)
    }
}

/// One `available_commands_update` entry, typed as "/name" in the composer.
struct ACPCommand: Decodable, Equatable, Sendable, ACPJSONDecodable {
    var name: String
    var description: String?
    var hint: String?
    enum CodingKeys: String, CodingKey { case name, description, input }
    init?(json: JSONValue) {
        guard case .object(let o) = json, let name = o["name"]?.string else { return nil }
        self.name = name
        self.description = o["description"]?.string
        self.hint = o["input"]?["hint"].string
    }
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        description = c.lenient(String.self, .description)
        hint = c.lenient(JSONValue.self, .input)?["hint"].string
    }
    static func list(_ value: JSONValue) -> [AgentCommand] {
        value.array.compactMap(Self.init(json:)).filter { !$0.name.isEmpty }
            .map { AgentCommand(name: $0.name, description: $0.description ?? "", inputHint: $0.hint) }
    }
}

struct ACPNewSessionResponse: Decodable, Equatable, Sendable, ACPJSONDecodable {
    var sessionId: String
    init(sessionId: String) { self.sessionId = sessionId }
    init?(json: JSONValue) {
        guard case .object(let o) = json, let sessionId = o["sessionId"]?.string else { return nil }
        self.sessionId = sessionId
    }
}

struct ACPContentBlock: Codable, Equatable, Sendable, ACPJSONDecodable {
    var type: String
    var text: String?
    var uri: String?
    var name: String?
    init(type: String, text: String? = nil, uri: String? = nil, name: String? = nil) {
        self.type = type; self.text = text; self.uri = uri; self.name = name
    }
    init?(json: JSONValue) {
        guard case .object(let o) = json, let type = o["type"]?.string else { return nil }
        let text = strictOptional(o, "text", \.string)
        let uri = strictOptional(o, "uri", \.string)
        let name = strictOptional(o, "name", \.string)
        guard text.valid, uri.valid, name.valid else { return nil }
        self.init(type: type, text: text.value, uri: uri.value, name: name.value)
    }
    static func text(_ text: String) -> Self { .init(type: "text", text: text) }
    /// Readable form of a block; non-text blocks are named, never fetched.
    var display: String {
        switch type {
        case "text": return text ?? ""
        case "resource_link": return "[" + (name ?? uri ?? "resource") + "]"
        case "resource": return text ?? "[resource]"
        default: return "[" + type + "]"
        }
    }
}

struct ACPPromptRequest: Encodable, Sendable {
    var sessionId: String
    var prompt: [ACPContentBlock]
}

enum ACPStopReason {
    static let endTurn = "end_turn", maxTokens = "max_tokens", maxTurnRequests = "max_turn_requests"
    static let refusal = "refusal", cancelled = "cancelled"
    static let all: Set<String> = [endTurn, maxTokens, maxTurnRequests, refusal, cancelled]
    /// The contract's stop reason; nil for a value the schema does not declare.
    static func contract(_ raw: String) -> AgentStopReason? {
        switch raw {
        case endTurn: .endTurn
        case maxTokens: .maxTokens
        case maxTurnRequests: .maxTurnRequests
        case refusal: .refusal
        case cancelled: .cancelled
        default: nil
        }
    }
}

// MARK: session/update

struct ACPToolCallLocation: Codable, Equatable, Sendable, ACPJSONDecodable {
    var path: String; var line: Int?
    init(path: String, line: Int? = nil) { self.path = path; self.line = line }
    init?(json: JSONValue) {
        guard case .object(let o) = json, let path = o["path"]?.string else { return nil }
        let line = strictOptional(o, "line", exactInt)
        guard line.valid else { return nil }
        self.init(path: path, line: line.value)
    }
}

struct ACPToolCallContent: Decodable, Equatable, Sendable, ACPJSONDecodable {
    var type: String
    var content: ACPContentBlock?
    var path: String?
    var oldText: String?
    var newText: String?
    var terminalId: String?
    init(type: String, content: ACPContentBlock? = nil, path: String? = nil, oldText: String? = nil, newText: String? = nil, terminalId: String? = nil) {
        self.type = type; self.content = content; self.path = path; self.oldText = oldText; self.newText = newText; self.terminalId = terminalId
    }
    init?(json: JSONValue) {
        guard case .object(let o) = json, let type = o["type"]?.string else { return nil }
        let content = strictOptional(o, "content", ACPContentBlock.init(json:))
        let path = strictOptional(o, "path", \.string)
        let oldText = strictOptional(o, "oldText", \.string)
        let newText = strictOptional(o, "newText", \.string)
        let terminalId = strictOptional(o, "terminalId", \.string)
        guard content.valid, path.valid, oldText.valid, newText.valid, terminalId.valid else { return nil }
        self.init(type: type, content: content.value, path: path.value, oldText: oldText.value, newText: newText.value, terminalId: terminalId.value)
    }
    var display: String {
        switch type {
        case "content": return content?.display ?? ""
        case "diff":
            let path = self.path ?? ""
            let kind = oldText == nil ? L10n.text("новый файл", "new file") : L10n.text("изменён", "modified")
            return "\(path) (\(kind))"
        case "terminal": return "[terminal \(terminalId ?? "")]"
        default: return "[" + type + "]"
        }
    }
}

/// A `tool_call`, a `tool_call_update` or the `toolCall` of a permission request: everything but the ID is optional on update.
struct ACPToolCall: Decodable, Equatable, Sendable, ACPJSONDecodable {
    var toolCallId: String
    var title: String?
    var kind: String?
    var status: String?
    var content: [ACPToolCallContent]?
    var locations: [ACPToolCallLocation]?
    var rawInput: JSONValue?
    var rawOutput: JSONValue?
    /// The next piece of the input's JSON text. ACP has no such field; agents that stream arguments name it differently.
    var inputDelta: String?
    enum CodingKeys: String, CodingKey {
        case toolCallId, title, kind, status, content, locations, rawInput, rawOutput, rawInputDelta, inputDelta, argumentsDelta
    }
    init?(json: JSONValue) {
        guard case .object(let o) = json, let toolCallId = o["toolCallId"]?.string else { return nil }
        self.toolCallId = toolCallId
        title = o["title"]?.string
        kind = o["kind"]?.string
        status = o["status"]?.string
        if case .array(let items) = o["content"] { content = items.compactMap(ACPToolCallContent.init(json:)) }
        if case .array(let items) = o["locations"] { locations = items.compactMap(ACPToolCallLocation.init(json:)) }
        rawInput = o["rawInput"].flatMap { $0 == .null ? nil : $0 }
        rawOutput = o["rawOutput"].flatMap { $0 == .null ? nil : $0 }
        inputDelta = o["rawInputDelta"]?.string ?? o["inputDelta"]?.string ?? o["argumentsDelta"]?.string
    }
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        toolCallId = try c.decode(String.self, forKey: .toolCallId)
        title = c.lenient(String.self, .title); kind = c.lenient(String.self, .kind); status = c.lenient(String.self, .status)
        content = c.lenient([JSONValue].self, .content).map { $0.compactMap(ACPToolCallContent.init(json:)) }
        locations = c.lenient([JSONValue].self, .locations).map { $0.compactMap(ACPToolCallLocation.init(json:)) }
        rawInput = c.lenient(JSONValue.self, .rawInput); rawOutput = c.lenient(JSONValue.self, .rawOutput)
        inputDelta = c.lenient(String.self, .rawInputDelta) ?? c.lenient(String.self, .inputDelta) ?? c.lenient(String.self, .argumentsDelta)
    }
}

struct ACPPlanEntry: Decodable, Equatable, Sendable, ACPJSONDecodable {
    var content: String; var priority: String?; var status: String?
    init(content: String, priority: String? = nil, status: String? = nil) {
        self.content = content; self.priority = priority; self.status = status
    }
    init?(json: JSONValue) {
        guard case .object(let o) = json, let content = o["content"]?.string else { return nil }
        let priority = strictOptional(o, "priority", \.string)
        let status = strictOptional(o, "status", \.string)
        guard priority.valid, status.valid else { return nil }
        self.init(content: content, priority: priority.value, status: status.value)
    }
}

struct ACPPermissionOption: Decodable, Equatable, Sendable, ACPJSONDecodable {
    var optionId: String
    var name: String
    /// allow_once, allow_always, reject_once or reject_always.
    var kind: String
    init(optionId: String, name: String, kind: String) {
        self.optionId = optionId; self.name = name; self.kind = kind
    }
    init?(json: JSONValue) {
        guard case .object(let o) = json,
              let optionId = o["optionId"]?.string,
              let name = o["name"]?.string,
              let kind = o["kind"]?.string else { return nil }
        self.init(optionId: optionId, name: name, kind: kind)
    }
}

struct ACPPermissionRequest: Decodable, Equatable, Sendable, ACPJSONDecodable {
    var sessionId: String
    var toolCall: ACPToolCall
    var options: [ACPPermissionOption]
    init(sessionId: String, toolCall: ACPToolCall, options: [ACPPermissionOption]) {
        self.sessionId = sessionId; self.toolCall = toolCall; self.options = options
    }
    init?(json: JSONValue) {
        guard case .object(let o) = json,
              let sessionId = o["sessionId"]?.string,
              let toolCall = o["toolCall"].flatMap(ACPToolCall.init(json:)),
              case .array(let rawOptions) = o["options"] else { return nil }
        var parsedOptions: [ACPPermissionOption] = []
        parsedOptions.reserveCapacity(rawOptions.count)
        for item in rawOptions {
            guard let option = ACPPermissionOption(json: item) else { return nil }
            parsedOptions.append(option)
        }
        self.init(sessionId: sessionId, toolCall: toolCall, options: parsedOptions)
    }
}

enum ACPPermissionOutcome {
    static func selected(_ option: String) -> JSONValue {
        .object(["outcome": .object(["outcome": .string("selected"), "optionId": .string(option)])])
    }
    static let cancelled: JSONValue = .object(["outcome": .object(["outcome": .string("cancelled")])])
}

/// Decodes an ACP `elicitation/create` request into the neutral `AgentInteraction.Kind` and encodes its answer.
struct ACPElicitation: Sendable {
    enum FieldType: Sendable { case string, boolean, integer, number }
    let sessionId: String
    let elicitationId: String?
    let message: String
    let kind: AgentInteraction.Kind
    let fieldTypes: [String: FieldType]

    static func parse(_ params: JSONValue) -> Self? {
        guard let sessionId = params["sessionId"].string, !sessionId.isEmpty else { return nil }
        let message = params["message"].string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = (message.map { $0.isEmpty ? nil : $0 } ?? nil)
            ?? L10n.text("Агенту нужен твой ответ", "The agent needs your input")
        let elicitationId = params["elicitationId"].string
        switch params["mode"].string {
        case "url":
            if let raw = params["url"].string, let url = URL(string: raw), url.scheme == "https", url.host != nil {
                return Self(sessionId: sessionId, elicitationId: elicitationId, message: prompt,
                            kind: .link(message: prompt, url: url), fieldTypes: [:])
            }
            return Self(sessionId: sessionId, elicitationId: elicitationId, message: prompt,
                        kind: .unsupported(message: prompt), fieldTypes: [:])
        case "form":
            if let parsed = formFields(params["requestedSchema"]) {
                return Self(sessionId: sessionId, elicitationId: elicitationId, message: prompt,
                            kind: .form(message: prompt, fields: parsed.fields), fieldTypes: parsed.types)
            }
            return Self(sessionId: sessionId, elicitationId: elicitationId, message: prompt,
                        kind: .unsupported(message: prompt), fieldTypes: [:])
        default:
            return Self(sessionId: sessionId, elicitationId: elicitationId, message: prompt,
                        kind: .unsupported(message: prompt), fieldTypes: [:])
        }
    }

    private static func formFields(_ schema: JSONValue) -> (fields: [AgentInteraction.Field], types: [String: FieldType])? {
        guard schema["type"].string == "object", case .object(let properties) = schema["properties"], !properties.isEmpty else { return nil }
        let required: Set<String>
        if schema["required"] == .null {
            required = []
        } else if case .array(let req) = schema["required"], req.allSatisfy({ $0.string != nil }) {
            required = Set(req.compactMap(\.string))
        } else {
            return nil
        }
        guard required.isSubset(of: Set(properties.keys)) else { return nil }
        var fields: [AgentInteraction.Field] = []
        var types: [String: FieldType] = [:]
        for key in properties.keys.sorted() {
            guard let prop = properties[key] else { continue }
            let rawType = prop["type"].string ?? "string"
            let label = prop["title"].string ?? prop["description"].string ?? key
            let header = prop["title"].string != nil && prop["description"].string != nil ? prop["title"].string : nil
            let text = header != nil ? (prop["description"].string ?? label) : label
            var options: [AgentInteraction.Field.Option] = []
            let fieldType: FieldType
            switch rawType {
            case "string":
                fieldType = .string
                if case .array(let choices) = prop["enum"] {
                    let names = prop["enumNames"].array.compactMap(\.string)
                    for (idx, choice) in choices.enumerated() {
                        if let val = choice.string {
                            let title = idx < names.count ? names[idx].trimmingCharacters(in: .whitespacesAndNewlines) : ""
                            options.append(.init(label: title.isEmpty ? val : title, value: val))
                        }
                    }
                } else if case .array(let oneOf) = prop["oneOf"] {
                    for entry in oneOf {
                        if let val = entry["const"].string {
                            let title = entry["title"].string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                            options.append(.init(label: title.isEmpty ? val : title, value: val))
                        }
                    }
                }
            case "boolean":
                fieldType = .boolean
                options = [
                    .init(label: L10n.text("Да", "Yes"), value: "true"),
                    .init(label: L10n.text("Нет", "No"), value: "false")
                ]
            case "integer": fieldType = .integer
            case "number": fieldType = .number
            default: return nil
            }
            types[key] = fieldType
            fields.append(.init(id: key, text: text, options: options, secret: prop["format"].string == "password",
                                required: required.contains(key), header: header, allowsCustomAnswer: options.isEmpty))
        }
        return (fields, types)
    }

    func encode(_ response: AgentInteractionResponse) -> JSONValue? {
        switch (kind, response) {
        case (.form(_, let fields), .answers(let answers)):
            guard Set(answers.keys).isSubset(of: Set(fields.map(\.id))),
                  fields.allSatisfy({ !$0.required || !(answers[$0.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                return nil
            }
            let fieldsByID = Dictionary(uniqueKeysWithValues: fields.map { ($0.id, $0) })
            var content: [String: JSONValue] = [:]
            for (key, value) in answers {
                let resolved: String
                if let field = fieldsByID[key], !field.options.isEmpty,
                   !field.options.contains(where: { $0.value == value }),
                   let byLabel = field.options.first(where: { $0.label == value }) {
                    resolved = byLabel.value
                } else {
                    resolved = value
                }
                let trimmed = resolved.trimmingCharacters(in: .whitespacesAndNewlines)
                switch fieldTypes[key] ?? .string {
                case .string: content[key] = .string(resolved)
                case .boolean:
                    switch trimmed.lowercased() {
                    case "true", "1", "yes", "да": content[key] = .bool(true)
                    case "false", "0", "no", "нет": content[key] = .bool(false)
                    default: return nil
                    }
                case .integer:
                    guard let n = Int(trimmed) else { return nil }
                    content[key] = .number(Double(n))
                case .number:
                    guard let n = Double(trimmed), n.isFinite else { return nil }
                    content[key] = .number(n)
                }
            }
            return .object(["action": .string("accept"), "content": .object(content)])
        case (.link, .completed):
            return .object(["action": .string("accept")])
        case (.form, .deny), (.link, .deny), (.unsupported, .deny):
            return .object(["action": .string("decline")])
        default: return nil
        }
    }

    static let declined: JSONValue = .object(["action": .string("decline")])
    static let cancelled: JSONValue = .object(["action": .string("cancel")])
}
