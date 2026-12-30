import EventKit
import Foundation

// MARK: - Capabilities

/// A group of tools the user can switch on or off in Settings.
enum Capability: String, CaseIterable, Sendable {
    case reminders = "Reminders"
    case notes = "Notes"
    case calendar = "Calendar"
    case messages = "Messages"
    case mail = "Mail"
    /// `apple_run_jxa`: arbitrary scripts, which can reach any app.
    case scripting = "Custom Scripts"

    /// The capabilities backed by a single Apple app.
    static let apps = allCases.filter { $0 != .scripting }

    /// What EventKit calls this app's data. Nil for apps EventKit doesn't
    /// cover, which are driven by scripts and need Automation permission.
    var eventKitEntity: EKEntityType? {
        switch self {
        case .reminders: .reminder
        case .calendar: .event
        case .notes, .messages, .mail, .scripting: nil
        }
    }

    /// The app's bundle identifier, for its icon and its Automation permission.
    /// Nil for custom scripts, which are not tied to one app.
    var bundleID: String? {
        switch self {
        case .reminders: "com.apple.reminders"
        case .notes: "com.apple.Notes"
        case .calendar: "com.apple.iCal"
        case .messages: "com.apple.MobileSMS"
        case .mail: "com.apple.mail"
        case .scripting: nil
        }
    }

    /// Tools are grouped by name prefix ("notes_list" → Notes). Anything
    /// unrecognized counts as scripting, the most restricted group.
    init(toolName: String) {
        self = Self.apps.first { toolName.hasPrefix($0.rawValue.lowercased() + "_") } ?? .scripting
    }

    /// The user's switch. Read from UserDefaults every time, so changes apply
    /// to the next request. On unless switched off.
    var isSwitchedOn: Bool {
        get { Self.defaults.object(forKey: key) as? Bool ?? true }
        nonmutating set { Self.defaults.set(newValue, forKey: key) }
    }

    /// Whether the server offers this capability's tools right now. Scripts
    /// can drive any app, so they are only offered while every app is on;
    /// otherwise they would bypass the other switches.
    var isAvailable: Bool {
        guard isSwitchedOn else { return false }
        return self != .scripting || Self.apps.allSatisfy(\.isSwitchedOn)
    }

    var unavailableMessage: String {
        if self == .scripting && isSwitchedOn {
            let off = Self.apps.filter { !$0.isSwitchedOn }.map(\.rawValue).joined(separator: ", ")
            return "Custom scripts are unavailable while any app is turned off in appl-daemon Settings (off: \(off))."
        }
        return "\(rawValue) is turned off in appl-daemon Settings on the Mac. The user must turn it on before this tool can be used."
    }

    private var key: String { "capability.\(self).enabled" }

    private static var defaults: UserDefaults { appPreferences }
}

/// The app bundle's preferences, also when running as the bare binary
/// (--no-gui, --stdio), so the switches and the token apply everywhere.
var appPreferences: UserDefaults {
    let domain = "com.rui.appl-daemon"
    if Bundle.main.bundleIdentifier == domain { return .standard }
    return UserDefaults(suiteName: domain) ?? .standard
}
