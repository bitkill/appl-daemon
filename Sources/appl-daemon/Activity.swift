// The Activity window: recent tool calls with filters. SwiftUI hosted in an
// NSWindow, like Settings.

#if canImport(AppKit)
import AppKit
import SwiftUI

// MARK: - Model

/// Mirrors the log on the main actor for SwiftUI.
@MainActor @Observable
final class ActivityModel {
    private(set) var entries: [ActivityEntry] = []
    @ObservationIgnored private let log: ActivityLog

    init(log: ActivityLog = .shared) {
        self.log = log
        log.observe { [weak self] in
            Task { @MainActor in self?.reload() }
        }
        reload()
    }

    func clear() { log.clear() }

    private func reload() { entries = log.snapshot }
}

// MARK: - Views

struct ActivityView: View {
    private enum StatusFilter: String, CaseIterable {
        case all = "All"
        case errors = "Errors"
        case rejected = "Rejected"

        func matches(_ entry: ActivityEntry) -> Bool {
            switch (self, entry.outcome) {
            case (.all, _), (.errors, .error), (.rejected, .rejected): true
            default: false
            }
        }
    }

    let model: ActivityModel
    @State private var status = StatusFilter.all
    @State private var capability: Capability?

    var body: some View {
        let shown = model.entries.filter {
            status.matches($0) && (capability == nil || $0.capability == capability)
        }
        VStack(spacing: 0) {
            filterBar
            Divider()
            content(shown)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer(shown: shown.count)
        }
        .frame(minWidth: 480, minHeight: 320)
    }

    private var filterBar: some View {
        HStack(spacing: 12) {
            Picker("Status", selection: $status) {
                ForEach(StatusFilter.allCases, id: \.self) { Text($0.rawValue) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Picker("Capability", selection: $capability) {
                Text("All Capabilities").tag(Capability?.none)
                Divider()
                ForEach(Capability.allCases, id: \.self) { Text($0.rawValue).tag(Capability?.some($0)) }
            }
            .labelsHidden()
            .fixedSize()
            Spacer()
            Button("Clear", action: model.clear)
                .disabled(model.entries.isEmpty)
                .help("Remove all entries")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private func content(_ shown: [ActivityEntry]) -> some View {
        if model.entries.isEmpty {
            ContentUnavailableView(
                "No Activity Yet", systemImage: "list.bullet.rectangle",
                description: Text("Tool calls from MCP clients appear here."))
        } else if shown.isEmpty {
            ContentUnavailableView {
                Label("No Matching Activity", systemImage: "line.3.horizontal.decrease.circle")
            } actions: {
                Button("Show All") {
                    status = .all
                    capability = nil
                }
            }
        } else {
            TimelineView(.periodic(from: .now, by: 10)) { timeline in
                // Looks like a grouped Form, which is slow with this many
                // rows because it builds them all.
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(shown) { entry in
                            ActivityRow(entry: entry, now: timeline.date)
                                .padding(.vertical, 9)
                            if entry.id != shown.last?.id { Divider() }
                        }
                    }
                    .padding(.horizontal, 10)
                    .background(.quinary.opacity(0.5), in: .rect(cornerRadius: 6))
                    .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.quinary) }
                    .padding(20)
                }
            }
        }
    }

    private func footer(shown: Int) -> some View {
        HStack {
            Text("Argument values are never recorded. The log is cleared when the app quits.")
            Spacer()
            if !model.entries.isEmpty {
                Text(shown == model.entries.count ? "\(shown) shown" : "\(shown) of \(model.entries.count) shown")
                    .monospacedDigit()
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }
}

private struct ActivityRow: View {
    let entry: ActivityEntry
    let now: Date

    var body: some View {
        let (symbol, tint, status) = entry.appearance
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .help(status)
                .accessibilityLabel(status)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.tool)
                Text(subtitle)
                    .font(.callout).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.tail)
                if let message = entry.message {
                    Text(message)
                        .font(.callout).foregroundStyle(tint)
                        .lineLimit(2)
                        .help(message)
                }
            }
            Spacer(minLength: 12)
            VStack(alignment: .trailing, spacing: 2) {
                Text(relativeTime)
                    .help(entry.finished.formatted(date: .abbreviated, time: .standard))
                if let duration = entry.durationText {
                    Text(duration).monospacedDigit()
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            Button("Copy Details", systemImage: "doc.on.doc", action: copy)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Copy details")
        }
        .contextMenu { Button("Copy Details", action: copy) }
    }

    private var subtitle: String {
        let keys = entry.argumentKeys.joined(separator: ", ")
        return keys.isEmpty ? entry.capability.rawValue : "\(entry.capability.rawValue) · \(keys)"
    }

    private var relativeTime: String {
        // `now` can be a few seconds old, so a new entry may be ahead of it.
        guard now.timeIntervalSince(entry.finished) >= 10 else { return "Just now" }
        return Self.formatter.localizedString(for: entry.finished, relativeTo: now)
    }

    private static let formatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }()

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(entry.details, forType: .string)
    }
}

extension ActivityEntry {
    fileprivate var appearance: (symbol: String, tint: Color, status: String) {
        switch outcome {
        case .success: ("checkmark.circle.fill", .green, "Succeeded")
        case .error: ("xmark.circle.fill", .red, "Error")
        case .rejected: ("minus.circle.fill", .orange, "Rejected")
        }
    }

    /// Nil for a rejected call, since nothing ran.
    fileprivate var durationText: String? {
        if case .rejected = outcome { return nil }
        if duration < .seconds(1) {
            return duration.formatted(.units(allowed: [.milliseconds], width: .narrow))
        }
        return duration.formatted(.units(
            allowed: [.minutes, .seconds], width: .narrow, fractionalPart: .show(length: 1)))
    }

    /// Plain text for the Copy action.
    var details: String {
        var lines = [
            "Tool: \(tool)",
            "Capability: \(capability.rawValue)",
            "Status: \(appearance.status)",
            "Finished: \(finished.ISO8601Format())",
        ]
        if let durationText { lines.append("Duration: \(durationText)") }
        lines.append("Arguments (names only): \(argumentKeys.isEmpty ? "none" : argumentKeys.joined(separator: ", "))")
        if let message { lines.append("Message: \(message)") }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Window

@MainActor
final class ActivityWindowController {
    private let window: NSWindow

    init() {
        window = NSWindow(contentViewController: NSHostingController(rootView: ActivityView(model: ActivityModel())))
        window.title = "Activity"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 600, height: 520))
        window.center()
    }

    func show() {
        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}
#endif
