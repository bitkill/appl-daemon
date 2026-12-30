import Foundation
import MCP

// MARK: - Entries

/// One tool call, as shown in the Activity window. Holds argument names only:
/// values can be message text, note contents or other personal data.
struct ActivityEntry: Identifiable, Sendable {
    enum Outcome: Equatable, Sendable {
        case success
        case error(String)
        /// The capability was off, so nothing ran.
        case rejected(String)
    }

    let id = UUID()
    let finished: Date
    let tool: String
    let capability: Capability
    let argumentKeys: [String]
    let outcome: Outcome
    let duration: Duration

    var message: String? {
        switch outcome {
        case .success: nil
        case .error(let message), .rejected(let message): message
        }
    }
}

// MARK: - Log

/// The most recent tool calls, in memory only. Safe to use from any thread.
final class ActivityLog: @unchecked Sendable {
    static let shared = ActivityLog()
    static let capacity = 500

    private let lock = NSLock()
    private var entries: [ActivityEntry] = []
    private var onChange: (@Sendable () -> Void)?

    /// Newest first.
    var snapshot: [ActivityEntry] {
        lock.withLock { entries.reversed() }
    }

    func record(_ entry: ActivityEntry) {
        change {
            entries.append(entry)
            if entries.count > Self.capacity {
                entries.removeFirst(entries.count - Self.capacity)
            }
        }
    }

    func clear() {
        change { entries.removeAll() }
    }

    /// Sets the one observer, called on the thread that made the change.
    func observe(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { onChange = handler }
    }

    private func change(_ body: () -> Void) {
        let handler = lock.withLock {
            body()
            return onChange
        }
        handler?()
    }
}

// MARK: - Recording a call

/// Times one tool call and records it when it ends.
struct ActivityRecorder {
    private let tool: AppleTool
    private let arguments: [String: Value]
    private let start = ContinuousClock.now

    init(tool: AppleTool, arguments: [String: Value]) {
        self.tool = tool
        self.arguments = arguments
    }

    func succeeded() { record(.success) }
    func rejected(_ message: String) { record(.rejected(message)) }

    func failed(_ message: String) {
        record(.error(tool.capability == .scripting
            ? Self.scriptFailure(message)
            : Self.redact(message, arguments: arguments)))
    }

    private func record(_ outcome: ActivityEntry.Outcome) {
        ActivityLog.shared.record(ActivityEntry(
            finished: Date(), tool: tool.tool.name, capability: tool.capability,
            argumentKeys: Self.keys(of: arguments, tool: tool.tool), outcome: outcome,
            duration: start.duration(to: .now)))
    }

    /// Argument names the tool declares. Any other name is the client's own
    /// text, so it is only counted.
    static func keys(of arguments: [String: Value], tool: Tool) -> [String] {
        let declared = tool.inputSchema.objectValue?["properties"]?.objectValue ?? [:]
        let known = arguments.keys.filter { declared[$0] != nil }.sorted()
        let unknown = arguments.count - known.count
        return unknown == 0 ? known : known + ["\(unknown) unrecognized"]
    }

    /// Removes argument values from an error. The scripts echo them, as in
    /// "No note matching: <text>", and an app could too.
    static func redact(_ message: String, arguments: [String: Value]) -> String {
        var text = message
        let code = errorCode(in: message)
        for marker in [" named: ", " matching: ", " with id "] {
            if let range = text.range(of: marker) {
                text = text[..<range.upperBound] + "[hidden]" + (code.map { " (\($0))" } ?? "")
                break
            }
        }
        // Longest first, so a value inside another one leaves no remainder.
        for value in arguments.values.flatMap(leaves).sorted(by: { $0.count > $1.count }) {
            let pattern = "(?<![\\p{L}\\p{N}])\(NSRegularExpression.escapedPattern(for: value))(?![\\p{L}\\p{N}])"
            text = text.replacingOccurrences(of: pattern, with: "[hidden]", options: .regularExpression)
        }
        text = text.replacingOccurrences(
            of: "^execution error: (Error: )*", with: "", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A custom script's error can hold anything the script read, so only its
    /// kind and code are kept.
    static func scriptFailure(_ message: String) -> String {
        if message == JxaError.timedOut.description { return message }
        let kind = message.range(
            of: "\\b(Syntax|Type|Reference|Range)Error(?=:)", options: .regularExpression
        ).map { String(message[$0]) }
        let detail = [kind, errorCode(in: message)].compactMap { $0 }.joined(separator: ", ")
        return "The script failed" + (detail.isEmpty ? "" : " (\(detail))") + ". Its message is not recorded."
    }

    /// The Apple event error code osascript puts last, as in "… (-1743)".
    private static func errorCode(in message: String) -> String? {
        message.range(of: "(?<=\\()-\\d+(?=\\)\\s*$)", options: .regularExpression).map { String(message[$0]) }
    }

    private static func leaves(_ value: Value) -> [String] {
        switch value {
        case .string(let text):
            // osascript trims line ends, so match without them.
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? [] : [trimmed]
        case .int(let number): return [String(number)]
        case .double(let number): return [String(number)]
        case .array(let items): return items.flatMap(leaves)
        case .object(let items): return items.values.flatMap(leaves)
        case .bool, .null: return []
        }
    }
}
