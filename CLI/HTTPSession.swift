// ABOUTME: HTTP relay session for pontemac-server: forwards one JSON-RPC message at a time to the app's /mcp endpoint.
// ABOUTME: Replays the client's initialize after a 401 (session lost to idle expiry or app restart) and waits, bounded, for an unreachable app.

import Foundation

/// Status and body of one HTTP exchange with the app.
struct HTTPReply: Sendable {
    let status: Int
    let body: Data
}

enum HTTPSessionError: Swift.Error {
    /// Nothing accepted the connection: the app is down or restarting. Safe to retry,
    /// because the request never reached the app.
    case unreachable
    case unauthorized
    case serverError(Int)
    case approvalTimeout
}

/// Relays JSON-RPC messages to the app over HTTP and recovers lost sessions.
///
/// The app keeps client sessions in memory and drops them after 30 idle minutes or
/// when it restarts; requests without a session get 401. MCP clients send
/// `initialize` only once, so this session remembers it and replays it on a 401.
actor HTTPSession {
    typealias Send = @Sendable (_ port: Int, _ body: Data) async throws -> HTTPReply
    typealias Sleep = @Sendable (Duration) async throws -> Void
    typealias Log = @Sendable (String) -> Void

    let clientID: String
    private let port: @Sendable () -> Int
    private let send: Send
    private let sleep: Sleep
    private let log: Log
    private let reconnectAttempts: Int
    private let reconnectDelay: Duration
    private let maxApprovalRetries = 30  // 30 retries * 2 seconds = 60 seconds max wait

    private var initializeMessage: Data?
    private var initializedNotification: Data?

    /// - Parameters:
    ///   - port: Read before every attempt, because the app can bind a different port after a restart.
    ///   - send: Posts a body to the app's /mcp endpoint. Throws `HTTPSessionError.unreachable`
    ///     only when the request cannot have reached the app.
    init(
        clientID: String,
        port: @escaping @Sendable () -> Int,
        send: @escaping Send,
        sleep: @escaping Sleep = { try await Task.sleep(for: $0) },
        log: @escaping Log,
        reconnectAttempts: Int = 30,
        reconnectDelay: Duration = .seconds(1)
    ) {
        self.clientID = clientID
        self.port = port
        self.send = send
        self.sleep = sleep
        self.log = log
        self.reconnectAttempts = reconnectAttempts
        self.reconnectDelay = reconnectDelay
    }

    /// Handles one message from the client. Returns the line to write to stdout, or nil
    /// when nothing should be written (notifications, empty replies).
    func handle(_ message: Data) async -> Data? {
        // Parse the request to extract the id (needed for error responses)
        let json = try? JSONSerialization.jsonObject(with: message) as? [String: Any]
        let requestId: Any? = json?["id"]
        let method = json?["method"] as? String

        // Per JSON-RPC 2.0, notifications (no id, or null id) must never
        // receive a response. Send the message to the app for processing
        // but don't forward anything back to stdout.
        let isNotification = requestId == nil || requestId is NSNull

        if method == "initialize" {
            initializeMessage = message
        } else if method == "notifications/initialized" {
            initializedNotification = message
        }

        do {
            let response = try await sendRecoveringSession(message, method: method)
            if isNotification { return nil }
            // Skip empty responses (e.g. from suppressed notification replies)
            guard !response.isEmpty else { return nil }
            return response
        } catch {
            log("HTTP request failed: \(error)")
            return Self.errorResponse(id: requestId)
        }
    }

    private func sendRecoveringSession(_ message: Data, method: String?) async throws -> Data {
        do {
            return try await post(message)
        } catch HTTPSessionError.unauthorized {
            // Replaying initialize for a failed initialize would loop on a user's denial.
            guard method != "initialize", let initializeMessage else {
                throw HTTPSessionError.unauthorized
            }
            log("Session lost (401), replaying initialize")
            _ = try await post(initializeMessage)
            if let initializedNotification {
                _ = try await post(initializedNotification)
            }
            return try await post(message)
        }
    }

    /// Posts one message, waiting for an unreachable app and polling while approval is pending.
    private func post(_ data: Data) async throws -> Data {
        var approvalRetries = 0
        var unreachableAttempts = 0

        while true {
            let reply: HTTPReply
            do {
                reply = try await send(port(), data)
            } catch HTTPSessionError.unreachable {
                unreachableAttempts += 1
                guard unreachableAttempts < reconnectAttempts else {
                    log("App unreachable after \(reconnectAttempts) attempts")
                    throw HTTPSessionError.unreachable
                }
                try await sleep(reconnectDelay)
                continue
            }

            switch reply.status {
            case 200:
                return reply.body
            case 202:
                // Pending approval - wait and retry with limit
                if approvalRetries >= maxApprovalRetries {
                    log("Connection approval timed out after \(maxApprovalRetries * 2) seconds")
                    throw HTTPSessionError.approvalTimeout
                }
                approvalRetries += 1
                log("Connection pending approval, waiting... (\(approvalRetries)/\(maxApprovalRetries))")
                try await sleep(.seconds(2))
            case 401:
                throw HTTPSessionError.unauthorized
            default:
                throw HTTPSessionError.serverError(reply.status)
            }
        }
    }

    /// Only requests (which have an id) get error responses. Built via JSONSerialization
    /// to ensure correct escaping of the id and a safe static message (error details
    /// stay in logs — never echo them to the client).
    private static func errorResponse(id: Any?) -> Data? {
        guard let id, !(id is NSNull), !isJSONBoolean(id), id is String || id is Int || id is Double else {
            return nil
        }
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "error": ["code": -32603, "message": "HTTP error"],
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
