---
name: mac-apps-mcp
description: Use when exposing Mac-only apps as remote MCP servers.
category: software-development
version: 1.0.0
author: rui
license: MIT
metadata:
  hermes:
    tags: [mcp, swift, macos, applescript, jxa]
    related_skills: [hermes-agent]
---

# macOS apps as remote MCP

## When to Use

- The user wants Mac/Apple ecosystem data (Reminders, Notes, Calendar, Messages, Mail,
  or any scriptable Mac app) available from a non-Mac agent.
- Extending or debugging the `~/Projects/appl-daemon` Swift MCP server.
- Building any Swift MCP server (standalone or Mac-bridging) with the modelcontextprotocol swift-sdk.

Hermes runs on Linux; Apple apps exist only on the Mac. The correct architecture is
**a Swift daemon running on the Mac** that drives the apps and exposes MCP over HTTP,
which Hermes connects to as a remote MCP server. Do not try to reach Apple apps from
Linux, and do not default to Go — the user prefers Swift for this class ("You can just
code it in swift"). Existing implementation: `~/Projects/appl-daemon` (Reminders, Notes,
Calendar, Messages, Mail; bearer-token auth; launchd plist in its README).

## Procedure

1. **Clarify the architecture first** if the request is vague: daemon runs on the Mac,
   Hermes connects remotely. Confirm scope (which apps) and how the Mac is reachable
   (LAN / Tailscale).
2. **Pick the driver per app: EventKit for Reminders and Calendar, JXA for everything
   else.** JXA (`osascript -l JavaScript`) is the only route to Notes, Mail and Messages,
   and it needs no Xcode project or entitlements — one Automation prompt per app at first
   use. Reminders and Calendar are better on EventKit: real object ids (Calendar scripting
   cannot read its own ids), no property-name drift, and a recorded decision that can be
   read without prompting. Per-app JXA property names and patterns:
   `references/jxa-applescript.md`; the permission model they share:
   `references/macos-permissions.md`.
3. **Build the MCP server with modelcontextprotocol/swift-sdk** on the two-era routing
   pattern from its `Examples/http-server/main.swift`. SwiftPM gotchas, server shape,
   tool registration, and a curl test matrix: `references/swift-mcp-server.md`.
4. **Compile and test on the Linux box** even though the target is macOS — swift-sdk and
   swift-nio build on Linux, so the entire HTTP/session/tool layer can be verified
   locally. Only the JXA calls themselves need the Mac.
5. **Ship auth**: require a `--token` (bearer) whenever binding beyond localhost; refuse
   to start otherwise. Hermes then installs the daemon as a remote MCP with the token
   stored as a secret env var.
5b. **Connecting needs HTTPS, not a LAN IP.** `manage_connections` install refuses
   `http://` for anything but localhost/127.0.0.1/::1 (error: "remote MCP servers must use
   https://"). Two working shapes, both Tailscale: `tailscale serve --bg <port>` on the
   Mac (proxies to the local port, path preserved, cert provided), or an **embedded
   tsnet node in the daemon** (a small Go helper using tsnet drives it) which yields a
   dedicated `<name>.<tailnet>.ts.net` hostname with a real Let's Encrypt cert and no
   external proxy. Verify before installing: initialize with the bearer token → 200,
   without it → 401; a Tailscale `404 page not found` means no serve mapping exists yet.
6. **Deliver as a menu bar app by default on macOS**: status icon (green=up,
   yellow=tool errors, red=bind failure), a menu with endpoint/stats, and a
   first-launch permissions screen that probes each app once (the probe itself
   triggers the Automation prompt) and shows granted / prompt-pending / denied.
   Ship it as a double-clickable `LSUIElement` .app bundle via a `make-app.sh`
   (SwiftPM needs no Xcode project — build programmatic AppKit: `NSStatusItem`,
   `setActivationPolicy(.accessory)`), registered as a Login Item. Keep a
   `--no-gui` headless mode for launchd. GUI pattern and build caveats:
   `references/swift-mcp-server.md` → "Menu bar UI (macOS-only code)".
   Then connect it from Hermes.
7. **Debug typed tools against the live Mac with `apple_run_jxa` probes, one suspect
   property per call**: fetch each property inside try/catch (return `"PROP FAIL: " +
   e.message`) through the escape-hatch tool. This isolates the drifted property name
   in one round trip — patching blind costs a full Mac rebuild cycle (git pull,
   `swift build -c release`, daemon restart) per guess. Push the fixed script only
   after the probe confirms the correct name. Reachability gotchas: try the Tailscale
   IP first but fall back to the LAN address — a Mac can answer ping on one and still
   close the port on the other; a closed port usually means the daemon started with
   the default `--host 127.0.0.1`; an osascript timeout usually means an unanswered
   Automation permission prompt on the Mac's screen, not a code bug. To tell "not
   running" from "bound to localhost" from "firewall", have the user run
   `lsof -nP -iTCP:<port> -sTCP:LISTEN | grep -i <name>` on the Mac.
8. **Expect the Mac to edit the same repo**: this project is worked from both machines,
   so run `git pull --rebase` before every push. A rejected push here means new
   Mac-side commits arrived, never a credential problem — rebase and push again.
9. **When a tool reports a permission problem, diagnose the gate — do not rebuild code.**
   The three gates (Automation, EventKit per entity, Full Disk Access) are independent, and
   grants are per entity *and* per identity, so one app working proves nothing about the
   next. Read the error wording to name the gate, then hand the user the `ps` /
   `TCC.db` / `tccutil reset` checks rather than changing Swift:
   `references/macos-permissions.md`.

## Always-on rules

- macOS grants are **per entity and per identity**, and the loops are expensive —
  `EventKit` Reminders and Calendars are separate TCC services, so granting one leaves the
  other `notDetermined` ("has not been given access to X yet"), and a grant made to the
  `.app` bundle does not apply to a bare binary started from a terminal (that process
  inherits the terminal's identity). Diagnose before touching code: `ps -Ao pid,command |
  grep -i <name>` for the running path, `sqlite3 "$HOME/Library/Application
  Support/com.apple.TCC/TCC.db" "select service, client, auth_value from access where
  service like '%Reminder%' or service like '%Calendar%'"` for what macOS recorded
  (`auth_value 2` = allowed), then `tccutil reset <Service> <bundle-id>` to clear a stale
  record and re-request from the app's own Settings. "has not been given access yet" =
  notDetermined (a grant problem); "is not allowed" = denied (a toggle problem).
- A tool failure counts against the client's circuit breaker: after a few permission
  errors Hermes marks the server unreachable for ~60 s and answers with "unreachable
  after N consecutive failures". While iterating on grants, verify against the endpoint
  directly (curl / the HTTPS host) instead of retrying the tool, and don't call more
  tools to "check" — each attempt can extend the cooldown.

- Keep every tool's error path graceful and self-explanatory: a failing osascript must
  produce a helpful tool error (pointing at the Automation permission pane when it
  hangs), never a wedged tool call. Wrap JXA property reads that vary by app version in
  try/catch inside the script.
- Always include a generic `apple_run_jxa` escape-hatch tool — JXA property names drift
  between macOS versions, and the remote agent can bridge a broken typed tool
  interactively without a rebuild. In a server with per-app capability switches it is
  correctly hidden while any app is switched off (it would bypass the others), so a
  connected client may legitimately see one tool fewer than the server implements.
- Trim bulk from tools that feed an agent's context: `calendar_events` notes carry full
  event HTML, so a one-week window can return tens of KB — truncate notes or gate them
  behind an `include_notes` flag.
- Keep macOS-only frameworks from breaking the build box: wrap EventKit/AppKit/SwiftUI
  files in `#if canImport(...)` with `#else` stubs that keep the same method signatures
  and throw a clear error, and route shared types through a platform-neutral enum
  (e.g. `EventKitEntity { reminder, event }` instead of `EKEntityType`). Unguarded
  `import EventKit` in one file silently costs the whole Linux compile check.
- Never issue a `whose({...})` query against Calendar events (e.g.
  `events.whose({startDate: {_greaterThan: from}})()`): it hangs past the osascript
  timeout and has taken the whole daemon process down with it. Enumerate instead, with
  try/catch around each calendar's `events()` and around each property read, stop a
  calendar once an event's start is past the range end, and hold a wall-clock budget —
  returning partial results plus `skipped_calendars`/`truncated` rather than failing
  the call. Event-property reads are the other Calendar landmine: one unguarded
  property read turned a whole `calendar_events` call into a JSON-RPC error.
- Syntax-check every embedded JXA script before pushing: extract the `"""` blocks
  (plus the prelude and trampoline) from the Swift source, write each to a `.js` file
  and run `node --check` on it — catches brace/quote errors inside the JS strings
  without spending a Mac rebuild round trip. Assert the block count equals the tool
  count so a script silently failing to extract is noticed. Recipe:
  `references/jxa-applescript.md` → "Verifying scripts without a Mac".
- Test the MCP layer with real curl initialize → tools/list → tools/call round trips and
  assert HTTP status codes for the auth cases before declaring it works. The raw-call
  shape (session handshake, SSE `data:` parsing) and where to run it, for when the
  agent-side tool path is unavailable or a scripted client is needed:
  `references/mcp-raw-call.md`.
- **Use the typed update tool before delete + re-add.** Every app has one:
  `reminders_update` (title/notes/due_date/completed/list — pass `completed: false`
  to reopen, there is no separate reopen tool; empty string clears notes or due date),
  `calendar_update` (by id or `match_title`+`near`; a new start without end keeps
  the event's length; `span` picks thisEvent/futureEvents for repeating events),
  `notes_update` (rename / replace body / move folder), and `mail_mark` /
  `mail_move` / `mail_delete` for Mail state (trash is recoverable, never permanent).
  Delete + re-add is only for fields no update tool covers — it mints a fresh id,
  so hand-copy notes and re-verify with a list call.
- **Read the Mac's checkout, not the Linux clone, for what the running daemon
  implements.** The user edits and rebuilds from the Mac in parallel, so the Linux
  snapshot lags; load `Sources/appl-daemon/Tools.swift` on the Mac (read_file with
  `device="user"`) before reasoning about the live tool set. Capabilities can gate tools
  out of `tools/list` entirely — `apple_run_jxa` may be switched off — so plan any
  mutation to be completable with the typed tools alone; if it would need the escape
  hatch, say so and stop.
- **Expect the client to punish repeated failures.** Permission errors come back as
  ordinary tool-call failures, so after a handful the client marks the whole server
  unreachable and refuses calls for about a minute ("unreachable after N consecutive
  failures — auto-retry available in ~60s"), and a stale session can also lose the tool
  catalog entirely ("not available in this session"). Do not keep re-calling the failing
  tool: refresh discovery with `manage_connections` (`action: authorize` on the server),
  and use the wait to verify over the HTTPS endpoint with a scripted client instead. This
  is why every fix must be provable without the client's tool path.
- **Fixture tests prove the query shape; live data proves the matching.** Hand-built
  fixtures pass while real records fail on formatting and ambiguity the fixture never had
  (Apple-formatted phone numbers against unformatted stored handles; a group chat
  satisfying a participant match better than the intended 1:1 chat). After the fixture
  suite, probe the same tools against the live Mac and read the actual values before
  calling a tool finished.
