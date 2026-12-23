// ABOUTME: Remembers whether the user approved each MCP client, so per-request protocol versions don't prompt repeatedly.
// ABOUTME: Requests that arrive while a client's approval dialog is open wait for that dialog's answer.

import Foundation

/// Decides once per client connection whether it may use Pontemac.
///
/// MCP 2026-07-28 has no session, so the admission check runs on every request. This gate
/// asks the user on the first one and reuses the answer. An approval lasts until the client
/// has been idle for `idleTimeout`; a denial lasts that long however often the client retries.
actor ClientApprovalGate {
    /// One client as the user sees it, on one connection. `connection` separates two runs
    /// of a client with the same name.
    struct Client: Hashable, Sendable {
        let connection: String?
        let name: String
    }

    typealias Ask = @Sendable (_ clientName: String) async -> Bool

    private struct Decision {
        let isApproved: Bool
        var lastUsed: Date
    }

    private let ask: Ask
    private let idleTimeout: TimeInterval
    private let now: @Sendable () -> Date
    private var decisions: [Client: Decision] = [:]
    private var pending: [Client: Task<Bool, Never>] = [:]

    init(
        idleTimeout: TimeInterval = 30 * 60,
        now: @escaping @Sendable () -> Date = { Date() },
        ask: @escaping Ask
    ) {
        self.idleTimeout = idleTimeout
        self.now = now
        self.ask = ask
    }

    /// Whether `client` may continue. Asks the user when there is no recent decision.
    func isApproved(_ client: Client) async -> Bool {
        let time = now()
        decisions = decisions.filter { time.timeIntervalSince($0.value.lastUsed) <= idleTimeout }

        if let decision = decisions[client] {
            if decision.isApproved { decisions[client]?.lastUsed = time }
            return decision.isApproved
        }
        if let question = pending[client] {
            return await question.value
        }

        let question = Task { [ask] in await ask(client.name) }
        pending[client] = question
        let answer = await question.value
        pending[client] = nil
        decisions[client] = Decision(isApproved: answer, lastUsed: now())
        return answer
    }
}
