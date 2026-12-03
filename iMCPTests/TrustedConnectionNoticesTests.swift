// ABOUTME: Unit tests for TrustedConnectionNotices, which decides when a trusted client's connection posts a notification (#54).
// ABOUTME: Pins notify-once-per-app-run so idle-expiry reconnects from #51 stay silent.

import Testing

@Suite struct TrustedConnectionNoticesTests {
    @Test func testFirstConnectionNotifies() {
        var notices = TrustedConnectionNotices()
        let notified = notices.shouldNotify(clientName: "claude-code")
        #expect(notified)
    }

    @Test func testReconnectInSameRunDoesNotNotify() {
        var notices = TrustedConnectionNotices()
        _ = notices.shouldNotify(clientName: "claude-code")
        let second = notices.shouldNotify(clientName: "claude-code")
        let third = notices.shouldNotify(clientName: "claude-code")
        #expect(!second)
        #expect(!third)
    }

    @Test func testEachClientNameNotifiesOnce() {
        var notices = TrustedConnectionNotices()
        _ = notices.shouldNotify(clientName: "claude-code")
        let other = notices.shouldNotify(clientName: "claude-ai")
        #expect(other)
    }

    @Test func testClientApprovedInDialogDoesNotNotifyOnReconnect() {
        var notices = TrustedConnectionNotices()
        notices.markSeen(clientName: "claude-code")
        let notified = notices.shouldNotify(clientName: "claude-code")
        #expect(!notified)
    }

    @Test func testAppRestartNotifiesAgain() {
        var firstRun = TrustedConnectionNotices()
        _ = firstRun.shouldNotify(clientName: "claude-code")
        var secondRun = TrustedConnectionNotices()
        let notified = secondRun.shouldNotify(clientName: "claude-code")
        #expect(notified)
    }
}
