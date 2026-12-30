// Opening the app at login, through the system's own Login Items list.

#if canImport(AppKit)
import AppKit
import ServiceManagement

enum LoginItemState {
    case on
    case off
    /// Registered, but the user has to allow it in System Settings.
    case needsApproval
    /// macOS has no record of the app. This is also the usual answer before
    /// the first registration, so it does not mean that registering will fail.
    case notFound
    /// Running as the bare binary, which cannot be a login item.
    case notAnApp
}

@MainActor
enum LoginItem {
    /// Read from macOS on every use, because the user can change it in System Settings.
    static var state: LoginItemState {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return .notAnApp }
        return switch SMAppService.mainApp.status {
        case .enabled: .on
        case .notRegistered: .off
        case .requiresApproval: .needsApproval
        case .notFound: .notFound
        @unknown default: .off
        }
    }

    static func setOn(_ on: Bool) throws {
        if on {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    static func openSystemSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }
}
#endif
