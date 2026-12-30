import CSQLite
import Foundation
import MCP

/// Message history, read from the Messages database with sqlite3 in-process.
///
/// The Messages app's own scripting can no longer enumerate messages —
/// `chat.messages()` fails with `-1700 Can't convert types` however it is
/// addressed — so the chat database is the only remaining route. That file
/// belongs to Messages, so this needs **Full Disk Access** for appl-daemon
/// (System Settings → Privacy & Security → Full Disk Access), and the app has
/// to be restarted after granting it.
enum MessagesStore {
    /// Overridable so the queries can be exercised against a fixture database.
    static var databasePath: String {
        ProcessInfo.processInfo.environment["APPL_MESSAGES_DB"]
            ?? NSHomeDirectory() + "/Library/Messages/chat.db"
    }

    private static let notPermitted = """
        Cannot read the Messages database. Grant appl-daemon Full Disk Access \
        (System Settings > Privacy & Security > Full Disk Access), then quit and \
        reopen the app.
        """

    // MARK: Access

    enum Access: Equatable, Sendable {
        case readable
        /// macOS refused, which is what a missing Full Disk Access looks like.
        case notPermitted
        /// There is no database, so nothing shows whether access is allowed.
        case missing
        case failed(String)
    }

    /// Whether `read` could open the database now. Opens and closes it without
    /// running a query.
    static func checkAccess() -> Access {
        let path = databasePath
        let (status, handle) = Database.open(path: path)
        let message = String(cString: sqlite3_errmsg(handle))
        sqlite3_close_v2(handle)
        switch status {
        case SQLITE_OK: return .readable
        case SQLITE_AUTH, SQLITE_PERM: return .notPermitted
        default: break
        }
        // SQLite reports most other failures alike, so ask the system for the reason.
        let descriptor = open(path, O_RDONLY)
        guard descriptor < 0 else {
            close(descriptor)
            return .failed(message)
        }
        return switch errno {
        case EPERM, EACCES: .notPermitted
        case ENOENT: .missing
        default: .failed(message)
        }
    }

    // MARK: Tool

    static func read(_ args: ToolArguments) async throws -> Value {
        let chat = try args.require("chat")
        let limit = max(1, min(args.int("limit") ?? 20, 200))

        return try Database(path: databasePath).use { database in
            // Apple hands out participant names formatted ("+351 910 532 933")
            // while the database stores handles unformatted ("+351910532933"),
            // so both forms are matched.
            let bindings: [Database.Binding] = [.text(chat), .text(compact(chat))]
            guard let matched = try database.query(resolveChatSQL, bindings).first else {
                throw MessagesError("No chat matching: \(chat)")
            }
            let chatID = matched["rowid"] ?? ""
            let messages = try database.query(fetchSQL, [.text(chatID), .int(limit)])

            var result: [String: Value] = [
                "chat": s(matched["name"].flatMap { $0.isEmpty ? nil : $0 } ?? matched["identifier"] ?? chat),
                "chat_id": s(matched["identifier"] ?? ""),
                // Newest first for the LIMIT, then oldest first for reading.
                "messages": .array(messages.reversed().map(message)),
            ]
            if let participants = matched["participants"], !participants.isEmpty {
                result["participants"] = .array(participants.components(separatedBy: ", ").map(s))
            }
            if let handles = matched["handle_count"], let count = Int(handles), count > 1 {
                result["group"] = b(true)
            }
            if messages.isEmpty {
                result["note"] = s("No messages in this chat yet.")
            }
            return .object(result)
        }
    }

    // MARK: Row → JSON

    private static func message(_ row: [String: String]) -> Value {
        let text = row["text"] ?? ""
        let attachments = Int(row["attachments"] ?? "0") ?? 0
        let body: String
        if !text.isEmpty {
            body = text
        } else if let rich = row["rich_body"], let extracted = textFromAttributedBody(rich) {
            // Current macOS keeps most message bodies here instead of `text`.
            body = extracted
        } else if attachments > 0 {
            body = "(no text — \(attachments) attachment\(attachments == 1 ? "" : "s"))"
        } else if row["has_rich_text"] == "1" {
            body = "(rich text body that could not be read)"
        } else {
            body = ""
        }
        return .object([
            "id": n(Int(row["id"] ?? "0") ?? 0),
            "date": s(row["date"] ?? ""),
            "from": row["from_me"] == "1" ? s("me") : s(row["sender"] ?? ""),
            "text": s(body),
        ])
    }

    // MARK: Queries

    /// A phone number or address with the formatting taken out, so a handle can
    /// be compared however each side happens to punctuate it.
    static func compact(_ value: String) -> String {
        value.filter { !" -()[].".contains($0) }
    }

    /// The chat named by an id, a display name or a participant. A direct chat
    /// with the participant wins over a group that merely contains them.
    private static let resolveChatSQL = """
        SELECT c.ROWID AS rowid,
               COALESCE(c.display_name, '') AS name,
               c.chat_identifier AS identifier,
               COALESCE((SELECT group_concat(h.id, ', ')
                         FROM chat_handle_join j JOIN handle h ON h.ROWID = j.handle_id
                         WHERE j.chat_id = c.ROWID), '') AS participants,
               (SELECT COUNT(*) FROM chat_handle_join j2 WHERE j2.chat_id = c.ROWID) AS handle_count
        FROM chat c
        WHERE c.chat_identifier = ?1
           OR c.chat_identifier = ?2
           OR c.guid = ?1
           OR c.chat_identifier LIKE '%' || ?2 || '%'
           OR COALESCE(c.display_name, '') LIKE '%' || ?1 || '%'
           OR EXISTS (SELECT 1 FROM chat_handle_join j JOIN handle h ON h.ROWID = j.handle_id
                      WHERE j.chat_id = c.ROWID
                        AND (h.id = ?1
                             OR replace(replace(replace(replace(h.id, ' ', ''), '-', ''), '(', ''), ')', '')
                                LIKE '%' || ?2 || '%'))
        ORDER BY (c.chat_identifier = ?1 OR c.chat_identifier = ?2) DESC, handle_count ASC, c.ROWID DESC
        LIMIT 1
        """

    private static let fetchSQL = """
        SELECT m.ROWID AS id,
               COALESCE(m.text, '') AS text,
               CASE WHEN m.text IS NULL THEN hex(m.attributedBody) ELSE NULL END AS rich_body,
               strftime('%Y-%m-%dT%H:%M:%S.000Z', m.date / 1000000000 + 978307200, 'unixepoch') AS date,
               COALESCE(h.id, '') AS sender,
               m.is_from_me AS from_me,
               (m.attributedBody IS NOT NULL) AS has_rich_text,
               (SELECT COUNT(*) FROM message_attachment_join a WHERE a.message_id = m.ROWID) AS attachments
        FROM chat_message_join j JOIN message m ON m.ROWID = j.message_id
        LEFT JOIN handle h ON h.ROWID = m.handle_id
        WHERE j.chat_id = ?1
        ORDER BY m.date DESC
        LIMIT ?2
        """

    // MARK: Rich-text bodies

    /// The message text out of an `attributedBody` blob (hex, as SQLite prints it).
    ///
    /// The blob is an NSKeyedArchiver typedstream, which has no published layout,
    /// so this is deliberately best effort: find the last `NSString` marker, drop
    /// the framing and any bytes that don't decode, then keep the longest run of
    /// printable text. Messages whose text lives in `text` never come through
    /// here; when extraction fails the caller says so rather than inventing text.
    static func textFromAttributedBody(_ hex: String) -> String? {
        guard let data = Data(hexString: hex) else { return nil }
        // Without the marker there is nothing to anchor on, and scanning the
        // whole blob would just return its own framing words ("streamtyped").
        guard let marker = data.range(of: Data("NSString".utf8), options: .backwards) else { return nil }
        let payload = data[marker.upperBound...]
        let decoded = String(decoding: payload, as: UTF8.self)

        // Split on anything that isn't ordinary text — framing bytes decode to
        // replacement characters, and the blob is padded with control bytes.
        var best = ""
        var current = ""
        for character in decoded {
            let isText = character == "\n" || character == "\t"
                || (character >= " " && character != "\u{FFFC}" && character != "\u{FFFD}"
                    && character != "\u{FFFE}" && character != "\u{FFFF}")
            if isText {
                current.append(character)
            } else {
                if current.count > best.count { best = current }
                current = ""
            }
        }
        if current.count > best.count { best = current }
        let trimmed = best.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

struct MessagesError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// A read-only connection to one SQLite database.
private final class Database {
    enum Binding {
        case text(String)
        case int(Int)
    }

    private let handle: OpaquePointer?

    /// The caller closes the handle, which SQLite can return even on failure.
    static func open(path: String) -> (status: Int32, handle: OpaquePointer?) {
        var handle: OpaquePointer?
        // Read-only, so a busy database is reported instead of locked harder.
        let status = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY, nil)
        return (status, handle)
    }

    init(path: String) throws {
        let (status, handle) = Self.open(path: path)
        guard status == SQLITE_OK, handle != nil else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            sqlite3_close_v2(handle)
            throw Self.error(status: status, message: message)
        }
        self.handle = handle
    }

    deinit { sqlite3_close_v2(handle) }

    /// Runs `body`. The connection closes in `deinit`, once the last reference is gone.
    func use<T>(_ body: (Database) throws -> T) throws -> T {
        try body(self)
    }

    /// One row per result, column name → text (SQLite's own rendering of
    /// numbers, and NULL as an empty string).
    func query(_ sql: String, _ bindings: [Binding] = []) throws -> [[String: String]] {
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard prepared == SQLITE_OK else {
            throw Self.error(status: prepared, message: message)
        }
        defer { sqlite3_finalize(statement) }

        for (offset, binding) in bindings.enumerated() {
            let index = Int32(offset + 1)
            switch binding {
            case .text(let value):
                // SQLITE_TRANSIENT: SQLite copies it, so the Swift string can go.
                sqlite3_bind_text(statement, index, value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            case .int(let value):
                sqlite3_bind_int64(statement, index, Int64(value))
            }
        }

        var rows: [[String: String]] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                throw Self.error(status: step, message: message)
            }
            var row: [String: String] = [:]
            for column in 0..<sqlite3_column_count(statement) {
                guard let name = sqlite3_column_name(statement, column) else { continue }
                let key = String(cString: name)
                if sqlite3_column_type(statement, column) == SQLITE_NULL { continue }
                if let text = sqlite3_column_text(statement, column) {
                    row[key] = String(cString: text)
                }
            }
            rows.append(row)
        }
        return rows
    }

    private var message: String {
        handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
    }

    /// A denial or a missing file reads as an opaque "unable to open database
    /// file", so both are reported with the permission to grant.
    private static func error(status: Int32, message: String) -> MessagesError {
        switch status {
        case SQLITE_CANTOPEN, SQLITE_PERM, SQLITE_AUTH, SQLITE_READONLY, SQLITE_NOTADB:
            return MessagesError(
                "Cannot read the Messages database (\(message)). Grant appl-daemon Full Disk Access "
                    + "(System Settings > Privacy & Security > Full Disk Access), then quit and reopen the app.")
        default:
            return MessagesError("Reading the Messages database failed: \(message)")
        }
    }
}

extension Data {
    /// Bytes from a hex string, as SQLite's `hex()` prints them.
    init?(hexString: String) {
        let characters = Array(hexString.utf8)
        guard characters.count.isMultiple(of: 2) else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(characters.count / 2)
        var index = 0
        while index < characters.count {
            guard let high = Self.hexValue(characters[index]),
                let low = Self.hexValue(characters[index + 1])
            else { return nil }
            bytes.append(high << 4 | low)
            index += 2
        }
        self.init(bytes)
    }

    private static func hexValue(_ character: UInt8) -> UInt8? {
        switch character {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): character - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): character - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): character - UInt8(ascii: "A") + 10
        default: nil
        }
    }
}
