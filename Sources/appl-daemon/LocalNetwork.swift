// Checks whether other devices on the local network can reach the server.

#if canImport(AppKit)
import Foundation
import NIOCore
import NIOPosix

enum LocalNetworkState: Equatable, Sendable {
    case unknown
    case checking
    /// Listening on loopback, so no other device can connect.
    case thisMacOnly
    case noNetwork
    case notAnswering(address: String)
    case blockedByFirewall
    /// Answering on `urls`. `firewallUnsure` means the firewall is on and has
    /// no rule for this app, so macOS may still ask or block.
    case serving(urls: [String], firewallUnsure: Bool)
}

enum LocalNetwork {
    /// This Mac cannot see its own traffic as another device would, so this
    /// checks each part: the listening address, a connection to it, and the
    /// firewall. A router can still keep devices apart.
    static func check(host: String, port: Int) async -> LocalNetworkState {
        if ListenAddress.isLoopback(host) { return .thisMacOnly }
        let addresses = isWildcard(host) ? lanAddresses() : [host]
        guard !addresses.isEmpty else { return .noNetwork }

        var answering: [String] = []
        for address in addresses where await canConnect(to: address, port: port) {
            answering.append(address)
        }
        guard !answering.isEmpty else { return .notAnswering(address: addresses[0]) }

        let firewall = await Task.detached { firewallVerdict() }.value
        if firewall == .blocked { return .blockedByFirewall }
        return .serving(
            urls: answering.map { url(host: $0, port: port) },
            firewallUnsure: firewall == .unsure)
    }

    /// The URL clients should use: this Mac's network address when the server
    /// listens on all interfaces, if it has one.
    static func endpoint(host: String, port: Int) -> String {
        url(host: isWildcard(host) ? lanAddresses().first ?? host : host, port: port)
    }

    private static func isWildcard(_ host: String) -> Bool {
        ["0.0.0.0", "::", "*"].contains(host)
    }

    private static func url(host: String, port: Int) -> String {
        "http://\(host.contains(":") ? "[\(host)]" : host):\(port)/mcp"
    }

    /// IPv4 addresses of active Wi-Fi and Ethernet interfaces. VPN tunnels
    /// are point-to-point, so they are left out.
    static func lanAddresses() -> [String] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        var result: [String] = []
        for item in sequence(first: first, next: { $0?.pointee.ifa_next }) {
            guard let interface = item?.pointee, let address = interface.ifa_addr,
                address.pointee.sa_family == UInt8(AF_INET)
            else { continue }
            let flags = Int32(bitPattern: interface.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0,
                flags & IFF_BROADCAST != 0, flags & IFF_LOOPBACK == 0
            else { continue }
            var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(
                address, socklen_t(address.pointee.sa_len), &name, socklen_t(name.count),
                nil, 0, NI_NUMERICHOST) == 0
            else { continue }
            let text = name.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            // 169.254.x.x is self-assigned: no router gave out an address.
            if !text.hasPrefix("169.254.") { result.append(text) }
        }
        return result
    }

    static func canConnect(to address: String, port: Int) async -> Bool {
        do {
            let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .connectTimeout(.seconds(3))
                .connect(host: address, port: port).get()
            try? await channel.close().get()
            return true
        } catch {
            return false
        }
    }

    // MARK: Firewall

    enum FirewallVerdict { case open, blocked, unsure }

    static func firewallVerdict() -> FirewallVerdict {
        guard let state = firewallTool("--getglobalstate") else { return .unsure }
        if state.contains("State = 0") { return .open }
        if state.contains("State = 2") || firewallTool("--getblockall")?.contains("set to enabled") == true {
            return .blocked
        }
        // The rule can be on the bundle or on the binary inside it. The tool
        // says "permitted" for an app without a rule, so also look for one.
        let paths = [Bundle.main.bundlePath, Bundle.main.executablePath].compactMap { $0 }
        if paths.contains(where: { firewallTool("--getappblocked", $0)?.contains("is blocked") == true }) {
            return .blocked
        }
        let rules = (firewallTool("--listapps") ?? "").components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let hasRule = paths.contains { path in rules.contains { $0.hasSuffix(" : \(path)") } }
        return hasRule ? .open : .unsure
    }

    /// Runs a read-only query; needs no administrator rights.
    private static func firewallTool(_ arguments: String...) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/libexec/ApplicationFirewall/socketfilterfw")
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(data: data, encoding: .utf8)
    }
}
#endif
