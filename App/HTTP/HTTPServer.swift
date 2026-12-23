// ABOUTME: Hummingbird HTTP server actor that carries /mcp requests to MCPEndpoint and its responses back.
// ABOUTME: Tries ports starting at 9847 until one binds. Exposes boundPort for TXT record.

import Foundation
import HTTPTypes
import Hummingbird
import Logging
import MCP
import OSLog

private let log = Logger.server

/// Default starting port for the HTTP server
private let defaultStartPort = 9847
/// Maximum number of ports to try before giving up
private let maxPortAttempts = 10

/// Largest request body accepted
private let maxRequestBodySize = 10 * 1024 * 1024

/// HTTP server actor that listens for MCP requests on localhost
actor HTTPMCPServer {
    private var serverTask: Task<Void, Swift.Error>?
    private let endpoint: MCPEndpoint
    private var isRunning = false

    /// The port the server successfully bound to (nil if not yet started)
    private(set) var boundPort: Int?

    private let logger: Logging.Logger

    init(endpoint: MCPEndpoint, logger: Logging.Logger = Logging.Logger(label: "me.mattt.iMCP.http")) {
        self.endpoint = endpoint
        self.logger = logger
    }

    /// Start the HTTP server, trying successive ports if needed
    func start() async throws {
        guard !isRunning else {
            log.warning("HTTP server already running")
            return
        }

        let endpoint = self.endpoint
        try await endpoint.start()

        // Build the router
        let router = Router()

        // Health check endpoint
        router.get("/health") { _, _ in
            return "OK"
        }

        // MCP endpoint
        for method in [HTTPTypes.HTTPRequest.Method.post, .get, .delete] {
            router.on("/mcp", method: method) { request, _ -> Response in
                // Hummingbird moves the Host header into the request's authority.
                var fields = request.headers.map { ($0.name.rawName, $0.value) }
                if let authority = request.head.authority {
                    fields.append((HTTPHeaderName.host, authority))
                }
                let headerFields = fields

                // A client that leaves before its response cancels the request: a tool must not
                // run once nobody waits for it, such as after a late approval.
                let response = try await request.body.consumeWithCancellationOnInboundClose { body in
                    guard let buffer = try? await Self.collect(body) else {
                        log.error("Failed to read request body")
                        return MCP.HTTPResponse.error(
                            statusCode: 400, .invalidRequest("Unreadable or oversized request body"))
                    }
                    return await endpoint.handle(
                        MCP.HTTPRequest(
                            method: method.rawValue,
                            headerFields: headerFields,
                            body: buffer.readableBytes > 0 ? Data(buffer: buffer) : nil,
                            path: request.uri.path
                        )
                    )
                }
                return Self.makeResponse(response)
            }
        }

        // Try successive ports until one binds successfully
        var lastError: Swift.Error?
        for portOffset in 0..<maxPortAttempts {
            let port = defaultStartPort + portOffset
            log.info("Attempting to start HTTP MCP server on localhost:\(port)")

            // Bind outcome for this port: true once our own listener is up, false if
            // runService fails or nothing happens in time. Polling /health cannot tell,
            // because another app (upstream iMCP) may already answer on the port.
            let (bindOutcomes, bindOutcome) = AsyncStream.makeStream(of: Bool.self)

            let app = Application(
                router: router,
                configuration: .init(
                    address: .hostname("127.0.0.1", port: port),
                    serverName: Bundle.main.name ?? "Pontemac"
                ),
                onServerRunning: { _ in bindOutcome.yield(true) },
                logger: logger
            )

            // Start the server in a task
            let startTask = Task {
                do {
                    try await app.runService()
                } catch {
                    bindOutcome.yield(false)
                    throw error
                }
                bindOutcome.yield(false)
            }
            let timeoutTask = Task {
                try await Task.sleep(for: .seconds(2))
                bindOutcome.yield(false)
            }

            var outcomes = bindOutcomes.makeAsyncIterator()
            let serverReady = await outcomes.next() ?? false
            timeoutTask.cancel()
            bindOutcome.finish()

            if serverReady {
                // Success - record the port and keep the server running
                self.boundPort = port
                self.isRunning = true
                self.serverTask = startTask
                log.notice("HTTP MCP server started on http://127.0.0.1:\(port)")
                return
            } else {
                // Port didn't become available, cancel task and try next
                startTask.cancel()
                log.warning("Port \(port) did not bind, trying next")
                lastError = HTTPServerError.portInUse(port)
            }
        }

        // All ports failed
        log.error("Failed to bind HTTP server after trying \(maxPortAttempts) ports")
        throw lastError ?? HTTPServerError.allPortsInUse
    }

    /// Stop the HTTP server
    func stop() async {
        log.info("Stopping HTTP MCP server")
        isRunning = false

        // Cancel the server task
        serverTask?.cancel()
        serverTask = nil

        await endpoint.stop()

        log.notice("HTTP MCP server stopped")
    }

    /// Reads a request body to its end. Returns nil if it is larger than `maxRequestBodySize`.
    ///
    /// The rest of an oversized body is discarded rather than left unread: reading stops for
    /// good once the request is answered, and a client that sends its whole body before it
    /// reads would then wait forever.
    private static func collect(_ body: RequestBody) async throws -> ByteBuffer? {
        var collected = ByteBuffer()
        var isOversized = false
        for try await var part in body where !isOversized {
            if collected.readableBytes + part.readableBytes > maxRequestBodySize {
                isOversized = true
                collected = ByteBuffer()
            } else {
                collected.writeBuffer(&part)
            }
        }
        return isOversized ? nil : collected
    }

    /// Converts the SDK's response, streaming server-sent events as they are produced
    private static func makeResponse(_ response: MCP.HTTPResponse) -> Response {
        var headers = HTTPFields()
        for (name, value) in response.headers {
            if let fieldName = HTTPField.Name(name) { headers[fieldName] = value }
        }
        // Watching for a client that leaves uses up the connection, so tell clients not to reuse it.
        headers[.connection] = "close"
        let status = HTTPTypes.HTTPResponse.Status(code: response.statusCode)

        switch response.body {
        case .empty:
            return Response(status: status, headers: headers)
        case .data(let data):
            return Response(status: status, headers: headers, body: .init(byteBuffer: ByteBuffer(data: data)))
        case .stream(let events):
            let body = ResponseBody { writer in
                for try await event in events {
                    try await writer.write(ByteBuffer(data: event))
                }
                try await writer.finish(nil)
            }
            return Response(status: status, headers: headers, body: body)
        }
    }

    /// Check if server is running
    func getIsRunning() -> Bool {
        return isRunning
    }
}

/// Errors that can occur when starting the HTTP server
enum HTTPServerError: Swift.Error {
    case portInUse(Int)
    case allPortsInUse
}
