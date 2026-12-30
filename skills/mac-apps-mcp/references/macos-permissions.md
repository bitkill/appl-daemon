# macOS permissions for a Mac-bridging daemon

Three separate gates, routinely confused, and each one reaches only part of the
tool surface:

| Gate | Covers | Notes |
|---|---|---|
| **Automation** (Apple Events) | JXA/osascript scripts talking to an app | One prompt per *target app*; the client is the daemon |
| **EventKit data access** | Reminders, Calendar when driven by EventKit | Two *independent* services: `kTCCServiceReminders`, `kTCCServiceCalendars` |
| **Full Disk Access** | Reading TCC-protected files directly (`~/Library/Messages/chat.db`) | `kTCCServiceSystemPolicyAllFiles`; nothing to do with Automation |

## The error wording names the gate — read it before touching code

- `has not been given access to <app> yet … click Request Access` → status is
  **notDetermined**: the prompt was never answered (or was answered by a different
  process — see identity below). It is not a denial, and no amount of rebuilding fixes it.
- `is not allowed to use <app>` / `Not authorized to send Apple events (-1743)` → denied.
- `can only add to <app>` → EventKit **write-only** access; the flow needs full access.
- `Cannot read the Messages database (unable to open database file)` → missing Full Disk
  Access (a denied open and a missing file are indistinguishable in SQLite's message).
- An osascript call that *hangs* rather than failing → an unanswered Automation prompt is
  sitting on the Mac's screen.

## Grants are per entity AND per identity

- **Per entity:** Calendars granted does **not** imply Reminders. The same process,
  holding valid Calendar access, will legitimately return `notDetermined` for Reminders.
  Request and check each entity separately (`EKEventStore.authorizationStatus(for:)`,
  separate TCC services, separate panes in System Settings).
- **Per identity:** the grant attaches to the process that asked. A bare binary started
  from a shell is covered by the **terminal's** Automation/EventKit identity, so granting
  the app bundle does nothing for that process and vice versa. Ship a `.app` bundle,
  launch it with `open <App>.app`, and have the user grant against *that* entry — then the
  grants they click apply to the daemon that answers MCP calls.
- After granting, **quit and reopen the app** if the status has not flipped; EventKit can
  hold the decision for the life of the process.

## Diagnostics to hand the user (run on the Mac)

```bash
# 1. What is actually running — the identity the grants must match
ps -Ao pid,command | grep -i <daemon-name> | grep -v grep

# 2. What macOS recorded (auth_value 2 = allowed); needs Full Disk Access for the shell
sqlite3 "$HOME/Library/Application Support/com.apple.TCC/TCC.db" \
  "select service, client, auth_value from access
   where service like '%Reminder%' or service like '%Calendar%'
      or service like '%SystemPolicyAllFiles%';"

# 3. Clear a stale record left by an earlier build, then re-ask
#    (tccutil reset All <bundle-id> for everything)
tccutil reset Reminders com.example.daemon
```

A status row in the app's own Settings is the ground truth to point the user at when a
click appears to do nothing.

## Design rules that keep this manageable

- **Tools fail, they never prompt.** Showing a permission dialog belongs to an explicit
  *Request Access* button in the app's UI, so a remote agent can never throw a modal onto
  the user's screen; every tool error should name the pane to visit instead.
- **Read the recorded decision without asking**: `EKEventStore.authorizationStatus(for:)`
  for EventKit, `AEDeterminePermissionToAutomateTarget` with `askUser: false` for
  Automation. Worth its own status row per app — the user sees truth instead of guessing.
- Keep the three gates mapped to capabilities in one place; a per-app capability switch
  that also knows its EventKit entity and bundle id keeps Settings, gating and error
  messages consistent.
