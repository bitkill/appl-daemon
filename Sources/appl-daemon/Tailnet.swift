// Runs the tailnet helper, which joins the user's tailnet as its own device
// and forwards HTTPS requests to this server. The helper's protocol is
// described in tailnet-helper/main.go.

#if canImport(AppKit)
import Foundation
import Observation

enum TailnetState: Equatable, Sendable {
    case off
    case starting
    case needsLogin(url: URL)
    case needsApproval
    case connected(url: String)
    case stopping
    case failed(String)
}

/// Starts and stops the helper. It is never restarted on its own: after a
/// failure it stays stopped until the user asks again.
@MainActor @Observable
final class Tailnet {
    static let storageKey = "tailnet.enabled"
    static let hostname = "appl-daemon"

    private(set) var isOn = false
    private(set) var state: TailnetState = .off

    @ObservationIgnored private let port: Int
    @ObservationIgnored private let helper: URL
    @ObservationIgnored private let directory: URL
    @ObservationIgnored private var process: Process?
    /// The helper runs until this closes, so it also stops if the app crashes.
    @ObservationIgnored private var input: Pipe?
    @ObservationIgnored private var startsAfterExit = false

    /// The switch in Settings. Off unless switched on.
    static var isSwitchedOn: Bool {
        get { appPreferences.bool(forKey: storageKey) }
        set { appPreferences.set(newValue, forKey: storageKey) }
    }

    init(
        port: Int,
        helper: URL = (Bundle.main.executableURL ?? Bundle.main.bundleURL)
            .deletingLastPathComponent().appending(path: "tailnet-helper"),
        directory: URL = .applicationSupportDirectory.appending(path: "appl-daemon")
    ) {
        self.port = port
        self.helper = helper
        self.directory = directory
    }

    /// Shows the switch as on while the caller checks the server.
    func prepare() {
        isOn = true
        state = .starting
    }

    /// Starts the helper, or starts it again after a failure.
    func start() {
        prepare()
        // Two helpers cannot share the device's state, so the old one exits first.
        if process != nil {
            startsAfterExit = true
            stopHelper()
            return
        }
        do {
            try launch()
        } catch {
            process = nil
            input = nil
            state = .failed("Could not start the tailnet helper: \(error.localizedDescription)")
        }
    }

    /// Stops the helper. The device stays logged in for the next start.
    func stop() {
        isOn = false
        startsAfterExit = false
        state = process == nil ? .off : .stopping
        stopHelper()
    }

    /// Reports a problem found before the helper could start.
    func fail(_ message: String) {
        state = .failed(message)
    }

    private func launch() throws {
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            state = .failed("The tailnet helper is missing. Build the app with make-app.sh.")
            return
        }
        let stateDirectory = directory.appending(path: "tailnet")
        try FileManager.default.createDirectory(
            at: stateDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Starts a new log each time. stdout is not logged: it has login URLs.
        let log = directory.appending(path: "tailnet.log")
        guard FileManager.default.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600])
        else { throw CocoaError(.fileWriteUnknown) }

        let process = Process()
        process.executableURL = helper
        process.arguments = [
            "-port", String(port), "-state-dir", stateDirectory.path, "-hostname", Self.hostname,
        ]
        // Leaves out the app's variables: APPL_TOKEN is not the helper's
        // business, and TS_* ones would change how it logs in.
        process.environment = ProcessInfo.processInfo.environment.filter {
            ["HOME", "PATH", "TMPDIR", "USER"].contains($0.key)
        }
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = try FileHandle(forWritingTo: log)

        let (chunks, chunksContinuation) = AsyncStream<Data>.makeStream()
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                chunksContinuation.finish()
            } else {
                chunksContinuation.yield(data)
            }
        }
        let (exits, exitsContinuation) = AsyncStream<Int32>.makeStream()
        process.terminationHandler = {
            exitsContinuation.yield($0.terminationStatus)
            exitsContinuation.finish()
        }
        do {
            try process.run()
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            throw error
        }
        self.process = process
        self.input = input

        Task {
            var buffer = Data()
            for await chunk in chunks {
                buffer.append(chunk)
                while let end = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                    handle(line: Data(buffer[..<end]))
                    buffer = Data(buffer[buffer.index(after: end)...])
                }
            }
            for await status in exits { helperExited(status: status) }
        }
    }

    private struct Event: Decodable {
        let state: String
        let url: String?
        let message: String?
    }

    private func handle(line: Data) {
        // Ignores what a helper that is being stopped still says.
        guard isOn, !startsAfterExit, let event = try? JSONDecoder().decode(Event.self, from: line) else { return }
        switch event.state {
        case "starting":
            state = .starting
        case "needsLogin":
            // Opened in the browser on click, so only a web page will do.
            if let url = event.url.flatMap(URL.init(string:)), url.scheme == "https" { state = .needsLogin(url: url) }
        case "needsApproval":
            state = .needsApproval
        case "connected":
            if let url = event.url { state = .connected(url: url) }
        case "error":
            state = .failed(event.message ?? "Unknown error")
        default:
            break
        }
    }

    private func helperExited(status: Int32) {
        process = nil
        input = nil
        if startsAfterExit {
            startsAfterExit = false
            start()
        } else if !isOn {
            state = .off
        } else if case .failed = state {
            // Keeps the helper's own message.
        } else {
            state = .failed("The tailnet helper stopped unexpectedly (status \(status)). See tailnet.log in \(directory.path).")
        }
    }

    private func stopHelper() {
        guard let process else { return }
        try? input?.fileHandleForWriting.close()
        input = nil
        // The helper gives itself about 4 seconds to close.
        Task {
            try? await Task.sleep(for: .seconds(8))
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }
}
#endif
