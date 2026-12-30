# Driving Apple apps from Swift via JXA (osascript -l JavaScript)

JXA covers Reminders, Notes, Calendar, Messages and Mail — EventKit alone cannot reach Notes/Mail/Messages, and JXA needs no Xcode project or entitlements. First run triggers one macOS Automation permission prompt per app (System Settings → Privacy & Security → Automation). Design for prompts: a script blocked on a permission dialog will hang, so give the Process a generous but finite timeout, then kill and report an error pointing at the Automation pane.

## Runner pattern

Pass args as one JSON string via argv, return JSON on stdout:

```swift
p.arguments = ["-l", "JavaScript", "-e", script, "--", jsonString]
```

Script = prelude (parseArgs/esc/textToHtml/iso/err helpers) + tool body defining `main(a)` + trampoline:

```js
function run(argv) {
    const r = main(parseArgs(argv));
    return (typeof r === 'string') ? r : JSON.stringify(r);
}
```

A `function run(argv)` receives the `--`-separated args, so the trampoline makes every tool uniform. Read stdout+stderr only AFTER exit; nonzero status → surface stderr as the tool error.

## Per-app JXA patterns

Property names follow the AppleScript dictionaries — expect to fix one or two after the first real run, because names drift between macOS versions (JXA camel-cases two-word names: `dueDate` from `due date`).

- **Reminders**: `Application('Reminders').lists()`, `l.reminders()`. Create: `Rem.Reminder({name: t})` then `lst.reminders.push(r)`; default list is `Rem.defaultList()`. Notes field is `body` (not `notes`); complete via `r.completed = true`; delete via `Rem.delete(r)`. `dueDate = new Date(iso)` accepts a JS Date.
- **Notes**: `Notes.folders()`, `f.notes()`. Create: `Notes.Note({name, body})` + `dest.notes.push(note)`. `body` is HTML — escape text, wrap paragraphs in `<div>`, line breaks as `<br>`; plain text via `n.plaintext()` (expensive: slice/sort before fetching, keep previews short). Append = `note.body = String(note.body()) + textToHtml(x)`. Dates: `creationDate()` / `modificationDate()`.
- **Calendar**: `Cal.calendars()`, `c.events()` — fetch-all then filter in JS. Create: `Cal.Event({summary, startDate: new Date(iso), endDate: ..., location, description, alldayEvent: 'yes'|'no'})` + `cal.events.push(ev)`. Delete: `Cal.delete(e)`. On some macOS versions `id()`/`uid()` on calendars and events fail with `AppleEvent handler failed (-10000)` — never build a flow on Calendar ids; match by title (+date for delete), and wrap any id read in try/catch → null.
  Calendar is the flakiest app of the five, so read events defensively:
  - **No `whose` queries on events.** `c.events.whose({startDate: {_greaterThan: from, _lessThan: to}})()` hangs — past the osascript timeout, and it has killed the daemon process. Filter in JS.
  - Guard every level: `try { events = c.events() } catch` (skip that calendar, record it), and read each property through a `read(fn, fallback)` helper — a single unguarded `e.description()`/`e.alldayEvent()` can fail the whole tool call (-1743 / -10000 vary by calendar and macOS version, including on read-only subscribed calendars).
  - Cap the work: stop that calendar as soon as `e.startDate() > to` (events come back in ascending start order), and keep a wall-clock budget (~45 s) since enumerating every event of every calendar can exceed a minute (thousands of events).
  - Return a partial result object (`{events, count}` plus `skipped_calendars` / `truncated`) instead of throwing — the caller can still use the window it got.
  - When `calendar_events` errors, isolate with `apple_run_jxa` before touching Swift: enumerate `c.events().length` per calendar inside try/catch, then read one event's properties one at a time; that names the failing calendar or property in one round trip.
- **Messages**: `Msgs.chats()`; participants via `c.participants().map(p => p.name())` wrapped in try/catch (varies by chat type). Send: `Msgs.send(text, {to: chat})`, falling back to the iMessage service's `svc.buddies.byName(phone)()` (`svc.serviceType() === 'iMessage'`) when no chat exists. **Reading chat history is not scriptable on current macOS**: `chat.messages()` fails with `Can't convert types (-1700)` for every form — `M.chats()[0].messages()`, `.messages.length()`, `.messages.whose({})()`, `M.chats.byId(id)()` — while `M.chats()` itself works. Apple dropped that surface, so don't iterate on the script: read `~/Library/Messages/chat.db` (join `chat_message_join` → `message`, `LEFT JOIN handle` on `handle_id`; dates are Apple epoch ns: `datetime(m.date/1000000000 + 978307200, 'unixepoch')`) via the `sqlite3 -json` CLI, which needs **Full Disk Access** for the daemon (an error like "unable to open database file" means it is missing). Report that requirement in the tool error instead of failing opaquely.
- **Reminders + Calendar**: prefer **EventKit** over scripts in a native Swift daemon (it needs only the Reminders/Calendars privacy grants, reports the recorded decision without launching the app, and has real ids/uid-free objects) — keep JXA for Notes, Messages and Mail, which EventKit cannot reach. Guard the EventKit files with `#if canImport(EventKit)` plus `#else` stubs, or the package stops building on Linux and the compile check is lost.

## Reading Messages history from chat.db (the only route left)

The Messages app cannot enumerate messages (`chat.messages()` → `-1700`), so read
`~/Library/Messages/chat.db` in-process with system sqlite3. This needs **Full Disk
Access** for the daemon (denial and a missing file both surface as the opaque
`unable to open database file`, so map `SQLITE_CANTOPEN`/`PERM`/`AUTH`/`READONLY`/
`NOTADB` to an error naming System Settings → Privacy & Security → Full Disk Access,
and tell the user to restart the app after granting it).

- Link SQLite through a SwiftPM system library, since the toolchain ships no
  `SQLite3` module: `Sources/CSQLite/{module.modulemap,shim.h}` with
  `module CSQLite [system] { header "shim.h" link "sqlite3" export * }` and a shim that
  includes `<sqlite3.h>`, plus `.systemLibrary(name: "CSQLite", path: "Sources/CSQLite")`
  in the manifest (macOS has the header in the SDK; Linux needs `sqlite-devel`).
  Prefer this over shelling out to the `sqlite3` CLI: the CLI takes **no bound
  parameters** on the command line (extra argv entries are read as further SQL
  statements), so the alternative is hand-escaping every literal.
- Schema: `chat(ROWID, guid, chat_identifier, display_name)`, `handle(ROWID, id)`,
  `message(ROWID, text, attributedBody, handle_id, date, is_from_me)`,
  `chat_message_join(chat_id, message_id)`, `chat_handle_join(chat_id, handle_id)`,
  `message_attachment_join(message_id, attachment_id)`. Dates are Apple-epoch
  **nanoseconds**: `strftime('%Y-%m-%dT%H:%M:%S.000Z', date/1000000000 + 978307200, 'unixepoch')`.
- Match the chat on `chat_identifier`, `guid`, `display_name` and any participant's
  `handle.id`, ordering by exact-id match first — and **normalize phone numbers on both
  sides**: Apple reports participants formatted (`+351 910 532 933`) while `handle.id`
  holds them unformatted (`+351910532933`), so a plain LIKE on the caller's string
  silently matches nothing on real data (the failure looks like "No chat matching" — note
  that phrasing means the database *opened*, so Full Disk Access is fine; a denial gives
  the Full Disk Access error instead). Strip spaces, dashes, brackets and dots from the
  needle and compare against a `replace()` chain on `handle.id`. Rank a direct chat above
  a group chat that merely contains the same handle (`COUNT(*)` from `chat_handle_join`),
  otherwise searching a number returns whichever group chat matched first, and flag
  multi-handle chats in the result (`group: true`) so the caller knows what it got.
  A masked id (Apple's `any;-;+351****2933` form) legitimately matches nothing.
- **`text` is often NULL on current macOS**: the body lives in `attributedBody`, an
  NSKeyedArchiver typedstream with no published layout. Extract best-effort — take the
  bytes after the last `NSString` marker and keep the longest run of printable text
  (framing bytes decode to replacement characters). Require the marker: without it,
  scanning the whole blob returns its own header words (`streamtyped`), which reads as
  message content and is worse than admitting failure. Fall back to
  `(no text — N attachment(s))` / `(rich text body that could not be read)`.
- Test it off-Mac against a fixture database built from that schema (Apple-epoch dates,
  a hand-built typedstream blob, an attachment-only row, a blob with no marker) and an
  env override for the database path (`APPL_MESSAGES_DB`). Assert matching by phone with
  spaces / display name / chat id, the limit, chronological ordering, the ISO date
  format, the unreadable-body fallback and the error paths — every one of those caught a
  real defect here, including a leaked `"streamtyped"` body and an injection-style chat
  name (bound parameters make it inert, but prove it).
- **Mail**: iterate `Mail.accounts()` → `acc.mailboxes()`, filter `mb.name() === 'INBOX'`, query `mb.messages.whose({readStatus: false})()` (the property is `read status` → `readStatus()`; `read`/`readMessage` do NOT exist on messages); search `whose({subject: {_contains: q}})`; full body `String(m.content())`. Send: `Mail.OutgoingMessage().make()`, set `subject`/`content`, `msg.toRecipients.push(Mail.ToRecipient({address}))`, then `Mail.send(msg)`. Guard `mb.messages()` — some mailboxes (Gmail-style) return null, so wrap the element fetch and length in try/catch before use.

## Verifying scripts without a Mac

The JXA bodies live as Swift multiline strings, so a brace or quote slip is a silent
runtime bug that only shows up on the Mac. Syntax-check them on the build box:

1. Regex the Swift source for `let (\w+)\s*=\s*"""\n(.*?)\n"""` blocks, and pull
   `jxaPrelude` / `jxaTrampoline` the same way out of the runner file.
2. Write `prelude + body + trampoline` to `<name>.js` per block and run
   `node --check <file>`; report each result and assert the number of blocks equals
   the number of registered tools.

Run this after every script edit — it is the only part of the stack testable without a
Mac, and it turns a build-run-debug cycle into a one-second local check.

## Dates

JSON.stringify serializes JS `Date` to ISO automatically; `iso(d)` is null-safety. Accept ISO-8601 strings in, `new Date(...)` in the script.
