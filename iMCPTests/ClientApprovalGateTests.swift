// ABOUTME: Unit tests for ClientApprovalGate: one question per client, shared while open, forgotten when idle (#62).
// ABOUTME: Uses a scripted answer and a movable clock instead of the approval dialog.

import Foundation
import Testing

private actor User {
    private(set) var questions: [String] = []
    private let answer: Bool
    init(answer: Bool) { self.answer = answer }
    func ask(_ name: String) async -> Bool {
        questions.append(name)
        for _ in 0..<20 { await Task.yield() }  // let concurrent requests arrive while the dialog is open
        return answer
    }
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = Date(timeIntervalSince1970: 0)
    var now: Date { lock.withLock { time } }
    func advance(_ seconds: TimeInterval) { lock.withLock { time += seconds } }
}

@Suite struct ClientApprovalGateTests {
    private let client = ClientApprovalGate.Client(connection: "run-1", name: "claude")

    @Test(arguments: [true, false])
    func testRemembersTheAnswer(answer: Bool) async {
        let user = User(answer: answer)
        let gate = ClientApprovalGate { await user.ask($0) }
        #expect(await gate.isApproved(client) == answer)
        #expect(await gate.isApproved(client) == answer)
        #expect(await user.questions == ["claude"])
    }

    @Test func testConcurrentRequestsShareOneQuestion() async {
        let user = User(answer: true)
        let gate = ClientApprovalGate { await user.ask($0) }
        let answers = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<10 { group.addTask { await gate.isApproved(client) } }
            return await group.reduce(into: []) { $0.append($1) }
        }
        #expect(answers == Array(repeating: true, count: 10))
        #expect(await user.questions.count == 1)
    }

    @Test func testAnotherConnectionIsAskedAgain() async {
        let user = User(answer: true)
        let gate = ClientApprovalGate { await user.ask($0) }
        _ = await gate.isApproved(client)
        _ = await gate.isApproved(.init(connection: "run-2", name: "claude"))
        #expect(await user.questions.count == 2)
    }

    @Test func testForgetsAnIdleClient() async {
        let user = User(answer: true)
        let clock = Clock()
        let gate = ClientApprovalGate(idleTimeout: 60, now: { clock.now }) { await user.ask($0) }
        _ = await gate.isApproved(client)
        clock.advance(50)
        _ = await gate.isApproved(client)
        clock.advance(50)
        _ = await gate.isApproved(client)
        #expect(await user.questions.count == 1)
        clock.advance(61)
        _ = await gate.isApproved(client)
        #expect(await user.questions.count == 2)
    }

    @Test func testRetriesDoNotExtendADenial() async {
        let user = User(answer: false)
        let clock = Clock()
        let gate = ClientApprovalGate(idleTimeout: 60, now: { clock.now }) { await user.ask($0) }
        for _ in 0..<3 {
            _ = await gate.isApproved(client)
            clock.advance(40)
        }
        #expect(await user.questions.count == 2)
    }
}
