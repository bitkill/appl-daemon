// Menu bar UI for appl-daemon on macOS: status icon, live server state,
// call stats, and a first-launch permissions screen that triggers (and
// tracks) the macOS Automation prompts for each Apple app.
//
// Excluded on non-Apple platforms; the daemon runs headless there.

#if canImport(AppKit)
import AppKit
import MCP

// MARK: - Shared server handle

/// Keeps the NIO channel alive for the lifetime of the process (GUI mode).
final class ChannelBox: @unchecked Sendable {
    static let shared = ChannelBox()
    var channel: Channel?
}

// MARK: - Permissions model

let permissionApps = ["Reminders", "Notes", "Calendar", "Messages", "Mail"]

func permKey(_ app: String) -> String { "perm.\(app)" }

func probeScript(_ app: String) -> String {
    "function main(a) { return Application('\(app)').name(); }"
}

/// Talks to an app once; the first-ever call makes macOS show the
/// Automation permission prompt. Throws on denial or timeout.
func probeApp(_ app: String, timeout: TimeInterval = 25) throws {
    _ = try runJXA(body: probeScript(app), [:], timeout: timeout)
}

// MARK: - Menu bar app

enum ServerState {
    case starting
    case running(url: String)
    case failed(String)
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var state: ServerState = .starting
    private var statusItem: NSStatusItem?
    private var permissionsWindow: PermissionsWindowController?
    private let host: String
    private let port: Int
    private let token: String?

    init(host: String, port: Int, token: String?) {
        self.host = host
        self.port = port
        self.token = token
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        menu.delegate = self
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.menu = menu
        statusItem = item
        refreshIcon()
        rebuildMenu(menu)

        // Start the MCP server off the main actor.
        let host = self.host
        let port = self.port
        let token = self.token
        nonisolated(unsafe) let me = self
        Task.detached {
            do {
                let router = Router()
                let (channel, url) = try await startHTTPServer(
                    host: host, port: port, token: token, router: router)
                ChannelBox.shared.channel = channel
                await me.setState(.running(url: url))
            } catch {
                await me.setState(.failed("\(error)"))
            }
        }

        // First launch: silently probe each app (triggers the prompts),
        // then open the permissions window if anything is missing.
        nonisolated(unsafe) let me2 = self
        Task.detached {
            var missing = false
            for app in permissionApps {
                if UserDefaults.standard.bool(forKey: permKey(app)) { continue }
                do {
                    try probeApp(app)
                    UserDefaults.standard.set(true, forKey: permKey(app))
                } catch {
                    missing = true
                }
            }
            if missing {
                await me2.showPermissions()
            }
        }
    }

    @MainActor private func setState(_ s: ServerState) {
        state = s
        refreshIcon()
        if let menu = statusItem?.menu { rebuildMenu(menu) }
    }

    @MainActor func showPermissions() {
        if permissionsWindow == nil {
            permissionsWindow = PermissionsWindowController()
        }
        permissionsWindow?.show()
        permissionsWindow?.checkAll()
    }

    private var endpoint: String { "http://\(host):\(port)/mcp" }

    private func refreshIcon() {
        let symbol: String
        let tint: NSColor
        switch state {
        case .starting:
            symbol = "gearshape"
            tint = .systemGray
        case .running:
            let errors = CallStats.shared.snapshot.errors
            if errors > 0 {
                symbol = "exclamationmark.triangle.fill"
                tint = .systemYellow
            } else {
                symbol = "checkmark.circle.fill"
                tint = .systemGreen
            }
        case .failed:
            symbol = "xmark.circle.fill"
            tint = .systemRed
        }
        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "appl-daemon status") {
            statusItem?.button?.image = image
            statusItem?.button?.contentTintColor = tint
        } else {
            statusItem?.button?.title = "●"
            statusItem?.button?.contentTintColor = tint
        }
    }
}

extension AppDelegate: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        refreshIcon()
        rebuildMenu(menu)
    }

    private func rebuildMenu(_ menu: NSMenu) {
        menu.removeAllItems()

        switch state {
        case .starting:
            menu.addItem(withTitle: "Starting…", action: nil, keyEquivalent: "")
        case .running(let url):
            menu.addItem(withTitle: "Running — \(url)", action: nil, keyEquivalent: "")
        case .failed(let message):
            menu.addItem(withTitle: "Server failed", action: nil, keyEquivalent: "")
            menu.addItem(withTitle: String(message.prefix(120)), action: nil, keyEquivalent: "")
        }

        let granted = permissionApps.filter { UserDefaults.standard.bool(forKey: permKey($0)) }.count
        let permItem = menu.addItem(
            withTitle: "Permissions (\(granted)/\(permissionApps.count))…",
            action: #selector(showPermissionsAction), keyEquivalent: "")
        permItem.target = self

        if case .running = state {
            let copyItem = menu.addItem(
                withTitle: "Copy MCP URL", action: #selector(copyURL), keyEquivalent: "c")
            copyItem.target = self
            if token == nil {
                menu.addItem(withTitle: "No token set — local connections only", action: nil, keyEquivalent: "")
            }
        }

        let stats = CallStats.shared.snapshot
        if stats.calls > 0 {
            menu.addItem(
                withTitle: "\(stats.calls) tool calls · \(stats.errors) errors · last: \(stats.lastTool ?? "?")",
                action: nil, keyEquivalent: "")
        }

        menu.addItem(.separator)
        let quit = menu.addItem(withTitle: "Quit appl-daemon", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
    }

    @objc private func showPermissionsAction() { showPermissions() }

    @objc private func copyURL() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(endpoint, forType: .string)
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }
}

// MARK: - Permissions window

@MainActor
final class PermissionsWindowController: NSObject {
    private let window: NSWindow
    private var rows: [String: (icon: NSImageView, status: NSTextField)] = [:]
    private var checkButton: NSButton?
    private var checking = false

    enum RowState {
        case unknown
        case checking
        case granted
        case pendingPrompt
        case denied(String)
    }

    override init() {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 380),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered, defer: false)
        window.title = "appl-daemon — Permissions"
        window.isReleasedWhenClosed = false

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 16, right: 20)

        let blurb = NSTextField(wrappingLabelWithString:
            "appl-daemon needs macOS Automation permission for each app. Click Check Permissions and approve each prompt that appears (some apps may launch briefly). Denied apps can be enabled later in System Settings → Privacy & Security → Automation.")
        stack.addView(blurb, in: .leading)

        for app in permissionApps {
            let icon = NSImageView(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
            icon.imageScaling = .scaleProportionallyUpOrDown
            let name = NSTextField(labelWithString: app)
            name.font = .systemFont(ofSize: 13, weight: .semibold)
            let status = NSTextField(labelWithString: "not checked")
            status.textColor = .secondaryLabelColor
            let row = NSStackView(views: [icon, name, status])
            row.orientation = .horizontal
            row.spacing = 8
            rows[app] = (icon, status)
            setRow(app, .unknown)
            stack.addView(row, in: .leading)
        }

        let buttons = NSStackView()
        buttons.orientation = .horizontal
        buttons.spacing = 12
        let check = NSButton(title: "Check Permissions", target: nil, action: #selector(checkAllAction))
        check.bezelStyle = .rounded
        checkButton = check
        let close = NSButton(title: "Done", target: nil, action: #selector(closeAction))
        close.bezelStyle = .rounded
        buttons.addView(check, in: .leading)
        buttons.addView(close, in: .leading)
        stack.addView(buttons, in: .leading)

        window.contentView = stack
        window.center()
        check.target = self
        close.target = self
        super.init()
        for app in permissionApps {
            if UserDefaults.standard.bool(forKey: permKey(app)) {
                setRow(app, .granted)
            }
        }
    }

    func show() {
        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    @objc private func closeAction() {
        window.orderOut(nil)
    }

    @objc private func checkAllAction() {
        checkAll()
    }

    func checkAll() {
        guard !checking else { return }
        checking = true
        checkButton?.isEnabled = false
        nonisolated(unsafe) let me = self
        Task.detached {
            for app in permissionApps {
                await MainActor.run { me.setRow(app, .checking) }
                do {
                    try probeApp(app)
                    UserDefaults.standard.set(true, forKey: permKey(app))
                    await MainActor.run { me.setRow(app, .granted) }
                } catch let error as JxaError {
                    if case .timedOut = error {
                        await MainActor.run { me.setRow(app, .pendingPrompt) }
                    } else {
                        UserDefaults.standard.set(false, forKey: permKey(app))
                        await MainActor.run { me.setRow(app, .denied(error.description)) }
                    }
                } catch {
                    UserDefaults.standard.set(false, forKey: permKey(app))
                    await MainActor.run { me.setRow(app, .denied("\(error)")) }
                }
            }
            await MainActor.run {
                me.checking = false
                me.checkButton?.isEnabled = true
            }
        }
    }

    private func setRow(_ app: String, _ rowState: RowState) {
        guard let row = rows[app] else { return }
        let symbol: String
        let tint: NSColor
        let text: String
        switch rowState {
        case .unknown:
            symbol = "questionmark.circle"; tint = .systemGray; text = "not checked"
        case .checking:
            symbol = "arrow.triangle.2.circlepath"; tint = .systemBlue; text = "checking…"
        case .granted:
            symbol = "checkmark.circle.fill"; tint = .systemGreen; text = "granted"
        case .pendingPrompt:
            symbol = "hourglass"; tint = .systemYellow; text = "prompt pending — check your screen and approve"
        case .denied(let message):
            symbol = "xmark.circle.fill"; tint = .systemRed
            text = String(message.prefix(90)).isEmpty
                ? "denied — enable in System Settings → Privacy & Security → Automation"
                : String(message.prefix(90))
        }
        row.icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: app)
        row.icon.contentTintColor = tint
        row.status.stringValue = text
        row.status.textColor = tint
    }
}

// MARK: - GUI entry point (called from main.swift; never returns)

@MainActor
func runGUI(host: String, port: Int, token: String?) async {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate(host: host, port: port, token: token)
    app.delegate = delegate
    app.run()
}
#endif
