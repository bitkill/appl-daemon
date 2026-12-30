import Foundation
import MCP
#if canImport(EventKit)
import EventKit
#endif

// MARK: - Permission

/// What EventKit calls this app's data. Platform-neutral so the whole package
/// keeps building (and type-checking) away from macOS.
enum EventKitEntity: Sendable {
    case reminder
    case event

    var label: String { self == .reminder ? "Reminders" : "Calendar" }
}

#if canImport(EventKit)
extension EventKitEntity {
    var ekEntityType: EKEntityType { self == .reminder ? .reminder : .event }
}
#endif

/// Reminders and Calendar access through EventKit. Unlike Automation, macOS
/// reports the recorded decision without launching or contacting the app.
enum EventKitAccess {
    /// Fails unless macOS has granted full access. Tools never show the prompt;
    /// only the Request Access button in Settings does.
    static func require(_ entity: EventKitEntity) throws {
        #if canImport(EventKit)
        let name = entity.label
        switch EKEventStore.authorizationStatus(for: entity.ekEntityType) {
        case .fullAccess:
            return
        case .writeOnly:
            throw EventKitError("appl-daemon can only add to \(name). \(fullAccessHint(entity))")
        case .notDetermined:
            throw EventKitError(
                "appl-daemon has not been given access to \(name) yet. On the Mac, open appl-daemon Settings and "
                    + "click Request Access. If the server was started from a terminal, the terminal app needs the access.")
        default:
            throw EventKitError("appl-daemon is not allowed to use \(name). \(fullAccessHint(entity))")
        }
        #else
        throw EventKitError("\(entity.label) needs EventKit, which only exists on macOS.")
        #endif
    }

    static func fullAccessHint(_ entity: EventKitEntity) -> String {
        let pane = entity == .reminder ? "Reminders" : "Calendars"
        return "Allow full access in System Settings > Privacy & Security > \(pane)."
    }
}

#if canImport(AppKit)
extension EventKitAccess {
    /// The recorded decision. Never shows a prompt.
    static func state(_ entity: EventKitEntity) -> PermissionState {
        switch EKEventStore.authorizationStatus(for: entity.ekEntityType) {
        case .fullAccess: .granted
        case .denied, .restricted: .denied
        case .notDetermined: .unknown
        case .writeOnly: .failed("Can only add items. \(fullAccessHint(entity))")
        @unknown default: .failed("macOS returned an unknown permission status")
        }
    }

    /// Shows the macOS prompt if no decision is recorded yet, and waits for it.
    static func request(_ entity: EventKitEntity) async -> PermissionState {
        guard EKEventStore.authorizationStatus(for: entity.ekEntityType) == .notDetermined else { return state(entity) }
        do {
            let store = EKEventStore()
            _ = switch entity {
            case .reminder: try await store.requestFullAccessToReminders()
            default: try await store.requestFullAccessToEvents()
            }
            return state(entity)
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
#endif

struct EventKitError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

// MARK: - Tool arguments

/// A tool's arguments, read the way the scripts read them: an empty or null
/// value counts as missing.
struct ToolArguments: Sendable {
    let values: [String: Value]

    func string(_ key: String) -> String? {
        switch values[key] {
        case .string(let text) where !text.isEmpty: text
        case .int(let number): String(number)
        case .double(let number): String(number)
        default: nil
        }
    }

    func require(_ key: String, _ hint: String = "") throws -> String {
        guard let text = string(key) else { throw EventKitError("\(key)\(hint) is required") }
        return text
    }

    func bool(_ key: String) -> Bool {
        switch values[key] {
        case .bool(let flag): flag
        case .string(let text): text.lowercased() == "true"
        default: false
        }
    }

    /// Nil when missing, so a tool can tell "leave unchanged" from false.
    func optionalBool(_ key: String) throws -> Bool? {
        switch values[key] {
        case nil, .null: return nil
        case .bool(let flag): return flag
        case .string(let text) where ["true", "false"].contains(text.lowercased()): return text.lowercased() == "true"
        default: throw EventKitError("\(key) must be true or false")
        }
    }

    /// Whether the client passed "", which some tools take as "clear this field".
    func isEmptyString(_ key: String) -> Bool { values[key] == .string("") }

    func int(_ key: String) -> Int? {
        switch values[key] {
        case .int(let number): number
        case .double(let number): Int(number)
        case .string(let text): Int(text)
        default: nil
        }
    }

    func date(_ key: String) throws -> ISODate? {
        guard let text = string(key) else { return nil }
        guard let date = ISODate(text) else { throw EventKitError("\(key) is not an ISO-8601 date: \(text)") }
        return date
    }

    func requireDate(_ key: String) throws -> ISODate {
        _ = try require(key, " (ISO-8601)")
        return try date(key)!
    }
}

// MARK: - Dates

/// An ISO-8601 date from a client. Without an offset it is in local time.
struct ISODate: Sendable {
    let date: Date
    /// Given as "2027-01-05", with no time.
    let isDateOnly: Bool

    init?(_ text: String) {
        // Fractions of a second don't matter here.
        let text = text.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "\\.\\d+", with: "", options: .regularExpression)
            .replacingOccurrences(of: " ", with: "T")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.isLenient = false
        for format in [
            "yyyy-MM-dd'T'HH:mm:ssXXXXX", "yyyy-MM-dd'T'HH:mm:ssXX", "yyyy-MM-dd'T'HH:mm:ss",
            "yyyy-MM-dd'T'HH:mmXXXXX", "yyyy-MM-dd'T'HH:mmXX", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd",
        ] {
            formatter.dateFormat = format
            if let date = formatter.date(from: text) {
                self.date = date
                isDateOnly = format == "yyyy-MM-dd"
                return
            }
        }
        return nil
    }
}

/// UTC with milliseconds, the same as JavaScript's `toISOString()`.
func isoValue(_ date: Date?) -> Value {
    guard let date else { return .null }
    return s(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
}

// MARK: - Results

/// Long fields that mostly carry rich-text boilerplate (event notes) are cut
/// down for list results; callers ask for the whole thing explicitly.
func truncated(_ text: String?, limit: Int) -> String {
    guard let text, !text.isEmpty else { return "" }
    guard text.count > limit else { return text }
    return String(text.prefix(limit))
        + "… (\(text.count - limit) more characters — pass include_notes: true for the full text)"
}

/// Encodes a tool result as JSON text, as the scripts return it.
func jsonText(_ value: Value) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return String(decoding: try encoder.encode(value), as: UTF8.self)
}
