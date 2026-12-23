// ABOUTME: Tests HTTPMCPServer over a real localhost socket: Host handling and cancellation when a client disconnects (#62).
// ABOUTME: Uses the first free port from 9847, so it can run beside an installed Pontemac.

import Foundation
import Logging
import MCP
import Testing

private actor SlowTools: ToolProviding {
    let events: AsyncStream<String>.Continuation
    init(_ events: AsyncStream<String>.Continuation) { self.events = events }

    func listTools() async throws -> [MCP.Tool] { [] }

    func callTool(_ name: String, arguments: [String: Value]) async -> CallTool.Result {
        events.yield("started")
        do {
            try await Task.sleep(for: .seconds(10))
            events.yield("finished")
        } catch {
            events.yield("cancelled")
        }
        return CallTool.Result(content: [])
    }
}

private func request(_ method: String, port: Int) throws -> URLRequest {
    var request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)/mcp")))
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
    request.setValue("2026-07-28", forHTTPHeaderField: "MCP-Protocol-Version")
    request.setValue(method, forHTTPHeaderField: "Mcp-Method")
    if method == "tools/call" { request.setValue("slow", forHTTPHeaderField: "Mcp-Name") }
    request.httpBody = Data(
        #"{"jsonrpc":"2.0","id":1,"method":"\#(method)","params":{"name":"slow","_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{},"io.modelcontextprotocol/clientInfo":{"name":"test","version":"1"}}}}"#
            .utf8)
    return request
}

@Suite struct HTTPServerTests {
    @Test(.timeLimit(.minutes(1)))
    func testServesRequestsAndCancelsOneWhoseClientLeft() async throws {
        let (events, continuation) = AsyncStream.makeStream(of: String.self)
        let factory = MCPServerFactory(
            name: "Pontemac", version: "1", tools: SlowTools(continuation), approvals: ClientApprovalGate { _ in true })
        // Hummingbird logs its own cancellation as errors when stop() ends it.
        let silent = Logger(label: "test") { _ in SwiftLogNoOpLogHandler() }
        let server = HTTPMCPServer(endpoint: MCPEndpoint(factory: factory), logger: silent)
        try await server.start()
        let port = try #require(await server.boundPort)

        for _ in 0..<5 {
            let (_, response) = try await URLSession.shared.data(for: request("tools/list", port: port))
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
        }

        let call = Task { try await URLSession.shared.data(for: request("tools/call", port: port)) }
        var iterator = events.makeAsyncIterator()
        #expect(await iterator.next() == "started")
        call.cancel()
        #expect(await iterator.next() == "cancelled")
        await server.stop()
    }
}
