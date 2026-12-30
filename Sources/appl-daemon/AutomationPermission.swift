#if canImport(AppKit)
import AppKit
import CoreServices

/// Asks macOS directly whether appl-daemon may control an app. Unlike running
/// a script against the app, which can succeed without any permission, this
/// returns the real Automation decision that macOS has recorded.
enum AutomationPermission {
    // Apple Event constants, written out so they don't depend on header imports.
    private static let typeBundleID: DescType = 0x6275_6E64  // 'bund'
    private static let wildcard: UInt32 = 0x2A2A_2A2A  // '****'
    private static let notRunning: OSStatus = -600  // procNotFound
    private static let denied: OSStatus = -1743  // errAEEventNotPermitted
    private static let needsConsent: OSStatus = -1744  // errAEEventWouldRequireUserConsent

    /// With `askUser`, macOS shows its prompt when no answer is recorded yet and
    /// waits for it. The app is launched in the background if it isn't running.
    /// Blocks until macOS answers, so call it off the main thread.
    static func check(_ app: Capability, askUser: Bool = true) -> PermissionState {
        guard let bundleID = app.bundleID else { return .failed("Not an app") }
        var status = determine(bundleID, askUser: askUser)
        if status == notRunning && askUser {
            launchInBackground(bundleID)
            for _ in 0..<20 where status == notRunning {
                Thread.sleep(forTimeInterval: 0.25)
                status = determine(bundleID, askUser: askUser)
            }
        }
        switch status {
        case noErr: return .granted
        case denied: return .denied
        case needsConsent: return .pendingPrompt
        case notRunning: return .failed("\(app.rawValue) is not running and could not be launched")
        default: return .failed("macOS returned error \(status)")
        }
    }

    private static func determine(_ bundleID: String, askUser: Bool) -> OSStatus {
        var target = AEDesc()
        let bytes = Array(bundleID.utf8)
        let created = bytes.withUnsafeBytes { buffer in
            AECreateDesc(typeBundleID, buffer.baseAddress, buffer.count, &target)
        }
        guard created == noErr else { return OSStatus(created) }
        defer { AEDisposeDesc(&target) }
        return AEDeterminePermissionToAutomateTarget(&target, wildcard, wildcard, askUser)
    }

    /// Starts the app hidden and without taking focus, so the check can run.
    private static func launchInBackground(_ bundleID: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-g", "-j", "-b", bundleID]
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            // Nothing else to do; the status check reports whether it worked.
        }
    }
}
#endif
