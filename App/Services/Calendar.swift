// ABOUTME: MCP tools for Apple Calendar: list calendars; fetch, create, get, update and delete events.
// ABOUTME: Reads and writes through EventKit; all-day argument rules live in AllDayEvent.

import AppKit
import CoreLocation
import EventKit
import Foundation
import MCP
import OSLog
import Ontology

private let log = Logger.service("calendar")

/// Converts an EKEvent to a Value object with identifier for MCP responses
private func eventToValue(_ event: EKEvent) -> Value {
    var dict: [String: Value] = [
        "identifier": .string(event.eventIdentifier),
        "title": .string(event.title ?? ""),
        "start": .string(ISO8601DateFormatter().string(from: event.startDate)),
        "end": .string(ISO8601DateFormatter().string(from: event.endDate)),
        "isAllDay": .bool(event.isAllDay),
        "calendar": .string(event.calendar?.title ?? ""),
        "availability": .string(event.availability.stringValue),
        "hasRecurrenceRules": .bool(event.hasRecurrenceRules),
    ]

    if let location = event.location, !location.isEmpty {
        dict["location"] = .string(location)
    }

    if let notes = event.notes, !notes.isEmpty {
        dict["notes"] = .string(notes)
    }

    if let url = event.url {
        dict["url"] = .string(url.absoluteString)
    }

    if let creationDate = event.creationDate {
        dict["createdAt"] = .string(ISO8601DateFormatter().string(from: creationDate))
    }

    if let lastModifiedDate = event.lastModifiedDate {
        dict["modifiedAt"] = .string(ISO8601DateFormatter().string(from: lastModifiedDate))
    }

    if let alarms = event.alarms, !alarms.isEmpty {
        dict["alarms"] = .array(alarms.compactMap { alarm -> Value? in
            if let absoluteDate = alarm.absoluteDate {
                return .object([
                    "type": .string("absolute"),
                    "datetime": .string(ISO8601DateFormatter().string(from: absoluteDate))
                ])
            } else {
                let minutes = Int(-alarm.relativeOffset / 60)
                return .object([
                    "type": .string("relative"),
                    "minutes": .int(minutes)
                ])
            }
        })
    }

    return .object(dict)
}

/// Converts a saved event to its response, with a warning when the all-day flag did not save as requested
private func savedEventToValue(_ event: EKEvent, requestedAllDay: Bool?) -> Value {
    let value = eventToValue(event)
    guard let warning = AllDayEvent.mismatchWarning(requested: requestedAllDay, saved: event.isAllDay),
        case .object(var dict) = value
    else { return value }
    dict["warnings"] = .array([.string(warning)])
    return .object(dict)
}

/// Converts an EKEvent to a summary Value for list responses (reduces token usage)
private func eventToSummaryValue(_ event: EKEvent) -> Value {
    var dict: [String: Value] = [
        "identifier": .string(event.eventIdentifier),
        "title": .string(event.title ?? ""),
        "start": .string(ISO8601DateFormatter().string(from: event.startDate)),
        "end": .string(ISO8601DateFormatter().string(from: event.endDate)),
        "isAllDay": .bool(event.isAllDay),
        "calendar": .string(event.calendar?.title ?? ""),
        "attendeeCount": .int(event.attendees?.count ?? 0),
        "isOrganizer": .bool(event.organizer?.isCurrentUser ?? true),
        "availability": .string(event.availability.stringValue),
        "hasNotes": .bool(event.notes != nil && !event.notes!.isEmpty),
        "hasUrl": .bool(event.url != nil),
    ]

    if let location = event.location, !location.isEmpty {
        dict["location"] = .string(location)
    }

    return .object(dict)
}

final class CalendarService: Service {
    private let eventStore = EKEventStore()

    static let shared = CalendarService()

    var isActivated: Bool {
        get async {
            return EKEventStore.authorizationStatus(for: .event) == .fullAccess
        }
    }

    func activate() async throws {
        try await eventStore.requestFullAccessToEvents()
    }

    var tools: [Tool] {
        Tool(
            name: "calendars_list",
            description: "List available calendars. Returns calendar names for filtering events_fetch",
            inputSchema: .object(
                properties: [:],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Calendars",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else {
                log.error("Calendar access not authorized")
                throw NSError(
                    domain: "CalendarError", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Calendar access not authorized"]
                )
            }

            let calendars = self.eventStore.calendars(for: .event)

            return calendars.map { calendar in
                Value.object([
                    "title": .string(calendar.title),
                    "source": .string(calendar.source.title),
                    "color": .string(calendar.color.accessibilityName),
                    "isEditable": .bool(calendar.allowsContentModifications),
                    "isSubscribed": .bool(calendar.isSubscribed),
                ])
            }
        }

        Tool(
            name: "events_fetch",
            description: "Get calendar events with filtering. Returns summary data; use events_get for full details including notes.",
            inputSchema: .object(
                properties: [
                    "start": .string(
                        description: "Start date of the range (defaults to now)",
                        format: .dateTime
                    ),
                    "end": .string(
                        description: "End date of the range (defaults to one week from start)",
                        format: .dateTime
                    ),
                    "calendars": .array(
                        description:
                            "Names of calendars to fetch from; if empty, fetches from all calendars",
                        items: .string(),
                    ),
                    "query": .string(
                        description: "Text to search for in event titles and locations"
                    ),
                    "includeAllDay": .boolean(
                        default: true
                    ),
                    "status": .string(
                        description: "Filter by event status",
                        enum: ["none", "tentative", "confirmed", "canceled"]
                    ),
                    "availability": .string(
                        description: "Filter by availability status",
                        enum: EKEventAvailability.allCases.map { .string($0.stringValue) }
                    ),
                    "hasAlarms": .boolean(),
                    "isRecurring": .boolean(),
                    "limit": .integer(
                        description: "Maximum number of events to return",
                        default: .int(50)
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Fetch Events",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else {
                log.error("Calendar access not authorized")
                throw NSError(
                    domain: "CalendarError", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Calendar access not authorized"]
                )
            }

            // Filter calendars based on provided names
            var calendars = self.eventStore.calendars(for: .event)
            if case let .array(calendarNames) = arguments["calendars"],
                !calendarNames.isEmpty
            {
                let requestedNames = Set(calendarNames.compactMap { $0.stringValue?.lowercased() })
                calendars = calendars.filter { requestedNames.contains($0.title.lowercased()) }
            }

            // Parse dates and set defaults
            let now = Date()
            var startDate = now
            var endDate = Calendar.current.date(byAdding: .weekOfYear, value: 1, to: now)!

            if case let .string(start) = arguments["start"],
                let parsedStart = ISO8601DateFormatter.parseFlexibleISODate(start)
            {
                startDate = parsedStart
            }

            if case let .string(end) = arguments["end"],
                let parsedEnd = ISO8601DateFormatter.parseFlexibleISODate(end)
            {
                endDate = parsedEnd
            }

            // Create base predicate for date range and calendars
            let predicate = self.eventStore.predicateForEvents(
                withStart: startDate,
                end: endDate,
                calendars: calendars
            )

            // Fetch events
            var events = self.eventStore.events(matching: predicate)

            // Apply additional filters
            if case let .bool(includeAllDay) = arguments["includeAllDay"],
                !includeAllDay
            {
                events = events.filter { !$0.isAllDay }
            }

            if case let .string(searchText) = arguments["query"],
                !searchText.isEmpty
            {
                events = events.filter {
                    ($0.title?.localizedCaseInsensitiveContains(searchText) == true)
                        || ($0.location?.localizedCaseInsensitiveContains(searchText) == true)
                }
            }

            if case let .string(status) = arguments["status"] {
                let statusValue = EKEventStatus(status)
                events = events.filter { $0.status == statusValue }
            }

            if case let .string(availability) = arguments["availability"] {
                let availabilityValue = EKEventAvailability(availability)
                events = events.filter { $0.availability == availabilityValue }
            }

            if case let .bool(hasAlarms) = arguments["hasAlarms"] {
                events = events.filter { ($0.hasAlarms) == hasAlarms }
            }

            if case let .bool(isRecurring) = arguments["isRecurring"] {
                events = events.filter { ($0.hasRecurrenceRules) == isRecurring }
            }

            // Apply limit (default 50, max 200)
            let limit: Int
            if case .int(let value) = arguments["limit"] {
                limit = min(max(value, 1), 200)
            } else {
                limit = 50
            }

            let limitedEvents = Array(events.prefix(limit))
            return limitedEvents.map { eventToSummaryValue($0) }
        }

        Tool(
            name: "events_create",
            description: "Create a new calendar event with specified properties",
            inputSchema: .object(
                properties: [
                    "title": .string(),
                    "start": .string(
                        description: "ISO 8601 date and time with UTC offset; for all-day events use YYYY-MM-DD"
                    ),
                    "end": .string(
                        description: "Same format as start. For all-day events this is the last day, inclusive"
                    ),
                    "calendar": .string(
                        description: "Calendar to use (uses default if not specified)"
                    ),
                    "location": .string(
                        description: "Event location or address"
                    ),
                    "notes": .string(
                        description: "Additional notes for the event"
                    ),
                    "url": .string(
                        format: .uri
                    ),
                    "isAllDay": .boolean(
                        description: "Whether this is an all-day event",
                        default: false
                    ),
                    "availability": .string(
                        description: "Availability status",
                        default: .string(EKEventAvailability.busy.stringValue),
                        enum: EKEventAvailability.allCases.map { .string($0.stringValue) }
                    ),
                    "alarms": .array(
                        description: "Minutes before event start for each alarm",
                        items: .integer()
                    ),
                ],
                required: ["title", "start", "end"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Create Event",
                destructiveHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try await self.activate()

            guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else {
                log.error("Calendar access not authorized")
                throw NSError(
                    domain: "CalendarError", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Calendar access not authorized"]
                )
            }

            // Create new event
            let event = EKEvent(eventStore: self.eventStore)

            // Set required properties
            guard case let .string(title) = arguments["title"] else {
                throw NSError(
                    domain: "CalendarError", code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Event title is required"]
                )
            }
            event.title = title

            // Parse dates
            let requestedAllDay = try AllDayEvent.flag(from: arguments["isAllDay"])
            let allDay = requestedAllDay ?? false
            guard let startDate = try AllDayEvent.date(from: arguments["start"], named: "start", allDay: allDay),
                let endDate = try AllDayEvent.date(from: arguments["end"], named: "end", allDay: allDay)
            else {
                throw NSError(
                    domain: "CalendarError", code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Event start and end are required"]
                )
            }

            // For all-day events, ensure we use local midnight
            let days = allDay ? AllDayEvent.wholeDays(from: startDate, to: endDate) : (startDate, endDate)
            event.apply(.init(start: days.0, end: days.1, isAllDay: allDay))

            // Set calendar
            var calendar = self.eventStore.defaultCalendarForNewEvents
            if case let .string(calendarName) = arguments["calendar"] {
                if let matchingCalendar = self.eventStore.calendars(for: .event)
                    .first(where: { $0.title.lowercased() == calendarName.lowercased() })
                {
                    calendar = matchingCalendar
                }
            }
            event.calendar = calendar

            // Set optional properties
            if case let .string(location) = arguments["location"] {
                event.location = location
            }

            if case let .string(notes) = arguments["notes"] {
                event.notes = notes
            }

            if case let .string(urlString) = arguments["url"],
                let url = URL(string: urlString)
            {
                event.url = url
            }

            if case let .string(availability) = arguments["availability"] {
                event.availability = EKEventAvailability(availability)
            }

            // Set alarms
            if case let .array(alarmMinutes) = arguments["alarms"] {
                event.alarms = alarmMinutes.compactMap {
                    guard case let .int(minutes) = $0 else { return nil }
                    return EKAlarm(relativeOffset: TimeInterval(-minutes * 60))
                }
            }

            // Save the event
            try self.eventStore.save(event, span: .thisEvent)

            return savedEventToValue(event, requestedAllDay: requestedAllDay)
        }

        Tool(
            name: "events_get",
            description: "Fetch a single calendar event by its identifier",
            inputSchema: .object(
                properties: [
                    "identifier": .string(
                        description: "The unique identifier of the event"
                    )
                ],
                required: ["identifier"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Get Event",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try await self.activate()

            guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else {
                log.error("Calendar access not authorized")
                throw NSError(
                    domain: "CalendarError", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Calendar access not authorized"]
                )
            }

            guard case let .string(identifier) = arguments["identifier"] else {
                throw NSError(
                    domain: "CalendarError", code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Event identifier is required"]
                )
            }

            guard let event = self.eventStore.event(withIdentifier: identifier) else {
                throw NSError(
                    domain: "CalendarError", code: 3,
                    userInfo: [NSLocalizedDescriptionKey: "Event not found with identifier: \(identifier)"]
                )
            }

            return eventToValue(event)
        }

        Tool(
            name: "events_update",
            description: "Update an existing calendar event's properties",
            inputSchema: .object(
                properties: [
                    "identifier": .string(
                        description: "The unique identifier of the event to update"
                    ),
                    "title": .string(
                        description: "New title for the event"
                    ),
                    "start": .string(
                        description: "New start: ISO 8601 date and time with UTC offset; for all-day events use YYYY-MM-DD"
                    ),
                    "end": .string(
                        description: "New end, same format as start. For all-day events this is the last day, inclusive"
                    ),
                    "location": .string(
                        description: "New location for the event"
                    ),
                    "notes": .string(
                        description: "New notes for the event"
                    ),
                    "url": .string(
                        description: "New URL for the event",
                        format: .uri
                    ),
                    "isAllDay": .boolean(
                        description: "Change to an all-day event (true) or a timed one (false, which needs start and end)"
                    ),
                    "calendar": .string(
                        description: "Move event to a different calendar"
                    ),
                    "availability": .string(
                        description: "New availability status",
                        enum: EKEventAvailability.allCases.map { .string($0.stringValue) }
                    ),
                    "alarms": .array(
                        description: "Replace alarms (minutes before event start)",
                        items: .integer()
                    ),
                    "span": .string(
                        description: "For recurring events: thisEvent (default) or futureEvents",
                        default: "thisEvent",
                        enum: EKSpan.allCases.map { .string($0.stringValue) }
                    )
                ],
                required: ["identifier"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Update Event",
                destructiveHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try await self.activate()

            guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else {
                log.error("Calendar access not authorized")
                throw NSError(
                    domain: "CalendarError", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Calendar access not authorized"]
                )
            }

            guard case let .string(identifier) = arguments["identifier"] else {
                throw NSError(
                    domain: "CalendarError", code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Event identifier is required"]
                )
            }

            guard let event = self.eventStore.event(withIdentifier: identifier) else {
                throw NSError(
                    domain: "CalendarError", code: 3,
                    userInfo: [NSLocalizedDescriptionKey: "Event not found with identifier: \(identifier)"]
                )
            }

            guard event.calendar.allowsContentModifications else {
                throw NSError(
                    domain: "CalendarError", code: 4,
                    userInfo: [NSLocalizedDescriptionKey: "Calendar '\(event.calendar.title)' is read-only"]
                )
            }

            // Check every argument before changing the event: the store may hand the same object to a later call,
            // which would then save the leftovers of a rejected one.
            // Leaving isAllDay out keeps the event's current value.
            let requestedAllDay = try AllDayEvent.flag(from: arguments["isAllDay"])
            let allDay = requestedAllDay ?? event.isAllDay
            let timing = try AllDayEvent.updated(
                stored: .init(start: event.startDate, end: event.endDate, isAllDay: event.isAllDay),
                start: AllDayEvent.date(from: arguments["start"], named: "start", allDay: allDay),
                end: AllDayEvent.date(from: arguments["end"], named: "end", allDay: allDay),
                allDay: requestedAllDay
            )
            // Determine span for recurring events
            let span: EKSpan
            if case let .string(spanStr) = arguments["span"] {
                span = EKSpan(spanStr)
            } else {
                span = .thisEvent
            }

            // EventKit saves a single occurrence changed to all-day with an extra day, whatever end it is given.
            if timing.isAllDay, !event.isAllDay, event.hasRecurrenceRules, span == .thisEvent {
                throw NSError(
                    domain: "CalendarError", code: 9,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "One occurrence of a repeating event can't be changed to all-day. Use span futureEvents to change this and all later occurrences."
                    ]
                )
            }

            var targetCalendar: EKCalendar?
            if case let .string(calendarName) = arguments["calendar"] {
                guard let matchingCalendar = self.eventStore.calendars(for: .event)
                    .first(where: { $0.title.lowercased() == calendarName.lowercased() })
                else {
                    let availableCalendars = self.eventStore.calendars(for: .event)
                        .map { $0.title }.joined(separator: ", ")
                    throw NSError(
                        domain: "CalendarError", code: 6,
                        userInfo: [NSLocalizedDescriptionKey: "Calendar '\(calendarName)' not found. Available: \(availableCalendars)"]
                    )
                }
                guard matchingCalendar.allowsContentModifications else {
                    throw NSError(
                        domain: "CalendarError", code: 4,
                        userInfo: [NSLocalizedDescriptionKey: "Target calendar '\(matchingCalendar.title)' is read-only"]
                    )
                }
                targetCalendar = matchingCalendar
            }

            // Update title if provided
            if case let .string(title) = arguments["title"] {
                event.title = title
            }

            event.apply(timing)

            // Update location if provided
            if case let .string(location) = arguments["location"] {
                event.location = location
            }

            // Update notes if provided
            if case let .string(notes) = arguments["notes"] {
                event.notes = notes
            }

            // Update URL if provided
            if case let .string(urlString) = arguments["url"] {
                event.url = URL(string: urlString)
            }

            // Move to different calendar if provided
            if let targetCalendar {
                event.calendar = targetCalendar
            }

            // Update availability if provided
            if case let .string(availability) = arguments["availability"] {
                event.availability = EKEventAvailability(availability)
            }

            // Replace alarms if provided
            if case let .array(alarmMinutes) = arguments["alarms"] {
                event.alarms = alarmMinutes.compactMap {
                    guard case let .int(minutes) = $0 else { return nil }
                    return EKAlarm(relativeOffset: TimeInterval(-minutes * 60))
                }
            }

            try self.eventStore.save(event, span: span)

            return savedEventToValue(event, requestedAllDay: requestedAllDay)
        }

        Tool(
            name: "events_delete",
            description: "Delete a calendar event",
            inputSchema: .object(
                properties: [
                    "identifier": .string(
                        description: "The unique identifier of the event to delete"
                    ),
                    "span": .string(
                        description: "For recurring events: thisEvent (default) or futureEvents",
                        default: "thisEvent",
                        enum: EKSpan.allCases.map { .string($0.stringValue) }
                    )
                ],
                required: ["identifier"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Delete Event",
                destructiveHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try await self.activate()

            guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else {
                log.error("Calendar access not authorized")
                throw NSError(
                    domain: "CalendarError", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Calendar access not authorized"]
                )
            }

            guard case let .string(identifier) = arguments["identifier"] else {
                throw NSError(
                    domain: "CalendarError", code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Event identifier is required"]
                )
            }

            guard let event = self.eventStore.event(withIdentifier: identifier) else {
                throw NSError(
                    domain: "CalendarError", code: 3,
                    userInfo: [NSLocalizedDescriptionKey: "Event not found with identifier: \(identifier)"]
                )
            }

            guard event.calendar.allowsContentModifications else {
                throw NSError(
                    domain: "CalendarError", code: 4,
                    userInfo: [NSLocalizedDescriptionKey: "Calendar '\(event.calendar.title)' is read-only"]
                )
            }

            // Capture event details before deletion for response
            let deletedInfo = eventToValue(event)

            // Determine span for recurring events
            let span: EKSpan
            if case let .string(spanStr) = arguments["span"] {
                span = EKSpan(spanStr)
            } else {
                span = .thisEvent
            }

            try self.eventStore.remove(event, span: span)

            return deletedInfo
        }
    }
}
