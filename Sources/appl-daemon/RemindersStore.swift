import Foundation
import MCP

#if canImport(EventKit)
import EventKit

/// The Reminders tools, on EventKit. EventKit objects never leave the actor or
/// live across an `await`; reminders are looked up again by id to change them.
actor RemindersStore {
    static let shared = RemindersStore()
    private static let fetchTimeout: Duration = .seconds(30)

    private struct Item: Sendable {
        let id: String
        let listID: String
        let title: String
        let isCompleted: Bool
        let due: Date?
        let notes: String

        init(_ reminder: EKReminder) {
            id = reminder.calendarItemIdentifier
            listID = reminder.calendar?.calendarIdentifier ?? ""
            title = reminder.title ?? ""
            isCompleted = reminder.isCompleted
            due = reminder.dueDateComponents.flatMap { ($0.calendar ?? .current).date(from: $0) }
            notes = reminder.notes ?? ""
        }

        /// A reminder as the tools return it.
        func value(listName: String) -> Value {
            .object([
                "list": s(listName),
                "id": s(id),
                "name": s(title),
                "completed": b(isCompleted),
                "due_date": isoValue(due),
                "notes": s(notes),
            ])
        }
    }

    private struct List: Sendable {
        let id: String
        let name: String
    }

    // Created on first use after access is granted: a store made earlier sees nothing.
    private var openStore: EKEventStore?

    private func store() throws -> EKEventStore {
        try EventKitAccess.require(.reminder)
        let store = openStore ?? EKEventStore()
        openStore = store
        return store
    }

    // MARK: Tools

    func lists(_ args: ToolArguments) async throws -> Value {
        let lists = try matchingLists(nil)
        let counts = Dictionary(grouping: try await items(in: lists), by: \.listID).mapValues(\.count)
        return .array(lists.map {
            .object(["id": s($0.id), "name": s($0.name), "count": n(counts[$0.id] ?? 0)])
        })
    }

    func list(_ args: ToolArguments) async throws -> Value {
        let lists = try matchingLists(args.string("list"))
        let includeCompleted = args.bool("include_completed")
        let byList = Dictionary(grouping: try await items(in: lists), by: \.listID)
        return .array(lists.flatMap { list in
            (byList[list.id] ?? []).filter { includeCompleted || !$0.isCompleted }.map {
                $0.value(listName: list.name)
            }
        })
    }

    func add(_ args: ToolArguments) throws -> Value {
        let title = try args.require("title")
        let due = try args.date("due_date")
        let store = try store()
        let target: EKCalendar
        if let name = args.string("list") {
            guard let match = store.calendars(for: .reminder).first(where: { $0.title == name }) else {
                throw Self.noList(name)
            }
            target = match
        } else {
            guard let list = store.defaultCalendarForNewReminders() else {
                throw EventKitError("Reminders has no default list")
            }
            target = list
        }

        let reminder = EKReminder(eventStore: store)
        reminder.title = title
        reminder.notes = args.string("notes")
        reminder.calendar = target
        if let due { Self.setDue(due, on: reminder) }
        try store.save(reminder, commit: true)
        return .object([
            "ok": b(true), "id": s(reminder.calendarItemIdentifier), "name": s(title), "list": s(target.title),
        ])
    }

    /// Changes only the fields that were passed.
    func update(_ args: ToolArguments) throws -> Value {
        let id = try args.require("id")
        if args.isEmptyString("title") { throw EventKitError("title cannot be empty") }
        let title = args.string("title")
        let notes = args.isEmptyString("notes") ? "" : args.string("notes")
        let clearDue = args.isEmptyString("due_date")
        let due = try args.date("due_date")
        let completed = try args.optionalBool("completed")
        let listName = args.string("list")
        guard title != nil || notes != nil || clearDue || due != nil || completed != nil || listName != nil else {
            throw EventKitError("Nothing to update: pass at least one of title, notes, due_date, completed or list")
        }

        let store = try store()
        guard let reminder = store.calendarItem(withIdentifier: id) as? EKReminder else {
            throw EventKitError("No reminder with id: \(id)")
        }
        var target: EKCalendar?
        if let listName {
            let lists = store.calendars(for: .reminder)
            target = lists.first { $0.title == listName } ?? lists.first { $0.calendarIdentifier == listName }
            if target == nil { throw Self.noList(listName) }
        }

        do {
            if let title { reminder.title = title }
            if let notes { reminder.notes = notes.isEmpty ? nil : notes }
            if clearDue || due != nil { Self.setDue(due, on: reminder) }
            // Completing again would move the completion date.
            if let completed, completed != reminder.isCompleted { reminder.isCompleted = completed }
            if let target { reminder.calendar = target }
            try store.save(reminder, commit: true)
        } catch {
            store.reset()
            throw error
        }
        return Item(reminder).value(listName: reminder.calendar?.title ?? "")
    }

    func complete(_ args: ToolArguments) async throws -> Value {
        let title = try args.require("title")
        let lists = try matchingLists(args.string("list"))
        let hits = try await items(in: lists, matching: title).filter { !$0.isCompleted }
        guard let first = hits.first else {
            return .object(["ok": b(false), "completed": n(0), "error": s("No open reminder matching: \(title)")])
        }
        try change(hits) { store, reminder in
            reminder.isCompleted = true
            try store.save(reminder, commit: false)
        }
        return .object([
            "ok": b(true),
            "completed": n(hits.count),
            "list": s(lists.first { $0.id == first.listID }?.name ?? ""),
            "names": .array(hits.map { s($0.title) }),
        ])
    }

    func delete(_ args: ToolArguments) async throws -> Value {
        let title = try args.require("title")
        let hits = try await items(in: matchingLists(args.string("list")), matching: title)
        guard !hits.isEmpty else {
            return .object(["ok": b(false), "deleted": n(0), "error": s("No reminder matching: \(title)")])
        }
        try change(hits) { store, reminder in try store.remove(reminder, commit: false) }
        return .object(["ok": b(true), "deleted": n(hits.count), "names": .array(hits.map { s($0.title) })])
    }

    // MARK: Helpers

    /// Sets or removes the due date, along with the alarm at the due time.
    /// Other alarms stay.
    private static func setDue(_ due: ISODate?, on reminder: EKReminder) {
        if reminder.dueDateComponents?.hour != nil, let oldDue = Item(reminder).due {
            for alarm in reminder.alarms ?? [] where alarm.absoluteDate == oldDue { reminder.removeAlarm(alarm) }
        }
        guard let due else {
            reminder.dueDateComponents = nil
            return
        }
        // EventKit requires Gregorian components, whatever the system calendar.
        let gregorian = Calendar(identifier: .gregorian)
        let fields: Set<Calendar.Component> =
            due.isDateOnly ? [.year, .month, .day] : [.year, .month, .day, .hour, .minute, .second]
        var components = gregorian.dateComponents(fields, from: due.date)
        components.calendar = gregorian
        components.timeZone = gregorian.timeZone
        reminder.dueDateComponents = components
        // EventKit doesn't notify at the due time without an alarm.
        if !due.isDateOnly { reminder.addAlarm(EKAlarm(absoluteDate: due.date)) }
    }

    /// Every list, or those with exactly this name.
    private func matchingLists(_ name: String?) throws -> [List] {
        let lists = try store().calendars(for: .reminder)
            .filter { name == nil || $0.title == name }
            .map { List(id: $0.calendarIdentifier, name: $0.title) }
        if let name, lists.isEmpty { throw Self.noList(name) }
        return lists
    }

    private static func noList(_ name: String) -> EventKitError {
        EventKitError("No Reminders list named: \(name)")
    }

    /// Applies a change to all the reminders, or to none if one of them fails.
    private func change(_ items: [Item], _ body: (EKEventStore, EKReminder) throws -> Void) throws {
        let store = try store()
        do {
            for item in items {
                guard let reminder = store.calendarItem(withIdentifier: item.id) as? EKReminder else {
                    throw EventKitError("A matching reminder no longer exists. Nothing was changed.")
                }
                try body(store, reminder)
            }
            try store.commit()
        } catch {
            store.reset()
            throw error
        }
    }

    /// The reminders in these lists, in list order, optionally only those whose
    /// title contains `text`.
    private func items(in lists: [List], matching text: String? = nil) async throws -> [Item] {
        // EventKit reads an empty array as every list.
        guard !lists.isEmpty else { return [] }
        let order = Dictionary(uniqueKeysWithValues: lists.enumerated().map { ($1.id, $0) })
        let needle = text?.lowercased()
        return try await fetch(listIDs: Set(order.keys))
            .filter { item in needle.map { item.title.lowercased().contains($0) } ?? true }
            .sorted { (order[$0.listID] ?? 0) < (order[$1.listID] ?? 0) }
    }

    private func fetch(listIDs: Set<String>) async throws -> [Item] {
        let store = try store()
        let calendars = store.calendars(for: .reminder).filter { listIDs.contains($0.calendarIdentifier) }
        guard !calendars.isEmpty else { return [] }
        let predicate = store.predicateForReminders(in: calendars)
        var timeout: Task<Void, Never>?
        defer { timeout?.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            let result = FirstResult(continuation)
            // @Sendable, because EventKit calls this on its own thread.
            // An opaque token that is only handed back to EventKit.
            nonisolated(unsafe) let request = store.fetchReminders(matching: predicate) { @Sendable reminders in
                result.resume(.success((reminders ?? []).map(Item.init)))
            }
            timeout = Task {
                try? await Task.sleep(for: Self.fetchTimeout)
                guard !Task.isCancelled else { return }
                if result.resume(.failure(EventKitError("Reminders did not answer within 30 seconds"))) {
                    openStore?.cancelFetchRequest(request)
                }
            }
        }
    }
}

/// Resumes a continuation with whichever result comes first.
private final class FirstResult<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, any Error>?

    init(_ continuation: CheckedContinuation<T, any Error>) { self.continuation = continuation }

    /// Whether this was the first result.
    @discardableResult
    func resume(_ result: Result<T, any Error>) -> Bool {
        let pending = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        pending?.resume(with: result)
        return pending != nil
    }
}

#else

/// EventKit is macOS-only. Off it the tools still exist — so the server builds,
/// starts and lists them — and every call explains what is missing.
actor RemindersStore {
    static let shared = RemindersStore()

    private static let unavailable = EventKitError(
        "Reminders is served by EventKit, which only exists on macOS.")

    func lists(_ args: ToolArguments) async throws -> Value { throw Self.unavailable }
    func list(_ args: ToolArguments) async throws -> Value { throw Self.unavailable }
    func add(_ args: ToolArguments) throws -> Value { throw Self.unavailable }
    func update(_ args: ToolArguments) throws -> Value { throw Self.unavailable }
    func complete(_ args: ToolArguments) async throws -> Value { throw Self.unavailable }
    func delete(_ args: ToolArguments) async throws -> Value { throw Self.unavailable }
}

#endif
