// ABOUTME: Unit tests for HTTPRelay's ordering and cancellation, and for the server-sent event parser (#62).
// ABOUTME: A subscription that never ends must not hold up other requests.

import Foundation
import Testing

private func stateless(_ id: String, _ method: String) -> Data {
    Data(
        #"{"jsonrpc":"2.0","id":\#(id),"method":"\#(method)","params":{"name":"t","_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}"#
            .utf8)
}

/// Answers every request, except subscriptions, which stay open until cancelled.
private func makeRelay(output: AsyncStream<String>.Continuation, opened: AsyncStream<Void>.Continuation) -> HTTPRelay {
    let session = HTTPSession(
        clientID: "test",
        port: { 9847 },
        send: { _, post in
            let json = try JSONSerialization.jsonObject(with: post.body) as? [String: Any]
            if json?["method"] as? String == "subscriptions/listen" {
                opened.yield()
                return HTTPReply(status: 200, body: Data(), events: AsyncThrowingStream { _ in })
            }
            return HTTPReply(status: 200, body: Data(#"{"id":2}"#.utf8))
        },
        log: { _, _ in }
    )
    return HTTPRelay(session: session, write: { output.yield(String(decoding: $0, as: UTF8.self)) })
}

@Suite struct HTTPRelayTests {
    @Test(.timeLimit(.minutes(1)))
    func testSubscriptionDoesNotBlockOtherRequestsAndCancelsSilently() async throws {
        let (output, outputContinuation) = AsyncStream.makeStream(of: String.self)
        let (opened, openedContinuation) = AsyncStream.makeStream(of: Void.self)
        let relay = makeRelay(output: outputContinuation, opened: openedContinuation)

        await relay.receive(stateless("1", "subscriptions/listen"))
        for await _ in opened { break }
        await relay.receive(stateless("2", "tools/call"))
        var lines = output.makeAsyncIterator()
        #expect(await lines.next() == #"{"id":2}"#)

        await relay.receive(
            Data(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#.utf8))
        await relay.finish()
        outputContinuation.finish()
        #expect(await lines.next() == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func testFinishEndsAnOpenSubscription() async throws {
        let (_, outputContinuation) = AsyncStream.makeStream(of: String.self)
        let (_, openedContinuation) = AsyncStream.makeStream(of: Void.self)
        let relay = makeRelay(output: outputContinuation, opened: openedContinuation)
        await relay.receive(stateless("1", "subscriptions/listen"))
        await relay.finish()
    }

    @Test(.timeLimit(.minutes(1)))
    func testFinishWaitsForARequestThatReusesAnAnsweredID() async throws {
        let (requests, requestContinuation) = AsyncStream.makeStream(of: Void.self)
        let (output, outputContinuation) = AsyncStream.makeStream(of: String.self)
        let counter = Counter()
        let session = HTTPSession(
            clientID: "test", port: { 9847 },
            send: { _, _ in
                let number = await counter.next()
                requestContinuation.yield()
                if number == 2 { try await Task.sleep(for: .milliseconds(200)) }
                return HTTPReply(status: 200, body: Data("\(number)".utf8))
            },
            log: { _, _ in })
        let holder = RelayHolder()
        let relay = HTTPRelay(session: session) { line in
            outputContinuation.yield(String(decoding: line, as: UTF8.self))
            // The client may reuse the ID as soon as it has read the answer.
            if line == Data("1".utf8) { await holder.relay?.receive(stateless("1", "tools/call")) }
        }
        await holder.set(relay)

        await relay.receive(stateless("1", "tools/call"))
        var started = requests.makeAsyncIterator()
        _ = await started.next()
        _ = await started.next()
        try await Task.sleep(for: .milliseconds(50))
        await relay.finish()
        outputContinuation.finish()
        #expect(await output.reduce(into: []) { $0.append($1) } == ["1", "2"])
    }

    @Test func testParsesEventsAcrossCommentsPrimingAndLineEndings() async throws {
        let text = "id: 1\ndata:\n\n: keep-alive\n\nevent: message\r\ndata: {\"a\":1}\r\n\r\ndata: one\ndata: two\n\n"
        let bytes = AsyncStream<UInt8> { continuation in
            for byte in text.utf8 { continuation.yield(byte) }
            continuation.finish()
        }
        var events: [String] = []
        for try await event in serverSentEvents(in: bytes) { events.append(String(decoding: event, as: UTF8.self)) }
        #expect(events == [#"{"a":1}"#, "one\ntwo"])
    }
}

private actor Counter {
    private var value = 0
    func next() -> Int { value += 1; return value }
}

private actor RelayHolder {
    private(set) var relay: HTTPRelay?
    func set(_ relay: HTTPRelay) { self.relay = relay }
}
