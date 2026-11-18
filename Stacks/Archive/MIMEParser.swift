import Foundation

/// An email taken apart: who, when, the readable body, and the files that came with it.
nonisolated struct ParsedMail: Sendable {
    var messageID: String?
    var subject = ""
    var from = ""
    var to: [String] = []
    var cc: [String] = []
    var replyTo: [String] = []
    var date: Date?
    var text: String?
    var html: String?
    var attachments: [Attachment] = []

    struct Attachment: Sendable {
        var filename: String
        var mimeType: String
        var data: Data
    }
}

/// Reads a raw internet message (RFC 5322 + MIME) as stored on a mail server. Written for
/// importing old mail, so it is forgiving: anything it can't make sense of is skipped or kept
/// as an attachment, never a reason to fail the whole message.
nonisolated enum MIMEParser {
    static func parse(_ raw: Data) -> ParsedMail {
        var mail = ParsedMail()
        let (headers, _) = split(raw)

        mail.messageID = header("message-id", in: headers)?.trimmingCharacters(in: .whitespaces)
        mail.subject = decodeWords(header("subject", in: headers) ?? "")
        mail.from = decodeWords(header("from", in: headers) ?? "")
        mail.to = addresses(header("to", in: headers))
        mail.cc = addresses(header("cc", in: headers))
        mail.replyTo = addresses(header("reply-to", in: headers))
        mail.date = header("date", in: headers).flatMap(parseDate)

        walk(raw, depth: 0, into: &mail)
        return mail
    }

    // MARK: - Structure

    private typealias Headers = [(name: String, value: String)]

    private static func walk(_ part: Data, depth: Int, into mail: inout ParsedMail) {
        let (headers, body) = split(part)
        let contentType = parameters(header("content-type", in: headers) ?? "text/plain")
        let disposition = parameters(header("content-disposition", in: headers) ?? "")
        let type = contentType.value.lowercased()

        if type.hasPrefix("multipart/"), depth < 12, let boundary = contentType.params["boundary"], !boundary.isEmpty {
            for child in parts(of: body, boundary: boundary) {
                walk(child, depth: depth + 1, into: &mail)
            }
            return
        }

        let decoded = decodeBody(body, encoding: header("content-transfer-encoding", in: headers))
        let filename = (disposition.params["filename"] ?? contentType.params["name"]).map(decodeWords)
        let isAttachment = disposition.value.lowercased() == "attachment"

        if !isAttachment, filename == nil, type == "text/plain" || type == "text/html" || type.isEmpty {
            let string = string(decoded, charset: contentType.params["charset"])
            if type == "text/html" {
                if mail.html == nil { mail.html = string } else { mail.html! += string }
            } else {
                if mail.text == nil { mail.text = string } else { mail.text! += "\n\n" + string }
            }
            return
        }

        guard !decoded.isEmpty else { return }
        let fallback = type == "message/rfc822" ? "forwarded message.eml" : "attachment \(mail.attachments.count + 1)"
        mail.attachments.append(.init(
            filename: filename?.isEmpty == false ? filename! : fallback,
            mimeType: type.isEmpty ? "application/octet-stream" : type,
            data: decoded
        ))
    }

    /// Splits a message or part into its headers and body at the first blank line.
    private static func split(_ data: Data) -> (headers: Headers, body: Data) {
        let crlf = data.range(of: Data("\r\n\r\n".utf8))
        let lf = data.range(of: Data("\n\n".utf8))
        let separator: Range<Data.Index>? = switch (crlf, lf) {
        case let (a?, b?): a.lowerBound <= b.lowerBound ? a : b
        case let (a?, nil): a
        case let (nil, b?): b
        default: nil
        }
        let headerData = separator.map { data[data.startIndex..<$0.lowerBound] } ?? data
        let body = separator.map { Data(data[$0.upperBound...]) } ?? Data()

        var headers: Headers = []
        let text = String(data: headerData, encoding: .utf8) ?? String(decoding: headerData, as: UTF8.self)
        for line in text.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) {
            if line.first == " " || line.first == "\t", !headers.isEmpty {
                // A folded line continues the previous header.
                headers[headers.count - 1].value += " " + line.trimmingCharacters(in: .whitespaces)
            } else if let colon = line.firstIndex(of: ":") {
                headers.append((line[..<colon].lowercased(), line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)))
            }
        }
        return (headers, body)
    }

    private static func header(_ name: String, in headers: Headers) -> String? {
        headers.first { $0.name == name }?.value
    }

    /// The pieces of a multipart body between its boundary lines.
    private static func parts(of body: Data, boundary: String) -> [Data] {
        let delimiter = Data("--\(boundary)".utf8)
        var results: [Data] = []
        var partStart: Data.Index?
        var searchFrom = body.startIndex

        while let found = body.range(of: delimiter, in: searchFrom..<body.endIndex) {
            searchFrom = found.upperBound
            // A boundary only counts at the start of a line.
            guard found.lowerBound == body.startIndex || body[body.index(before: found.lowerBound)] == 0x0A else { continue }

            if let start = partStart {
                var end = body.index(before: found.lowerBound) // the "\n" before the boundary
                if end > start, body[body.index(before: end)] == 0x0D { end = body.index(before: end) }
                if end >= start { results.append(Data(body[start..<end])) }
            }
            // "--boundary--" closes the multipart.
            if body.distance(from: found.upperBound, to: body.endIndex) >= 2,
               body[found.upperBound] == 0x2D, body[body.index(after: found.upperBound)] == 0x2D {
                return results
            }
            guard let lineEnd = body[found.upperBound...].firstIndex(of: 0x0A) else { return results }
            partStart = body.index(after: lineEnd)
        }
        // No closing boundary (truncated mail): take what's left.
        if let start = partStart, start < body.endIndex { results.append(Data(body[start...])) }
        return results
    }

    // MARK: - Decoding

    private static func decodeBody(_ body: Data, encoding: String?) -> Data {
        switch encoding?.trimmingCharacters(in: .whitespaces).lowercased() {
        case "base64": Data(base64Encoded: body, options: .ignoreUnknownCharacters) ?? body
        case "quoted-printable": quotedPrintable(body, underscoreIsSpace: false)
        default: body
        }
    }

    private static func quotedPrintable(_ data: Data, underscoreIsSpace: Bool) -> Data {
        func hex(_ byte: UInt8) -> UInt8? {
            switch byte {
            case 0x30...0x39: byte - 0x30
            case 0x41...0x46: byte - 0x41 + 10
            case 0x61...0x66: byte - 0x61 + 10
            default: nil
            }
        }
        let bytes = [UInt8](data)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            let byte = bytes[i]
            if byte == 0x3D { // "="
                if i + 2 < bytes.count, let high = hex(bytes[i + 1]), let low = hex(bytes[i + 2]) {
                    out.append(high << 4 | low)
                    i += 3
                    continue
                }
                // A soft line break: "=" at the end of a line joins it to the next.
                if i + 1 < bytes.count, bytes[i + 1] == 0x0A { i += 2; continue }
                if i + 2 < bytes.count, bytes[i + 1] == 0x0D, bytes[i + 2] == 0x0A { i += 3; continue }
                if i + 1 == bytes.count { i += 1; continue }
            }
            out.append(underscoreIsSpace && byte == 0x5F ? 0x20 : byte)
            i += 1
        }
        return Data(out)
    }

    private static func string(_ data: Data, charset: String?) -> String {
        if let charset = charset?.trimmingCharacters(in: .whitespaces), !charset.isEmpty {
            let encoding = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
            if encoding != kCFStringEncodingInvalidId,
               let string = String(data: data, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding))) {
                return string
            }
        }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252) ?? String(decoding: data, as: UTF8.self)
    }

    /// Decodes `=?charset?B?…?=` / `=?charset?Q?…?=` words in a header value.
    static func decodeWords(_ value: String) -> String {
        guard value.contains("=?") else { return value }
        // Whitespace between two encoded words is not part of the text.
        let joined = value.replacing(#/\?=\s+=\?/#, with: "?==?")
        return joined.replacing(#/=\?([^?\s]+)\?([bBqQ])\?([^?]*)\?=/#) { match in
            let payload = Data(match.output.3.utf8)
            let bytes = match.output.2.lowercased() == "b"
                ? Data(base64Encoded: payload, options: .ignoreUnknownCharacters) ?? Data()
                : quotedPrintable(payload, underscoreIsSpace: true)
            return string(bytes, charset: String(match.output.1.split(separator: "*").first ?? ""))
        }
    }

    /// `text/html; charset="utf-8"; name=report.pdf` → the value and its parameters.
    private static func parameters(_ header: String) -> (value: String, params: [String: String]) {
        var pieces: [String] = []
        var current = ""
        var quoted = false
        var escaped = false
        for character in header {
            if escaped { current.append(character); escaped = false; continue }
            if quoted, character == "\\" { escaped = true; continue }
            if character == "\"" { quoted.toggle(); continue }
            if character == ";", !quoted { pieces.append(current); current = ""; continue }
            current.append(character)
        }
        pieces.append(current)

        var params: [String: String] = [:]
        var continued: [String: [(Int, String)]] = [:]
        for piece in pieces.dropFirst() {
            guard let equals = piece.firstIndex(of: "=") else { continue }
            var name = piece[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            var value = piece[piece.index(after: equals)...].trimmingCharacters(in: .whitespaces)

            // RFC 2231: `name*=utf-8''percent%20encoded` and `name*0=`, `name*1=` continuations.
            let extended = name.hasSuffix("*")
            if extended { name.removeLast() }
            var index: Int?
            if let star = name.lastIndex(of: "*"), let number = Int(name[name.index(after: star)...]) {
                index = number
                name = String(name[..<star])
            }
            if extended {
                let segments = value.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
                let encodedText = segments.count == 3 ? String(segments[2]) : value
                let charset = segments.count == 3 ? String(segments[0]) : "utf-8"
                var bytes = Data()
                var rest = Substring(encodedText)
                while let character = rest.first {
                    rest = rest.dropFirst()
                    if character == "%", rest.count >= 2, let byte = UInt8(rest.prefix(2), radix: 16) {
                        bytes.append(byte)
                        rest = rest.dropFirst(2)
                    } else {
                        bytes.append(contentsOf: String(character).utf8)
                    }
                }
                value = string(bytes, charset: charset)
            }
            if let index {
                continued[name, default: []].append((index, value))
            } else if params[name] == nil || extended {
                params[name] = value
            }
        }
        for (name, segments) in continued {
            params[name] = segments.sorted { $0.0 < $1.0 }.map(\.1).joined()
        }
        return (pieces.first?.trimmingCharacters(in: .whitespaces) ?? "", params)
    }

    /// Splits an address header on the commas that separate addresses (not ones inside quotes).
    private static func addresses(_ header: String?) -> [String] {
        guard let header, !header.isEmpty else { return [] }
        var results: [String] = []
        var current = ""
        var quoted = false
        var angle = false
        for character in header {
            if character == "\"" { quoted.toggle() }
            if !quoted, character == "<" { angle = true }
            if !quoted, character == ">" { angle = false }
            if character == ",", !quoted, !angle {
                results.append(current)
                current = ""
            } else {
                current.append(character)
            }
        }
        results.append(current)
        return results.map { decodeWords($0.trimmingCharacters(in: .whitespaces)) }.filter { !$0.isEmpty }
    }

    static func parseDate(_ value: String) -> Date? {
        let cleaned = value
            .replacing(#/\([^)]*\)/#, with: "")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for format in [
            "EEE, d MMM yyyy HH:mm:ss Z", "d MMM yyyy HH:mm:ss Z", "EEE, d MMM yyyy HH:mm Z", "d MMM yyyy HH:mm Z",
            "EEE, d MMM yyyy HH:mm:ss zzz", "d MMM yyyy HH:mm:ss zzz", "EEE, d MMM yy HH:mm:ss Z", "d-MMM-yyyy HH:mm:ss Z",
        ] {
            formatter.dateFormat = format
            if let date = formatter.date(from: cleaned) { return date }
        }
        return nil
    }
}
