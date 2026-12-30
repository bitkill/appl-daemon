// The Settings window: per-app switches and macOS permissions, plus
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
    /// Not checked, or macOS has no decision recorded yet.
    case unknown
    case checking
    case granted
    /// macOS needs the user to answer its prompt.
    case pendingPrompt
    case denied
    case failed(String)
}

/// Observable state shared by the menu and the Settings window.
@MainActor @Observable
final class AppModel {
    let token: String?
    let tailnet: Tailnet
    var address: ListenAddress
    var server: ServerState = .starting {
        didSet { serverRevision += 1 }
    }
    private(set) var switches: [Capability: Bool] = [:]
    private(set) var permissions: [Capability: PermissionState] = [:]
    private(set) var isChecking = false
    private(set) var localNetwork: LocalNetworkState = .unknown
    /// Whether the Messages database can be read. Nil until the first check.
    private(set) var messagesAccess: MessagesStore.Access?
    private(set) var isCheckingMessagesAccess = false
    /// The last failed change, and the state it left. Outdated once the state differs.
    private var loginItemFailure: (state: LoginItemState, message: String)?
    private var loginItemRevision = 0
    @ObservationIgnored private let port: Int
    @ObservationIgnored private var serverRevision = 0
    @ObservationIgnored var onCapabilitiesChanged: () -> Void = {}
    @ObservationIgnored var onNetworkAllowedChanged: (Bool) -> Void = { _ in }

    init(address: ListenAddress, port: Int, token: String?) {
        self.address = address
        self.port = port
        self.token = token
        tailnet = Tailnet(port: port)
        for capability in Capability.allCases {
            switches[capability] = capability.isSwitchedOn
        }
        // Permissions are read from macOS when checked, never from saved values.
        for app in Capability.apps {
            permissions[app] = .unknown
        }
    }

    /// Computed on every use, because this Mac's network address can change.
    var endpoint: String { LocalNetwork.endpoint(host: address.host, port: port) }

    func isOn(_ capability: Capability) -> Bool { switches[capability] ?? true }

    func setOn(_ capability: Capability, _ on: Bool) {
        capability.isSwitchedOn = on
        switches[capability] = on
        onCapabilitiesChanged()
    }

    var enabledApps: [Capability] { Capability.apps.filter(isOn) }
    var grantedApps: [Capability] { enabledApps.filter { permissions[$0] == .granted } }
    var allAppsOn: Bool { enabledApps.count == Capability.apps.count }

    /// Asks macOS for each app's permission in turn. For Reminders and Calendar
    /// this only reads the recorded decision, unless `requestingAccess`. For the
    /// other apps macOS shows its Automation prompt when no answer is recorded
    /// yet, and the app is launched if needed.
    func check(_ apps: [Capability], requestingAccess: Bool = false) async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        for app in apps {
            permissions[app] = .checking
            permissions[app] = if let entity = app.eventKitEntity {
                requestingAccess ? await EventKitAccess.request(entity) : EventKitAccess.state(entity)
            } else {
                await Task.detached { AutomationPermission.check(app) }.value
            }
        }
    }

    /// Checks whether other devices can reach the server, once it is running.
    func checkLocalNetwork() async {
        guard localNetwork != .checking else { return }
        localNetwork = .checking
        // Starts over if the server moved to another address meanwhile.
        while case .running = server {
            let revision = serverRevision
            let result = await LocalNetwork.check(host: address.host, port: port)
            if revision == serverRevision {
                localNetwork = result
                return
            }
        }
        localNetwork = .unknown
    }

    func setTailnetOn(_ on: Bool) {
        Tailnet.isSwitchedOn = on
        if on {
            Task { await startTailnet() }
        } else {
            tailnet.stop()
        }
    }

    /// Starts the tailnet device, unless it would have no server to forward to.
    func startTailnet() async {
        tailnet.prepare()
        guard token != nil else { return tailnet.fail("The server has no access token.") }
        guard case .running = server else { return tailnet.fail("The server is not running.") }
        // The server can be set to an address that leaves out loopback.
        let answers = await LocalNetwork.canConnect(to: "127.0.0.1", port: port)
        // Switched off meanwhile.
        guard Tailnet.isSwitchedOn else { return }
        guard answers else { return tailnet.fail("The server does not answer on 127.0.0.1.") }
        tailnet.start()
    }

    var loginItem: LoginItemState {
        _ = loginItemRevision  // macOS does not announce changes, so views observe this.
        return LoginItem.state
    }

    var loginItemError: String? {
        guard let loginItemFailure, loginItemFailure.state == loginItem else { return nil }
        return loginItemFailure.message
    }

    /// Makes views read the login item state again.
    func refreshLoginItem() { loginItemRevision += 1 }

    func setOpensAtLogin(_ on: Bool) {
        loginItemFailure = nil
        do {
            try LoginItem.setOn(on)
        } catch {
            let state = LoginItem.state
            // Registering can throw only because approval is missing, which has its own status.
            if !(on && state == .needsApproval) {
                loginItemFailure = (state, error.localizedDescription)
            }
        }
        refreshLoginItem()
    }

    /// Reads Full Disk Access by trying the file that needs it, since macOS has no API for it.
    func checkMessagesAccess() async {
        guard !isCheckingMessagesAccess else { return }
        isCheckingMessagesAccess = true
        defer { isCheckingMessagesAccess = false }
        messagesAccess = await Task.detached { MessagesStore.checkAccess() }.value
    }

    func copyEndpoint() { copy(endpoint) }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func copyToken() {
        guard let token else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(token, forType: .string)
    }
}

/// Opens the Privacy & Security pane that holds the app's permission.
@MainActor
private func openPrivacySettings(for app: Capability) {
    let pane = switch app {
    case .reminders: "Privacy_Reminders"
    case .calendar: "Privacy_Calendars"
    default: "Privacy_Automation"
    }
    openPrivacySettings(pane: pane)
}

@MainActor
private func openPrivacySettings(pane: String) {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
        NSWorkspace.shared.open(url)
    }
}

// MARK: - Views

struct SettingsView: View {
    let model: AppModel
    @State private var revealToken = false

    var body: some View {
        Form {
            GeneralSection(model: model)

            Section {
                ForEach(Capability.apps, id: \.self) { AppRow(app: $0, model: model) }
            } header: {
                Text("Apps")
                Text("Choose what MCP clients can use. macOS also has to allow access to each app.")
            } footer: {
                HStack {
                    Button("Open Automation Settings…") { openPrivacySettings(for: .scripting) }
                    Spacer()
                    if model.isChecking { ProgressView().controlSize(.small) }
                    Button("Check Permissions") {
                        Task { await model.check(model.enabledApps) }
                    }
                    .disabled(model.isChecking || model.enabledApps.isEmpty)
                    .help("Checks each app that is on. Notes, Messages and Mail may open in the background.")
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
                NetworkSwitch(model: model)
                LocalNetworkRow(model: model)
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

            TailnetSection(model: model)
        }
        .formStyle(.grouped)
        .frame(width: 500)
        .frame(minHeight: 400)
    }
}

private struct GeneralSection: View {
    let model: AppModel

    var body: some View {
        let state = model.loginItem
        Section("General") {
            Toggle(isOn: Binding(
                get: { state == .on || state == .needsApproval },
                set: { model.setOpensAtLogin($0) })
            ) {
                Text("Open at login")
                Text(caption(for: state))
            }
            .disabled(state == .notAnApp)
            if state == .needsApproval {
                LabeledContent {
                    HStack(spacing: 6) {
                        Label("Needs approval", systemImage: "clock.fill")
                            .labelStyle(StatusLabelStyle(tint: .orange))
                        Button("Open Login Items") { LoginItem.openSystemSettings() }.controlSize(.small)
                    }
                } label: {
                    Text("Status")
                    Text("Allow appl-daemon in System Settings > General > Login Items.")
                }
            }
            FullDiskAccessRow(model: model)
        }
        // The user may be back from changing it in System Settings.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            model.refreshLoginItem()
        }
    }

    private func caption(for state: LoginItemState) -> String {
        if let error = model.loginItemError {
            return "Could not change this: \(error)"
        }
        return switch state {
        case .on, .off, .needsApproval:
            "Starts appl-daemon when you log in to this Mac."
        case .notFound:
            "Starts appl-daemon when you log in to this Mac. Keep the app in a fixed place, such as Applications."
        case .notAnApp:
            "Available only when running as ApplDaemon.app."
        }
    }
}

private struct FullDiskAccessRow: View {
    let model: AppModel

    var body: some View {
        let (symbol, tint, title, detail) = appearance
        LabeledContent {
            VStack(alignment: .trailing, spacing: 4) {
                HStack(spacing: 6) {
                    Label(title, systemImage: symbol).labelStyle(StatusLabelStyle(tint: tint))
                    Button("Check Again", systemImage: "arrow.clockwise") {
                        Task { await model.checkMessagesAccess() }
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .disabled(model.isCheckingMessagesAccess)
                    .help("Check again")
                }
                if model.messagesAccess == .notPermitted {
                    Button("Open Full Disk Access…") { openPrivacySettings(pane: "Privacy_AllFiles") }
                        .controlSize(.small)
                }
            }
        } label: {
            Text("Full Disk Access")
            Text("""
                The messages_read tool needs this to read your message history. If you run appl-daemon from a \
                terminal (--no-gui or --stdio), the terminal app needs it instead.
                """)
            if let detail { Text(detail) }
        }
        .task { await model.checkMessagesAccess() }
        // The user may be back from changing it in System Settings.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            Task { await model.checkMessagesAccess() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.checkMessagesAccess() }
        }
    }

    private var appearance: (symbol: String, tint: Color, title: String, detail: String?) {
        switch model.messagesAccess {
        case nil:
            ("ellipsis.circle", .secondary, "Checking…", nil)
        case .readable:
            ("checkmark.circle.fill", .green, "Granted", nil)
        case .notPermitted:
            ("exclamationmark.triangle.fill", .orange, "Not granted",
             "Add this app to the list and turn it on. macOS may ask you to reopen the app.")
        case .missing:
            ("questionmark.circle", .secondary, "Unknown",
             "This Mac has no Messages history yet, so access cannot be checked.")
        case .failed(let message):
            ("questionmark.circle", .secondary, "Unknown", "Could not open the Messages database: \(message)")
        }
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
            settingsButton
            checkButton("Check Again")
        case .unknown:
            checkButton("Request Access", requestingAccess: true)
        case .failed where app.eventKitEntity != nil:
            settingsButton
            checkButton("Check Again")
        case .pendingPrompt, .failed:
            checkButton("Check Again")
        }
    }

    private var settingsButton: some View {
        Button("Open Settings…") { openPrivacySettings(for: app) }.controlSize(.small)
    }

    private func checkButton(_ title: String, requestingAccess: Bool = false) -> some View {
        Button(title) { Task { await model.check([app], requestingAccess: requestingAccess) } }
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
        case .unknown: ("questionmark.circle", .secondary, "Access not requested or checked yet")
        case .checking: ("ellipsis.circle", .secondary, "Checking…")
        case .granted: ("checkmark.circle.fill", .green, "Allowed")
        case .pendingPrompt: ("clock.fill", .orange, "No answer yet. Look for a macOS prompt.")
        case .denied: ("xmark.circle.fill", .red, "Not allowed")
        case .failed(let message): ("exclamationmark.triangle.fill", .orange, message)
        }
    }
}

private struct NetworkSwitch: View {
    let model: AppModel
    @State private var isConfirming = false

    var body: some View {
        Toggle(isOn: Binding(
            get: { !model.address.isLoopback },
            set: { on in
                if on { isConfirming = true } else { model.onNetworkAllowedChanged(false) }
            })
        ) {
            Text("Allow other devices on the network")
            Text(caption)
        }
        .disabled(isDisabled)
        .alert("Allow other devices on the network?", isPresented: $isConfirming) {
            Button("Allow on Network") { model.onNetworkAllowedChanged(true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("""
                Devices on your network will be able to reach Mail, Messages, Reminders, Notes, Calendar and \
                custom scripts on this Mac. Only the access token protects them, and it is sent over \
                unencrypted HTTP.

                The macOS firewall may ask you to allow the app.
                """)
        }
    }

    private var isDisabled: Bool {
        if case .starting = model.server { return true }
        return model.address.source != .setting
    }

    private var caption: String {
        switch model.address.source {
        case .flag: return "Set to \(model.address.host) by the --host option."
        case .environment: return "Set to \(model.address.host) by APPL_HOST in the environment."
        case .dotEnv: return "Set to \(model.address.host) by APPL_HOST in the .env file."
        case .setting: break
        }
        switch model.server {
        case .starting: return "Starting…"
        case .failed: return "The server is not running, so no device can connect."
        case .running:
            return model.address.isLoopback
                ? "Only this Mac can connect."
                : "Devices on your network can connect with the access token."
        }
    }
}

private struct LocalNetworkRow: View {
    let model: AppModel

    var body: some View {
        let (symbol, tint, title, detail) = appearance
        LabeledContent {
            VStack(alignment: .trailing, spacing: 4) {
                HStack(spacing: 6) {
                    Label(title, systemImage: symbol).labelStyle(StatusLabelStyle(tint: tint))
                    Button("Check Again", systemImage: "arrow.clockwise") {
                        Task { await model.checkLocalNetwork() }
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .disabled(model.localNetwork == .checking)
                    .help("Check again")
                }
                if case .serving(let urls, _) = model.localNetwork {
                    ForEach(urls, id: \.self) { url in
                        HStack(spacing: 6) {
                            Text(url).textSelection(.enabled)
                            Button("Copy Network Address", systemImage: "doc.on.doc") { model.copy(url) }
                                .labelStyle(.iconOnly)
                                .buttonStyle(.borderless)
                                .help("Copy network address")
                        }
                    }
                }
            }
        } label: {
            Text("Local network")
            if let detail { Text(detail) }
        }
    }

    private var appearance: (symbol: String, tint: Color, title: String, detail: String?) {
        switch model.localNetwork {
        case .unknown:
            ("questionmark.circle", .secondary, "Not checked", nil)
        case .checking:
            ("ellipsis.circle", .secondary, "Checking…", nil)
        case .thisMacOnly:
            ("lock.fill", .secondary, "This Mac only",
             model.address.source == .setting
                ? "To let other devices connect, turn on the switch above."
                : "To let other devices connect, change the address set outside the app.")
        case .noNetwork:
            ("wifi.slash", .orange, "No network", "This Mac has no Wi-Fi or Ethernet address.")
        case .notAnswering(let address):
            ("xmark.circle.fill", .red, "Not answering", "The server did not answer on \(address).")
        case .blockedByFirewall:
            ("xmark.circle.fill", .red, "Blocked by firewall",
             "Allow appl-daemon in System Settings > Network > Firewall > Options.")
        case .serving(_, firewallUnsure: true):
            ("exclamationmark.triangle.fill", .orange, "Firewall may block",
             "The macOS firewall is on and has no rule for this app. Allow it if macOS asks.")
        case .serving(_, firewallUnsure: false):
            ("checkmark.circle.fill", .green, "Available",
             "Devices on the same network can connect with the token, unless the router keeps them apart.")
        }
    }
}

private struct TailnetSection: View {
    let model: AppModel

    var body: some View {
        Section("Tailnet") {
            Toggle(isOn: Binding(get: { model.tailnet.isOn }, set: { model.setTailnetOn($0) })) {
                Text("Connect to my tailnet")
                Text("""
                    Adds this app to your Tailscale network as its own device, apart from the Tailscale app. \
                    Devices the tailnet allows can connect with the access token.
                    """)
            }
            if model.tailnet.state != .off { status }
            if case .connected(let url) = model.tailnet.state {
                LabeledContent("Address") {
                    HStack(spacing: 6) {
                        Text(url).textSelection(.enabled)
                        Button("Copy Tailnet Address", systemImage: "doc.on.doc") { model.copy(url) }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .help("Copy tailnet address")
                    }
                }
            }
        }
    }

    private var status: some View {
        let (symbol, tint, title, detail) = appearance
        return LabeledContent {
            HStack(spacing: 6) {
                Label(title, systemImage: symbol).labelStyle(StatusLabelStyle(tint: tint))
                switch model.tailnet.state {
                case .needsLogin(let url):
                    Button("Open…") { NSWorkspace.shared.open(url) }
                        .controlSize(.small)
                        .help(url.absoluteString)
                case .failed:
                    Button("Try Again") { model.setTailnetOn(true) }.controlSize(.small)
                default:
                    EmptyView()
                }
            }
        } label: {
            Text("Status")
            if let detail { Text(detail).textSelection(.enabled) }
        }
    }

    private var appearance: (symbol: String, tint: Color, title: String, detail: String?) {
        switch model.tailnet.state {
        case .off:
            ("circle", .secondary, "Off", nil)
        case .starting:
            ("ellipsis.circle", .secondary, "Starting…", "The first connection can take a minute.")
        case .needsLogin:
            ("person.crop.circle.badge.questionmark", .orange, "Needs login",
             "Open the Tailscale page to add this device to your tailnet.")
        case .needsApproval:
            ("clock.fill", .orange, "Needs approval", "Approve the device in the Tailscale admin console.")
        case .connected:
            ("checkmark.circle.fill", .green, "Connected", nil)
        case .stopping:
            ("ellipsis.circle", .secondary, "Stopping…", nil)
        case .failed(let message):
            ("xmark.circle.fill", .red, "Failed", message)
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
        let bundleID = bundleID ?? "com.apple.ScriptEditor2"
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
        window.setContentSize(NSSize(width: 500, height: 750))
        window.center()
    }

    func show() {
        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}
#endif
