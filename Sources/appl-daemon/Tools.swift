import Foundation
import MCP

// MARK: - Schema helpers

func s(_ x: String) -> Value { .string(x) }
func b(_ x: Bool) -> Value { .bool(x) }
func n(_ x: Int) -> Value { .int(x) }

func prop(_ type: String, _ desc: String) -> Value {
    .object(["type": s(type), "description": s(desc)])
}

func schema(_ props: [String: Value], _ required: [String]) -> Value {
    .object([
        "type": s("object"),
        "properties": .object(props),
        "required": .array(required.map(s)),
    ])
}

// MARK: - Tool table

struct AppleTool {
    enum Action: Sendable {
        /// Runs a script through osascript.
        case jxa(String)
        case eventKit(@Sendable (ToolArguments) async throws -> Value)
        /// Runs in this process, e.g. reading a local database.
        case local(@Sendable (ToolArguments) async throws -> Value)
    }

    let tool: Tool
    let action: Action

    var capability: Capability { Capability(toolName: tool.name) }

    /// Returns the result as text, usually JSON.
    func run(_ arguments: [String: Value]) async throws -> String {
        switch action {
        case .jxa(let script): try runJXA(body: script, arguments.mapValues(valueToAny))
        case .eventKit(let body), .local(let body):
            try jsonText(await body(ToolArguments(values: arguments)))
        }
    }
}

let appleTools: [AppleTool] = [
    // Reminders
    AppleTool(
        tool: Tool(
            name: "reminders_lists",
            description: "List all Reminders lists (name, id, item count).",
            inputSchema: schema([:], [])),
        action: .eventKit { try await RemindersStore.shared.lists($0) }),
    AppleTool(
        tool: Tool(
            name: "reminders_list",
            description: "List reminders, optionally filtered to one list. Each item: list, id, name, completed, due_date (ISO), notes. Open items only unless include_completed is true.",
            inputSchema: schema([
                "list": prop("string", "List name; omit for all lists"),
                "include_completed": prop("boolean", "Include completed reminders (default false)"),
            ], [])),
        action: .eventKit { try await RemindersStore.shared.list($0) }),
    AppleTool(
        tool: Tool(
            name: "reminders_add",
            description: "Create a reminder. Returns the new reminder's id. Dates must be ISO-8601.",
            inputSchema: schema([
                "title": prop("string", "Reminder title"),
                "list": prop("string", "Target list name; omit for the default list"),
                "notes": prop("string", "Notes/body text"),
                "due_date": prop("string", "Due date, ISO-8601, e.g. 2027-01-05T09:00:00"),
            ], ["title"])),
        action: .eventKit { try await RemindersStore.shared.add($0) }),
    AppleTool(
        tool: Tool(
            name: "reminders_update",
            description: "Update one reminder by id. Fields not passed stay unchanged; pass at least one besides id. An empty string clears notes or due_date. Returns the updated reminder in the same shape as a reminders_list item. Dates must be ISO-8601.",
            inputSchema: schema([
                "id": prop("string", "Reminder id, from reminders_list or reminders_add"),
                "title": prop("string", "New title; cannot be empty"),
                "notes": prop("string", "New notes/body text, replacing the old; empty string clears the notes"),
                "due_date": prop("string", "New due date, ISO-8601, e.g. 2027-01-05T09:00:00; empty string removes the due date"),
                "completed": prop("boolean", "true marks the reminder complete, false reopens it"),
                "list": prop("string", "Move to this list, by name or id"),
            ], ["id"])),
        action: .eventKit { try await RemindersStore.shared.update($0) }),
    AppleTool(
        tool: Tool(
            name: "reminders_complete",
            description: "Mark open reminder(s) complete. Matches reminders whose title contains the given string, case-insensitive; use `list` to disambiguate.",
            inputSchema: schema([
                "title": prop("string", "Substring of the reminder title"),
                "list": prop("string", "Restrict matching to this list"),
            ], ["title"])),
        action: .eventKit { try await RemindersStore.shared.complete($0) }),
    AppleTool(
        tool: Tool(
            name: "reminders_delete",
            description: "Delete reminder(s) whose title contains the given string, case-insensitive; use `list` to disambiguate.",
            inputSchema: schema([
                "title": prop("string", "Substring of the reminder title"),
                "list": prop("string", "Restrict matching to this list"),
            ], ["title"])),
        action: .eventKit { try await RemindersStore.shared.delete($0) }),

    // Notes
    AppleTool(
        tool: Tool(
            name: "notes_folders",
            description: "List Notes folders (name, id, note count).",
            inputSchema: schema([:], [])),
        action: .jxa(notesFoldersScript)),
    AppleTool(
        tool: Tool(
            name: "notes_list",
            description: "List notes, newest-modified first, with a 400-char preview of each. Optionally filter by folder and/or a text search over title and body.",
            inputSchema: schema([
                "folder": prop("string", "Folder name; omit for all"),
                "search": prop("string", "Case-insensitive text filter"),
                "limit": prop("integer", "Max notes to return (default 20)"),
            ], [])),
        action: .jxa(notesListScript)),
    AppleTool(
        tool: Tool(
            name: "notes_create",
            description: "Create a new note. Body is plain text (line breaks preserved); title is required.",
            inputSchema: schema([
                "title": prop("string", "Note title"),
                "body": prop("string", "Note text"),
                "folder": prop("string", "Target folder; omit for the first folder"),
            ], ["title"])),
        action: .jxa(notesCreateScript)),
    AppleTool(
        tool: Tool(
            name: "notes_append",
            description: "Append text to an existing note (matched by id or title substring).",
            inputSchema: schema([
                "note": prop("string", "Note id or title substring"),
                "text": prop("string", "Text to append"),
            ], ["note", "text"])),
        action: .jxa(notesAppendScript)),
    AppleTool(
        tool: Tool(
            name: "notes_update",
            description: "Change one note (matched by id or title substring): rename it, replace its text, or move it to another folder. Pass at least one of title, body or folder; the rest stays unchanged. WARNING: body rewrites the note's whole content, which drops formatting and can drop attachments and tables; use notes_append to add text. Fails without changing anything if no note or several notes match, or the folder does not exist. Returns the note's id (null if the move changed it), name and folder.",
            inputSchema: schema([
                "note": prop("string", "Note id or title substring; a substring must match only one note"),
                "title": prop("string", "New title; cannot be empty"),
                "body": prop("string", "New note text (plain text, line breaks preserved), without the title, replacing all the old text; empty string leaves only the title"),
                "folder": prop("string", "Move to this folder, by name or id"),
            ], ["note"])),
        action: .jxa(notesUpdateScript)),
    AppleTool(
        tool: Tool(
            name: "notes_delete",
            description: "Delete a note (matched by id or title substring).",
            inputSchema: schema([
                "note": prop("string", "Note id or title substring"),
            ], ["note"])),
        action: .jxa(notesDeleteScript)),

    // Calendar
    AppleTool(
        tool: Tool(
            name: "calendar_calendars",
            description: "List calendars (name, writable).",
            inputSchema: schema([:], [])),
        action: .eventKit { try await CalendarStore.shared.calendars($0) }),
    AppleTool(
        tool: Tool(
            name: "calendar_events",
            description: "List calendar events in a date range (ISO-8601). Defaults: from = 24h ago, to = 7 days ahead. Returns {events, count}, at most 200 events, plus truncated when the search ran out of time. Event notes are cut to 300 characters; pass include_notes to get them whole.",
            inputSchema: schema([
                "from": prop("string", "Range start, ISO-8601"),
                "to": prop("string", "Range end, ISO-8601"),
                "calendar": prop("string", "Restrict to this calendar"),
                "include_notes": prop("boolean", "Return full event notes instead of a 300-character excerpt (default false)"),
            ], [])),
        action: .eventKit { try await CalendarStore.shared.events($0) }),
    AppleTool(
        tool: Tool(
            name: "calendar_create",
            description: "Create a calendar event. start/end must be ISO-8601.",
            inputSchema: schema([
                "title": prop("string", "Event title"),
                "start": prop("string", "Start, ISO-8601"),
                "end": prop("string", "End, ISO-8601"),
                "calendar": prop("string", "Target calendar; omit for the default calendar"),
                "location": prop("string", "Location"),
                "notes": prop("string", "Notes/description"),
                "all_day": prop("boolean", "All-day event (default false)"),
            ], ["title", "start", "end"])),
        action: .eventKit { try await CalendarStore.shared.create($0) }),
    AppleTool(
        tool: Tool(
            name: "calendar_update",
            description: "Change one calendar event, found by id, or by match_title and near. title, location, notes, start, end and all_day are the new values; pass at least one, and the rest stay unchanged. An empty string clears location or notes. A new start without end keeps the event's length. Of a repeating event, the occurrence nearest to near is changed, or with span futureEvents, that one and all later ones. Fails without changing anything if several events match. Returns the updated event in the same shape as a calendar_events item. Dates must be ISO-8601.",
            inputSchema: schema([
                "id": prop("string", "Event id, from calendar_events or calendar_create"),
                "match_title": prop("string", "Substring of the event's current title, instead of id; needs near"),
                "near": prop("string", "ISO-8601 date within a day of the event's current start; required for repeating events and with match_title"),
                "calendar": prop("string", "Restrict to this calendar"),
                "span": .object([
                    "type": s("string"), "enum": .array([s("thisEvent"), s("futureEvents")]),
                    "description": s("For repeating events: change only this occurrence (thisEvent, the default) or also all later ones (futureEvents)"),
                ]),
                "title": prop("string", "New title; cannot be empty"),
                "location": prop("string", "New location; empty string clears it"),
                "notes": prop("string", "New notes/description, replacing the old; empty string clears them"),
                "start": prop("string", "New start, ISO-8601"),
                "end": prop("string", "New end, ISO-8601"),
                "all_day": prop("boolean", "Make it an all-day event or a timed one; false needs start and end if it is all-day now"),
            ], [])),
        action: .eventKit { try await CalendarStore.shared.update($0) }),
    AppleTool(
        tool: Tool(
            name: "calendar_delete",
            description: "Delete event(s) whose title contains the given string. If start (ISO-8601) is given, only events within a day of it match, and of a repeating event only the occurrence nearest to it is deleted. Without start, events from 1970 to 5 years ahead match, and repeating events are deleted entirely.",
            inputSchema: schema([
                "title": prop("string", "Substring of the event title"),
                "calendar": prop("string", "Restrict to this calendar"),
                "start": prop("string", "ISO-8601 date near the event"),
            ], ["title"])),
        action: .eventKit { try await CalendarStore.shared.delete($0) }),

    // Messages
    AppleTool(
        tool: Tool(
            name: "messages_chats",
            description: "List recent Messages chats (id, name, participants).",
            inputSchema: schema([
                "limit": prop("integer", "Max chats (default 20)"),
            ], [])),
        action: .jxa(messagesChatsScript)),
    AppleTool(
        tool: Tool(
            name: "messages_read",
            description: "Read the last N messages of a chat, oldest first. `chat` can be the chat id, the chat name, or a participant's phone number / name. Reads the Messages database, which needs Full Disk Access for appl-daemon.",
            inputSchema: schema([
                "chat": prop("string", "Chat id, chat name, or participant"),
                "limit": prop("integer", "Max messages (default 20)"),
            ], ["chat"])),
        action: .local { try await MessagesStore.read($0) }),
    AppleTool(
        tool: Tool(
            name: "messages_send",
            description: "Send an iMessage/SMS. `to` is a phone number (existing chat or new) or an existing chat participant.",
            inputSchema: schema([
                "to": prop("string", "Phone number or chat participant"),
                "text": prop("string", "Message text"),
            ], ["to", "text"])),
        action: .jxa(messagesSendScript)),

    // Mail
    AppleTool(
        tool: Tool(
            name: "mail_unread",
            description: "List unread messages across INBOX mailboxes of all accounts.",
            inputSchema: schema([
                "limit": prop("integer", "Max messages (default 20)"),
            ], [])),
        action: .jxa(mailUnreadScript)),
    AppleTool(
        tool: Tool(
            name: "mail_read",
            description: "Read one email by message id (as returned by mail_unread / mail_search), including full content.",
            inputSchema: schema([
                "message_id": prop("integer", "Message id"),
            ], ["message_id"])),
        action: .jxa(mailReadScript)),
    AppleTool(
        tool: Tool(
            name: "mail_search",
            description: "Search INBOX subjects for a string; returns ids for mail_read.",
            inputSchema: schema([
                "query": prop("string", "Subject text to match"),
                "limit": prop("integer", "Max messages (default 20)"),
            ], ["query"])),
        action: .jxa(mailSearchScript)),
    AppleTool(
        tool: Tool(
            name: "mail_mark",
            description: "Mark one email read or unread, and/or flag or unflag it. Pass at least one of read and flagged. Returns the message's resulting state.",
            inputSchema: schema([
                "message_id": prop("integer", "Message id, from mail_unread / mail_search"),
                "read": prop("boolean", "true marks it read, false unread"),
                "flagged": prop("boolean", "true flags it, false removes the flag"),
            ], ["message_id"])),
        action: .jxa(mailMarkScript)),
    AppleTool(
        tool: Tool(
            name: "mail_move",
            description: "Move one email to another mailbox, e.g. to archive or file it. Returns its new mailbox and account. message_id in the result is the id before the move; Mail can give the message a new one.",
            inputSchema: schema([
                "message_id": prop("integer", "Message id, from mail_unread / mail_search"),
                "mailbox": prop("string", "Destination mailbox name, e.g. Archive; if it does not exist, the error lists the account's mailboxes"),
                "account": prop("string", "Account name of the destination mailbox; omit for the message's own account"),
            ], ["message_id", "mailbox"])),
        action: .jxa(mailMoveScript)),
    AppleTool(
        tool: Tool(
            name: "mail_delete",
            description: "Move one email to its account's Trash. Never deletes permanently: it can be undone in Mail by moving the message out of Trash, until Trash is emptied. Fails if the message is already in Trash. message_id in the result is the id before the move; Mail can give the message a new one.",
            inputSchema: schema([
                "message_id": prop("integer", "Message id, from mail_unread / mail_search"),
            ], ["message_id"])),
        action: .jxa(mailDeleteScript)),
    AppleTool(
        tool: Tool(
            name: "mail_send",
            description: "Send an email via Mail.",
            inputSchema: schema([
                "to": prop("string", "Recipient email address"),
                "subject": prop("string", "Subject"),
                "body": prop("string", "Body text"),
            ], ["to", "subject"])),
        action: .jxa(mailSendScript)),

    // Escape hatch
    AppleTool(
        tool: Tool(
            name: "apple_run_jxa",
            description: "Run an arbitrary JXA (JavaScript for Automation) snippet on the Mac for anything the typed tools don't cover. Define nothing; write a statement sequence that may `return` a value — helpers esc(text), textToHtml(text), iso(date) and arg object `a` (from args_json) are in scope. Return JSON.stringify(...) or an object.",
            inputSchema: schema([
                "javascript": prop("string", "JXA code, e.g. \"const Cal = Application('Calendar'); return Cal.calendars().map(c => c.name());\""),
                "args_json": prop("string", "JSON object available as `a` inside the snippet"),
            ], ["javascript"])),
        action: .jxa(appleRunScript)),
]

// MARK: - Registration

func registerAppleTools(_ server: Server) async {
    for appleTool in appleTools {
        let capability = appleTool.capability
        await server.addTool(appleTool.tool) { arguments, _ in
            let activity = ActivityRecorder(tool: appleTool, arguments: arguments)
            guard capability.isAvailable else {
                let message = capability.unavailableMessage
                activity.rejected(message)
                return .error(message)
            }
            CallStats.shared.recordCall(appleTool.tool.name)
            do {
                let output = try await appleTool.run(arguments)
                activity.succeeded()
                return .text(output)
            } catch {
                let message = error.localizedDescription
                CallStats.shared.recordError()
                activity.failed(message)
                throw MCPError.internalError(message)
            }
        }
    }

    // List only the tools whose capability is on, checked on every request.
    await server.setHandler(for: ListTools.self) { params, _ in
        if params.cursor != nil {
            throw MCPError.invalidParams("Invalid cursor")
        }
        return ListTools.Result(tools: appleTools.filter { $0.capability.isAvailable }.map(\.tool))
    }
}
