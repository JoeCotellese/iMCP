// ABOUTME: Unit tests for the isAllDay rules shared by events_create and events_update (#58).
// ABOUTME: Covers argument reading, date parsing, whole-day ranges, updates, and the warning for a flag that did not save.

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

    // MARK: Date arguments

    @Test func testPlainDayIsLocalMidnightForAllDayEvents() throws {
        let day = try AllDayEvent.date(from: .string("2027-03-01"), named: "start", allDay: true, calendar: newYork)
        #expect(day == (try date("2027-03-01T00:00:00-05:00")))
    }

    @Test func testFullDateIsReadForBothKinds() throws {
        for allDay in [true, false] {
            let read = try AllDayEvent.date(
                from: .string("2027-03-01T09:00:00-05:00"), named: "start", allDay: allDay, calendar: newYork)
            #expect(read == (try date("2027-03-01T09:00:00-05:00")))
        }
    }

    @Test func testPlainDayIsRejectedForTimedEvents() {
        #expect(throws: (any Error).self) {
            try AllDayEvent.date(from: .string("2027-03-01"), named: "start", allDay: false, calendar: newYork)
        }
    }

    @Test(arguments: ["2027-02-30", "2027-13-01", "tomorrow", ""])
    func testUnreadableDateThrows(text: String) {
        #expect(throws: (any Error).self) {
            try AllDayEvent.date(from: .string(text), named: "start", allDay: true, calendar: newYork)
        }
    }

    // MARK: Updates

    private func timing(_ start: String, _ end: String, allDay: Bool) throws -> AllDayEvent.Timing {
        .init(start: try date(start), end: try date(end), isAllDay: allDay)
    }

    @Test func testStoredMidnightEndDoesNotAddADay() throws {
        let evening = try timing("2027-03-01T20:00:00-05:00", "2027-03-02T00:00:00-05:00", allDay: false)
        let result = try AllDayEvent.updated(stored: evening, start: nil, end: nil, allDay: true, calendar: newYork)
        #expect(result == (try timing("2027-03-01T00:00:00-05:00", "2027-03-01T23:59:59-05:00", allDay: true)))
    }

    @Test func testSentMidnightEndIsTheLastDay() throws {
        let morning = try timing("2027-03-01T09:00:00-05:00", "2027-03-01T10:00:00-05:00", allDay: false)
        let result = try AllDayEvent.updated(
            stored: morning, start: nil, end: try date("2027-03-02T00:00:00-05:00"), allDay: true, calendar: newYork)
        #expect(result == (try timing("2027-03-01T00:00:00-05:00", "2027-03-02T23:59:59-05:00", allDay: true)))
    }

    @Test func testSentMidnightEndOnTheSameDayIsAccepted() throws {
        let morning = try timing("2027-03-01T09:00:00-05:00", "2027-03-01T10:00:00-05:00", allDay: false)
        let result = try AllDayEvent.updated(
            stored: morning, start: nil, end: try date("2027-03-01T00:00:00-05:00"), allDay: true, calendar: newYork)
        #expect(result == (try timing("2027-03-01T00:00:00-05:00", "2027-03-01T23:59:59-05:00", allDay: true)))
    }

    @Test func testAllDayToTimedNeedsBothDates() throws {
        let day = try timing("2027-03-01T00:00:00-05:00", "2027-03-01T23:59:59-05:00", allDay: true)
        let nine = try date("2027-03-01T09:00:00-05:00")
        let ten = try date("2027-03-01T10:00:00-05:00")
        #expect(throws: (any Error).self) {
            try AllDayEvent.updated(stored: day, start: nil, end: nil, allDay: false, calendar: newYork)
        }
        #expect(throws: (any Error).self) {
            try AllDayEvent.updated(stored: day, start: nine, end: nil, allDay: false, calendar: newYork)
        }
        let result = try AllDayEvent.updated(stored: day, start: nine, end: ten, allDay: false, calendar: newYork)
        #expect(result == .init(start: nine, end: ten, isAllDay: false))
    }

    @Test(arguments: [true, false])
    func testUpdateWithoutTimingArgumentsChangesNothing(allDay: Bool) throws {
        let stored = allDay
            ? try timing("2027-03-01T00:00:00-05:00", "2027-03-03T23:59:59-05:00", allDay: true)
            : try timing("2027-03-01T09:00:00-05:00", "2027-03-02T00:00:00-05:00", allDay: false)
        #expect(try AllDayEvent.updated(stored: stored, start: nil, end: nil, allDay: nil, calendar: newYork) == stored)
    }

    @Test func testEndBeforeStartThrows() throws {
        let morning = try timing("2027-03-01T09:00:00-05:00", "2027-03-01T10:00:00-05:00", allDay: false)
        for allDay in [true, false] {
            #expect(throws: (any Error).self) {
                try AllDayEvent.updated(
                    stored: morning, start: nil, end: try date("2027-02-27T10:00:00-05:00"), allDay: allDay, calendar: newYork)
            }
        }
    }
}
