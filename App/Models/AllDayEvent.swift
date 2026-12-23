// ABOUTME: Rules for the isAllDay argument on the calendar event tools: reading it and widening dates to whole days.
// ABOUTME: Free of EventKit so unit tests can cover it without calendar access.

import Foundation
import MCP

enum AllDayEvent {
    /// Reads the isAllDay argument; nil when it was left out. Throws when it is not a boolean.
    static func flag(from value: Value?) throws -> Bool? {
        guard let value, !value.isNull else { return nil }
        guard let flag = Bool(value, strict: false) else {
            throw NSError(
                domain: "CalendarError", code: 7,
                userInfo: [NSLocalizedDescriptionKey: "isAllDay must be true or false, got '\(value)'"]
            )
        }
        return flag
    }

    /// Widens a date range to run from midnight on its first day to 23:59:59 on its last day.
    static func wholeDays(from start: Date, to end: Date, calendar: Calendar = .current) -> (start: Date, end: Date) {
        var lastDay = calendar.dateComponents([.year, .month, .day], from: end)
        lastDay.hour = 23
        lastDay.minute = 59
        lastDay.second = 59
        return (calendar.startOfDay(for: start), calendar.date(from: lastDay)!)
    }

    /// A warning when the saved flag differs from the requested one, nil when they agree or none was requested.
    static func mismatchWarning(requested: Bool?, saved: Bool) -> String? {
        guard let requested, requested != saved else { return nil }
        return "isAllDay was requested as \(requested) but the event was saved with \(saved); fix this event with events_update instead of creating another"
    }
}
