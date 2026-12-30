import Foundation
import MCP

#if canImport(EventKit)
import EventKit

/// The Calendar tools, on EventKit.
actor CalendarStore {
    static let shared = CalendarStore()
    private static let day: TimeInterval = 86400
    /// EventKit's event queries are synchronous, so the limit applies between them.
    private static let searchTimeout: Duration = .seconds(45)

    // Created on first use after access is granted: a store made earlier sees nothing.
    private var openStore: EKEventStore?

    private func store() throws -> EKEventStore {
        try EventKitAccess.require(.event)
        let store = openStore ?? EKEventStore()
        openStore = store
        return store
    }

    // MARK: Tools

    func calendars(_ args: ToolArguments) throws -> Value {
        .array(try store().calendars(for: .event).map {
            .object(["name": s($0.title), "writable": b($0.allowsContentModifications)])
        })
    }

    func events(_ args: ToolArguments) throws -> Value {
        let from = try args.date("from")?.date ?? Date(timeIntervalSinceNow: -Self.day)
        let to = try args.date("to")?.date ?? Date(timeIntervalSinceNow: 7 * Self.day)
        // Event notes are rich text and usually boilerplate (meeting links,
        // agendas), so hand back an excerpt unless the caller wants it all.
        let notesLimit = args.bool("include_notes") ? Int.max : 300
        let store = try store()
        var found: [EKEvent] = []
        let isComplete = search(store, from, to, in: try matchingCalendars(store, args.string("calendar"))) {
            found.append($0)
        }
        found.sort { $0.startDate < $1.startDate }

        var result: [String: Value] = [
            "events": .array(found.prefix(200).map { Self.value(of: $0, notesLimit: notesLimit) }),
            "count": n(found.count),
        ]
        if !isComplete { result["truncated"] = s("time budget reached — narrow the from/to range") }
        return .object(result)
    }

    func create(_ args: ToolArguments) throws -> Value {
        let title = try args.require("title")
        let start = try args.requireDate("start").date
        var end = try args.requireDate("end").date
        let store = try store()
        let target: EKCalendar
        if let name = args.string("calendar") {
            let matches = try matchingCalendars(store, name)
            target = matches.first(where: \.allowsContentModifications) ?? matches[0]
        } else {
            guard let calendar = store.defaultCalendarForNewEvents else {
                throw EventKitError("Calendar has no default calendar")
            }
            target = calendar
        }

        let isAllDay = args.bool("all_day")
        // EventKit's all-day events include the end day, so one that ends at
        // midnight has to end just before it.
        if isAllDay && end > start && end == Calendar.current.startOfDay(for: end) { end -= 1 }

        let event = EKEvent(eventStore: store)
        event.calendar = target
        event.title = title
        event.isAllDay = isAllDay
        event.startDate = start
        event.endDate = end
        event.location = args.string("location")
        event.notes = args.string("notes")
        try store.save(event, span: .thisEvent, commit: true)
        return .object([
            "ok": b(true),
            "id": event.calendarItemExternalIdentifier.map(s) ?? .null,
            "title": s(title),
            "calendar": s(target.title),
        ])
    }

    func delete(_ args: ToolArguments) throws -> Value {
        let title = try args.require("title")
        let near = try args.date("start")?.date
        let store = try store()
        let name = args.string("calendar")
        let calendars = try matchingCalendars(store, name).filter(\.allowsContentModifications)
        if let name, calendars.isEmpty { throw EventKitError("Read-only calendar, named: \(name)") }

        let hits = try near.map { try occurrences(store, near: $0, in: calendars) { Self.matches($0, title) } }
            ?? wholeEvents(store, titled: title, in: calendars)
        guard !hits.isEmpty else {
            return .object(["ok": b(false), "deleted": n(0), "error": s("No event matching: \(title)")])
        }
        let names = hits.map { s("\($0.event.calendar?.title ?? "?"): \($0.event.title ?? "")") }
        do {
            for hit in hits { try store.remove(hit.event, span: hit.span, commit: false) }
            try store.commit()
        } catch {
            store.reset()
            throw error
        }
        return .object(["ok": b(true), "deleted": n(hits.count), "names": .array(names)])
    }

    /// Changes only the fields that were passed, on exactly one event.
    func update(_ args: ToolArguments) throws -> Value {
        if args.isEmptyString("title") { throw EventKitError("title cannot be empty") }
        let title = args.string("title")
        let location = args.isEmptyString("location") ? "" : args.string("location")
        let notes = args.isEmptyString("notes") ? "" : args.string("notes")
        let start = try args.date("start")?.date
        let end = try args.date("end")?.date
        let allDay = try args.optionalBool("all_day")
        guard title != nil || location != nil || notes != nil || start != nil || end != nil || allDay != nil else {
            throw EventKitError("Nothing to update: pass at least one of title, location, notes, start, end or all_day")
        }
        let span: EKSpan
        switch args.string("span") {
        case nil, "thisEvent": span = .thisEvent
        case "futureEvents": span = .futureEvents
        default: throw EventKitError("span must be thisEvent or futureEvents")
        }

        let store = try store()
        let event = try eventToUpdate(store, args)
        do {
            if let title { event.title = title }
            if let location { event.location = location.isEmpty ? nil : location }
            if let notes { event.notes = notes.isEmpty ? nil : notes }
            if start != nil || end != nil || allDay != nil {
                try Self.reschedule(event, start: start, end: end, allDay: allDay)
            }
            try store.save(event, span: span, commit: true)
        } catch {
            store.reset()
            throw error
        }
        return Self.value(of: event)
    }

    /// Without a new end, moving the start keeps the event's length.
    private static func reschedule(_ event: EKEvent, start: Date?, end: Date?, allDay: Bool?) throws {
        guard let oldStart = event.startDate, let oldEnd = event.endDate else {
            throw EventKitError("The event has no dates")
        }
        let wasAllDay = event.isAllDay
        let isAllDay = allDay ?? wasAllDay
        if wasAllDay && !isAllDay && (start == nil || end == nil) {
            throw EventKitError("start and end are required to turn all_day off")
        }
        let newStart = start ?? oldStart
        var newEnd = end ?? oldEnd
        if end == nil && start != nil {
            if wasAllDay {
                // Whole days, since a day can be 23 or 25 hours long.
                let calendar = Calendar.current
                let days = calendar.dateComponents(
                    [.day], from: calendar.startOfDay(for: oldStart), to: calendar.startOfDay(for: oldEnd)).day ?? 0
                newEnd = calendar.date(byAdding: .day, value: days, to: newStart) ?? newStart
            } else {
                newEnd = newStart + oldEnd.timeIntervalSince(oldStart)
            }
        }
        // As in create: an all-day event includes its end day. One that already
        // was all-day has the right end day unless a new end was passed.
        if isAllDay && (end != nil || !wasAllDay) && newEnd > newStart
            && newEnd == Calendar.current.startOfDay(for: newEnd) { newEnd -= 1 }
        guard newEnd >= newStart else { throw EventKitError("end is before start") }

        event.isAllDay = isAllDay
        // All-day events have no time zone; a timed one needs it.
        if wasAllDay && !isAllDay && event.timeZone == nil { event.timeZone = .current }
        event.startDate = newStart
        event.endDate = newEnd
    }

    // MARK: Finding the event to update

    /// The one writable event with this id, or whose title matches near a date.
    private func eventToUpdate(_ store: EKEventStore, _ args: ToolArguments) throws -> EKEvent {
        let id = args.string("id")
        let title = args.string("match_title")
        guard id != nil || title != nil else { throw EventKitError("id or match_title is required") }
        // A date alone means that day, so aim for its middle: from midnight, the
        // previous day's occurrence could be nearer.
        let near = try args.date("near").map { $0.isDateOnly ? $0.date + Self.day / 2 - 1 : $0.date }
        let name = args.string("calendar")
        let calendars = try matchingCalendars(store, name)
        let writable = calendars.filter(\.allowsContentModifications)
        if let name, writable.isEmpty { throw EventKitError("Read-only calendar, named: \(name)") }

        let hits: [EKEvent]
        if let id {
            let calendarIDs = Set(calendars.map(\.calendarIdentifier))
            let items = store.calendarItems(withExternalIdentifier: id).compactMap { $0 as? EKEvent }
                .filter { calendarIDs.contains($0.calendar?.calendarIdentifier ?? "") }
            guard !items.isEmpty else { throw EventKitError("No event with id \(id)") }
            let editable = items.filter { $0.calendar.allowsContentModifications }
            guard !editable.isEmpty else { throw EventKitError("The event is in a read-only calendar") }
            if editable.contains(where: { $0.hasRecurrenceRules || $0.isDetached }) {
                guard let near else {
                    throw EventKitError("near is required for a repeating event, to choose the occurrence")
                }
                hits = try occurrences(store, near: near, in: writable) { $0.calendarItemExternalIdentifier == id }
                    .map(\.event)
                guard !hits.isEmpty else { throw EventKitError("No occurrence within a day of near, for the event with id \(id)") }
            } else {
                hits = editable
            }
        } else {
            let title = title ?? ""
            guard let near else { throw EventKitError("near is required with match_title") }
            hits = try occurrences(store, near: near, in: writable) { Self.matches($0, title) }.map(\.event)
            guard !hits.isEmpty else { throw EventKitError("No event in a writable calendar within a day of near, matching: \(title)") }
        }
        guard hits.count == 1 else {
            // The activity log hides what follows "matching: ".
            let names = hits.map { "\($0.calendar?.title ?? "?"): \($0.title ?? "")" }.joined(separator: ", ")
            throw EventKitError("Nothing was changed; pass id or calendar to choose one of \(hits.count) events matching: \(names)")
        }
        return hits[0]
    }

    // MARK: Finding events to delete

    private typealias Hit = (event: EKEvent, span: EKSpan)

    /// Matches within a day of `date`. Of a repeating event, only the
    /// occurrence nearest to `date`, so its neighbors and the rest are kept.
    private func occurrences(
        _ store: EKEventStore, near date: Date, in calendars: [EKCalendar], where isMatch: (EKEvent) -> Bool
    ) throws -> [Hit] {
        var nearest: [String: EKEvent] = [:]
        let isComplete = search(store, date - Self.day, date + Self.day, in: calendars) { event in
            guard isMatch(event) else { return }
            let key = Self.seriesKey(event)
            if let other = nearest[key],
               abs(other.startDate.timeIntervalSince(date)) <= abs(event.startDate.timeIntervalSince(date)) { return }
            nearest[key] = event
        }
        guard isComplete else { throw Self.searchTimedOut }
        return nearest.values.sorted { $0.startDate < $1.startDate }.map { ($0, .thisEvent) }
    }

    /// Matches at any date, each repeating event once and as a whole.
    private func wholeEvents(
        _ store: EKEventStore, titled title: String, in calendars: [EKCalendar]
    ) throws -> [Hit] {
        var series: [String: EKEvent] = [:]
        // Occurrences edited on their own, which can have their own title.
        var detached: [EKEvent] = []
        // EventKit has no query without dates.
        let from = Date(timeIntervalSince1970: 0)
        let to = Date(timeIntervalSinceNow: 5 * 365 * Self.day)
        let isComplete = search(store, from, to, in: calendars) { event in
            guard Self.matches(event, title) else { return }
            if event.isDetached {
                detached.append(event)
            } else if series[Self.seriesKey(event)] == nil {
                series[Self.seriesKey(event)] = event
            }
        }
        guard isComplete else { throw Self.searchTimedOut }
        let whole = series.values.sorted { $0.startDate < $1.startDate }.map { event -> Hit in
            // The lookup returns the first occurrence, so this covers them all.
            let first = store.calendarItem(withIdentifier: event.calendarItemIdentifier) as? EKEvent
            return (first ?? event, .futureEvents)
        }
        return whole + detached.filter { series[Self.seriesKey($0)] == nil }.map { ($0, .thisEvent) }
    }

    private static let searchTimedOut = EventKitError(
        "The search took too long. Nothing was deleted; pass start or calendar to narrow it.")

    private static func matches(_ event: EKEvent, _ title: String) -> Bool {
        (event.title ?? "").lowercased().contains(title.lowercased())
    }

    /// The same for every occurrence of a repeating event.
    private static func seriesKey(_ event: EKEvent) -> String {
        "\(event.calendar?.calendarIdentifier ?? "")/\(event.calendarItemExternalIdentifier ?? event.calendarItemIdentifier)"
    }

    // MARK: Helpers

    /// An event as the tools return it.
    private static func value(of event: EKEvent, notesLimit: Int = .max) -> Value {
        .object([
            "id": event.calendarItemExternalIdentifier.map(s) ?? .null,
            "calendar": s(event.calendar?.title ?? "?"),
            "title": s(event.title ?? ""),
            "start": isoValue(event.startDate),
            "end": isoValue(event.endDate),
            "all_day": b(event.isAllDay),
            "location": s(event.location ?? ""),
            "notes": s(truncated(event.notes, limit: notesLimit)),
        ])
    }

    /// Every calendar, or those with exactly this name.
    private func matchingCalendars(_ store: EKEventStore, _ name: String?) throws -> [EKCalendar] {
        let calendars = store.calendars(for: .event).filter { name == nil || $0.title == name }
        if let name, calendars.isEmpty { throw EventKitError("No calendar named: \(name)") }
        return calendars
    }

    /// Calls `body` for each occurrence that starts in the range. Returns false
    /// if it ran out of time.
    private func search(
        _ store: EKEventStore, _ from: Date, _ to: Date, in calendars: [EKCalendar], _ body: (EKEvent) -> Void
    ) -> Bool {
        // EventKit reads an empty array as every calendar.
        guard !calendars.isEmpty, from <= to else { return true }
        let deadline = ContinuousClock.now + Self.searchTimeout
        // One query covers at most four years.
        let step = 365 * Self.day
        var start = from
        while true {
            let end = min(start + step, to)
            let isLast = end >= to
            autoreleasepool {
                let predicate = store.predicateForEvents(withStart: start, end: end, calendars: calendars)
                for event in store.events(matching: predicate) {
                    // Queries also return events that only overlap the range.
                    guard let date = event.startDate, date >= start, isLast ? date <= end : date < end else { continue }
                    body(event)
                }
            }
            if isLast { return true }
            if ContinuousClock.now > deadline { return false }
            start = end
        }
    }
}

#else

/// EventKit is macOS-only. Off it the tools still exist — so the server builds,
/// starts and lists them — and every call explains what is missing.
actor CalendarStore {
    static let shared = CalendarStore()

    private static let unavailable = EventKitError(
        "Calendar is served by EventKit, which only exists on macOS.")

    func calendars(_ args: ToolArguments) throws -> Value { throw Self.unavailable }
    func events(_ args: ToolArguments) throws -> Value { throw Self.unavailable }
    func create(_ args: ToolArguments) throws -> Value { throw Self.unavailable }
    func update(_ args: ToolArguments) throws -> Value { throw Self.unavailable }
    func delete(_ args: ToolArguments) throws -> Value { throw Self.unavailable }
}

#endif
