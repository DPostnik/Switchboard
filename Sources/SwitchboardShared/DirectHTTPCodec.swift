import CryptoKit
import Foundation

// HTTP/1.1 and RFC 6455 for the Direct Tailscale connection, without a socket: bytes in, values out.
// Every size is bounded before the bytes are buffered.

public enum DirectHTTPLimits {
    public static let maxHeaderBytes = 16 * 1024
    public static let maxBodyBytes = 2 * 1024 * 1024
    public static let maxAttachmentBodyBytes = 4 * 1024 * 1024
    public static let attachmentPathPrefix = "/api/v1/attachments/"
    public static let idleTimeout: TimeInterval = 30

    public static func maxBody(path: String) -> Int {
        path.hasPrefix(attachmentPathPrefix) ? maxAttachmentBodyBytes : maxBodyBytes
    }
}

public enum DirectHTTPError: Error, Equatable, Sendable {
    case malformed, headersTooLarge, bodyTooLarge, unsupportedTransferEncoding, unsupportedVersion

    /// The answer before the connection closes: after a parse error the next request has no known start.
    public var status: Int {
        switch self {
        case .malformed: 400
        case .headersTooLarge: 431
        case .bodyTooLarge: 413
        case .unsupportedTransferEncoding: 501
        case .unsupportedVersion: 505
        }
    }
    public var code: String {
        switch self {
        case .malformed: "bad_request"
        case .headersTooLarge: "headers_too_large"
        case .bodyTooLarge: "too_large"
        case .unsupportedTransferEncoding: "unsupported_transfer_encoding"
        case .unsupportedVersion: "unsupported_version"
        }
    }
}

/// Header fields in order; names compare without case.
public struct DirectHTTPHeaders: Equatable, Sendable {
    public struct Field: Equatable, Sendable {
        public let name: String
        public let value: String
    }
    public private(set) var fields: [Field] = []
    public init() {}

    /// The first value.
    public subscript(_ name: String) -> String? { fields.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value }
    public func values(_ name: String) -> [String] {
        fields.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map(\.value)
    }
    /// Whether a comma-separated header such as `Connection` lists the token.
    public func contains(_ name: String, token: String) -> Bool {
        values(name).flatMap { $0.split(separator: ",") }
            .contains { $0.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(token) == .orderedSame }
    }

    public mutating func add(_ name: String, _ value: String) throws {
        guard Self.isToken(name), Self.isFieldValue(value) else { throw DirectHTTPError.malformed }
        fields.append(Field(name: name, value: value))
    }

    static func isToken(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"): true
            default: "!#$%&'*+-.^_`|~".utf8.contains(byte)
            }
        }
    }
    /// No CR, LF, NUL or other control characters except a tab.
    static func isFieldValue(_ text: String) -> Bool { text.utf8.allSatisfy { ($0 >= 0x20 && $0 != 0x7F) || $0 == 0x09 } }
}

public struct DirectHTTPRequest: Equatable, Sendable {
    public var method: String
    /// The path and query exactly as received; bridge signatures cover it.
    public var target: String
    public var headers: DirectHTTPHeaders
    public var body: Data

    public init(method: String, target: String, headers: DirectHTTPHeaders, body: Data = Data()) {
        self.method = method; self.target = target; self.headers = headers; self.body = body
    }

    /// Still percent-encoded.
    public var path: String { String(target.prefix { $0 != "?" }) }

    /// What a client sends. The caller sets `Host`; the length of a body is added here.
    public func serialized() -> Data {
        var text = "\(method) \(target) HTTP/1.1\r\n"
        for field in headers.fields { text += "\(field.name): \(field.value)\r\n" }
        if !body.isEmpty || !["GET", "HEAD"].contains(method), headers["Content-Length"] == nil { text += "Content-Length: \(body.count)\r\n" }
        return Data((text + "\r\n").utf8) + body
    }
}

/// The part of a message before its body, the same for requests and responses.
private enum DirectHTTPHead {
    /// Removes a complete head from the buffer, or returns nil when more bytes are needed.
    static func take(from buffer: inout Data) throws -> (startLine: String, headers: DirectHTTPHeaders)? {
        let window = buffer.prefix(DirectHTTPLimits.maxHeaderBytes)
        guard let end = window.firstRange(of: Data("\r\n\r\n".utf8)) else {
            if buffer.count >= DirectHTTPLimits.maxHeaderBytes { throw DirectHTTPError.headersTooLarge }
            return nil
        }
        let data = Data(buffer[buffer.startIndex..<end.lowerBound])
        buffer = Data(buffer[end.upperBound...])
        guard let text = String(data: data, encoding: .utf8) else { throw DirectHTTPError.malformed }
        var lines = text.components(separatedBy: "\r\n")
        // A lone CR or LF inside a line is what another parser could read as a line end.
        guard lines.allSatisfy({ line in !line.utf8.contains { $0 == 0x0D || $0 == 0x0A } }) else { throw DirectHTTPError.malformed }
        let startLine = lines.removeFirst()
        var headers = DirectHTTPHeaders()
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { throw DirectHTTPError.malformed }
            try headers.add(String(line[..<colon]), line[line.index(after: colon)...].trimmingCharacters(in: CharacterSet(charactersIn: " \t")))
        }
        return (startLine, headers)
    }

    /// Two readers must never disagree about where the body ends. Nil without a `Content-Length`.
    static func bodyLength(_ headers: DirectHTTPHeaders, limit: Int) throws -> Int? {
        let lengths = headers.values("Content-Length")
        guard headers.values("Transfer-Encoding").isEmpty else {
            throw lengths.isEmpty ? DirectHTTPError.unsupportedTransferEncoding : DirectHTTPError.malformed
        }
        guard let text = lengths.first else { return nil }
        guard lengths.count == 1, !text.isEmpty, text.utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }) else {
            throw DirectHTTPError.malformed
        }
        // More digits than an Int holds are too many bytes, not a malformed number.
        guard let length = Int(text), length <= limit else { throw DirectHTTPError.bodyTooLarge }
        return length
    }
}

public struct DirectHTTPRequestParser: Sendable {
    private var buffer = Data()
    private var head: (request: DirectHTTPRequest, bodyLength: Int)?

    public init() {}

    public mutating func append(_ data: Data) { buffer.append(data) }

    /// The next complete request, or nil when more bytes are needed. After an error the parser must not be used again.
    public mutating func next() throws -> DirectHTTPRequest? {
        if head == nil {
            guard let (line, headers) = try DirectHTTPHead.take(from: &buffer) else { return nil }
            head = try Self.parse(line, headers)
        }
        guard let (parsed, length) = head, buffer.count >= length else { return nil }
        var request = parsed
        request.body = Data(buffer.prefix(length))
        buffer = Data(buffer.dropFirst(length))
        head = nil
        return request
    }

    /// Bytes after the last request: after an upgrade they are WebSocket frames.
    public mutating func takeRemaining() -> Data {
        defer { buffer = Data() }
        return buffer
    }

    private static func parse(_ line: String, _ headers: DirectHTTPHeaders) throws -> (DirectHTTPRequest, Int) {
        let parts = line.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, DirectHTTPHeaders.isToken(parts[0]), parts[1].hasPrefix("/"),
              parts[1].utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else { throw DirectHTTPError.malformed }
        guard parts[2] == "HTTP/1.1" else {
            throw parts[2].hasPrefix("HTTP/") ? DirectHTTPError.unsupportedVersion : DirectHTTPError.malformed
        }
        guard headers.values("Host").count == 1 else { throw DirectHTTPError.malformed }
        let request = DirectHTTPRequest(method: parts[0], target: parts[1], headers: headers)
        return (request, try DirectHTTPHead.bodyLength(headers, limit: DirectHTTPLimits.maxBody(path: request.path)) ?? 0)
    }
}

/// The client side: answers to `GET`, `POST` and `DELETE` requests and to a WebSocket upgrade.
public struct DirectHTTPResponseParser: Sendable {
    private var buffer = Data()
    private var head: (response: DirectHTTPResponse, bodyLength: Int)?
    private var isUpgraded = false

    public init() {}

    public mutating func append(_ data: Data) { buffer.append(data) }

    /// The next complete response, or nil when more bytes are needed. After a 101 there is none: the rest are WebSocket frames.
    /// After an error the parser must not be used again.
    public mutating func next() throws -> DirectHTTPResponse? {
        guard !isUpgraded else { return nil }
        if head == nil {
            guard let (line, headers) = try DirectHTTPHead.take(from: &buffer) else { return nil }
            head = try Self.parse(line, headers)
        }
        guard let (parsed, length) = head, buffer.count >= length else { return nil }
        var response = parsed
        response.body = Data(buffer.prefix(length))
        buffer = Data(buffer.dropFirst(length))
        head = nil
        isUpgraded = response.status == 101
        return response
    }

    /// Bytes after the last response: after a 101 they are WebSocket frames.
    public mutating func takeRemaining() -> Data {
        defer { buffer = Data() }
        return buffer
    }

    private static func parse(_ line: String, _ headers: DirectHTTPHeaders) throws -> (DirectHTTPResponse, Int) {
        // The reason may be empty or contain spaces.
        let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/") else { throw DirectHTTPError.malformed }
        guard parts[0] == "HTTP/1.1" else { throw DirectHTTPError.unsupportedVersion }
        guard parts[1].utf8.count == 3, let status = Int(parts[1]), (100...599).contains(status) else { throw DirectHTTPError.malformed }
        var response = try DirectHTTPResponse(status: status)
        response.headers = headers
        // RFC 9112: these never have a body, whatever the headers say.
        if status < 200 || status == 204 || status == 304 { return (response, 0) }
        // The server always sends a length; without one the end of a cut connection would look like the end of the body.
        guard let length = try DirectHTTPHead.bodyLength(headers, limit: DirectHTTPLimits.maxAttachmentBodyBytes) else { throw DirectHTTPError.malformed }
        return (response, length)
    }
}

public struct DirectHTTPResponse: Equatable, Sendable {
    public var status: Int
    public var headers = DirectHTTPHeaders()
    public var body: Data

    public init(status: Int, headers: KeyValuePairs<String, String> = [:], body: Data = Data()) throws {
        self.status = status; self.body = body
        for (name, value) in headers { try self.headers.add(name, value) }
    }

    /// `includeBody: false` answers HEAD: the length of the body without the body.
    public func serialized(includeBody: Bool = true) -> Data {
        var text = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
        for field in headers.fields { text += "\(field.name): \(field.value)\r\n" }
        // RFC 9110: 1xx and 204 carry no length.
        if status >= 200, status != 204 { text += "Content-Length: \(body.count)\r\n" }
        return Data((text + "\r\n").utf8) + (includeBody ? body : Data())
    }

    static func reason(_ status: Int) -> String {
        switch status {
        case 101: "Switching Protocols"
        case 200: "OK"
        case 201: "Created"
        case 204: "No Content"
        case 206: "Partial Content"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 409: "Conflict"
        case 413: "Payload Too Large"
        case 415: "Unsupported Media Type"
        case 416: "Range Not Satisfiable"
        case 421: "Misdirected Request"
        case 426: "Upgrade Required"
        case 429: "Too Many Requests"
        case 431: "Request Header Fields Too Large"
        case 500: "Internal Server Error"
        case 501: "Not Implemented"
        case 503: "Service Unavailable"
        case 505: "HTTP Version Not Supported"
        default: "Status"
        }
    }
}

// MARK: ranges

public enum DirectByteRange: Equatable, Sendable {
    case full
    case partial(Range<Int>)
    case unsatisfiable

    /// One range of `bytes`. RFC 9110 lets a server ignore a header it does not serve: other units, several ranges, bad syntax.
    public static func parse(_ header: String?, size: Int) -> Self {
        guard let header, header.lowercased().hasPrefix("bytes=") else { return .full }
        let bounds = header.dropFirst("bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2, let first = number(bounds[0]), let last = number(bounds[1]) else { return .full }
        switch (first, last) {
        case (nil, nil): return .full
        case (nil, let suffix?):
            return suffix == 0 || size == 0 ? .unsatisfiable : .partial(max(0, size - suffix)..<size)
        case (let start?, let end):
            if let end, end < start { return .full }
            guard start < size else { return .unsatisfiable }
            return .partial(start..<min(size, (end ?? size - 1) < size ? (end ?? size - 1) + 1 : size))
        }
    }
    /// `.some(nil)` for an empty bound, nil for anything but digits; more digits than an Int holds mean "past the end".
    private static func number(_ text: Substring) -> Int?? {
        if text.isEmpty { return .some(nil) }
        guard text.utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }) else { return nil }
        return Int(text) ?? .max
    }

    /// 200, 206 or 416 for a resource of `size` bytes. `read` loads only the bytes that are sent.
    public static func response(range header: String?, size: Int, headers: KeyValuePairs<String, String>,
                                read: (Range<Int>) throws -> Data) throws -> DirectHTTPResponse {
        var response: DirectHTTPResponse
        switch parse(header, size: size) {
        case .full:
            response = try DirectHTTPResponse(status: 200, headers: headers, body: read(0..<size))
        case .partial(let range):
            response = try DirectHTTPResponse(status: 206, headers: headers, body: read(range))
            try response.headers.add("Content-Range", "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(size)")
        case .unsatisfiable:
            response = try DirectHTTPResponse(status: 416)
            try response.headers.add("Content-Range", "bytes */\(size)")
        }
        try response.headers.add("Accept-Ranges", "bytes")
        return response
    }
}

// MARK: cookies

public enum DirectCookies {
    /// The first cookie with this name.
    public static func value(_ name: String, in headers: DirectHTTPHeaders) -> String? {
        for pair in headers.values("Cookie").flatMap({ $0.split(separator: ";") }) {
            guard let equals = pair.firstIndex(of: "="), pair[..<equals].trimmingCharacters(in: .whitespaces) == name else { continue }
            return pair[pair.index(after: equals)...].trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    /// A `Set-Cookie` value scripts cannot read and other sites cannot send. `maxAge: 0` deletes the cookie.
    public static func setCookie(_ name: String, value: String, maxAge: Int) throws -> String {
        guard DirectHTTPHeaders.isToken(name),
              value.utf8.allSatisfy({ (0x21...0x7E).contains($0) && !"\",;\\".utf8.contains($0) }) else { throw DirectHTTPError.malformed }
        return "\(name)=\(value); Max-Age=\(maxAge); HttpOnly; Secure; SameSite=Strict; Path=/"
    }
}

// MARK: WebSocket

public enum DirectWebSocket {
    /// `Sec-WebSocket-Accept` for a `Sec-WebSocket-Key` (RFC 6455 section 1.3; SHA-1 is part of the protocol, not a protection).
    public static func accept(key: String) -> String {
        Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
    }
    /// 16 bytes in base64.
    public static func isValidKey(_ key: String) -> Bool { Data(base64Encoded: key)?.count == 16 }
}

public enum DirectWSCloseCode {
    public static let normal: UInt16 = 1000
    public static let goingAway: UInt16 = 1001
    public static let protocolError: UInt16 = 1002
    public static let invalidText: UInt16 = 1007
    public static let tooBig: UInt16 = 1009
    /// The app restarts; the client reconnects.
    public static let serviceRestart: UInt16 = 1012
    /// Not signed in, or the pairing was revoked.
    public static let unauthorized: UInt16 = 4001
}

public enum DirectWSOpcode: UInt8, Sendable {
    case continuation = 0x0, text = 0x1, binary = 0x2, close = 0x8, ping = 0x9, pong = 0xA
    var isControl: Bool { rawValue & 0x8 != 0 }
}

/// The connection must close with this code.
public struct DirectWSError: Error, Equatable, Sendable {
    public let closeCode: UInt16
    public init(closeCode: UInt16) { self.closeCode = closeCode }
}

public struct DirectWSFrame: Equatable, Sendable {
    public var fin: Bool
    public var opcode: DirectWSOpcode
    public var payload: Data

    public init(fin: Bool = true, opcode: DirectWSOpcode, payload: Data) {
        self.fin = fin; self.opcode = opcode; self.payload = payload
    }
    public static func close(_ code: UInt16) -> Self {
        Self(opcode: .close, payload: Data([UInt8(code >> 8), UInt8(code & 0xFF)]))
    }

    /// A client passes four random bytes as `mask`; a server sends without one.
    public func encoded(mask: [UInt8]? = nil) -> Data {
        var data = Data([(fin ? 0x80 : 0) | opcode.rawValue])
        let maskBit: UInt8 = mask == nil ? 0 : 0x80
        switch payload.count {
        case ..<126: data.append(maskBit | UInt8(payload.count))
        case ..<65536:
            data.append(maskBit | 126)
            data.append(contentsOf: withUnsafeBytes(of: UInt16(payload.count).bigEndian, Array.init))
        default:
            data.append(maskBit | 127)
            data.append(contentsOf: withUnsafeBytes(of: UInt64(payload.count).bigEndian, Array.init))
        }
        guard let mask else { return data + payload }
        precondition(mask.count == 4)
        data.append(contentsOf: mask)
        data.append(contentsOf: payload.enumerated().map { $1 ^ mask[$0 & 3] })
        return data
    }
}

public struct DirectWSLimits: Equatable, Sendable {
    public var maxFrameBytes: Int
    public var maxMessageBytes: Int
    /// `/api/v1/events`.
    public static let control = Self(maxFrameBytes: 256 * 1024, maxMessageBytes: 4 * 1024 * 1024)
    /// Raw TCP bytes of the preview tunnel; message borders carry no meaning there.
    public static let tunnel = Self(maxFrameBytes: 64 * 1024, maxMessageBytes: 64 * 1024)
}

public struct DirectWSFrameDecoder: Sendable {
    private var buffer: [UInt8] = []
    private var offset = 0
    private let maxFrameBytes: Int
    private let expectsMask: Bool

    /// A server expects masked frames, a client expects unmasked ones (RFC 6455 section 5.1).
    public init(maxFrameBytes: Int, expectsMask: Bool) { self.maxFrameBytes = maxFrameBytes; self.expectsMask = expectsMask }

    public mutating func append(_ data: Data) {
        buffer.removeFirst(offset)
        offset = 0
        buffer.append(contentsOf: data)
    }

    /// The next complete frame, or nil when more bytes are needed. The length is checked before the payload arrives.
    public mutating func next() throws -> DirectWSFrame? {
        let available = buffer.count - offset
        guard available >= 2 else { return nil }
        let first = buffer[offset], second = buffer[offset + 1]
        guard first & 0x70 == 0, let opcode = DirectWSOpcode(rawValue: first & 0x0F), (second & 0x80 != 0) == expectsMask else {
            throw DirectWSError(closeCode: DirectWSCloseCode.protocolError)
        }
        let fin = first & 0x80 != 0, short = Int(second & 0x7F)
        if opcode.isControl, !fin || short > 125 { throw DirectWSError(closeCode: DirectWSCloseCode.protocolError) }
        let lengthBytes = short == 126 ? 2 : short == 127 ? 8 : 0
        guard available >= 2 + lengthBytes else { return nil }
        let extended = buffer[(offset + 2)..<(offset + 2 + lengthBytes)].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        let length = lengthBytes == 0 ? UInt64(short) : extended
        guard lengthBytes == 0 || length >= (lengthBytes == 2 ? 126 : 65536), length >> 63 == 0 else {
            throw DirectWSError(closeCode: DirectWSCloseCode.protocolError)
        }
        guard length <= UInt64(maxFrameBytes) else { throw DirectWSError(closeCode: DirectWSCloseCode.tooBig) }
        let start = 2 + lengthBytes + (expectsMask ? 4 : 0), end = start + Int(length)
        guard available >= end else { return nil }
        var payload = Array(buffer[(offset + start)..<(offset + end)])
        if expectsMask {
            let mask = Array(buffer[(offset + start - 4)..<(offset + start)])
            for index in payload.indices { payload[index] ^= mask[index & 3] }
        }
        offset += end
        return DirectWSFrame(fin: fin, opcode: opcode, payload: Data(payload))
    }
}

public enum DirectWSEvent: Equatable, Sendable {
    case text(String)
    case binary(Data)
    case ping(Data)
    case pong
    /// nil when the peer sent no code.
    case close(UInt16?)
}

/// Joins fragments into messages. Every violation is a `DirectWSError` with the close code to send.
public struct DirectWSMessageAssembler: Sendable {
    private var decoder: DirectWSFrameDecoder
    private let maxMessageBytes: Int
    private var partial: (opcode: DirectWSOpcode, data: Data)?

    public init(limits: DirectWSLimits, expectsMask: Bool) {
        decoder = DirectWSFrameDecoder(maxFrameBytes: limits.maxFrameBytes, expectsMask: expectsMask)
        maxMessageBytes = limits.maxMessageBytes
    }

    public mutating func append(_ data: Data) { decoder.append(data) }

    public mutating func next() throws -> DirectWSEvent? {
        while let frame = try decoder.next() {
            switch frame.opcode {
            case .ping: return .ping(frame.payload)
            case .pong: return .pong
            case .close:
                guard frame.payload.count != 1 else { throw DirectWSError(closeCode: DirectWSCloseCode.protocolError) }
                return .close(frame.payload.isEmpty ? nil : frame.payload.prefix(2).reduce(UInt16(0)) { $0 << 8 | UInt16($1) })
            case .text, .binary:
                guard partial == nil else { throw DirectWSError(closeCode: DirectWSCloseCode.protocolError) }
                partial = (frame.opcode, frame.payload)
            case .continuation:
                guard let started = partial else { throw DirectWSError(closeCode: DirectWSCloseCode.protocolError) }
                guard started.data.count + frame.payload.count <= maxMessageBytes else { throw DirectWSError(closeCode: DirectWSCloseCode.tooBig) }
                partial?.data.append(frame.payload)
            }
            guard frame.fin, let message = partial else { continue }
            partial = nil
            if message.opcode == .binary { return .binary(message.data) }
            guard let text = String(data: message.data, encoding: .utf8) else { throw DirectWSError(closeCode: DirectWSCloseCode.invalidText) }
            return .text(text)
        }
        return nil
    }
}
