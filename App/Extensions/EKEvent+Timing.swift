// ABOUTME: Applies dates and the all-day flag to an EKEvent in the order EventKit needs.
// ABOUTME: Used by the calendar tools that create and update events.

import EventKit

extension EKEvent {
    /// Sets the event's dates and all-day flag together.
    func apply(_ timing: AllDayEvent.Timing) {
        if timing.isAllDay, !isAllDay {
            // Whole days are worked out in the Mac's time zone; in another zone they would straddle an extra day.
            timeZone = .current
        }
        // The flag goes first, so a timed event gets its times after it stops being all-day.
        isAllDay = timing.isAllDay
        startDate = timing.start
        endDate = timing.end
    }
}
