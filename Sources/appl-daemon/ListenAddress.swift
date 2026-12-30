import Foundation
import NIOCore

// MARK: - Listening address

/// The address the server binds: loopback for this Mac only, or all
/// interfaces so devices on the local network can connect.
struct ListenAddress: Equatable, Sendable {
    /// Where the address came from. Settings can only change `.setting`.
    enum Source: Equatable, Sendable {
        case flag
        case environment
        case dotEnv
        case setting
    }

    let host: String
    let source: Source

    static let storageKey = "server.allowNetwork"

    /// The "Allow other devices on the network" switch. Off unless switched on.
    static var isNetworkAllowed: Bool {
        get { appPreferences.bool(forKey: storageKey) }
        set { appPreferences.set(newValue, forKey: storageKey) }
    }

    /// First non-empty source wins: --host, then APPL_HOST in the
    /// environment, then .env, then the switch in Settings.
    static func resolve(flag: String?) -> ListenAddress {
        let overrides: [(String?, Source)] = [
            (flag, .flag),
            (ProcessInfo.processInfo.environment["APPL_HOST"], .environment),
            (dotEnvValue("APPL_HOST"), .dotEnv),
        ]
        for (host, source) in overrides {
            if let host, !host.isEmpty { return ListenAddress(host: host, source: source) }
        }
        return setting(networkAllowed: isNetworkAllowed)
    }

    /// The address for a position of the switch.
    static func setting(networkAllowed: Bool) -> ListenAddress {
        ListenAddress(host: networkAllowed ? "0.0.0.0" : "127.0.0.1", source: .setting)
    }

    var isLoopback: Bool { Self.isLoopback(host) }

    static func isLoopback(_ host: String) -> Bool {
        host == "localhost" || host == "::1" || host.hasPrefix("127.")
    }
}

// MARK: - Open connections

/// The open connections from other devices. Closing the listening channel
/// leaves accepted connections open, so they have to be closed separately
/// when the server stops serving the network.
final class NetworkConnections: @unchecked Sendable {
    private let lock = NSLock()
    private var channels: [ObjectIdentifier: Channel] = [:]
    private var isClosed = false

    /// Tracks a new connection, unless it comes from this Mac.
    func add(_ channel: Channel) {
        if let address = channel.remoteAddress?.ipAddress, ListenAddress.isLoopback(address) { return }
        let id = ObjectIdentifier(channel)
        let isLate = lock.withLock {
            if !isClosed { channels[id] = channel }
            return isClosed
        }
        // Accepted just before the listening channel closed.
        if isLate {
            channel.close(promise: nil)
            return
        }
        channel.closeFuture.whenComplete { _ in
            self.lock.withLock { self.channels[id] = nil }
        }
    }

    /// Closes every tracked connection, and any that is added later.
    func closeAll() {
        let open = lock.withLock {
            isClosed = true
            return Array(channels.values)
        }
        for channel in open { channel.close(promise: nil) }
    }
}
