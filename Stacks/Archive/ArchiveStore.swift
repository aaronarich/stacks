import Foundation
import SQLite3

/// One search result from the archive.
nonisolated struct ArchiveHit: Identifiable, Hashable, Sendable {
    let id: String
    let date: Date
    let sender: String
    let subject: String
    let mailbox: String
    let hasAttachment: Bool
    let snippet: String
}

/// A message as stored in the archive. Same field names as Resend's thread emails, so a stored
/// message decodes straight into `ThreadEmail` and the normal reader can show it.
nonisolated struct ArchivedMessage: Encodable, Sendable {
    struct Attachment: Encodable, Sendable {
        let id: String
        let filename: String
        let size: Int
    }

    let id: String
    var direction = "inbound"
    let from: String
    let to: [String]
    let cc: [String]
    let replyTo: [String]
    let subject: String
    let messageId: String?
    let html: String?
    let text: String?
    let attachments: [Attachment]
    var read = true
    let receivedAt: Date
}

/// What the importer hands over for each message: the stored message plus the fields to index.
nonisolated struct ArchiveImportItem: Sendable {
    let id: String
    let date: Date
    let sender: String
    let recipients: String
    let subject: String
    let mailbox: String
    let hasAttachment: Bool
    let text: String
    let message: ArchivedMessage
}

nonisolated enum ArchiveError: LocalizedError {
    case database(String)
    case notFound

    var errorDescription: String? {
        switch self {
        case .database(let message): "The mail archive's database reported a problem: \(message)"
        case .notFound: "That message isn't in the archive any more."
        }
    }
}

/// The mail archive on this device: one SQLite database (messages plus a full-text index) and a
/// folder of attachment files, in Application Support. Nothing here leaves the device.
actor ArchiveStore {
    static let shared = ArchiveStore()

    private static let folder = AnnotationStore.root.appending(path: "MailArchive")
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private var database: OpaquePointer?

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }()

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }()

    // MARK: Reading

    func count() throws -> Int {
        try query("SELECT COUNT(*) FROM messages").first.flatMap { $0[0] as? Int64 }.map(Int.init) ?? 0
    }

    /// Every word must appear in the subject, sender, or body; the last word also matches as a
    /// prefix so results appear while typing. `startDate` / `endDate` are `YYYY-MM-DD`.
    func search(_ text: String, sender: String? = nil, startDate: String? = nil, endDate: String? = nil, limit: Int = 25) throws -> [ArchiveHit] {
        var conditions: [String] = []
        var values: [Any?] = []

        // Words are quoted, so nothing typed is read as search syntax.
        let words = text.matches(of: #/[\p{L}\p{N}]+/#).prefix(16).map { String($0.output) }
        let match = words.enumerated().map { "\"\($0.element)\"" + ($0.offset == words.count - 1 ? "*" : "") }.joined(separator: " ")
        if !match.isEmpty {
            conditions.append("messages_fts MATCH ?")
            values.append(match)
        }
        if let sender, !sender.isEmpty {
            conditions.append("m.sender LIKE ?")
            values.append("%\(sender.replacing(#/[%_]/#, with: ""))%")
        }
        if let start = startDate.flatMap(Self.day) {
            conditions.append("m.date >= ?")
            values.append(Int64(start.timeIntervalSince1970))
        }
        if let end = endDate.flatMap(Self.day) {
            conditions.append("m.date <= ?")
            values.append(Int64(end.timeIntervalSince1970) + 86_399)
        }
        guard !conditions.isEmpty else { return [] }

        let sql = match.isEmpty
            ? "SELECT m.id, m.date, m.sender, m.subject, m.mailbox, m.has_attachment, m.snippet FROM messages m WHERE \(conditions.joined(separator: " AND ")) ORDER BY m.date DESC LIMIT ?"
            : """
              SELECT m.id, m.date, m.sender, m.subject, m.mailbox, m.has_attachment, snippet(messages_fts, 3, '', '', '…', 18)
              FROM messages_fts JOIN messages m ON m.id = messages_fts.id
              WHERE \(conditions.joined(separator: " AND ")) ORDER BY m.date DESC LIMIT ?
              """
        return try query(sql, values + [Int64(limit)]).map { row in
            ArchiveHit(
                id: row[0] as? String ?? "",
                date: Date(timeIntervalSince1970: Double(row[1] as? Int64 ?? 0)),
                sender: row[2] as? String ?? "",
                subject: row[3] as? String ?? "",
                mailbox: row[4] as? String ?? "",
                hasAttachment: (row[5] as? Int64 ?? 0) == 1,
                snippet: (row[6] as? String ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
            )
        }
    }

    func message(id: String) throws -> ThreadEmail {
        guard let data = try query("SELECT message FROM messages WHERE id = ?", [id]).first?[0] as? Data else {
            throw ArchiveError.notFound
        }
        return try Self.decoder.decode(ThreadEmail.self, from: data)
    }

    /// Where an attachment's file is. Attachments are plain files, so Quick Look can open them.
    nonisolated static func attachmentURL(messageID: String, index: String, filename: String) -> URL {
        let safeName = filename.replacing(#/[\/:\x00-\x1f]/#, with: "_")
        return folder.appending(path: "attachments/\(messageID)/\(index)-\(String(safeName.suffix(120)))")
    }

    // MARK: Writing

    /// Adds messages the archive doesn't have yet. Importing the same message twice changes
    /// nothing, so an interrupted import can simply be run again.
    func add(_ items: [ArchiveImportItem]) throws {
        guard !items.isEmpty else { return }
        try execute("BEGIN")
        do {
            for item in items {
                guard try query("SELECT 1 FROM messages WHERE id = ?", [item.id]).isEmpty else { continue }
                let stored = try Self.encoder.encode(item.message)
                try query(
                    "INSERT INTO messages (id, date, sender, recipients, subject, mailbox, has_attachment, snippet, message) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
                    [item.id, Int64(item.date.timeIntervalSince1970), item.sender, item.recipients, item.subject, item.mailbox,
                     Int64(item.hasAttachment ? 1 : 0), String(item.text.prefix(200)), stored]
                )
                try query("INSERT INTO messages_fts (id, subject, sender, body) VALUES (?, ?, ?, ?)", [item.id, item.subject, item.sender, item.text])
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func saveAttachment(_ data: Data, filename: String, messageID: String, index: Int) throws {
        let url = Self.attachmentURL(messageID: messageID, index: String(index), filename: filename)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    /// Removes the whole archive from this device.
    func deleteEverything() {
        if let database { sqlite3_close(database) }
        database = nil
        try? FileManager.default.removeItem(at: Self.folder)
    }

    /// Bytes the archive takes on disk.
    func sizeOnDisk() -> Int64 {
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .isRegularFileKey]
        guard let files = FileManager.default.enumerator(at: Self.folder, includingPropertiesForKeys: Array(keys)) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in files {
            let values = try? file.resourceValues(forKeys: keys)
            if values?.isRegularFile == true { total += Int64(values?.totalFileAllocatedSize ?? 0) }
        }
        return total
    }

    // MARK: - SQLite plumbing

    private func connection() throws -> OpaquePointer {
        if let database { return database }
        try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        var handle: OpaquePointer?
        guard sqlite3_open(Self.folder.appending(path: "archive.sqlite").path, &handle) == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "couldn't open the file"
            sqlite3_close(handle)
            throw ArchiveError.database(message)
        }
        database = handle
        try execute("PRAGMA journal_mode = WAL")
        try execute("""
            CREATE TABLE IF NOT EXISTS messages (
                id TEXT PRIMARY KEY, date INTEGER NOT NULL, sender TEXT, recipients TEXT, subject TEXT,
                mailbox TEXT, has_attachment INTEGER NOT NULL DEFAULT 0, snippet TEXT, message BLOB NOT NULL
            )
            """)
        try execute("CREATE INDEX IF NOT EXISTS messages_date ON messages (date)")
        try execute("CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(id UNINDEXED, subject, sender, body, tokenize = 'porter unicode61')")
        return handle
    }

    private func execute(_ sql: String) throws {
        let handle = try connection()
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
            throw ArchiveError.database(String(cString: sqlite3_errmsg(handle)))
        }
    }

    /// Runs one statement with bound values and returns its rows (Int64, Double, String, Data, or nil).
    @discardableResult
    private func query(_ sql: String, _ values: [Any?] = []) throws -> [[Any?]] {
        let handle = try connection()
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else {
            throw ArchiveError.database(String(cString: sqlite3_errmsg(handle)))
        }
        defer { sqlite3_finalize(statement) }

        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case let value as String: sqlite3_bind_text(statement, index, value, -1, Self.transient)
            case let value as Int64: sqlite3_bind_int64(statement, index, value)
            case let value as Double: sqlite3_bind_double(statement, index, value)
            case let value as Data:
                _ = value.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), Self.transient) }
            default: sqlite3_bind_null(statement, index)
            }
        }

        var rows: [[Any?]] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return rows }
            guard step == SQLITE_ROW else { throw ArchiveError.database(String(cString: sqlite3_errmsg(handle))) }
            rows.append((0..<sqlite3_column_count(statement)).map { column in
                switch sqlite3_column_type(statement, column) {
                case SQLITE_INTEGER: sqlite3_column_int64(statement, column)
                case SQLITE_FLOAT: sqlite3_column_double(statement, column)
                case SQLITE_TEXT: String(cString: sqlite3_column_text(statement, column))
                case SQLITE_BLOB:
                    sqlite3_column_blob(statement, column).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(statement, column))) } ?? Data()
                default: nil
                }
            })
        }
    }

    private static func day(_ text: String) -> Date? {
        try? Date.ISO8601FormatStyle().year().month().day().parse(text)
    }
}
