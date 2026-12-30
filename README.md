# appl-daemon

A macOS daemon that exposes Apple **Reminders, Notes, Calendar, Messages and Mail**
as an MCP (Model Context Protocol) server over HTTP, so agents on other machines can
read and act on your Apple apps.

It uses EventKit for Reminders and Calendar, and JXA (`osascript -l JavaScript`) for
Notes, Messages and Mail, which have no public API. No Xcode project,
entitlements or provisioning profiles are needed — just the Swift toolchain, and Go
(1.21 or later) to build the app bundle with its tailnet helper.

## Build & run (on the Mac)

```bash
cd appl-daemon
swift build -c release

# For LAN access a token is REQUIRED:
.build/release/appl-daemon --host 0.0.0.0 --port 7433 --token "$(openssl rand -hex 24)"
```

First run: macOS will pop one **Automation permission** prompt per app
(Notes, Messages, Mail) — click Allow on each. If you miss one:
System Settings → Privacy & Security → Automation → appl-daemon → enable the app.
For Reminders and Calendar, click **Request Access** in the app's Settings. A server
started from a terminal uses the terminal app's Reminders and Calendars access instead.

`messages_read` reads the Messages database, which needs **Full Disk Access**. Settings
shows whether it is granted and opens the right pane: add `ApplDaemon.app` there and turn
it on, then reopen the app if macOS asks. A server started from a terminal needs the
terminal app to have it instead. The app is ad hoc signed, so after a rebuild you may have
to remove it from the list and add it again.

Arguments:

| Flag | Default | Meaning |
|---|---|---|
| `--host` | `127.0.0.1` | Bind address. `0.0.0.0` for LAN / Tailscale access. If omitted, read from `APPL_HOST` in the environment, then `.env`, then the network switch in Settings |
| `--port` | `7433` | TCP port. MCP endpoint is `http://host:port/mcp` |
| `--token` | none | Bearer token. **Required** when binding beyond localhost. If omitted, read from `APPL_TOKEN` in the environment, then `.env` in the working directory (so the example above can drop `--token` when that file is present) |
| `--stdio` | off | Run with the stdio transport instead of HTTP (for local testing) |

## Run at login (launchd)

```bash
cat > ~/Library/LaunchAgents/com.rui.appl-daemon.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.rui.appl-daemon</string>
  <key>ProgramArguments</key><array>
    <string>$PWD/.build/release/appl-daemon</string>
    <string>--host</string><string>0.0.0.0</string>
    <string>--port</string><string>7433</string>
    <string>--token</string><string>YOUR-TOKEN-HERE</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardErrorPath</key><string>/tmp/appl-daemon.err</string>
</dict></plist>
EOF
launchctl load ~/Library/LaunchAgents/com.rui.appl-daemon.plist
```

## Tools

**Reminders** — `reminders_lists`, `reminders_list` (filter by list / include
completed), `reminders_add` (list, title, notes, due_date ISO-8601),
`reminders_update` (by id: title, notes, due_date ISO-8601, completed, list; an
empty string clears notes or due_date), `reminders_complete`, `reminders_delete` (both
match by title substring).

**Notes** — `notes_folders`, `notes_list` (folder, search, limit),
`notes_create` (title, body, folder), `notes_append`, `notes_search`,
`notes_update` (by id or title: new title, body, folder), `notes_delete`.

**Calendar** — `calendar_calendars`, `calendar_events` (from/to ISO-8601,
defaults last 24h → next 7 days), `calendar_create`, `calendar_update`
(by id, or match_title + near: new title, location, notes, start, end, all_day; an
empty string clears location or notes), `calendar_delete`.

**Messages** — `messages_chats`, `messages_read` (chat id, participant name or
phone), `messages_send` (to = phone number or chat name).

**Mail** — `mail_unread`, `mail_read` (message id), `mail_send`,
`mail_search` (subject contains), `mail_mark` (read, flagged), `mail_move` (mailbox,
account), `mail_delete` (moves to Trash).

**Escape hatch** — `apple_run_jxa` runs an arbitrary JXA snippet for anything
the typed tools don't cover; return `JSON.stringify(...)` from `main(a)`.

## Connecting from Hermes (Linux box)

Remote MCP install, with the token stored as a secret env var:

```
manage_connections install  name=appl  url=http://<mac>:7433/mcp  headers.Authorization=Bearer ${APPL_TOKEN}  env_keys=[APPL_TOKEN]
```

## Run as a menu bar app

On macOS the binary is a **menu bar app by default** (no dock icon). The icon is
dimmed while the server starts and becomes a warning triangle if it fails to bind.

The menu shows the server state, whether a token is required, the endpoint (click
to copy), a tool-call counter, and how many apps are on and allowed.

**Settings…** starts with **Open at login**, which is off by default. macOS may ask you to
allow the app in System Settings → General → Login Items. Use either this switch or the
launchd agent above, not both, since they would compete for the port.

Below it is one row per app (Reminders, Notes, Calendar, Messages, Mail) with
its on/off switch and its macOS permission. Turning an app off hides its
tools from clients and rejects calls to them, without a restart. `apple_run_jxa` has
its own switch, and is also unavailable while any app is off, since a script could
reach that app anyway. The switches also apply to `--no-gui` and `--stdio`.

The Server section also shows whether other devices on the local network can connect:
it checks the listening address, connects to this Mac's own network address, and reads
the macOS firewall's rules. By default the server is on `127.0.0.1`, this Mac only; turn
on **Allow other devices on the network** to serve the network, without a restart. The
switch also applies to `--no-gui`, and is disabled while `--host` or `APPL_HOST` sets the
address.

**Tailnet** puts the server on your Tailscale network, so you can use it from anywhere;
see [Tailnet access](#tailnet-access).

**Activity…** lists the last 500 tool calls, including rejected ones, with filters by
status and capability. It records argument names but never their values, and is kept
in memory only.

On launch the app checks each app that is on, so macOS shows its Automation prompts
for Notes, Messages and Mail, and opens Settings if any permission is still missing.

Build a double-clickable bundle and run it at login:

```bash
./make-app.sh          # → ApplDaemon.app
# optional config: ~/.config/appl-daemon.env with APPL_TOKEN / APPL_PORT.
# Leave APPL_HOST out so the Settings switch controls network access.
# move to /Applications, open it, then turn on Settings → Open at login
```

CLI flags still work; `--no-gui` forces the headless server (use this under
launchd), and `--stdio` runs the stdio transport. Config resolution order:
CLI flag → `APPL_*` environment → `.env` in the working directory →
`~/.config/appl-daemon.env`.

## Tailnet access

The menu bar app can join your tailnet as its own device, named `appl-daemon`. It does
not use or change the Tailscale app on the Mac, and does not change the address the
server listens on. It is off by default.

1. In the Tailscale admin console, on the DNS page, turn on MagicDNS and HTTPS
   certificates. The device's name then appears in public certificate logs, but the
   device is reachable only from the tailnet (Funnel is not used).
2. In Settings, turn on **Connect to my tailnet**, then click **Open…** and log in.
   Approve the device in the admin console if your tailnet requires it.
3. Copy the address, `https://appl-daemon.<tailnet>.ts.net/mcp`, into your MCP client,
   with the same `Authorization: Bearer <token>` header as before.

The helper, `tailnet-helper/`, is a small Go program built on Tailscale's `tsnet` and
bundled by `make-app.sh`. It runs only while the switch is on and the app is open; after
a failure, click **Try Again**. The device's keys are in
`~/Library/Application Support/appl-daemon/tailnet`, and the log is `tailnet.log` next to
that folder. Turning the switch off disconnects the device but keeps it logged in; to
remove it, delete it in the admin console.

The helper does not upload logs to Tailscale, so it cannot join a tailnet that requires
client logging.

## Notes for agents

`skills/mac-apps-mcp/` holds the working notes for building and debugging this
daemon — architecture, per-app JXA property names and pitfalls, the Messages
`chat.db` route, the swift-sdk server shape, permission diagnosis, and the test
recipes (fixture databases, `node --check` on embedded scripts, the call matrix).

## Caveats

- `calendar_events` returns at most 200 events, and reports `truncated` if a very
  long range takes more than 45s.
- `calendar_delete` without `start` deletes repeating events entirely; with `start`,
  only the occurrence nearest to it.
- `calendar_update` needs `near` for repeating events, and changes only the occurrence
  nearest to it unless `span` is `futureEvents`.
- `notes_update` with `body` rewrites the whole note, which can drop attachments and
  tables.
- Apple events (osascript) require the target app to be scriptable, and launch it
  if it isn't running.
- Listing chats and sending go through the Messages app itself; keep it logged in.
  `messages_read` reads its database directly.
