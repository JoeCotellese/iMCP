// ABOUTME: Routes /mcp requests to the SDK's HTTP transports: one shared server for MCP 2026-07-28, one per session before that.
// ABOUTME: Refuses non-local Host and Origin headers before anything else sees the request.

import Foundation
import MCP

actor MCPEndpoint {
    private struct Session {
        let server: Server
        let transport: StatefulHTTPServerTransport
        var lastUsed: Date
        /// Requests whose response, or event stream, has not ended.
        var inFlight = 0
    }

    private static let idleTimeout: TimeInterval = 30 * 60

    private let factory: MCPServerFactory
    private let maximumSessions: Int
    private let origins = OriginValidator.localhost()
    private let stateless = StatelessHTTPServerTransport()
    private var statelessServer: Server?
    private var sessions: [String: Session] = [:]
    /// `initialize` requests whose session is not stored yet; they count toward the limit.
    private var pendingSessions = 0
    private var reaper: Task<Void, Never>?

    init(factory: MCPServerFactory, maximumSessions: Int = 100) {
        self.factory = factory
        self.maximumSessions = maximumSessions
    }

    func start() async throws {
        guard statelessServer == nil else { return }
        let server = await factory.makeServer()
        statelessServer = server
        try await server.start(transport: stateless)
        reaper = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                await self?.closeIdleSessions()
            }
        }
    }

    func stop() async {
        reaper?.cancel()
        reaper = nil
        await statelessServer?.stop()
        statelessServer = nil
        for id in Array(sessions.keys) { await close(id) }
    }

    func handle(_ request: HTTPRequest) async -> HTTPResponse {
        if let refusal = origins.validate(request, context: HTTPValidationContext(method: request.method)) {
            return refusal
        }
        if request.statelessProtocolVersion != nil {
            return await stateless.handleRequest(request)
        }
        if let id = request.value(forHeader: HTTPHeaderName.sessionID) {
            return await handle(request, inSession: id)
        }
        return await openSession(request)
    }

    /// Tells clients with an open `subscriptions/listen` stream to fetch the tool list again.
    func toolListChanged() async throws {
        try await statelessServer?.notify(ToolListChangedNotification.message())
    }

    private func handle(_ request: HTTPRequest, inSession id: String) async -> HTTPResponse {
        guard let session = sessions[id] else {
            return .error(statusCode: 404, .invalidRequest("Session not found"))
        }
        sessions[id]?.lastUsed = Date()
        sessions[id]?.inFlight += 1
        let response = await session.transport.handleRequest(request)
        if request.method == "DELETE", response.statusCode == 200 {
            await close(id)
            return response
        }
        return tracked(response, session: id)
    }

    private func openSession(_ request: HTTPRequest) async -> HTTPResponse {
        guard request.method == "POST", Self.isInitialize(request.body) else {
            return .error(statusCode: 400, .invalidRequest("Missing Mcp-Session-Id; send initialize first"))
        }
        // Clients leave without closing their session, so make room. A client whose session
        // is closed this way opens a new one: pontemac-server replays its initialize.
        if sessions.count + pendingSessions >= maximumSessions,
            let idle = sessions.filter({ $0.value.inFlight == 0 }).min(by: { $0.value.lastUsed < $1.value.lastUsed })
        {
            await close(idle.key)
        }
        guard sessions.count + pendingSessions < maximumSessions else {
            return .error(statusCode: 503, .internalError("Too many sessions"))
        }
        pendingSessions += 1
        defer { pendingSessions -= 1 }

        let transport = StatefulHTTPServerTransport()
        // pontemac-server opens no GET stream, so nothing could carry list changes here.
        let server = await factory.makeServer(announcesToolChanges: false)
        do {
            try await server.start(transport: transport)
        } catch {
            return .error(statusCode: 500, .internalError("Server failed to start"))
        }
        let response = await transport.handleRequest(request)
        // A refused initialize also streams its error under a session ID. The transport
        // refuses later requests with that ID, and the reaper closes it.
        if let id = response.headers[HTTPHeaderName.sessionID], case .stream = response.body {
            sessions[id] = Session(server: server, transport: transport, lastUsed: Date(), inFlight: 1)
            return tracked(response, session: id)
        }
        await server.stop()
        return response
    }

    private static func isInitialize(_ body: Data?) -> Bool {
        guard let body, let message = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return false
        }
        return message["method"] as? String == Initialize.name
    }

    /// Marks the session's request as finished once the response, or its stream, ends.
    private func tracked(_ response: HTTPResponse, session id: String) -> HTTPResponse {
        guard case .stream(let events) = response.body else {
            finished(id)
            return response
        }
        let (forwarded, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
        let forwarding = Task {
            do {
                for try await chunk in events { continuation.yield(chunk) }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
            self.finished(id)
        }
        continuation.onTermination = { reason in
            if case .cancelled = reason { forwarding.cancel() }
        }
        var copy = response
        copy.body = .stream(forwarded)
        return copy
    }

    private func finished(_ id: String) {
        sessions[id]?.inFlight -= 1
        sessions[id]?.lastUsed = Date()
    }

    private func close(_ id: String) async {
        await sessions.removeValue(forKey: id)?.server.stop()
    }

    private func closeIdleSessions() async {
        for id in Array(sessions.keys) {
            guard let session = sessions[id], session.inFlight == 0,
                Date().timeIntervalSince(session.lastUsed) > Self.idleTimeout
            else { continue }
            await close(id)
        }
    }
}
