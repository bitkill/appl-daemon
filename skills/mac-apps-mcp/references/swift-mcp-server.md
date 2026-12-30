# Building an MCP server with modelcontextprotocol/swift-sdk

Verified against swift-sdk 1.0.0 on Swift 6.4 (Linux build). The SDK moves fast — `git ls-remote --tags https://github.com/modelcontextprotocol/swift-sdk.git` before pinning.

## Toolchain (Linux build box)

Install from swift.org's release API — pick the Fedora build for this box:
`curl -s https://www.swift.org/api/v1/install/releases.json` → download `swift-<ver>-RELEASE-fedora41.tar.gz` → extract to `~/.local/swift` and `export PATH="$HOME/.local/swift/usr/bin:$PATH"`. The whole package (swift-sdk + swift-nio) builds on Linux; macOS is only needed to *run* the JXA tools.

## SwiftPM gotchas

- Never pipe a long `swift build` through `head`/`tail` — SIGPIPE from the closed pipe kills the build partway with a confusing frontend error. Redirect to a log file and grep the log instead.

- The product reference must use the explicit form when the package name differs from the URL slug: `.product(name: "MCP", package: "swift-sdk")` for `https://github.com/modelcontextprotocol/swift-sdk.git` (package name `mcp-swift-sdk`). A bare `"MCP"` in target dependencies fails with `product 'MCP' ... not found`.
- Your manifest's `swift-tools-version` must be ≥ the SDK's (1.0.0 requires `6.2.3`). Minimum platform is macOS 15 — declare `platforms: [.macOS("15.0")]`.
- Expect API renames between tags (e.g. `Server.waitUntilCompleted()` → unavailable in 1.0.0, renamed `waitUntilFinished()`, and it throws). Budget one small fix round after pinning.

## Server shape (serves both protocol eras)

Base the executable on the SDK's `Examples/http-server/main.swift`: a `Router` actor with one shared `StatelessHTTPServerTransport` (stateless era) plus per-session `StatefulHTTPServerTransport` + `Server` for the handshake era, an idle-session reaper, and a SwiftNIO `ChannelInboundHandler` adapter converting NIO parts to `HTTPRequest`/`HTTPResponse`. Drop `OriginValidator.localhost` (used in the example) when serving non-localhost clients — use a bearer-token check in the NIO handler instead. Endpoint is always `POST <host>/mcp`.

```swift
let server = Server(name: "x", version: "1.0.0")
let tool = Tool(
    name: "t", description: "",
    inputSchema: [
        "type": "object",
        "properties": ["x": ["type": "string", "description": ""]],
        "required": ["x"],
    ])
await server.addTool(tool) { arguments, _ in
    guard let x = arguments["x"]?.stringValue else {
        throw MCPError.invalidParams("t needs a string argument \"x\"")
    }
    return .text(x)
}
```

`Value` cases: `.string`, `.int`, `.double`, `.bool`, `.null`, `.array([Value])`, `.object([String: Value])`. `try await server.start(transport:)` per session. `StdioTransport` gives a `--stdio` mode for local debugging (`try await server.waitUntilFinished()`).

## Test matrix on Linux (curl)

1. `initialize` POST with `Accept: application/json, text/event-stream` → capture `Mcp-Session-Id` from response headers; body is SSE (`data: {json}` lines).
2. `tools/list` with the session header → parse the SSE data line for the tool list.
3. A `tools/call` hitting a Mac-only path must fail gracefully (JSON-RPC error with a helpful message), not hang.
4. Auth: no token and wrong token → HTTP 401, correct token → 200.
5. stdio mode: pipe newline-delimited initialize + tools/list JSON to stdin (read incrementally; writing both messages then reading once races the server).
6. HTTP 000 (connection refused) during the test means the daemon never started — background terminal calls do NOT inherit the workdir, so launch the binary by absolute path.

When a curl auth test unexpectedly returns 200, an older daemon may still hold the port — a killed shell wrapper can leave the child alive. Check `pgrep -af <binary>` and `ss -tlnp` before suspecting the auth code.

### Parsing test responses (Python client traps)

The daemon may answer a `tools/call` either as SSE frames (`event: message` + `data: {json}`) or as one plain JSON document, so a client must try `json.loads(whole_body)` first and fall back to frames. Two traps that look like server bugs but are not:

- **Never `str.splitlines()`** on the body: it splits on Unicode separators (`\u2028`, `\u2029`, `\x0b`, `\x85`) that appear inside real Mail/Notes bodies, shredding a JSON string and raising `Unterminated string` / `IncompleteRead`. Split on `"\n"` (or `body.split("\n")`) and concatenate consecutive `data:` lines until the next blank line.
- A trailing `curl -w` status line appended to the captured file also breaks `json.loads` — exclude it or write the body and the status to separate files.

When a tool result looks truncated, verify with `curl -sD headers -o body` first: if curl sees a complete JSON document, the bug is in the test client, not the daemon.

## Menu bar UI (macOS-only code)

The user wants the daemon visible: a menu bar status icon (green = server up,
yellow = tool calls errored, red = bind failed, gray = starting), a menu with the
endpoint, live "N tool calls · M errors" counter, a Permissions (x/5) item, and a
first-launch permissions window that probes each target app and shows granted /
prompt-pending / denied.

- Guard all UI code with `#if canImport(AppKit)` and keep the headless path
  outside the guard, so the Linux build still compiles and the `--no-gui` HTTP
  test matrix still runs there. AppKit itself cannot be compile-checked on
  Linux — say so and have the user paste any Mac build error for a one-round fix.
- No Xcode project needed: `NSStatusBar.system.statusItem`, an `NSMenu`
  (rebuild items in `menuWillOpen` for live stats), `NSWindow` + `NSStackView` for
  the permissions window, all from SwiftPM. `NSApplication.shared.setActivationPolicy(.accessory)`
  gives tray-only behavior (no dock icon) without an Info.plist.
- Wrap the release binary into an `LSUIElement` true `.app` bundle with a
  `make-app.sh` (CFBundleExecutable + minimal Info.plist). The bundle's working
  directory is `/`, so read config (token/host/port) from
  `~/.config/<name>.env` in addition to `./.env` and env vars — resolve CLI flag
  → env → `./.env` → `~/.config/<name>.env`.
- Permission probe: a cheap `Application('X').name()` call per app triggers the
  macOS Automation prompt; short timeout (~25 s) ⇒ treat as "prompt pending —
  check the screen", an error mentioning not authorized ⇒ denied (System Settings
  → Privacy & Security → Automation). Persist granted state in UserDefaults so
  later launches probe only what's missing. Run probes on a detached task and hop
  to `@MainActor` (`MainActor.run`) for UI updates; capture Sendable values before
  detaching, `nonisolated(unsafe)` for the controller reference.
- Keep a `--no-gui` headless mode (launchd) and `--stdio` for local testing; the
  server start must be extracted into a shared `startHTTPServer(...)` both modes
  call.
