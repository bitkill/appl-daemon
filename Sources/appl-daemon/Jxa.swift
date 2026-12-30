import Foundation
import MCP

// MARK: - osascript bridge
//
// Every tool runs one JXA script:  osascript -l JavaScript <script> -- <json>
// The script receives its arguments as JSON in argv[0], must define
// `main(a)`, and returns either a JS object (stringified by the trampoline)
// or a string.

enum JxaError: LocalizedError, CustomStringConvertible {
    case failed(String)
    case timedOut

    var description: String {
        switch self {
        case .failed(let m): return m
        case .timedOut: return "osascript timed out (the target app may be showing a permission prompt — check System Settings → Privacy & Security → Automation)"
        }
    }

    var errorDescription: String? { description }
}

/// Shared helpers injected into every JXA script.
let jxaPrelude = """
function parseArgs(argv) { return JSON.parse(argv[0] || '{}'); }
function esc(s) { return String(s == null ? '' : s).replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;'); }
function textToHtml(s) { return String(s == null ? '' : s).split(/\\n\\n+/).map(function(p){return '<div>'+esc(p).replace(/\\n/g,'<br>')+'</div>';}).join(''); }
function iso(d) { return (d && d.toISOString) ? d.toISOString() : (d || null); }
function err(m) { throw new Error(m); }
"""

/// Trampoline appended after a script's `main`.
let jxaTrampoline = """
function run(argv) {
    const r = main(parseArgs(argv));
    return (typeof r === 'string') ? r : JSON.stringify(r);
}
"""

/// Runs a JXA script body (defining `main(a)`) with JSON args; returns stdout.
func runJXA(body: String, _ args: [String: Any], timeout: TimeInterval = 120) throws -> String {
    let script = jxaPrelude + "\n" + body + "\n" + jxaTrampoline
    let data = (try? JSONSerialization.data(withJSONObject: args)) ?? Data("{}".utf8)
    let json = String(data: data, encoding: .utf8) ?? "{}"

    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = ["-l", "JavaScript", "-e", script, "--", json]
    let out = Pipe()
    let errPipe = Pipe()
    p.standardOutput = out
    p.standardError = errPipe

    do {
        try p.run()
    } catch {
        throw JxaError.failed("could not launch /usr/bin/osascript (this daemon must run on macOS): \(error)")
    }

    // Long enough to ride out app launches / permission-prompt stalls, short
    // enough that a wedged script doesn't hang the tool call forever.
    let deadline = Date().addingTimeInterval(timeout)
    while p.isRunning && Date() < deadline {
        usleep(200_000)
    }
    if p.isRunning {
        p.terminate()
        usleep(500_000)
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        throw JxaError.timedOut
    }

    let stdout = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    let stderr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    if p.terminationStatus != 0 {
        throw JxaError.failed(stderr.isEmpty ? stdout : stderr)
    }
    return stdout.trimmingCharacters(in: .whitespacesAndNewlines)
}

// MARK: - Value plumbing

/// Tool-call counters shown in the menu bar UI.
final class CallStats: @unchecked Sendable {
    static let shared = CallStats()
    private let lock = NSLock()
    private var calls = 0
    private var errors = 0
    private var lastTool: String?

    func recordCall(_ tool: String) {
        lock.lock(); defer { lock.unlock() }
        calls += 1
        lastTool = tool
    }

    func recordError() {
        lock.lock(); defer { lock.unlock() }
        errors += 1
    }

    var snapshot: (calls: Int, errors: Int, lastTool: String?) {
        lock.lock(); defer { lock.unlock() }
        return (calls, errors, lastTool)
    }
}

func valueToAny(_ v: Value) -> Any {
    switch v {
    case .string(let s): return s
    case .int(let i): return i
    case .double(let d): return d
    case .bool(let b): return b
    case .null: return NSNull()
    case .array(let a): return a.map(valueToAny)
    case .object(let o): return o.mapValues(valueToAny)
    }
}
