// ABOUTME: Tests HTTPMCPServer over a real localhost socket: Host handling, disconnecting clients and oversized bodies (#62, #65).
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

private func startServer(tools: any ToolProviding) async throws -> (HTTPMCPServer, port: Int) {
    let factory = MCPServerFactory(
        name: "Pontemac", version: "1", tools: tools, approvals: ClientApprovalGate { _ in true })
    // Hummingbird logs its own cancellation as errors when stop() ends it.
    let silent = Logger(label: "test") { _ in SwiftLogNoOpLogHandler() }
    let server = HTTPMCPServer(endpoint: MCPEndpoint(factory: factory), logger: silent)
    try await server.start()
    return (server, try #require(await server.boundPort))
}

/// Sends every byte of a request before it reads, as Python's http.client does, and returns the
/// response head. URLSession can't stand in: it reads while it sends.
private func responseHead(sending parts: [Data], port: Int) async throws -> String {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global().async {
            continuation.resume(with: Result { try blockingResponseHead(sending: parts, port: port) })
        }
    }
}

private func blockingResponseHead(sending parts: [Data], port: Int) throws -> String {
    func check(_ result: Int) throws -> Int {
        guard result >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return result
    }
    let descriptor = Int32(try check(Int(socket(AF_INET, SOCK_STREAM, 0))))
    defer { Darwin.close(descriptor) }
    // Turns a server that stopped reading into a thrown EAGAIN.
    var timeout = timeval(tv_sec: 8, tv_usec: 0)
    for option in [SO_SNDTIMEO, SO_RCVTIMEO] {
        _ = setsockopt(descriptor, SOL_SOCKET, option, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }
    var noSignal: Int32 = 1
    _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))

    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = in_port_t(port).bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    _ = try check(
        withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Int(connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)))
            }
        })

    for part in parts {
        try part.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                sent += try check(Darwin.send(descriptor, bytes.baseAddress! + sent, bytes.count - sent, 0))
            }
        }
    }

    var received = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while received.range(of: Data("\r\n\r\n".utf8)) == nil {
        let count = try check(recv(descriptor, &buffer, buffer.count, 0))
        if count == 0 { break }
        received.append(contentsOf: buffer[..<count])
    }
    return String(decoding: received, as: UTF8.self)
}

@Suite(.serialized) struct HTTPServerTests {
    @Test(.timeLimit(.minutes(1)))
    func testServesRequestsAndCancelsOneWhoseClientLeft() async throws {
        let (events, continuation) = AsyncStream.makeStream(of: String.self)
        let (server, port) = try await startServer(tools: SlowTools(continuation))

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

    /// Watching for a client that leaves uses up the connection, so clients must not reuse it.
    @Test func testResponseTellsTheClientToCloseTheConnection() async throws {
        let (server, port) = try await startServer(tools: SlowTools(AsyncStream.makeStream(of: String.self).continuation))
        let head = try await responseHead(
            sending: [Data("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Length: 2\r\n\r\n{}".utf8)], port: port)
        await server.stop()
        #expect(head.lowercased().contains("\r\nconnection: close\r\n"))
    }

    @Test(arguments: [true, false])
    func testOversizedBodyIsAnsweredWhenTheClientSendsAllOfItFirst(chunked: Bool) async throws {
        let (server, port) = try await startServer(tools: SlowTools(AsyncStream.makeStream(of: String.self).continuation))
        let megabyte = Data(repeating: UInt8(ascii: "x"), count: 1 << 20)
        let head = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n"
        var parts: [Data] = []
        if chunked {
            parts.append(Data((head + "Transfer-Encoding: chunked\r\n\r\n").utf8))
            for _ in 0..<40 { parts += [Data("100000\r\n".utf8), megabyte, Data("\r\n".utf8)] }
            parts.append(Data("0\r\n\r\n".utf8))
        } else {
            parts.append(Data((head + "Content-Length: \(40 << 20)\r\n\r\n").utf8))
            parts += Array(repeating: megabyte, count: 40)
        }
        let response = try await responseHead(sending: parts, port: port)
        await server.stop()
        #expect(response.hasPrefix("HTTP/1.1 400"))
    }
}
