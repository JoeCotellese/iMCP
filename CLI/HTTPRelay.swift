// ABOUTME: Orders the client's messages for HTTPSession: older protocol versions one at a time, 2026-07-28 requests concurrently.
// ABOUTME: Also turns notifications/cancelled into a closed request, and parses the app's server-sent events.

import Foundation

actor HTTPRelay {
    private struct InFlight {
        /// Tells this request from a later one that reuses its JSON-RPC ID.
        let token: UUID
        let task: Task<Void, Never>
        let isSubscription: Bool
    }

    private let session: HTTPSession
    private let write: HTTPSession.Emit
    private var inFlight: [String: InFlight] = [:]

    /// - Parameter write: Sends one line to the client. Calls may overlap.
    init(session: HTTPSession, write: @escaping HTTPSession.Emit) {
        self.session = session
        self.write = write
    }

    /// Takes the client's next message. Returns once the following one may be taken.
    func receive(_ message: Data) async {
        let json = try? JSONSerialization.jsonObject(with: message) as? [String: Any]
        let method = json?["method"] as? String

        // At 2026-07-28 closing the request's connection is what cancels it.
        if method == "notifications/cancelled",
            let key = Self.key((json?["params"] as? [String: Any])?["requestId"]),
            let request = inFlight[key]
        {
            request.task.cancel()
            return
        }

        // A subscription stays open for as long as the client listens, so it can't hold up the rest.
        guard HTTPSession.statelessVersion(of: json) != nil, let key = Self.key(json?["id"]) else {
            await forward(message)
            return
        }
        let token = UUID()
        let task = Task {
            await self.forward(message)
            if self.inFlight[key]?.token == token { self.inFlight[key] = nil }
        }
        inFlight[key] = InFlight(token: token, task: task, isSubscription: method == "subscriptions/listen")
    }

    /// Ends subscriptions and waits for the other requests, once the client closed its input.
    func finish() async {
        for request in inFlight.values where request.isSubscription { request.task.cancel() }
        for request in inFlight.values { await request.task.value }
    }

    private func forward(_ message: Data) async {
        if let response = await session.handle(message) {
            await write(response)
        }
    }

    /// Tells the ids 1 and "1" apart.
    private static func key(_ id: Any?) -> String? {
        switch id {
        case let string as String: "s:\(string)"
        case let number as NSNumber: "n:\(number)"
        default: nil
        }
    }
}

/// The data of each server-sent event in `bytes`. Events without data are skipped.
func serverSentEvents<Bytes: AsyncSequence & Sendable>(
    in bytes: Bytes
) -> AsyncThrowingStream<Data, any Swift.Error> where Bytes.Element == UInt8 {
    AsyncThrowingStream { continuation in
        let reader = Task {
            var line = Data()
            var eventLines: [Data] = []
            do {
                for try await byte in bytes {
                    guard byte == UInt8(ascii: "\n") else {
                        line.append(byte)
                        continue
                    }
                    if line.last == UInt8(ascii: "\r") { line.removeLast() }
                    if line.isEmpty {
                        let event = Data(eventLines.joined(separator: [UInt8(ascii: "\n")]))
                        if !event.isEmpty { continuation.yield(event) }
                        eventLines = []
                    } else if line.starts(with: Data("data:".utf8)) {
                        var value = line.dropFirst(5)
                        if value.first == UInt8(ascii: " ") { value = value.dropFirst() }
                        eventLines.append(Data(value))
                    }
                    line = Data()
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in reader.cancel() }
    }
}
