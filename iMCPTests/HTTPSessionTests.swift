// ABOUTME: Unit tests for HTTPSession, pontemac-server's HTTP relay to the app (#51).
// ABOUTME: A scripted fake app stands in for /mcp to pin initialize replay, reconnect and bounded-wait rules.

import Foundation
import Testing

/// Scripted stand-in for the app's /mcp endpoint. Replies per JSON-RPC method, in order.
private actor FakeApp {
    enum Reply {
        case status(Int, String)
        case session(String, String)
        case events([String])
        case unreachable
        /// Fails after the request may have reached the app, so it must not be resent.
        case timedOut
    }

    private var scripts: [String: [Reply]]
    private(set) var methods: [String] = []
    private(set) var ports: [Int] = []
    private(set) var headers: [[String: String]] = []

    init(_ scripts: [String: [Reply]]) {
        self.scripts = scripts
    }

    func receive(port: Int, post: HTTPPost) throws -> HTTPReply {
        ports.append(port)
        headers.append(post.headers)
        let method = Self.method(of: post.body)
        methods.append(method)
        guard var queue = scripts[method], !queue.isEmpty else {
            Issue.record("unscripted request: \(method)")
            return HTTPReply(status: 500, body: Data())
        }
        // The last reply repeats once the script runs out.
        let reply = queue.count > 1 ? queue.removeFirst() : queue[0]
        scripts[method] = queue
        switch reply {
        case .status(let code, let text):
            return HTTPReply(status: code, body: Data(text.utf8))
        case .session(let id, let text):
            return HTTPReply(status: 200, body: Data(text.utf8), sessionID: id)
        case .events(let texts):
            let events = AsyncThrowingStream<Data, any Swift.Error> { continuation in
                for text in texts { continuation.yield(Data(text.utf8)) }
                continuation.finish()
            }
            return HTTPReply(status: 200, body: Data(), events: events)
        case .unreachable:
            throw HTTPSessionError.unreachable
        case .timedOut:
            throw URLError(.timedOut)
        }
    }

    func count(_ method: String) -> Int {
        methods.filter { $0 == method }.count
    }

    private static func method(of body: Data) -> String {
        let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        return json?["method"] as? String ?? "?"
    }
}

private let initialize = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"inspector-cli","version":"0"}}}"#
private let initialized = #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#
private let toolsCall = #"{"jsonrpc":"2.0","id":"call-7","method":"tools/call","params":{"name":"reminders_lists"}}"#
private let initResult = #"{"jsonrpc":"2.0","id":1,"result":{"serverInfo":{"name":"Pontemac"}}}"#
private let toolResult = #"{"jsonrpc":"2.0","id":"call-7","result":{"content":[]}}"#

private func makeSession(
    _ app: FakeApp, ports: @escaping @Sendable () -> Int = { 9847 }, reconnectAttempts: Int = 3,
    emit: @escaping HTTPSession.Emit = { _ in }
) -> HTTPSession {
    HTTPSession(
        clientID: "test-client",
        port: ports,
        send: { port, post in try await app.receive(port: port, post: post) },
        sleep: { _ in },
        log: { _, _ in },
        emit: emit,
        reconnectAttempts: reconnectAttempts
    )
}

private func text(_ data: Data?) -> String? {
    data.map { String(decoding: $0, as: UTF8.self) }
}

/// The id of a JSON-RPC error response, rendered as JSON text ("\"call-7\"", "1"), or nil if not an error.
private func errorID(_ data: Data?) -> String? {
    guard let data, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        json["error"] != nil, let id = json["id"],
        let idData = try? JSONSerialization.data(withJSONObject: id, options: .fragmentsAllowed)
    else { return nil }
    return String(decoding: idData, as: UTF8.self)
}

@Suite struct HTTPSessionTests {
    @Test func testReplaysInitializeAfterUnauthorizedAndReturnsOnlyTheToolResult() async throws {
        let app = FakeApp([
            "initialize": [.status(200, initResult)],
            "notifications/initialized": [.status(200, "")],
            "tools/call": [.status(401, ""), .status(200, toolResult)],
        ])
        let session = makeSession(app)

        _ = await session.handle(Data(initialize.utf8))
        _ = await session.handle(Data(initialized.utf8))
        let output = await session.handle(Data(toolsCall.utf8))

        #expect(text(output) == toolResult)
        #expect(
            await app.methods == [
                "initialize", "notifications/initialized", "tools/call",
                "initialize", "notifications/initialized", "tools/call",
            ])
    }

    @Test func testReplaysAtMostOncePerRequest() async throws {
        let app = FakeApp([
            "initialize": [.status(200, initResult)],
            "notifications/initialized": [.status(200, "")],
            "tools/call": [.status(401, "")],
        ])
        let session = makeSession(app)

        _ = await session.handle(Data(initialize.utf8))
        _ = await session.handle(Data(initialized.utf8))
        let output = await session.handle(Data(toolsCall.utf8))

        #expect(errorID(output) == #""call-7""#)
        #expect(await app.count("tools/call") == 2)
        #expect(await app.count("initialize") == 2)
    }

    @Test func testDoesNotReplayWhenInitializeItselfIsUnauthorized() async throws {
        let app = FakeApp(["initialize": [.status(401, "")]])
        let session = makeSession(app)

        let output = await session.handle(Data(initialize.utf8))

        // Integer ids 0 and 1 bridge to Bool through NSNumber; they must still get an error response.
        #expect(errorID(output) == "1")
        #expect(await app.count("initialize") == 1)
    }

    @Test func testUnauthorizedWithoutStoredInitializePassesThrough() async throws {
        let app = FakeApp(["tools/call": [.status(401, "")]])
        let session = makeSession(app)

        let output = await session.handle(Data(toolsCall.utf8))

        #expect(errorID(output) == #""call-7""#)
        #expect(await app.methods == ["tools/call"])
    }

    @Test func testRereadsPortOnEachReconnectAttempt() async throws {
        let app = FakeApp(["tools/call": [.unreachable, .status(200, toolResult)]])
        let ports = PortSequence([9847, 9848])
        let session = makeSession(app, ports: { ports.next() })

        let output = await session.handle(Data(toolsCall.utf8))

        #expect(text(output) == toolResult)
        #expect(await app.ports == [9847, 9848])
    }

    @Test func testWaitForUnreachableAppIsBoundedAndErrorKeepsRequestID() async throws {
        let app = FakeApp(["tools/call": [.unreachable]])
        let session = makeSession(app, reconnectAttempts: 3)

        let output = await session.handle(Data(toolsCall.utf8))

        #expect(errorID(output) == #""call-7""#)
        #expect(await app.count("tools/call") == 3)
    }

    @Test func testFailedInitializeIsNotReplayedLater() async throws {
        let app = FakeApp([
            "initialize": [.status(401, "")],
            "tools/call": [.status(401, "")],
        ])
        let session = makeSession(app)

        _ = await session.handle(Data(initialize.utf8))
        let output = await session.handle(Data(toolsCall.utf8))

        #expect(errorID(output) == #""call-7""#)
        #expect(await app.count("initialize") == 1)
    }

    @Test func testFailureAfterRequestMayHaveReachedAppSendsOnce() async throws {
        let app = FakeApp(["tools/call": [.timedOut]])
        let session = makeSession(app)

        let output = await session.handle(Data(toolsCall.utf8))

        #expect(errorID(output) == #""call-7""#)
        #expect(await app.count("tools/call") == 1)
    }

    @Test func testFailsFastAfterExhaustedWaitUntilAppAnswersAgain() async throws {
        let app = FakeApp([
            "tools/call": [.unreachable, .unreachable, .unreachable, .unreachable, .status(200, toolResult)]
        ])
        let session = makeSession(app, reconnectAttempts: 3)

        _ = await session.handle(Data(toolsCall.utf8))  // waits: 3 attempts
        let second = await session.handle(Data(toolsCall.utf8))  // fails fast: 1 attempt
        #expect(errorID(second) == #""call-7""#)
        #expect(await app.count("tools/call") == 4)

        let third = await session.handle(Data(toolsCall.utf8))  // app is back
        #expect(text(third) == toolResult)
        #expect(await app.count("tools/call") == 5)

        let fourth = await session.handle(Data(toolsCall.utf8))  // waits again after recovery
        #expect(text(fourth) == toolResult)
    }

    @Test func testSendsSessionAndVersionAfterInitializeAndReplaysOnNotFound() async throws {
        let app = FakeApp([
            "initialize": [.session("one", versionedInitResult), .session("two", versionedInitResult)],
            "tools/call": [.status(404, ""), .status(200, toolResult)],
        ])
        let session = makeSession(app)

        _ = await session.handle(Data(initialize.utf8))
        let output = await session.handle(Data(toolsCall.utf8))

        #expect(text(output) == toolResult)
        let first = ["Mcp-Session-Id": "one", "MCP-Protocol-Version": "2025-06-18"]
        let second = ["Mcp-Session-Id": "two", "MCP-Protocol-Version": "2025-06-18"]
        #expect(await app.headers.map(lowercasedKeys) == [[:], first, [:], second].map(lowercasedKeys))
    }

    @Test func testDeniedInitializeReturnsTheErrorAndIsNotReplayed() async throws {
        let denied = #"{"jsonrpc":"2.0","id":1,"error":{"code":-32600,"message":"denied"}}"#
        let app = FakeApp(["initialize": [.events([denied])], "tools/call": [.status(401, "")]])
        let session = makeSession(app)

        #expect(text(await session.handle(Data(initialize.utf8))) == denied)
        _ = await session.handle(Data(toolsCall.utf8))
        #expect(await app.count("initialize") == 1)
    }

    @Test func testFailedReplayIsRetriedOnTheNextRequest() async throws {
        let app = FakeApp([
            "initialize": [
                .session("one", versionedInitResult), .status(503, ""), .session("two", versionedInitResult),
            ],
            "tools/call": [.status(404, ""), .status(200, toolResult)],
        ])
        let session = makeSession(app)

        _ = await session.handle(Data(initialize.utf8))
        #expect(errorID(await session.handle(Data(toolsCall.utf8))) == #""call-7""#)
        #expect(text(await session.handle(Data(toolsCall.utf8))) == toolResult)
        #expect(await app.methods == ["initialize", "tools/call", "initialize", "initialize", "tools/call"])
    }

    @Test func testDeniedReplayIsNotRetried() async throws {
        let denied = #"{"jsonrpc":"2.0","id":1,"error":{"code":-32600,"message":"denied"}}"#
        let app = FakeApp([
            "initialize": [.session("one", versionedInitResult), .events([denied])],
            "tools/call": [.status(404, ""), .status(400, "")],
        ])
        let session = makeSession(app)

        _ = await session.handle(Data(initialize.utf8))
        for _ in 0..<3 {
            #expect(errorID(await session.handle(Data(toolsCall.utf8))) == #""call-7""#)
        }
        #expect(await app.methods == ["initialize", "tools/call", "initialize", "tools/call", "tools/call"])
    }

    @Test func testReplayToAnUnreachableAppIsRetriedOnTheNextRequest() async throws {
        let app = FakeApp([
            "initialize": [.session("one", versionedInitResult), .unreachable, .session("two", versionedInitResult)],
            "tools/call": [.status(404, ""), .status(200, toolResult)],
        ])
        let session = makeSession(app, reconnectAttempts: 1)

        _ = await session.handle(Data(initialize.utf8))
        #expect(errorID(await session.handle(Data(toolsCall.utf8))) == #""call-7""#)
        #expect(text(await session.handle(Data(toolsCall.utf8))) == toolResult)
        #expect(await app.count("initialize") == 3)
    }

    @Test func testStatelessRequestCarriesDescribingHeadersAndNoSession() async throws {
        let app = FakeApp(["initialize": [.session("one", versionedInitResult)], "tools/call": [.status(200, toolResult)]])
        let session = makeSession(app)

        _ = await session.handle(Data(initialize.utf8))
        _ = await session.handle(Data(statelessCall(name: "café").utf8))

        let expected = [
            "MCP-Protocol-Version": "2026-07-28", "Mcp-Method": "tools/call", "Mcp-Name": "=?base64?Y2Fmw6k=?=",
        ]
        #expect(await app.headers.last.map(lowercasedKeys) == lowercasedKeys(expected))
    }

    @Test func testStatelessNotFoundPassesTheAppErrorOnWithoutReplaying() async throws {
        let error = #"{"jsonrpc":"2.0","id":null,"error":{"code":-32601,"message":"Method not found"}}"#
        let app = FakeApp(["tools/call": [.status(404, error)]])
        let session = makeSession(app)

        let output = await session.handle(Data(statelessCall(name: "x").utf8))

        #expect(errorID(output) == "0")
        #expect(errorCode(output) == -32601)
        #expect(await app.methods == ["tools/call"])
    }

    @Test func testAcceptedNotificationIsSentOnce() async throws {
        let app = FakeApp(["notifications/initialized": [.status(202, "")]])
        let output = await makeSession(app).handle(Data(initialized.utf8))
        #expect(output == nil)
        #expect(await app.count("notifications/initialized") == 1)
    }

    @Test func testEventStreamEmitsNotificationsThenReturnsTheResponse() async throws {
        let progress = #"{"jsonrpc":"2.0","method":"notifications/progress"}"#
        let app = FakeApp(["tools/call": [.events([progress, toolResult])]])
        let emitted = Lines()
        let session = makeSession(app, emit: { await emitted.append($0) })

        #expect(text(await session.handle(Data(toolsCall.utf8))) == toolResult)
        #expect(await emitted.lines == [progress])
    }

    @Test func testEventStreamWithoutResponseIsAnError() async throws {
        let app = FakeApp(["tools/call": [.events([])]])
        #expect(errorID(await makeSession(app).handle(Data(toolsCall.utf8))) == #""call-7""#)
    }
}

private let versionedInitResult = #"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18"}}"#

private func statelessCall(name: String) -> String {
    #"{"jsonrpc":"2.0","id":0,"method":"tools/call","params":{"name":"\#(name)","_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}"#
}

private func lowercasedKeys(_ headers: [String: String]) -> [String: String] {
    Dictionary(uniqueKeysWithValues: headers.map { ($0.key.lowercased(), $0.value) })
}

private func errorCode(_ data: Data?) -> Int? {
    let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    return (json?["error"] as? [String: Any])?["code"] as? Int
}

private actor Lines {
    private(set) var lines: [String] = []
    func append(_ data: Data) { lines.append(String(decoding: data, as: UTF8.self)) }
}

/// Hands out ports in order, repeating the last one.
private final class PortSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var ports: [Int]

    init(_ ports: [Int]) {
        self.ports = ports
    }

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return ports.count > 1 ? ports.removeFirst() : ports[0]
    }
}
