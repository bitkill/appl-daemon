# appl-daemon

A macOS daemon that exposes Apple **Reminders, Notes, Calendar, Messages and Mail**
as an MCP (Model Context Protocol) server over HTTP, so agents on other machines can
read and act on your Apple apps.

It speaks to the apps via JXA (`osascript -l JavaScript`), so no Xcode project,
entitlements or provisioning profiles are needed — just the Swift toolchain.

## Build & run (on the Mac)

```bash
cd appl-daemon
swift build -c release

# For LAN access a token is REQUIRED:
.build/release/appl-daemon --host 0.0.0.0 --port 7433 --token "$(openssl rand -hex 24)"
```

First run: macOS will pop one **Automation permission** prompt per app
(Reminders, Notes, Calendar, Messages, Mail) — click Allow on each. If you miss one:
System Settings → Privacy & Security → Automation → appl-daemon → enable the app.

Arguments:

| Flag | Default | Meaning |
|---|---|---|
| `--host` | `127.0.0.1` | Bind address. `0.0.0.0` for LAN / Tailscale access |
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
`reminders_complete`, `reminders_delete` (both match by title substring).

**Notes** — `notes_folders`, `notes_list` (folder, search, limit),
`notes_create` (title, body, folder), `notes_append`, `notes_search`,
`notes_delete`.

**Calendar** — `calendar_calendars`, `calendar_events` (from/to ISO-8601,
defaults last 24h → next 7 days), `calendar_create`, `calendar_delete`.

**Messages** — `messages_chats`, `messages_read` (chat id, participant name or
phone), `messages_send` (to = phone number or chat name).

**Mail** — `mail_unread`, `mail_read` (message id), `mail_send`,
`mail_search` (subject contains).

**Escape hatch** — `apple_run_jxa` runs an arbitrary JXA snippet for anything
the typed tools don't cover; return `JSON.stringify(...)` from `main(a)`.

## Connecting from Hermes (Linux box)

Remote MCP install, with the token stored as a secret env var:

```
manage_connections install  name=appl  url=http://<mac>:7433/mcp  headers.Authorization=Bearer ${APPL_TOKEN}  env_keys=[APPL_TOKEN]
```

## Caveats

- `calendar_events` fetches every event of each calendar and filters in
  process — fine for personal calendars, slow for huge ones.
- Apple events (osascript) require the target app to be scriptable and, for
  Mail/Calendar, will launch them on first use.
- Reading Messages chat history and sending both go through the Messages app
  itself; keep it logged in.
