// appl-daemon: an MCP server exposing Apple Reminders, Notes, Calendar,
// Messages and Mail (via JXA) over HTTP. Build and run on macOS.
//
// Based on the routing pattern from the swift-sdk http-server example.

import Foundation
import MCP
@preconcurrency import NIOCore
@preconcurrency import NIOHTTP1
@preconcurrency import NIOPosix

let serverName = "com.rui.appl-daemon"
let serverVersion = "1.0.0"

// MARK: - Server construction

func makeServer() async -> Server {
    let server = Server(name: serverName, version: serverVersion)
    await registerAppleTools(server)
    return server
}

// MARK: - Routing (both protocol eras on one endpoint)

actor Router {
    private struct Session {
        let server: Server
        let transport: StatefulHTTPServerTransport
        var lastUsed = Date()
        var inFlight = 0
    }

    static let maxSessions = 100
    static let idleTimeout: TimeInterval = 600

    private let stateless: StatelessHTTPServerTransport
    private var statelessServer: Server?
    private var sessions: [String: Session] = [:]
    private var pendingSessions = 0

    init() {
        stateless = StatelessHTTPServerTransport(
            validators: [
                AcceptHeaderValidator(mode: .requiresJSON),
                ContentTypeValidator(),
                ProtocolVersionValidator(),
            ])
    }

    /// Starts the shared stateless server and the idle-session reaper. Does
    /// nothing if already started, so the listening address can change.
    func start() async throws {
        guard statelessServer == nil else { return }
        let server = await makeServer()
        try await server.start(transport: stateless)
        statelessServer = server
        Task { await reapIdleSessions() }
    }

    /// Tells connected clients to re-fetch the tool list (best effort).
    func notifyToolsChanged() async {
        let servers = [statelessServer].compactMap { $0 } + sessions.values.map(\.server)
        for server in servers {
            try? await server.notify(ToolListChangedNotification.message())
        }
    }

    func handle(_ request: HTTPRequest) async -> HTTPResponse {
        // Stateless revision: no session, one shared server.
        if request.statelessProtocolVersion != nil {
            return await stateless.handleRequest(request)
        }
        // Handshake era: route by session.
        if let id = request.value(forHeader: HTTPHeaderName.sessionID) {
            guard let session = sessions[id] else {
                return .error(statusCode: 404, .invalidRequest("Session not found"))
            }
            sessions[id]?.lastUsed = Date()
            sessions[id]?.inFlight += 1
            let response = await session.transport.handleRequest(request)
            if request.method == "DELETE", response.statusCode == 200 {
                await close(id)
                return response
            }
            return tracked(response) { await self.finished(id) }
        }
        // No session: only a POST `initialize` creates one.
        guard request.method == "POST", Self.isInitialize(request.body) else {
            return .error(statusCode: 400, .invalidRequest("Missing Mcp-Session-Id; send initialize first"))
        }
        guard sessions.count + pendingSessions < Self.maxSessions else {
            return .error(statusCode: 503, .internalError("Too many sessions"))
        }
        pendingSessions += 1
        defer { pendingSessions -= 1 }
        let transport = StatefulHTTPServerTransport(
            validators: [
                AcceptHeaderValidator(mode: .requiresEventStream),
                ContentTypeValidator(),
                ProtocolVersionValidator(),
                SessionValidator(),
            ])
        let server = await makeServer()
        do {
            try await server.start(transport: transport)
        } catch {
            return .error(statusCode: 500, .internalError("\(error)"))
        }
        let response = await transport.handleRequest(request)
        if let id = response.headers[HTTPHeaderName.sessionID], case .stream = response.body {
            sessions[id] = Session(server: server, transport: transport, inFlight: 1)
            return tracked(response) { await self.finished(id) }
        }
        await server.stop()
        return response
    }

    private static func isInitialize(_ body: Data?) -> Bool {
        guard let body, let message = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return false
        }
        return message["method"] as? String == "initialize"
    }

    /// Calls `onEnd` when the response, or its SSE stream, ends.
    private nonisolated func tracked(
        _ response: HTTPResponse, onEnd: @escaping @Sendable () async -> Void
    ) -> HTTPResponse {
        guard case .stream(let events) = response.body else {
            Task { await onEnd() }
            return response
        }
        let (forwarded, continuation) = AsyncThrowingStream<Data, Swift.Error>.makeStream()
        let forwarding = Task {
            do {
                for try await chunk in events { continuation.yield(chunk) }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
            await onEnd()
        }
        continuation.onTermination = { _ in forwarding.cancel() }
        var copy = response
        copy.body = .stream(forwarded)
        return copy
    }

    private func finished(_ id: String) {
        sessions[id]?.inFlight -= 1
        sessions[id]?.lastUsed = Date()
    }

    private func close(_ id: String) async {
        await sessions.removeValue(forKey: id)?.server.stop()
    }

    private func reapIdleSessions() async {
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: .seconds(60))
            } catch {
                break
            }
            for id in Array(sessions.keys) {
                guard let session = sessions[id], session.inFlight == 0,
                    Date().timeIntervalSince(session.lastUsed) > Self.idleTimeout
                else { continue }
                await close(id)
            }
        }
    }
}

// MARK: - SwiftNIO adapter

final class HTTPHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    static let maxBodySize = 4 << 20

    private let router: Router
    private let token: String?
    private var head: HTTPRequestHead?
    private var body = ByteBuffer()
    private var bodyTooLarge = false
    private var task: Task<Void, Never>?

    init(router: Router, token: String?) {
        self.router = router
        self.token = token
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let requestHead):
            head = requestHead
            body.clear()
            bodyTooLarge = false
        case .body(var chunk):
            guard !bodyTooLarge else { return }
            guard body.readableBytes + chunk.readableBytes <= Self.maxBodySize else {
                bodyTooLarge = true
                body.clear()
                return
            }
            body.writeBuffer(&chunk)
        case .end:
            guard let head else { return }
            if bodyTooLarge {
                let response = HTTPResponse.error(statusCode: 413, .invalidRequest("Request body too large"))
                nonisolated(unsafe) let context = context
                task = Task {
                    await self.write(response, version: head.version, context: context)
                    context.eventLoop.execute { context.close(promise: nil) }
                }
                return
            }
            let request = makeRequest(head)
            nonisolated(unsafe) let context = context
            task = Task {
                var response: HTTPResponse
                if request.path == "/mcp" {
                    if let token = self.token {
                        let auth = request.value(forHeader: "Authorization") ?? ""
                        guard auth == "Bearer \(token)" else {
                            response = .error(statusCode: 401, .invalidRequest("Invalid or missing bearer token"))
                            await self.write(response, version: head.version, context: context)
                            return
                        }
                    }
                    response = await router.handle(request)
                } else {
                    response = .error(statusCode: 404, .invalidRequest("Not Found"))
                }
                await self.write(response, version: head.version, context: context)
            }
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        task?.cancel()
        context.fireChannelInactive()
    }

    private func makeRequest(_ head: HTTPRequestHead) -> HTTPRequest {
        let bytes = body.readableBytes > 0 ? body.getBytes(at: body.readerIndex, length: body.readableBytes) : nil
        let path = String(head.uri.split(separator: "?").first ?? "")
        return HTTPRequest(
            method: head.method.rawValue, headerFields: Array(head.headers), body: bytes.map { Data($0) },
            path: path)
    }

    private func write(_ response: HTTPResponse, version: HTTPVersion, context: ChannelHandlerContext) async {
        nonisolated(unsafe) let context = context
        let responseHead = HTTPResponseHead(
            version: version, status: HTTPResponseStatus(statusCode: response.statusCode),
            headers: HTTPHeaders(response.headers.map { ($0.key, $0.value) }))
        let send: @Sendable (HTTPServerResponsePart) async throws -> Void = { part in
            try await context.eventLoop.flatSubmit {
                context.writeAndFlush(self.wrapOutboundOut(part))
            }.get()
        }
        do {
            try await send(.head(responseHead))
            switch response.body {
            case .empty:
                break
            case .data(let data):
                try await send(.body(.byteBuffer(ByteBuffer(bytes: data))))
            case .stream(let events):
                for try await chunk in events { try await send(.body(.byteBuffer(ByteBuffer(bytes: chunk)))) }
            }
        } catch {}
        context.eventLoop.execute {
            context.writeAndFlush(self.wrapOutboundOut(.end(nil)), promise: nil)
        }
    }
}

// MARK: - Main

func flag(_ name: String, default def: String) -> String? {
    guard let i = CommandLine.arguments.firstIndex(of: name), i + 1 < CommandLine.arguments.count else {
        return def == "\0" ? nil : def
    }
    return CommandLine.arguments[i + 1]
}

/// Value of `key` from a `.env` file — the current directory, then
/// `~/.config/appl-daemon.env` (needed when run from an .app bundle whose
/// working directory is `/`). Nil if no file defines the key.
func dotEnvValue(_ key: String) -> String? {
    let candidates = [".env", NSHomeDirectory() + "/.config/appl-daemon.env"]
    for path in candidates {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let eq = line.firstIndex(of: "="),
                  line[..<eq].trimmingCharacters(in: .whitespaces) == key else { continue }
            var value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, let quote = value.first, quote == "\"" || quote == "'", value.last == quote {
                value = String(value.dropFirst().dropLast())
            }
            return value
        }
    }
    return nil
}

if CommandLine.arguments.contains("--stdio") {
    let server = await makeServer()
    let transport = StdioTransport()
    try await server.start(transport: transport)
    try await server.waitUntilFinished()
    exit(0)
}

// From --host, APPL_HOST, .env, or the network switch in Settings.
let listenAddress = ListenAddress.resolve(flag: flag("--host", default: "\0"))
let port = [
    flag("--port", default: "\0"),
    dotEnvValue("APPL_PORT"),
].compactMap { $0 }.first.flatMap { Int($0) } ?? 7433
// Always set: from --token, APPL_TOKEN, .env, or the token saved in the app.
let token: String? = AccessToken.resolve(flag: flag("--token", default: "\0")).value

/// Starts the router and binds the HTTP server; returns the listening channel.
/// Connections from other devices are added to `connections`.
func startHTTPServer(
    host: String, port: Int, token: String?, router: Router, connections: NetworkConnections = NetworkConnections()
) async throws -> (channel: Channel, url: String) {
    try await router.start()
    let bootstrap = ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
        .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
        .childChannelInitializer { channel in
            connections.add(channel)
            return channel.pipeline.configureHTTPServerPipeline().flatMap {
                channel.pipeline.addHandler(HTTPHandler(router: router, token: token))
            }
        }
    let channel = try await bootstrap.bind(host: host, port: port).get()
    return (channel, "http://\(host):\(port)/mcp")
}

#if canImport(AppKit)
// Default on macOS: menu bar app with status icon and permissions screen.
// Pass --no-gui (e.g. under launchd) for the headless server.
if !CommandLine.arguments.contains("--no-gui") {
    await runGUI(address: listenAddress, port: port, token: token)
    exit(0)
}
#endif

let router = Router()
let (channel, url) = try await startHTTPServer(
    host: listenAddress.host, port: port, token: token, router: router)
print("appl-daemon MCP server listening on \(url)" + (token != nil ? " (bearer token required)" : ""))
try await channel.closeFuture.get()
