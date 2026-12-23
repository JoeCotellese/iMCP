// ABOUTME: HTTP relay session for pontemac-server: forwards one JSON-RPC message at a time to the app's /mcp endpoint.
// ABOUTME: Replays the client's initialize after its session is lost (idle expiry or app restart) and waits, bounded, for an unreachable app.

import Foundation
import MCP

/// One POST to the app: a JSON-RPC message and the MCP headers that describe it.
struct HTTPPost: Sendable {
    let body: Data
    let headers: [String: String]
}

/// Status and body of one HTTP exchange with the app.
struct HTTPReply: Sendable {
    let status: Int
    let body: Data
    /// The session the app opened, on a reply to `initialize`.
    var sessionID: String? = nil
    /// The JSON-RPC messages of a server-sent event stream; replaces `body` when set.
    var events: AsyncThrowingStream<Data, any Swift.Error>? = nil
}

/// Severity of an HTTPSession log line; main.swift maps it to swift-log levels.
enum HTTPSessionLogLevel: Sendable {
    case info
    case warning
    case error
}

enum HTTPSessionError: Swift.Error {
    /// Nothing accepted the connection: the app is down or restarting. Safe to retry,
    /// because the request never reached the app.
    case unreachable
    /// The app no longer knows this session, or never did.
    case unauthorized
    case serverError(Int, body: Data)
    /// The app closed an event stream before sending the response.
    case streamEndedEarly
}

/// Relays JSON-RPC messages to the app over HTTP and recovers lost sessions.
///
/// Requests at MCP 2026-07-28 describe themselves and need no session. For older versions
/// the app keeps sessions in memory and drops them after 30 idle minutes or when it
/// restarts; requests with a lost session get 404. MCP clients send `initialize` only
/// once, so this session remembers it and replays it.
actor HTTPSession {
    typealias Send = @Sendable (_ port: Int, _ post: HTTPPost) async throws -> HTTPReply
    typealias Sleep = @Sendable (Duration) async throws -> Void
    typealias Log = @Sendable (HTTPSessionLogLevel, String) -> Void
    typealias Emit = @Sendable (Data) async -> Void

    let clientID: String
    private let port: @Sendable () -> Int
    private let send: Send
    private let sleep: Sleep
    private let log: Log
    private let emit: Emit
    private let reconnectAttempts: Int
    private let reconnectDelay: Duration

    /// Stored only once the app accepted them, so a denied initialize is never replayed.
    private var initializeMessage: Data?
    private var initializedNotification: Data?
    private var sessionID: String?
    private var negotiatedVersion: String?
    /// The app lost the session and no replay has succeeded yet.
    private var needsReplay = false
    /// Set when a wait for the app ran out; later requests try once instead of waiting
    /// again, until the app answers.
    private var appUnreachable = false

    /// - Parameters:
    ///   - port: Read before every attempt, because the app can bind a different port after a restart.
    ///   - send: Posts a body to the app's /mcp endpoint. Throws `HTTPSessionError.unreachable`
    ///     only when the request cannot have reached the app.
    ///   - emit: Receives messages the app sends before the response, such as notifications.
    init(
        clientID: String,
        port: @escaping @Sendable () -> Int,
        send: @escaping Send,
        sleep: @escaping Sleep = { try await Task.sleep(for: $0) },
        log: @escaping Log,
        emit: @escaping Emit = { _ in },
        reconnectAttempts: Int = 30,
        reconnectDelay: Duration = .seconds(1)
    ) {
        self.clientID = clientID
        self.port = port
        self.send = send
        self.sleep = sleep
        self.log = log
        self.emit = emit
        self.reconnectAttempts = reconnectAttempts
        self.reconnectDelay = reconnectDelay
    }

    /// Handles one message from the client. Returns the line to write to stdout, or nil
    /// when nothing should be written (notifications, empty replies).
    ///
    /// Messages before 2026-07-28 must be handled serially (one at a time, in order):
    /// concurrent calls could each replay initialize after a lost session. Stateless
    /// requests may overlap; cancelling the calling task cancels one.
    func handle(_ message: Data) async -> Data? {
        // Parse the request to extract the id (needed for error responses)
        let json = try? JSONSerialization.jsonObject(with: message) as? [String: Any]
        let requestId: Any? = json?["id"]
        let method = json?["method"] as? String

        // Per JSON-RPC 2.0, notifications (no id, or null id) must never
        // receive a response. Send the message to the app for processing
        // but don't forward anything back to stdout.
        let isNotification = requestId == nil || requestId is NSNull

        do {
            let response: Data
            if let version = Self.statelessVersion(of: json) {
                response = try await post(message, headers: Self.statelessHeaders(json, version: version))
            } else {
                response = try await sendRecoveringSession(message, method: method)
            }
            if method == "notifications/initialized" {
                initializedNotification = message
            }
            if isNotification { return nil }
            // Skip empty responses (e.g. from suppressed notification replies)
            guard !response.isEmpty else { return nil }
            return response
        } catch {
            // The client cancelled this request and expects no answer.
            if Task.isCancelled { return nil }
            log(.error, "HTTP request failed: \(error)")
            return Self.errorResponse(id: requestId, for: error)
        }
    }

    private func sendRecoveringSession(_ message: Data, method: String?) async throws -> Data {
        if method == "initialize" {
            initializeMessage = nil
            needsReplay = false
            let response = try await openSession(message)
            // Stored only when a session opened, so a denied initialize is never replayed.
            if Self.isResult(response) { initializeMessage = message }
            return response
        }
        if needsReplay { try await replayInitialize() }
        do {
            return try await postInSession(message)
        } catch HTTPSessionError.unauthorized {
            guard initializeMessage != nil else { throw HTTPSessionError.unauthorized }
            log(.warning, "Session lost, replaying initialize")
            needsReplay = true
            try await replayInitialize()
            return try await postInSession(message)
        }
    }

    /// Opens a session again with the client's own `initialize`. When the app can't answer,
    /// `needsReplay` stays set, so the next request tries again. When the app refuses, as after
    /// a denied approval, the client has to send `initialize` itself.
    private func replayInitialize() async throws {
        guard let initializeMessage else { throw HTTPSessionError.unauthorized }
        let response = try await openSession(initializeMessage)
        guard Self.isResult(response) else {
            if Self.isError(response) {
                log(.warning, "The app refused the replayed initialize; not replaying it again")
                self.initializeMessage = nil
                needsReplay = false
            }
            throw HTTPSessionError.unauthorized
        }
        if let initializedNotification {
            _ = try await postInSession(initializedNotification)
        }
        needsReplay = false
    }

    /// Sends `initialize` and keeps what the app needs to see on later messages.
    private func openSession(_ message: Data) async throws -> Data {
        sessionID = nil
        negotiatedVersion = nil
        let reply = try await exchange(message, headers: [:])
        let json = try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any]
        if let result = json?["result"] as? [String: Any] {
            sessionID = reply.sessionID
            negotiatedVersion = result["protocolVersion"] as? String
        }
        return reply.body
    }

    /// Whether a JSON-RPC response is a result rather than an error.
    private static func isResult(_ response: Data) -> Bool {
        (try? JSONSerialization.jsonObject(with: response) as? [String: Any])?["result"] != nil
    }

    private static func isError(_ response: Data) -> Bool {
        (try? JSONSerialization.jsonObject(with: response) as? [String: Any])?["error"] != nil
    }

    private func postInSession(_ message: Data) async throws -> Data {
        var headers: [String: String] = [:]
        headers[HTTPHeaderName.sessionID] = sessionID
        headers[HTTPHeaderName.protocolVersion] = negotiatedVersion
        return try await post(message, headers: headers)
    }

    private func post(_ data: Data, headers: [String: String]) async throws -> Data {
        try await exchange(data, headers: headers).body
    }

    /// Posts one message, waiting for an unreachable app, and reads the reply to its end.
    private func exchange(_ data: Data, headers: [String: String]) async throws -> HTTPReply {
        var unreachableAttempts = 0
        let attemptLimit = appUnreachable ? 1 : reconnectAttempts

        while true {
            let reply: HTTPReply
            do {
                reply = try await send(port(), HTTPPost(body: data, headers: headers))
            } catch HTTPSessionError.unreachable {
                unreachableAttempts += 1
                guard unreachableAttempts < attemptLimit else {
                    if !appUnreachable {
                        log(.error, "App unreachable after \(attemptLimit) attempts; failing fast until it answers")
                    }
                    appUnreachable = true
                    throw HTTPSessionError.unreachable
                }
                try await sleep(reconnectDelay)
                continue
            }
            appUnreachable = false

            switch reply.status {
            case 200:
                guard let events = reply.events else { return reply }
                let response = try await readResponse(from: events)
                return HTTPReply(status: 200, body: response, sessionID: reply.sessionID)
            case 202:
                // A notification was accepted, or the request was cancelled: nothing to pass on.
                return HTTPReply(status: 202, body: Data())
            case 401:
                throw HTTPSessionError.unauthorized
            case 404 where headers[HTTPHeaderName.sessionID] != nil:
                throw HTTPSessionError.unauthorized
            default:
                throw HTTPSessionError.serverError(reply.status, body: reply.body)
            }
        }
    }

    /// Passes on the messages of an event stream until the response arrives, and returns it.
    private func readResponse(from events: AsyncThrowingStream<Data, any Swift.Error>) async throws -> Data {
        for try await event in events {
            let json = try? JSONSerialization.jsonObject(with: event) as? [String: Any]
            guard json?["method"] != nil else { return event }
            await emit(event)
        }
        throw HTTPSessionError.streamEndedEarly
    }

    // MARK: - Stateless requests (MCP 2026-07-28)

    /// The version a message names in `_meta`, unless it is one that uses `initialize`.
    static func statelessVersion(of json: [String: Any]?) -> String? {
        let params = json?["params"] as? [String: Any]
        let meta = params?["_meta"] as? [String: Any]
        guard let version = meta?[MetaKey.protocolVersion] as? String, !Version.handshake.contains(version)
        else { return nil }
        return version
    }

    /// The headers that repeat parts of the body, which the app checks against it.
    private static func statelessHeaders(_ json: [String: Any]?, version: String) -> [String: String] {
        var headers = [HTTPHeaderName.protocolVersion: version]
        guard let method = json?["method"] as? String else { return headers }
        headers[HTTPHeaderName.mcpMethod] = headerValue(method)

        let params = json?["params"] as? [String: Any]
        let name = params?[method == "resources/read" ? "uri" : "name"] as? String
        if let name, ["tools/call", "prompts/get", "resources/read"].contains(method) {
            headers[HTTPHeaderName.mcpName] = headerValue(name)
        }
        return headers
    }

    /// Wraps a value in base64 when it isn't safe as a header, as the MCP spec defines.
    private static func headerValue(_ value: String) -> String {
        let isPrintable = value.unicodeScalars.allSatisfy { (0x20...0x7E).contains($0.value) }
        let isSafe =
            isPrintable && !value.isEmpty && !value.hasPrefix(" ") && !value.hasSuffix(" ")
            && !value.hasPrefix("=?base64?")
        return isSafe ? value : "=?base64?\(Data(value.utf8).base64EncodedString())?="
    }

    // MARK: - Errors

    /// Only requests (which have an id) get error responses. Built via JSONSerialization
    /// to ensure correct escaping of the id and a safe static message (error details
    /// stay in logs — never echo them to the client). A JSON-RPC error the app sent with
    /// an HTTP error status is meant for the client, so it is passed on.
    private static func errorResponse(id: Any?, for failure: any Swift.Error) -> Data? {
        guard let id, !(id is NSNull), !isJSONBoolean(id), id is String || id is Int || id is Double else {
            return nil
        }
        var error: [String: Any] = ["code": -32603, "message": "HTTP error"]
        if case HTTPSessionError.serverError(_, let body) = failure,
            let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
            let appError = json["error"] as? [String: Any]
        {
            error = appError
        }
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "error": error,
            "id": id,
        ]
        return try? JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])
    }

    /// `id is Bool` is also true for the NSNumbers 0 and 1 that JSONSerialization returns
    /// for integer ids, so check for a real CFBoolean instead.
    private static func isJSONBoolean(_ value: Any) -> Bool {
        CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID()
    }
}
