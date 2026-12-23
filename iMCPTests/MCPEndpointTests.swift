// ABOUTME: Integration tests for MCPEndpoint with the real SDK servers: both protocol eras, approval, and Host/Origin checks (#62).
// ABOUTME: Sends HTTP requests to the endpoint directly, with fake tools and a scripted approval answer.

import Foundation
import MCP
import Testing

private actor FakeTools: ToolProviding {
    private(set) var calls: [[String: Value]] = []
    func listTools() async throws -> [MCP.Tool] {
        [MCP.Tool(name: "echo", description: "Echoes", inputSchema: ["type": "object"])]
    }
    func callTool(_ name: String, arguments: [String: Value]) async -> CallTool.Result {
        calls.append(arguments)
        return CallTool.Result(content: [.text("called \(name)")])
    }
}

private actor Approvals {
    private(set) var count = 0
    let answer: Bool
    let deniedClient: String?
    init(_ answer: Bool, deniedClient: String?) {
        self.answer = answer
        self.deniedClient = deniedClient
    }
    func ask(_ client: String) -> Bool { count += 1; return answer && client != deniedClient }
}

private let local = ["Host": "127.0.0.1:9847"]

private struct Harness {
    let endpoint: MCPEndpoint
    let tools = FakeTools()
    let approvals: Approvals

    init(approve: Bool = true, deniedClient: String? = nil, maximumSessions: Int = 100) async throws {
        let approvals = Approvals(approve, deniedClient: deniedClient)
        self.approvals = approvals
        endpoint = MCPEndpoint(
            factory: MCPServerFactory(
                name: "Pontemac", version: "1", tools: tools,
                approvals: ClientApprovalGate { await approvals.ask($0) }),
            maximumSessions: maximumSessions)
        try await endpoint.start()
    }

    func post(_ body: [String: Any], headers: [String: String] = local) async throws -> Reply {
        let response = await endpoint.handle(
            MCP.HTTPRequest(
                method: "POST",
                headers: headers.merging(
                    ["Content-Type": "application/json", "Accept": "application/json, text/event-stream"]
                ) { own, _ in own },
                body: try JSONSerialization.data(withJSONObject: body)))
        return try await Reply(response)
    }

    /// Sends a 2026-07-28 request.
    func stateless(
        _ method: String, id: Any = 1, params: [String: Any] = [:], client: String? = "claude",
        version: String = "2026-07-28", headers: [String: String] = local
    ) async throws -> Reply {
        var meta: [String: Any] = [
            "io.modelcontextprotocol/protocolVersion": version, "io.modelcontextprotocol/clientCapabilities": [:],
        ]
        if let client { meta["io.modelcontextprotocol/clientInfo"] = ["name": client, "version": "1"] }
        var headers = headers
        headers["MCP-Protocol-Version"] = version
        headers["Mcp-Method"] = method
        headers["Mcp-Name"] = params["name"] as? String
        return try await post(
            ["jsonrpc": "2.0", "id": id, "method": method, "params": params.merging(["_meta": meta]) { $1 }],
            headers: headers)
    }

    func initialize(version: String = "2025-06-18", client: String = "claude") async throws -> Reply {
        try await post([
            "jsonrpc": "2.0", "id": 0, "method": "initialize",
            "params": [
                "protocolVersion": version, "capabilities": [:], "clientInfo": ["name": client, "version": "1"],
            ],
        ])
    }
}

private struct Reply {
    let status: Int
    let sessionID: String?
    let json: [String: Any]
    var result: [String: Any]? { json["result"] as? [String: Any] }
    var error: [String: Any]? { json["error"] as? [String: Any] }
    var errorCode: Int? { error?["code"] as? Int }

    init(_ response: MCP.HTTPResponse) async throws {
        status = response.statusCode
        sessionID = response.headers[HTTPHeaderName.sessionID]
        var data = response.bodyData ?? Data()
        if case .stream(let chunks) = response.body {
            for try await chunk in chunks {
                let lines = String(decoding: chunk, as: UTF8.self).split(separator: "\n")
                if let line = lines.first(where: { $0.hasPrefix("data: {") }) { data = Data(line.dropFirst(6).utf8) }
            }
        }
        json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }
}

@Suite struct MCPEndpointTests {
    @Test func testStatelessClientListsAndCallsWithoutInitializeAndIsAskedOnce() async throws {
        let app = try await Harness()
        let discovered = try await app.stateless("server/discover")
        #expect((discovered.result?["supportedVersions"] as? [String])?.contains("2026-07-28") == true)
        #expect(await app.approvals.count == 0)

        let list = try await app.stateless("tools/list")
        #expect((list.result?["tools"] as? [[String: Any]])?.map { $0["name"] as? String } == ["echo"])
        #expect(list.result?["ttlMs"] as? Int == 0)
        #expect(list.result?["cacheScope"] as? String == "private")
        #expect(list.result?["resultType"] as? String == "complete")

        // Numbers 0 and 1 and booleans must reach the tool as what they are (#58).
        let call = try await app.stateless(
            "tools/call", params: ["name": "echo", "arguments": ["on": true, "one": 1, "list": [false, 0]]])
        #expect(call.result != nil)
        #expect(await app.tools.calls == [["on": true, "one": 1, "list": [false, 0]]])
        #expect(await app.approvals.count == 1)
    }

    @Test(arguments: ["2025-06-18", "2025-11-25"])
    func testOlderClientWorksInASession(version: String) async throws {
        let app = try await Harness()
        let opened = try await app.initialize(version: version)
        #expect(opened.result?["protocolVersion"] as? String == version)
        var headers = local
        headers["Mcp-Session-Id"] = try #require(opened.sessionID)
        headers["MCP-Protocol-Version"] = version
        let ready = try await app.post(["jsonrpc": "2.0", "method": "notifications/initialized"], headers: headers)
        #expect(ready.status == 202)
        let call = try await app.post(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "echo"]], headers: headers)
        #expect(call.result != nil)
        #expect(await app.approvals.count == 1)
    }

    @Test func testUnknownSessionIsNotFound() async throws {
        let app = try await Harness()
        let reply = try await app.post(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/list"],
            headers: local.merging(["Mcp-Session-Id": "gone"]) { $1 })
        #expect(reply.status == 404)
    }

    @Test func testNewSessionReplacesTheLongestIdleOneAtTheLimit() async throws {
        let app = try await Harness(maximumSessions: 2)
        var ids: [String] = []
        for _ in 0..<3 { ids.append(try #require(try await app.initialize().sessionID)) }
        var statuses: [Int] = []
        for id in ids {
            let reply = try await app.post(
                ["jsonrpc": "2.0", "id": 1, "method": "tools/list"],
                headers: local.merging(["Mcp-Session-Id": id, "MCP-Protocol-Version": "2025-06-18"]) { $1 })
            statuses.append(reply.status)
        }
        #expect(statuses == [404, 200, 200])
    }

    @Test func testRefusedInitializeTakesNoSessionFromOtherClients() async throws {
        let app = try await Harness(deniedClient: "denied", maximumSessions: 2)
        let id = try #require(try await app.initialize().sessionID)
        for _ in 0..<3 { #expect(try await app.initialize(client: "denied").error != nil) }
        let reply = try await app.post(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/list"],
            headers: local.merging(["Mcp-Session-Id": id, "MCP-Protocol-Version": "2025-06-18"]) { $1 })
        #expect(reply.status == 200)
    }

    @Test func testConcurrentClientsAtTheLimitEachReplaceAnIdleSession() async throws {
        let app = try await Harness(maximumSessions: 2)
        for _ in 0..<2 { _ = try await app.initialize() }
        // Repeated, because the two requests must overlap in the endpoint.
        for _ in 0..<20 {
            async let first = app.initialize()
            async let second = app.initialize()
            #expect(try await [first.status, second.status] == [200, 200])
        }
    }

    @Test func testDeniedClientReachesNoTool() async throws {
        let app = try await Harness(approve: false)
        #expect(try await app.stateless("tools/list").errorCode == -32600)
        #expect(try await app.stateless("tools/call", params: ["name": "echo"]).errorCode == -32600)
        #expect(await app.approvals.count == 1)

        let opened = try await app.initialize()
        #expect(opened.error != nil)
        var headers = local
        headers["Mcp-Session-Id"] = opened.sessionID
        let call = try await app.post(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "echo"]], headers: headers)
        #expect(call.result == nil)
        #expect(await app.tools.calls.isEmpty)
    }

    @Test func testUnnamedClientIsRefusedWithoutAsking() async throws {
        let app = try await Harness()
        #expect(try await app.stateless("tools/list", client: nil).errorCode == -32600)
        #expect(await app.approvals.count == 0)
    }

    @Test(arguments: [
        (["Host": "127.0.0.1:9847", "Origin": "https://evil.example"], 403),
        (["Host": "evil.example:9847"], 421),
    ])
    func testForeignOriginOrHostIsRefusedBeforeApproval(headers: [String: String], status: Int) async throws {
        let app = try await Harness()
        let call = try await app.stateless("tools/call", params: ["name": "echo"], headers: headers)
        #expect(call.status == status)
        let opening = try await app.post(
            [
                "jsonrpc": "2.0", "id": 0, "method": "initialize",
                "params": ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "c", "version": "1"]],
            ], headers: headers)
        #expect(opening.status == status)
        let unknownSession = try await app.post(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/list"],
            headers: headers.merging(["Mcp-Session-Id": "x"]) { $1 })
        #expect(unknownSession.status == status)
        #expect(await app.approvals.count == 0)
        #expect(await app.tools.calls.isEmpty)
    }

    @Test func testUnknownMethodKeepsTheRequestID() async throws {
        let app = try await Harness()
        for id in [0, 1, 2, "a"] as [any Equatable] {
            let reply = try await app.stateless("no/such", id: id)
            #expect(reply.errorCode == -32601)
            #expect("\(reply.json["id"] ?? "missing")" == "\(id)")
        }
    }

    @Test func testUnsupportedVersionListsTheSupportedOnes() async throws {
        let app = try await Harness()
        let reply = try await app.stateless("tools/list", version: "2099-01-01")
        #expect(reply.errorCode == -32022)
        let data = reply.error?["data"] as? [String: Any]
        #expect((data?["supported"] as? [String])?.contains("2026-07-28") == true)
    }

    @Test(.timeLimit(.minutes(1)))
    func testSubscriptionReportsToolListChanges() async throws {
        let app = try await Harness()
        let body: [String: Any] = [
            "jsonrpc": "2.0", "id": 1, "method": "subscriptions/listen",
            "params": [
                "notifications": ["toolsListChanged": true],
                "_meta": [
                    "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                    "io.modelcontextprotocol/clientCapabilities": [:],
                    "io.modelcontextprotocol/clientInfo": ["name": "claude", "version": "1"],
                ],
            ],
        ]
        let response = await app.endpoint.handle(
            MCP.HTTPRequest(
                method: "POST",
                headers: [
                    "Host": "127.0.0.1:9847", "Content-Type": "application/json",
                    "Accept": "application/json, text/event-stream", "MCP-Protocol-Version": "2026-07-28",
                    "Mcp-Method": "subscriptions/listen",
                ],
                body: try JSONSerialization.data(withJSONObject: body)))
        guard case .stream(let chunks) = response.body else {
            Issue.record("expected an event stream, got \(response.statusCode)")
            return
        }
        for try await chunk in chunks {
            let text = String(decoding: chunk, as: UTF8.self)
            if text.contains("notifications/subscriptions/acknowledged") { try await app.endpoint.toolListChanged() }
            if text.contains("notifications/tools/list_changed") { return }
        }
        Issue.record("stream ended without a list change")
    }
}

@Suite struct ToolResultContentTests {
    @Test func testImagesAndAudioBecomeTypedContent() throws {
        let bytes = Data([1, 2, 3])
        #expect(
            try CallTool.Result(toolValue: .dataURL(mimeType: "image/png", bytes)).content
                == [.image(bytes, mimeType: "image/png")])
        #expect(
            try CallTool.Result(toolValue: .dataURL(mimeType: "audio/mp4", bytes)).content
                == [.audio(bytes, mimeType: "audio/mp4")])
    }

    @Test func testOtherValuesBecomeSortedJSONText() throws {
        #expect(try CallTool.Result(toolValue: ["b": "x/y", "a": 1]).content == [.text(#"{"a":1,"b":"x/y"}"#)])
        #expect(try CallTool.Result(toolValue: "data:nonsense").content == [.text(#""data:nonsense""#)])
    }
}
