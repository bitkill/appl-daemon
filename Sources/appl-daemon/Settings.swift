// The Settings window: per-app switches and Automation permissions, plus
// server details. SwiftUI hosted in an NSWindow.

#if canImport(AppKit)
import AppKit
import SwiftUI

// MARK: - Model

enum ServerState {
    case starting
    case running(url: String)
    case failed(String)
}

enum PermissionState: Equatable, Sendable {
    case unknown
    case checking
    case granted
    /// The probe timed out, usually because macOS is still showing its prompt.
    case pendingPrompt
    case denied
    case failed(String)
}

/// Observable state shared by the menu and the Settings window.
@MainActor @Observable
final class AppModel {
    let endpoint: String
    let token: String?
    var server: ServerState = .starting
    private(set) var switches: [Capability: Bool] = [:]
    private(set) var permissions: [Capability: PermissionState] = [:]
    private(set) var isChecking = false
    @ObservationIgnored var onCapabilitiesChanged: () -> Void = {}

    init(endpoint: String, token: String?) {
        self.endpoint = endpoint
        self.token = token
        for capability in Capability.allCases {
            switches[capability] = capability.isSwitchedOn
        }
        for app in Capability.apps {
            let granted = UserDefaults.standard.bool(forKey: permKey(app.rawValue))
            permissions[app] = granted ? .granted : .unknown
        }
    }

    func isOn(_ capability: Capability) -> Bool { switches[capability] ?? true }

    func setOn(_ capability: Capability, _ on: Bool) {
        capability.isSwitchedOn = on
        switches[capability] = on
        onCapabilitiesChanged()
    }

    var enabledApps: [Capability] { Capability.apps.filter(isOn) }
    var grantedApps: [Capability] { enabledApps.filter { permissions[$0] == .granted } }
    var allAppsOn: Bool { enabledApps.count == Capability.apps.count }

    /// Contacts each app in turn. macOS shows its Automation prompt the
    /// first time, and the app may launch.
    func check(_ apps: [Capability]) async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        for app in apps {
            permissions[app] = .checking
            let result = await Task.detached { Self.probe(app) }.value
            permissions[app] = result
            // A timeout says nothing either way, so it keeps the saved value.
            if result != .pendingPrompt {
                UserDefaults.standard.set(result == .granted, forKey: permKey(app.rawValue))
            }
        }
    }

    private nonisolated static func probe(_ app: Capability) -> PermissionState {
        do {
            try probeApp(app.rawValue)
            return .granted
        } catch JxaError.timedOut {
            return .pendingPrompt
        } catch {
            // -1743 is errAEEventNotPermitted.
            let message = "\(error)".trimmingCharacters(in: .whitespacesAndNewlines)
            return message.contains("-1743") ? .denied : .failed(message)
        }
    }

    func copyEndpoint() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(endpoint, forType: .string)
    }

    func copyToken() {
        guard let token else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(token, forType: .string)
    }
}

@MainActor
func openAutomationSettings() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
        NSWorkspace.shared.open(url)
    }
}

// MARK: - Views

struct SettingsView: View {
    let model: AppModel
    @State private var revealToken = false

    var body: some View {
        Form {
            Section {
                ForEach(Capability.apps, id: \.self) { AppRow(app: $0, model: model) }
            } header: {
                Text("Apps")
                Text("Choose what MCP clients can use. macOS also has to allow Automation for each app.")
            } footer: {
                HStack {
                    Button("Open Automation Settings…", action: openAutomationSettings)
                    Spacer()
                    if model.isChecking { ProgressView().controlSize(.small) }
                    Button("Check Permissions") {
                        Task { await model.check(model.enabledApps) }
                    }
                    .disabled(model.isChecking || model.enabledApps.isEmpty)
                    .help("Contacts each app that is on. Apps may open briefly.")
                }
            }

            Section("Advanced") {
                Toggle(isOn: Binding(
                    get: { model.isOn(.scripting) && model.allAppsOn },
                    set: { model.setOn(.scripting, $0) })
                ) {
                    Text(Capability.scripting.rawValue)
                    Text(model.allAppsOn
                        ? "Lets clients run any JXA script on this Mac, beyond the apps above."
                        : "Unavailable while any app above is off, because a script could still reach it.")
                }
                .disabled(!model.allAppsOn)
            }

            Section("Server") {
                LabeledContent("Status") { ServerStatusLabel(state: model.server) }
                LabeledContent("Endpoint") {
                    HStack(spacing: 6) {
                        Text(model.endpoint).textSelection(.enabled)
                        Button("Copy Endpoint", systemImage: "doc.on.doc", action: model.copyEndpoint)
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .help("Copy endpoint")
                    }
                }
                LabeledContent("Access token") {
                    if let token = model.token {
                        HStack(spacing: 6) {
                            Text(revealToken ? token : String(repeating: "•", count: 16))
                                .font(.system(.body, design: .monospaced))
                                .textSelection(.enabled)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Button(revealToken ? "Hide" : "Show",
                                   systemImage: revealToken ? "eye.slash" : "eye") {
                                revealToken.toggle()
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .help(revealToken ? "Hide token" : "Show token")
                            Button("Copy Token", systemImage: "doc.on.doc", action: model.copyToken)
                                .labelStyle(.iconOnly)
                                .buttonStyle(.borderless)
                                .help("Copy token")
                        }
                    } else {
                        Text("None, this Mac only").foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 500)
        .frame(minHeight: 400)
    }
}

private struct AppRow: View {
    let app: Capability
    let model: AppModel

    var body: some View {
        let isOn = model.isOn(app)
        let state = model.permissions[app] ?? .unknown
        HStack(spacing: 10) {
            Image(nsImage: app.icon)
                .resizable()
                .frame(width: 30, height: 30)
                .opacity(isOn ? 1 : 0.4)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(app.rawValue)
                if isOn {
                    PermissionLabel(state: state)
                } else {
                    Text("Off, hidden from clients").font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if isOn { action(for: state) }
            Toggle(app.rawValue, isOn: Binding(get: { isOn }, set: { model.setOn(app, $0) }))
                .labelsHidden()
                .toggleStyle(.switch)
        }
    }

    @ViewBuilder
    private func action(for state: PermissionState) -> some View {
        switch state {
        case .granted, .checking:
            EmptyView()
        case .denied:
            Button("Open Settings…", action: openAutomationSettings).controlSize(.small)
            checkButton("Check Again")
        case .unknown:
            checkButton("Request Access")
        case .pendingPrompt, .failed:
            checkButton("Check Again")
        }
    }

    private func checkButton(_ title: String) -> some View {
        Button(title) { Task { await model.check([app]) } }
            .controlSize(.small)
            .disabled(model.isChecking)
    }
}

private struct PermissionLabel: View {
    let state: PermissionState

    var body: some View {
        let (symbol, tint, text) = appearance
        HStack(spacing: 4) {
            Image(systemName: symbol).foregroundStyle(tint)
            Text(text).foregroundStyle(.secondary).lineLimit(2)
        }
        .font(.callout)
        .help(text)
    }

    private var appearance: (String, Color, String) {
        switch state {
        case .unknown: ("questionmark.circle", .secondary, "Permission not checked")
        case .checking: ("ellipsis.circle", .secondary, "Checking…")
        case .granted: ("checkmark.circle.fill", .green, "Allowed")
        case .pendingPrompt: ("clock.fill", .orange, "No answer yet. Look for a macOS prompt.")
        case .denied: ("xmark.circle.fill", .red, "Not allowed")
        case .failed(let message): ("exclamationmark.triangle.fill", .orange, message)
        }
    }
}

private struct ServerStatusLabel: View {
    let state: ServerState

    var body: some View {
        switch state {
        case .starting:
            Text("Starting…")
        case .running:
            Label("Running", systemImage: "checkmark.circle.fill")
                .labelStyle(StatusLabelStyle(tint: .green))
        case .failed(let message):
            Label(message, systemImage: "xmark.circle.fill")
                .labelStyle(StatusLabelStyle(tint: .red))
                .textSelection(.enabled)
        }
    }
}

private struct StatusLabelStyle: LabelStyle {
    let tint: Color

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.foregroundStyle(tint)
            configuration.title
        }
    }
}

extension Capability {
    /// The Apple app's own icon.
    @MainActor fileprivate var icon: NSImage {
        let bundleID: String
        switch self {
        case .reminders: bundleID = "com.apple.reminders"
        case .notes: bundleID = "com.apple.Notes"
        case .calendar: bundleID = "com.apple.iCal"
        case .messages: bundleID = "com.apple.MobileSMS"
        case .mail: bundleID = "com.apple.mail"
        case .scripting: bundleID = "com.apple.ScriptEditor2"
        }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            return NSImage(systemSymbolName: "app", accessibilityDescription: nil) ?? NSImage()
        }
        return NSWorkspace.shared.icon(forFile: url.path)
    }
}

// MARK: - Window

@MainActor
final class SettingsWindowController {
    private let window: NSWindow

    init(model: AppModel) {
        window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(model: model)))
        window.title = "appl-daemon Settings"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 500, height: 690))
        window.center()
    }

    func show() {
        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}
#endif
