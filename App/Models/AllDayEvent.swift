// ABOUTME: Rules for the isAllDay argument on the calendar event tools: reading arguments and working out dates.
// ABOUTME: Free of EventKit so unit tests can cover it without calendar access.

import Foundation
import MCP

enum AllDayEvent {
    /// An event's dates together with its all-day flag.
    struct Timing: Equatable {
        var start: Date
        var end: Date
        var isAllDay: Bool
    }

    /// Reads the isAllDay argument; nil when it was left out. Throws when it is not a boolean.
    static func flag(from value: Value?) throws -> Bool? {
        guard let value, !value.isNull else { return nil }
        switch value {
        case .bool(let flag):
            return flag
        case .int(1), .double(1), .string("true"), .string("t"), .string("yes"), .string("y"), .string("on"),
            .string("1"):
            return true
        case .int(0), .double(0), .string("false"), .string("f"), .string("no"), .string("n"), .string("off"),
            .string("0"):
            return false
        default:
            throw error(7, "isAllDay must be true or false, got '\(value)'")
        }
    }

    /// Widens a date range to run from midnight on its first day to 23:59:59 on its last day.
    /// The day containing `end` counts as the last day, even when `end` is midnight.
    static func wholeDays(from start: Date, to end: Date, calendar: Calendar = .current) -> (start: Date, end: Date) {
        var lastDay = calendar.dateComponents([.year, .month, .day], from: end)
        lastDay.hour = 23
        lastDay.minute = 59
        lastDay.second = 59
        return (calendar.startOfDay(for: start), calendar.date(from: lastDay)!)
    }

    /// Reads a tool's date argument: a full ISO 8601 date and time or, for all-day events only, a plain
    /// YYYY-MM-DD day in the local time zone. Nil when left out.
    static func date(from value: Value?, named name: String, allDay: Bool, calendar: Calendar = .current) throws -> Date? {
        guard let value, !value.isNull else { return nil }
        if case let .string(text) = value {
            if let date = ISO8601DateFormatter.parseFlexibleISODate(text) { return date }
            if allDay, let day = localDay(text, calendar: calendar) { return day }
        }
        throw error(
            2,
            "Invalid \(name) '\(value)'. Expected an ISO 8601 date and time with a UTC offset, or YYYY-MM-DD with isAllDay true."
        )
    }

    private static func localDay(_ text: String, calendar: Calendar) -> Date? {
        guard text.wholeMatch(of: /\d{4}-\d{2}-\d{2}/) != nil else { return nil }
        let parts = text.split(separator: "-").compactMap { Int($0) }
        let components = DateComponents(year: parts[0], month: parts[1], day: parts[2])
        // Calendar rolls 2027-02-30 over to March, so check that the day survives.
        guard let date = calendar.date(from: components),
            calendar.dateComponents([.year, .month, .day], from: date) == components
        else { return nil }
        return date
    }

    /// Works out an updated event's dates and flag from its stored values and the arguments that were sent.
    /// Throws when the result makes no sense, so callers can run it before changing the event.
    static func updated(
        stored: Timing, start: Date?, end: Date?, allDay: Bool?, calendar: Calendar = .current
    ) throws -> Timing {
        let isAllDay = allDay ?? stored.isAllDay
        if stored.isAllDay, !isAllDay, start == nil || end == nil {
            throw error(8, "Changing an all-day event to a timed one needs both start and end")
        }
        var result = Timing(start: start ?? stored.start, end: end ?? stored.end, isAllDay: isAllDay)
        if isAllDay {
            // A stored timed event that ends at midnight does not take up the day that begins then.
            if end == nil, !stored.isAllDay, result.end > result.start, calendar.startOfDay(for: result.end) == result.end {
                result.end -= 1
            }
            let days = wholeDays(from: result.start, to: result.end, calendar: calendar)
            result.start = days.start
            result.end = days.end
        }
        guard result.end >= result.start else { throw error(5, "End date must be after start date") }
        return result
    }

    private static func error(_ code: Int, _ message: String) -> NSError {
        NSError(domain: "CalendarError", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }

    /// A warning when the saved flag differs from the requested one, nil when they agree or none was requested.
    static func mismatchWarning(requested: Bool?, saved: Bool) -> String? {
        guard let requested, requested != saved else { return nil }
        return "isAllDay was requested as \(requested) but the event was saved with \(saved); fix this event with events_update instead of creating another"
    }
}
