// Menu bar UI for appl-daemon on macOS: status icon and menu with live
// server state, call stats and ways into Settings (Settings.swift) and
// Activity (Activity.swift). First
// launch triggers the macOS Automation prompt for each Apple app.
//
// Excluded on non-Apple platforms; the daemon runs headless there.

#if canImport(AppKit)
import AppKit
import MCP
import NIOCore

// MARK: - Shared server handle

/// Keeps the NIO channel alive for the lifetime of the process (GUI mode).
final class ChannelBox: @unchecked Sendable {
    static let shared = ChannelBox()
    var channel: Channel?
}

// MARK: - Permissions model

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

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model: AppModel
    private let router = Router()
    private var statusItem: NSStatusItem?
    private var settingsWindow: SettingsWindowController?
    private var activityWindow: ActivityWindowController?
    private let host: String
    private let port: Int
    private let token: String?

    init(host: String, port: Int, token: String?) {
        self.host = host
        self.port = port
        self.token = token
        model = AppModel(host: host, port: port, token: token)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Foundation.Notification) {
        let menu = NSMenu()
        menu.delegate = self
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.menu = menu
        statusItem = item
        refresh()

        let router = self.router
        model.onCapabilitiesChanged = {
            Task { await router.notifyToolsChanged() }
        }

        Task {
            do {
                let (channel, url) = try await startHTTPServer(
                    host: host, port: port, token: token, router: router)
                ChannelBox.shared.channel = channel
                model.server = .running(url: url)
            } catch {
                model.server = .failed("\(error)")
            }
            refresh()
            await model.checkLocalNetwork()
        }

        // Probe each app that is on but not yet allowed (this triggers the
        // macOS prompts), then open Settings if any is still missing.
        Task {
            await model.check(model.enabledApps.filter { model.permissions[$0] != .granted })
            if model.grantedApps.count < model.enabledApps.count { showSettings() }
        }
    }

    @objc private func showSettings() {
        let controller = settingsWindow ?? SettingsWindowController(model: model)
        settingsWindow = controller
        controller.show()
        Task { await model.checkLocalNetwork() }
    }

    @objc private func showActivity() {
        let controller = activityWindow ?? ActivityWindowController()
        activityWindow = controller
        controller.show()
    }

    /// Updates the icon and menu to match the current state.
    private func refresh() {
        refreshIcon()
        if let menu = statusItem?.menu { rebuildMenu(menu) }
    }

    private func refreshIcon() {
        guard let button = statusItem?.button else { return }
        switch model.server {
        case .starting, .running:
            button.image = Self.markImage
        case .failed:
            button.image = NSImage(
                systemSymbolName: "exclamationmark.triangle.fill",
                accessibilityDescription: "appl-daemon: server failed")
        }
        if case .starting = model.server {
            button.appearsDisabled = true
        } else {
            button.appearsDisabled = false
        }
    }

    private static let markImage: NSImage = {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            Mark.draw(in: rect, color: .black, context: context)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "appl-daemon"
        return image
    }()
}

extension AppDelegate: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildMenu(menu)
    }

    private func rebuildMenu(_ menu: NSMenu) {
        menu.removeAllItems()

        let access = token == nil ? "No token, this Mac only" : "Bearer token required"
        switch model.server {
        case .starting:
            addInfo(to: menu, "Starting…", symbol: "circle.dotted", tint: .systemGray)
        case .running:
            addInfo(to: menu, "Server Running", subtitle: access, symbol: "circle.fill", tint: .systemGreen)
            let copy = addAction(to: menu, "Copy Endpoint", #selector(copyEndpoint), key: "c")
            copy.subtitle = model.endpoint
        case .failed(let message):
            addInfo(
                to: menu, "Server Failed", subtitle: String(message.prefix(80)),
                symbol: "circle.fill", tint: .systemRed)
        }

        let stats = CallStats.shared.snapshot
        if stats.calls > 0 {
            let calls = stats.calls == 1 ? "1 tool call" : "\(stats.calls) tool calls"
            let errors = stats.errors == 1 ? "1 error" : "\(stats.errors) errors"
            addInfo(to: menu, "\(calls), \(errors)", subtitle: stats.lastTool.map { "Last: \($0)" })
        }

        menu.addItem(.separator())
        let enabled = model.enabledApps.count
        let apps = addAction(to: menu, "Apps On", #selector(showSettings))
        apps.badge = NSMenuItemBadge(string: "\(enabled) of \(Capability.apps.count)")
        let permissions = addAction(to: menu, "Permissions Allowed", #selector(showSettings))
        permissions.badge = NSMenuItemBadge(string: "\(model.grantedApps.count) of \(enabled)")
        addAction(to: menu, "Activity…", #selector(showActivity))
        addAction(to: menu, "Settings…", #selector(showSettings), key: ",")

        menu.addItem(.separator())
        addAction(to: menu, "Quit appl-daemon", #selector(quit), key: "q")
    }

    /// Adds a non-clickable line, with a colored status symbol if given.
    private func addInfo(
        to menu: NSMenu, _ title: String, subtitle: String? = nil, symbol: String? = nil, tint: NSColor = .labelColor
    ) {
        let item = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
        item.subtitle = subtitle
        if let symbol {
            let configuration = NSImage.SymbolConfiguration(pointSize: 9, weight: .regular)
                .applying(.init(paletteColors: [tint]))
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(configuration)
        }
    }

    @discardableResult
    private func addAction(to menu: NSMenu, _ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    @objc private func copyEndpoint() { model.copyEndpoint() }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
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
