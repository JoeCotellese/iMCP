// ABOUTME: Unit tests for the isAllDay rules shared by events_create and events_update (#58).
// ABOUTME: Covers argument reading, whole-day date ranges, and the warning for a flag that did not save.

import Foundation
import MCP
import Testing

@Suite struct AllDayEventTests {
    private var newYork: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }

    private func date(_ iso: String) throws -> Date {
        try #require(ISO8601DateFormatter().date(from: iso))
    }

    @Test func testFlagReadsBooleans() throws {
        #expect(try AllDayEvent.flag(from: .bool(true)) == true)
        #expect(try AllDayEvent.flag(from: .bool(false)) == false)
    }

    @Test func testFlagReadsBooleanSentAsString() throws {
        #expect(try AllDayEvent.flag(from: .string("true")) == true)
        #expect(try AllDayEvent.flag(from: .string("false")) == false)
    }

    @Test func testFlagIsNilWhenLeftOutOrNull() throws {
        #expect(try AllDayEvent.flag(from: nil) == nil)
        #expect(try AllDayEvent.flag(from: .null) == nil)
    }

    @Test(arguments: [Value.string("maybe"), .int(2), .array([.bool(true)])])
    func testUnreadableFlagThrows(value: Value) {
        #expect(throws: (any Error).self) { try AllDayEvent.flag(from: value) }
    }

    @Test func testOneDayRangeCoversThatDay() throws {
        let days = AllDayEvent.wholeDays(
            from: try date("2027-03-01T09:30:00-05:00"), to: try date("2027-03-01T10:00:00-05:00"), calendar: newYork)
        #expect(days.start == (try date("2027-03-01T00:00:00-05:00")))
        #expect(days.end == (try date("2027-03-01T23:59:59-05:00")))
    }

    /// The range crosses the start of daylight saving time on 2027-03-14.
    @Test func testMultiDayRangeKeepsFirstAndLastDays() throws {
        let days = AllDayEvent.wholeDays(
            from: try date("2027-03-12T15:00:00-05:00"), to: try date("2027-03-16T09:00:00-04:00"), calendar: newYork)
        #expect(days.start == (try date("2027-03-12T00:00:00-05:00")))
        #expect(days.end == (try date("2027-03-16T23:59:59-04:00")))
    }

    @Test func testMismatchWarnsOnlyWhenSavedFlagDiffers() {
        #expect(AllDayEvent.mismatchWarning(requested: true, saved: false) != nil)
        #expect(AllDayEvent.mismatchWarning(requested: false, saved: true) != nil)
        #expect(AllDayEvent.mismatchWarning(requested: true, saved: true) == nil)
        #expect(AllDayEvent.mismatchWarning(requested: nil, saved: true) == nil)
    }
}
