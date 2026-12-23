// ABOUTME: Unit tests for applying dates and the all-day flag to an EKEvent (#58).
// ABOUTME: Uses events that are never saved, so no calendar access is needed.

import EventKit
import Testing

@Suite struct EKEventTimingTests {
    private let nine = Calendar.current.date(from: DateComponents(year: 2027, month: 3, day: 1, hour: 9))!
    private var day: AllDayEvent.Timing {
        let days = AllDayEvent.wholeDays(from: nine, to: nine)
        return .init(start: days.start, end: days.end, isAllDay: true)
    }

    /// Whichever zone the Mac is in, at least one of these is far from it.
    @Test(arguments: ["Asia/Tokyo", "America/Los_Angeles"])
    func testEventInAnotherTimeZoneBecomesOneLocalDay(zone: String) {
        let event = EKEvent(eventStore: EKEventStore())
        event.timeZone = TimeZone(identifier: zone)
        event.startDate = nine
        event.endDate = nine + 3600
        event.apply(day)
        #expect(event.isAllDay)
        #expect(event.startDate == day.start)
        #expect(event.endDate == day.end)
    }

    @Test func testAllDayEventBecomesTimedWithItsTimes() {
        let event = EKEvent(eventStore: EKEventStore())
        event.apply(day)
        event.apply(.init(start: nine, end: nine + 3600, isAllDay: false))
        #expect(!event.isAllDay)
        #expect(event.startDate == nine)
        #expect(event.endDate == nine + 3600)
    }
}
