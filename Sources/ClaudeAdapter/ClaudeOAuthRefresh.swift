import Foundation
import os
import AppCore

// Host-side proactive OAuth token refresh for Switchboard's dedicated ClaudeHome Keychain item
// (`Claude Code-credentials-<sha256(home.path)[:8]>`).
//
// Contract verified against Claude CLI 2.1.355 binary:
// - Token endpoint: `POST https://platform.claude.com/v1/oauth/token`
// - OAuth client ID: `9d1c250a-e61b-44d9-88ed-5944d1962f5e`
// - JSON payload: `{"grant_type":"refresh_token","refresh_token":"...","client_id":"..."}`
// - Keychain item: updated atomically via `/usr/bin/security -i` (`add-generic-password -U -a ... -s ... -X <hex>`)
//   so secrets stay on stdin (never argv/ps/logs) and `/usr/bin/security` keeps its existing Keychain ACL.
// - Never touches `~/.claude` (dedicated `ClaudeHome` only) and never retries on uncertain transport results (invariant 13).

private let oauthRefreshLog = Logger(subsystem: AppIdentity.logSubsystem, category: "externalSandbox")

/// Safe, non-secret failure classification for host-side OAuth token refresh.
public enum ClaudeTokenRefreshError: Error, Equatable, Sendable {
    case missingRefreshToken
    case httpStatus(Int)
    case networkError
    case invalidResponse
    case keychainDocumentTooLarge
    case keychainWriteFailed
    case refreshedTokenTooShort
    case unavailable

    /// Fixed ASCII code safe for logs and error notices (never contains tokens or response bodies).
    public var safeReason: String {
        switch self {
        case .missingRefreshToken: "missing_refresh_token"
        case .httpStatus(let code): "http_\(code)"
        case .networkError: "network_error"
        case .invalidResponse: "invalid_response"
        case .keychainDocumentTooLarge: "keychain_document_too_large"
        case .keychainWriteFailed: "keychain_write_failed"
        case .refreshedTokenTooShort: "refreshed_token_too_short"
        case .unavailable: "refresh_unavailable"
        }
    }
}

/// Outcome of ensuring a ClaudeHome OAuth token has at least `minimumLifetime` remaining before launch.
public enum ClaudeTokenRefreshOutcome: Equatable, Sendable {
    /// Existing token already satisfies `minimumLifetime`; no refresh request was made.
    case valid(ClaudeAccessToken)
    /// Token was proactively refreshed on the host and persisted to `ClaudeHome` Keychain.
    case refreshed(ClaudeAccessToken)
    /// No Claude OAuth document found in `ClaudeHome` Keychain.
    case missing
    /// Token expires within `minimumLifetime` and host-side refresh failed or was unavailable.
    case refreshFailed(ClaudeTokenRefreshError)
}

/// Parsed OAuth refresh response fields from `platform.claude.com/v1/oauth/token`.
public struct ClaudeOAuthRefreshResponse: Equatable, Sendable {
    public let accessToken: String
    public let refreshToken: String?
    public let expiresIn: TimeInterval
    public let scopes: [String]?

    public init(accessToken: String, refreshToken: String? = nil, expiresIn: TimeInterval, scopes: [String]? = nil) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresIn = expiresIn
        self.scopes = scopes
    }
}

/// Pure helpers for ClaudeHome OAuth refresh requests, responses, and atomic Keychain document updates.
public enum ClaudeOAuthRefreshCodec {
    public static let tokenEndpoint = URL(string: "https://platform.claude.com/v1/oauth/token")!
    public static let clientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    /// Conservative stdin line budget for `/usr/bin/security -i` (never fall back to argv, which leaks to `ps`).
    static let maxSecurityStdinBytes = 3800

    /// Extracts the `claudeAiOauth.refreshToken` from a Keychain credential document, rejecting newlines.
    public static func refreshToken(from data: Data) -> String? {
        guard let document = try? JSONDecoder().decode(JSONValue.self, from: data),
              let token = document["claudeAiOauth"]["refreshToken"].string,
              !token.isEmpty,
              !token.contains(where: \.isNewline) else {
            return nil
        }
        return token
    }

    /// Builds the `POST /v1/oauth/token` request for a `refresh_token` grant.
    public static func makeRequest(refreshToken: String, endpoint: URL = tokenEndpoint, clientID: String = clientID) throws -> URLRequest {
        var request = URLRequest(url: endpoint, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let body: [String: String] = [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": clientID,
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return request
    }

    /// Parses a 200 OK JSON response from the OAuth token endpoint.
    public static func parseResponse(_ data: Data) -> Result<ClaudeOAuthRefreshResponse, ClaudeTokenRefreshError> {
        guard let document = try? JSONDecoder().decode(JSONValue.self, from: data),
              let accessToken = document["access_token"].string,
              !accessToken.isEmpty,
              !accessToken.contains(where: \.isNewline),
              case .number(let expiresIn) = document["expires_in"],
              expiresIn.isFinite, expiresIn > 0 else {
            return .failure(.invalidResponse)
        }
        var rotatedRefresh: String?
        if let rawRefresh = document["refresh_token"].string, !rawRefresh.isEmpty {
            guard !rawRefresh.contains(where: \.isNewline) else { return .failure(.invalidResponse) }
            rotatedRefresh = rawRefresh
        }
        let scopes: [String]? = document["scope"].string.flatMap { raw in
            let parsed = raw.split(whereSeparator: \.isWhitespace).map(String.init).filter { !$0.isEmpty }
            return parsed.isEmpty ? nil : parsed
        }
        return .success(ClaudeOAuthRefreshResponse(
            accessToken: accessToken,
            refreshToken: rotatedRefresh,
            expiresIn: expiresIn,
            scopes: scopes
        ))
    }

    /// Merges refreshed OAuth fields into the existing Keychain JSON document while preserving all sibling keys.
    public static func updatedDocument(
        original: Data,
        response: ClaudeOAuthRefreshResponse,
        now: Date
    ) -> (data: Data, token: ClaudeAccessToken)? {
        guard var root = (try? JSONSerialization.jsonObject(with: original)) as? [String: Any],
              var oauth = root["claudeAiOauth"] as? [String: Any] else {
            return nil
        }
        let expiresAt = now.addingTimeInterval(response.expiresIn)
        let expiresAtMs = Int64((expiresAt.timeIntervalSince1970 * 1000).rounded())
        oauth["accessToken"] = response.accessToken
        oauth["expiresAt"] = expiresAtMs
        if let rotated = response.refreshToken {
            oauth["refreshToken"] = rotated
        }
        let effectiveScopes: [String]
        if let updatedScopes = response.scopes {
            oauth["scopes"] = updatedScopes
            effectiveScopes = updatedScopes
        } else if let existing = oauth["scopes"] as? [String] {
            effectiveScopes = existing.filter { !$0.isEmpty && !$0.contains(where: \.isWhitespace) }
        } else {
            effectiveScopes = []
        }
        root["claudeAiOauth"] = oauth
        guard let encoded = try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]) else {
            return nil
        }
        return (encoded, ClaudeAccessToken(value: response.accessToken, expiresAt: expiresAt, scopes: effectiveScopes))
    }

    /// Formats a `/usr/bin/security -i` command line for atomic `-U` Keychain update with hex-encoded payload.
    static func securityInteractiveCommand(account: String, service: String, data: Data) -> Data? {
        func quote(_ value: String) -> String {
            let escaped = value
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            return "\"\(escaped)\""
        }
        guard !account.contains(where: \.isNewline), !service.contains(where: \.isNewline) else { return nil }
        let hex = data.map { String(format: "%02x", $0) }.joined()
        let line = "add-generic-password -U -a \(quote(account)) -s \(quote(service)) -X \(quote(hex))\n"
        let command = Data(line.utf8)
        guard command.count <= maxSecurityStdinBytes else { return nil }
        return command
    }
}

/// Serializes host-side ClaudeHome OAuth refreshes per profile directory so concurrent launches
/// never race on rotating refresh tokens.
public actor ClaudeOAuthRefresher {
    public typealias HTTPTransport = @Sendable (URLRequest) async throws -> (Data, Int)
    public typealias DocumentReader = @Sendable (URL) -> Data?
    public typealias DocumentWriter = @Sendable (URL, Data) -> Result<Void, ClaudeTokenRefreshError>

    public static let shared = ClaudeOAuthRefresher()

    private let readDocument: DocumentReader
    private let writeDocument: DocumentWriter
    private let transport: HTTPTransport
    private let now: @Sendable () -> Date
    private var inFlight: [String: Task<ClaudeTokenRefreshOutcome, Never>] = [:]

    public init(
        readDocument: DocumentReader? = nil,
        writeDocument: DocumentWriter? = nil,
        transport: HTTPTransport? = nil,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.readDocument = readDocument ?? ClaudeKeychainTokenSource.readRawDocument
        self.writeDocument = writeDocument ?? ClaudeKeychainTokenSource.writeRawDocument
        self.transport = transport ?? ClaudeOAuthRefresher.liveTransport
        self.now = now
    }

    /// Ensures the `ClaudeHome` Keychain token has more than `minimumLifetime` seconds left,
    /// proactively refreshing once on the host when needed.
    public func ensureToken(home: URL, minimumLifetime: TimeInterval) async -> ClaudeTokenRefreshOutcome {
        let key = home.standardizedFileURL.path
        if let existing = inFlight[key] {
            let result = await existing.value
            switch result {
            case .valid(let token) where token.expiresAt.timeIntervalSince(now()) > minimumLifetime:
                return .valid(token)
            case .refreshed(let token) where token.expiresAt.timeIntervalSince(now()) > minimumLifetime:
                return .refreshed(token)
            default:
                break
            }
        }

        let task = Task { [readDocument, writeDocument, transport, now] in
            await Self.performEnsure(
                home: home,
                minimumLifetime: minimumLifetime,
                readDocument: readDocument,
                writeDocument: writeDocument,
                transport: transport,
                now: now
            )
        }
        inFlight[key] = task
        let outcome = await task.value
        if inFlight[key] == task {
            inFlight.removeValue(forKey: key)
        }
        return outcome
    }

    private static func performEnsure(
        home: URL,
        minimumLifetime: TimeInterval,
        readDocument: DocumentReader,
        writeDocument: DocumentWriter,
        transport: HTTPTransport,
        now: @Sendable () -> Date
    ) async -> ClaudeTokenRefreshOutcome {
        guard let raw = readDocument(home) else { return .missing }
        let checkTime = now()
        switch ClaudeBoundaryToken.parse(raw, now: checkTime, minimumLifetime: minimumLifetime) {
        case .success(let token):
            return .valid(token)
        case .failure(.missing):
            return .missing
        case .failure(.expiring):
            break
        }

        guard let refreshToken = ClaudeOAuthRefreshCodec.refreshToken(from: raw) else {
            oauthRefreshLog.notice("ClaudeHome OAuth refresh skipped: missing refreshToken")
            return .refreshFailed(.missingRefreshToken)
        }

        let request: URLRequest
        do {
            request = try ClaudeOAuthRefreshCodec.makeRequest(refreshToken: refreshToken)
        } catch {
            return .refreshFailed(.invalidResponse)
        }

        // Single attempt only — never retry on uncertain transport results (PERMISSIONS.md invariant 13).
        let responseData: Data
        let statusCode: Int
        do {
            (responseData, statusCode) = try await transport(request)
        } catch {
            oauthRefreshLog.notice("ClaudeHome OAuth refresh failed: network_error")
            return .refreshFailed(.networkError)
        }

        guard statusCode == 200 else {
            oauthRefreshLog.notice("ClaudeHome OAuth refresh failed: http_\(statusCode, privacy: .public)")
            return .refreshFailed(.httpStatus(statusCode))
        }

        let parsed: ClaudeOAuthRefreshResponse
        switch ClaudeOAuthRefreshCodec.parseResponse(responseData) {
        case .success(let value):
            parsed = value
        case .failure(let error):
            oauthRefreshLog.notice("ClaudeHome OAuth refresh failed: \(error.safeReason, privacy: .public)")
            return .refreshFailed(error)
        }

        let updatedTime = now()
        guard let updated = ClaudeOAuthRefreshCodec.updatedDocument(original: raw, response: parsed, now: updatedTime) else {
            return .refreshFailed(.invalidResponse)
        }

        switch writeDocument(home, updated.data) {
        case .success:
            break
        case .failure(let error):
            oauthRefreshLog.notice("ClaudeHome OAuth refresh persist failed: \(error.safeReason, privacy: .public)")
            return .refreshFailed(error)
        }

        let remaining = updated.token.expiresAt.timeIntervalSince(updatedTime)
        guard remaining > minimumLifetime else {
            oauthRefreshLog.notice("ClaudeHome OAuth refreshed token too short: \(Int(remaining), privacy: .public)s <= \(Int(minimumLifetime), privacy: .public)s")
            return .refreshFailed(.refreshedTokenTooShort)
        }

        oauthRefreshLog.info("ClaudeHome OAuth token refreshed on host (remaining: \(Int(remaining), privacy: .public)s)")
        return .refreshed(updated.token)
    }

    private static func liveTransport(_ request: URLRequest) async throws -> (Data, Int) {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCache = nil
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ClaudeTokenRefreshError.invalidResponse
        }
        return (data, http.statusCode)
    }
}
