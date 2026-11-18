import CryptoKit
import Foundation

nonisolated struct ImportProgress: Sendable, Equatable {
    var mailbox = ""
    var done = 0
    var total = 0
    /// Messages that couldn't be read or stored and were left out.
    var skipped = 0
    var attachmentsSkipped = 0
    /// One line per folder that has mail: how many messages iCloud reports, how many were new.
    /// Shown when the import ends, so "nothing new" can be told apart from "nothing found".
    var folders: [String] = []
}

/// How far a folder has been imported, so the next run only fetches what's new.
nonisolated struct ImportCheckpoint: Codable, Sendable {
    var uidValidity: UInt32
    var lastUID: UInt32
}

/// Copies an iCloud Mail account into the archive: connects over IMAP, reads every message in
/// every folder (not Junk, Trash, or Drafts), and stores each one, parsed, in the archive.
/// The mailbox itself is only read. Safe to stop and run again: it resumes per folder, and the
/// archive ignores messages it already has.
nonisolated enum ArchiveImporter {
    static let host = "imap.mail.me.com"
    private static let maxMessageBytes = 60_000_000
    private static let maxAttachmentBytes = 50_000_000
    private static let maxHTMLBytes = 2_000_000
    private static let batchCount = 25
    private static let batchBytes = 8_000_000

    // `@concurrent`: parsing tens of thousands of messages must not happen on the main thread,
    // which is where a plain async function called from the model would run.
    @concurrent
    static func run(
        appleID: String,
        password: String,
        includeAttachments: Bool,
        archive: ArchiveStore,
        checkpoints: [String: ImportCheckpoint],
        progress: @escaping @Sendable (ImportProgress) async -> Void,
        saveCheckpoint: @escaping @Sendable (String, ImportCheckpoint) async -> Void
    ) async throws -> ImportProgress {
        let imap = IMAPClient(host: host)
        return try await withTaskCancellationHandler {
            try await imap.connect()
            try await login(imap, appleID: appleID, password: password)

            // Work out what there is to do before starting, so progress has a total.
            var plan: [(mailbox: IMAPMailbox, validity: UInt32, uids: [UInt32])] = []
            var status = ImportProgress()
            for mailbox in try await imap.listMailboxes() where shouldImport(mailbox) {
                try Task.checkCancellation()
                status.mailbox = mailbox.name
                await progress(status)
                let (validity, onServer) = try await imap.examine(mailbox.name)
                let saved = checkpoints[mailbox.name]
                let after = saved?.uidValidity == validity ? saved!.lastUID : 0
                let (uids, sample) = try await imap.uids(after: after, maxBytes: maxMessageBytes)
                if !uids.isEmpty { plan.append((mailbox, validity, uids)) }
                status.total += uids.count
                if onServer > 0 {
                    var line = "\(mailbox.name): \(onServer) on iCloud, \(uids.count) new"
                    if after > 0 { line += " (already imported up to message \(after))" }
                    // A folder with mail that lists nothing from the start means the reply wasn't understood.
                    if uids.isEmpty, after == 0 { line += ". Server replied: \(sample)" }
                    status.folders.append(line)
                }
            }

            for (mailbox, validity, uids) in plan {
                status.mailbox = mailbox.name
                await progress(status)
                _ = try await imap.examine(mailbox.name)

                var batch: [ArchiveImportItem] = []
                var batchSize = 0
                func flush(through uid: UInt32) async throws {
                    // A batch where every message was skipped stored nothing, so it must not
                    // mark the folder as done: the next import would never try those again.
                    guard !batch.isEmpty else { return }
                    try await archive.add(batch)
                    batch = []
                    batchSize = 0
                    await saveCheckpoint(mailbox.name, ImportCheckpoint(uidValidity: validity, lastUID: uid))
                }

                for uid in uids {
                    try Task.checkCancellation()
                    if let fetched = try await imap.fetch(uid: uid) {
                        let mail = MIMEParser.parse(fetched.data)
                        let id = identifier(for: mail, mailbox: mailbox.name, validity: validity, uid: uid)
                        var stored: [ArchivedMessage.Attachment] = []
                        if includeAttachments {
                            for (index, attachment) in mail.attachments.enumerated() {
                                guard attachment.data.count <= maxAttachmentBytes else {
                                    status.attachmentsSkipped += 1
                                    continue
                                }
                                do {
                                    try await archive.saveAttachment(attachment.data, filename: attachment.filename, messageID: id, index: index)
                                    stored.append(.init(id: String(index), filename: attachment.filename, size: attachment.data.count))
                                } catch {
                                    status.attachmentsSkipped += 1
                                }
                            }
                        }
                        let item = item(for: mail, id: id, mailbox: mailbox.name, receivedAt: fetched.receivedAt, attachments: stored)
                        batch.append(item)
                        batchSize += (item.message.html?.utf8.count ?? 0) + item.text.utf8.count
                    } else {
                        status.skipped += 1
                    }
                    status.done += 1
                    if batch.count >= batchCount || batchSize >= batchBytes { try await flush(through: uid) }
                    await progress(status)
                }
                if let last = uids.last { try await flush(through: last) }
            }

            await imap.logout()
            return status
        } onCancel: {
            imap.cancel()
        }
    }

    /// Apple documents the username as the part before the @ for iCloud addresses, with the full
    /// address as the fallback. Two tries at most, so a wrong password can't trip a lockout.
    private static func login(_ imap: IMAPClient, appleID: String, password: String) async throws {
        let address = appleID.trimmingCharacters(in: .whitespaces)
        let parts = address.split(separator: "@")
        let isAppleDomain = parts.count == 2 && ["icloud.com", "me.com", "mac.com"].contains(parts[1].lowercased())
        let candidates = isAppleDomain ? [String(parts[0]), address] : [address]
        for (index, user) in candidates.enumerated() {
            do {
                try await imap.login(user: user, password: password)
                return
            } catch IMAPError.loginFailed(let reason) {
                if index == candidates.count - 1 { throw IMAPError.loginFailed(reason) }
            }
        }
    }

    private static func shouldImport(_ mailbox: IMAPMailbox) -> Bool {
        let flags = mailbox.flags.lowercased()
        if ["\\noselect", "\\junk", "\\trash", "\\drafts", "\\all"].contains(where: flags.contains) { return false }
        return !["junk", "deleted messages", "trash", "drafts", "notes"].contains(mailbox.name.lowercased())
    }

    /// Stable across runs and folders: derived from the Message-ID when there is one.
    private static func identifier(for mail: ParsedMail, mailbox: String, validity: UInt32, uid: UInt32) -> String {
        let basis = mail.messageID.map { "id:" + $0.lowercased() } ?? "uid:\(mailbox)/\(validity)/\(uid)"
        return SHA256.hash(data: Data(basis.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private static func item(for mail: ParsedMail, id: String, mailbox: String, receivedAt: Date?, attachments: [ArchivedMessage.Attachment]) -> ArchiveImportItem {
        let date = mail.date ?? receivedAt ?? Date(timeIntervalSince1970: 0)
        let html = mail.html.flatMap { $0.utf8.count <= maxHTMLBytes ? $0 : nil }
        let plain = EmailText.plain(text: mail.text, html: mail.html)
        return ArchiveImportItem(
            id: id,
            date: date,
            sender: mail.from,
            recipients: (mail.to + mail.cc).joined(separator: ", "),
            subject: mail.subject,
            mailbox: mailbox,
            hasAttachment: !mail.attachments.isEmpty,
            text: String(plain.prefix(200_000)),
            message: ArchivedMessage(
                id: id, from: mail.from, to: mail.to, cc: mail.cc, replyTo: mail.replyTo, subject: mail.subject,
                messageId: mail.messageID, html: html, text: mail.text ?? (html == nil ? plain : nil),
                attachments: attachments, receivedAt: date
            )
        )
    }
}
