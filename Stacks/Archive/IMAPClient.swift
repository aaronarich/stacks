import Foundation
import Network

nonisolated struct IMAPMailbox: Sendable, Hashable {
    /// The name exactly as the server sent it, for use in commands.
    let name: String
    let flags: String
}

nonisolated enum IMAPError: LocalizedError {
    case closed
    case connection(String)
    case loginFailed(String)
    case command(String)

    var errorDescription: String? {
        switch self {
        case .closed: "The mail server closed the connection."
        case .connection(let reason): "Couldn't connect to the mail server. \(reason)"
        case .loginFailed(let reason): "The mail server didn't accept that Apple Account and app-specific password. \(reason)"
        case .command(let reason): "The mail server refused a request: \(reason)"
        }
    }
}

/// Just enough IMAP to read a mailbox: sign in, list folders, list message numbers, download
/// a message. It only ever opens folders read-only (EXAMINE) and fetches with PEEK, so nothing
/// on the server changes: nothing is marked read, moved, or deleted.
actor IMAPClient {
    private let connection: NWConnection
    private var buffer = Data()
    private var tagNumber = 0

    /// `tls: false` exists for testing against a local stand-in server; real servers need TLS.
    init(host: String, port: UInt16 = 993, tls: Bool = true) {
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 30
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: NWParameters(tls: tls ? .init() : nil, tcp: tcp))
    }

    /// Stops everything, from any thread. Pending reads fail.
    nonisolated func cancel() {
        connection.cancel()
    }

    func connect() async throws {
        let connection = connection
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let resumed = OSAllocatedFlag()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if resumed.setOnce() { continuation.resume() }
                case .failed(let error), .waiting(let error):
                    if resumed.setOnce() {
                        connection.cancel()
                        continuation.resume(throwing: IMAPError.connection(error.localizedDescription))
                    }
                case .cancelled:
                    if resumed.setOnce() { continuation.resume(throwing: IMAPError.closed) }
                default:
                    break
                }
            }
            connection.start(queue: .global(qos: .utility))
        }
        _ = try await readResponseLine() // the server's greeting
    }

    func login(user: String, password: String) async throws {
        do {
            _ = try await command("LOGIN \(quoted(user)) \(quoted(password))")
        } catch IMAPError.command(let reason) {
            throw IMAPError.loginFailed(reason)
        }
    }

    func logout() async {
        _ = try? await command("LOGOUT")
        connection.cancel()
    }

    func listMailboxes() async throws -> [IMAPMailbox] {
        try await command("LIST \"\" \"*\"").compactMap { line in
            guard let match = line.text.firstMatch(of: #/^\* LIST \(([^)]*)\) (?:"(?:[^"\\]|\\.)*"|NIL) (.*)$/#) else { return nil }
            let rest = String(match.output.2)
            let name: String
            if let literal = line.literals.first {
                name = String(decoding: literal, as: UTF8.self)
            } else if rest.hasPrefix("\"") {
                name = String(rest.dropFirst().dropLast()).replacing("\\\"", with: "\"").replacing("\\\\", with: "\\")
            } else {
                name = rest
            }
            return IMAPMailbox(name: name, flags: String(match.output.1))
        }
    }

    /// Opens a folder read-only. `uidValidity` changes if the server renumbers the folder.
    func examine(_ mailbox: String) async throws -> (uidValidity: UInt32, count: Int) {
        let lines = try await command("EXAMINE \(quoted(mailbox))")
        var validity: UInt32 = 0
        var count = 0
        for line in lines {
            if let match = line.text.firstMatch(of: #/UIDVALIDITY (\d+)/#) { validity = UInt32(match.output.1) ?? 0 }
            if let match = line.text.firstMatch(of: #/^\* (\d+) EXISTS/#) { count = Int(match.output.1) ?? 0 }
        }
        return (validity, count)
    }

    /// Message numbers (UIDs) in the open folder above `after`, skipping messages over `maxBytes`.
    /// `sample` is the start of the server's reply, for reporting when nothing could be read from it.
    ///
    /// This lists with FETCH rather than SEARCH: iCloud answered a combined
    /// `UID SEARCH UID n:* SMALLER x` with no matches for folders holding thousands of messages.
    func uids(after: UInt32, maxBytes: Int) async throws -> (uids: [UInt32], sample: String) {
        let lines = try await command("UID FETCH \(after + 1):* (UID RFC822.SIZE)")
        var found: [UInt32] = []
        for line in lines where line.text.contains("FETCH") {
            guard let uid = line.text.firstMatch(of: #/\bUID (\d+)/#).flatMap({ UInt32($0.output.1) }) else { continue }
            let size = line.text.firstMatch(of: #/RFC822\.SIZE (\d+)/#).flatMap { Int($0.output.1) } ?? 0
            // "n:*" always includes the newest message, even when it's not above `after`.
            if uid > after, size <= maxBytes { found.append(uid) }
        }
        return (found.sorted(), String((lines.first?.text ?? "(no reply lines)").prefix(100)))
    }

    /// One whole message, without marking it read. `nil` if it has gone since it was listed.
    func fetch(uid: UInt32) async throws -> (data: Data, receivedAt: Date?)? {
        let lines = try await command("UID FETCH \(uid) (UID INTERNALDATE BODY.PEEK[])")
        guard let line = lines.first(where: { $0.text.contains("FETCH") && !$0.literals.isEmpty }),
              let data = line.literals.max(by: { $0.count < $1.count }) else { return nil }
        let received = line.text.firstMatch(of: #/INTERNALDATE "([^"]+)"/#).flatMap { MIMEParser.parseDate(String($0.output.1)) }
        return (data, received)
    }

    // MARK: - Protocol plumbing

    private struct Line {
        var text: String
        /// Blocks of raw bytes the server sent inline (announced as `{count}` in the text).
        var literals: [Data] = []
    }

    /// Sends a command and collects the server's lines until its tagged completion.
    private func command(_ text: String) async throws -> [Line] {
        tagNumber += 1
        let tag = "s\(tagNumber)"
        try await send(Data("\(tag) \(text)\r\n".utf8))

        var lines: [Line] = []
        while true {
            let line = try await readResponseLine()
            if line.text.hasPrefix(tag + " ") {
                let status = line.text.dropFirst(tag.count + 1)
                guard status.uppercased().hasPrefix("OK") else { throw IMAPError.command(String(status.prefix(200))) }
                return lines
            }
            if line.text.hasPrefix("* BYE") { throw IMAPError.closed }
            lines.append(line)
        }
    }

    private func readResponseLine() async throws -> Line {
        var line = Line(text: "")
        while true {
            let piece = try await readLine()
            line.text += piece
            guard let match = piece.firstMatch(of: #/\{(\d+)\}$/#), let count = Int(match.output.1) else { return line }
            line.literals.append(try await readBytes(count))
        }
    }

    private func readLine() async throws -> String {
        let terminator = Data([0x0D, 0x0A])
        while true {
            if let range = buffer.range(of: terminator) {
                let line = String(decoding: buffer[buffer.startIndex..<range.lowerBound], as: UTF8.self)
                buffer = Data(buffer[range.upperBound...])
                return line
            }
            buffer.append(try await receive())
        }
    }

    private func readBytes(_ count: Int) async throws -> Data {
        while buffer.count < count {
            buffer.append(try await receive())
        }
        let bytes = Data(buffer.prefix(count))
        buffer = Data(buffer.dropFirst(count))
        return bytes
    }

    private func receive() async throws -> Data {
        let connection = connection
        return try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 18) { data, _, _, error in
                if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: error.map { IMAPError.connection($0.localizedDescription) } ?? IMAPError.closed)
                }
            }
        }
    }

    private func send(_ data: Data) async throws {
        let connection = connection
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: IMAPError.connection(error.localizedDescription))
                } else {
                    continuation.resume()
                }
            })
        }
    }

    private func quoted(_ value: String) -> String {
        "\"" + value.replacing("\\", with: "\\\\").replacing("\"", with: "\\\"") + "\""
    }
}

/// A one-shot flag: `setOnce()` is true only for the first caller. Guards a continuation that
/// several connection-state callbacks could otherwise resume twice.
nonisolated private final class OSAllocatedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var isSet = false

    func setOnce() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if isSet { return false }
        isSet = true
        return true
    }
}
