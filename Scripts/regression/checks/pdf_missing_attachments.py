from __future__ import annotations

import hashlib
import shutil
import sqlite3
import subprocess
import tempfile
from pathlib import Path


PROBE = r'''
import Foundation
import PDFKit

extension Date {
    var shortString: String { "Dec 1, 2026" }
    var iso8601String: String { ISO8601DateFormatter().string(from: self) }
}

struct ContactDirectory {
    static let empty = ContactDirectory()
    func groupTitle(participants: [String]) -> String { participants.joined() }
    func name(forHandle: String) -> String? { nil }
    func displayName(forHandle: String) -> String { forHandle }
}

struct BackupUnlockStore {
    static let shared = Self()
    func isUnlocked(_ path: String) -> Bool { false }
}

struct BackupManifest {
    struct FileEntry { let isFile = true }
    init(backupPath: String) throws {}
    func entry(withFileID: String) -> FileEntry? { FileEntry() }
    func readablePath(for entry: FileEntry) throws -> String { throw CocoaError(.fileReadCorruptFile) }
}

@main
struct Probe {
    static func main() throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let original = URL(fileURLWithPath: CommandLine.arguments[2])
        let source = root.appendingPathComponent("sms.db").path
        let exporter = try MessageExporter(databasePath: source, backupPath: root.path)
        let chat = MessageChat(id: 1, chatIdentifier: "Fixture", displayName: "", participants: [],
                               resolvedTitle: "", lastMessageDate: nil, messageCount: 6, isGroupChat: false)
        let all = try exporter.getMessages(chatId: 1)
        precondition(all.count == 6)
        let mixed = Array(all.prefix(3))
        let target = root.appendingPathComponent("exports")
        func export(_ messages: [Message], partial: Bool) throws -> (URL, Int) {
            try exporter.exportChatPDFBundle(chat: chat, messages: messages, to: target.path,
                                             allowMissingAttachments: partial)
        }
        func pdf(_ folder: URL) -> PDFDocument {
            PDFDocument(url: folder.appendingPathComponent("Fixture.pdf"))!
        }
        func checkClean() throws {
            let entries = try fm.contentsOfDirectory(atPath: target.path)
            precondition(!entries.contains { $0.contains(".staging-") || !$0.hasPrefix(".") })
        }

        do {
            _ = try exporter.exportChatPDFBundle(chat: chat, messages: mixed, to: target.path)
            fatalError("Default export accepted a missing file")
        } catch MessageExportError.attachmentUnavailable {}
        do {
            _ = try export([all[2]], partial: false)
            fatalError("Strict export accepted missing filename")
        } catch MessageExportError.attachmentUnavailable {}
        for format in MessageExportFormat.allCases {
            do {
                try exporter.exportMessages(mixed, chatTitle: chat.title, format: format,
                                            to: target.appendingPathComponent("strict." + format.fileExtension).path)
                fatalError("Ordinary export accepted a missing original")
            } catch MessageExportError.attachmentUnavailable {}
        }
        do {
            _ = try export([all[4]], partial: true)
            fatalError("A directory was silently treated as a missing original")
        } catch MessageExportError.attachmentUnavailable {}
        do {
            _ = try export([all[5]], partial: true)
            fatalError("A missing attachment record was silently ignored")
        } catch MessageExportError.attachmentDetailsChanged {}
        let damaged = try MessageExporter(databasePath: root.appendingPathComponent("damaged.db").path, backupPath: root.path)
        do {
            _ = try damaged.exportChatPDFBundle(chat: chat, messages: mixed, to: target.path, allowMissingAttachments: true)
            fatalError("A failed attachment query was ignored")
        } catch SQLiteReader.SQLiteError.prepareFailed {}
        let encrypted = try MessageExporter(databasePath: source, backupPath: root.path, unlockedManifest: BackupManifest(backupPath: root.path))
        for partial in [true, false] {
            do {
                _ = try encrypted.exportChatPDFBundle(chat: chat, messages: mixed, to: target.path, allowMissingAttachments: partial)
                fatalError("Decryption failure was ignored")
            } catch let error as CocoaError where error.code == .fileReadCorruptFile {}
        }
        if getuid() != 0 {
            try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: original.path)
            do {
                _ = try export(mixed, partial: true)
                fatalError("Read permission failure was ignored")
            } catch let error as CocoaError where error.code == .fileReadNoPermission || error.code == .fileWriteNoPermission {}
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: original.path)
        }
        do {
            _ = try exporter.exportChatPDFBundle(chat: chat, messages: mixed, to: source, allowMissingAttachments: true)
            fatalError("Invalid output directory accepted")
        } catch is CocoaError {}
        do {
            var checks = 0
            _ = try exporter.exportChatPDFBundle(chat: chat, messages: mixed, to: target.path, allowMissingAttachments: true,
                                                 cancellationCheck: {
                checks += 1
                if checks == 9 { throw CancellationError() }
            })
            fatalError("Cancellation was ignored")
        } catch is CancellationError {}
        try checkClean()

        let (folder, count) = try export(mixed, partial: true)
        let text = pdf(folder).string!
        precondition(count == 2 && text.contains("Incomplete PDF"))
        precondition(text.components(separatedBy: "Missing attachment •").count == 3)
        for label in ["Before", "After", "good.png", "missing.jpg", "IMG_5448.jpg"] {
            precondition(text.contains(label), label)
        }
        let copied = try Data(contentsOf: folder.appendingPathComponent("Attachments/good.png"))
        let bytes = try Data(contentsOf: original)
        precondition(copied == bytes)
        let (complete, zero) = try export([all[0]], partial: true)
        precondition(zero == 0 && !pdf(complete).string!.contains("Incomplete PDF"))
        let (many, total) = try export([all[3]], partial: true)
        let pages = pdf(many)
        precondition(total == 50 && pages.pageCount > 1)
        let first = pages.page(at: 0)!.string!
        precondition(first.contains("1 message") && !first.contains("1 messages") && first.contains("missing-0.jpg"))
        precondition(pages.string!.contains("missing-49.jpg") && pages.string!.contains("Last body"))
        let empty = try fm.contentsOfDirectory(atPath: many.appendingPathComponent("Attachments").path)
        precondition(empty.isEmpty)

        let thread = try exporter.getMessages(chatId: 2)
        precondition(thread.count == 6)
        let (quoted, _) = try export(thread, partial: false)
        let quotes = pdf(quoted).string!
        precondition(quotes.components(separatedBy: "Inline reply:").count == 2 && quotes.contains("Me: Thread root"))
        precondition(!quotes.contains("original message"))
        let (filtered, _) = try export(Array(thread.dropFirst()), partial: false)
        precondition(!pdf(filtered).string!.contains("Inline reply:"))
        let json = target.appendingPathComponent("thread.json")
        try exporter.exportMessages(thread, chatTitle: chat.title, format: .json, to: json.path)
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: json)) as! [String: Any]
        let messages = raw["messages"] as! [[String: Any]]
        precondition(messages[1]["reply_to_guid"] as? String == "m7" && messages[1]["thread_originator_guid"] == nil)
        precondition(messages[4]["reply_to_guid"] as? String == "m8" && messages[4]["thread_originator_guid"] as? String == " bp:0/m7 ")
    }
}
'''


def test_single_pdf_explicit_partial_export(root: Path) -> None:
    with tempfile.TemporaryDirectory() as tmp:
        folder = Path(tmp)
        with sqlite3.connect(folder / 'sms.db') as db:
            db.executescript("""
                CREATE TABLE chat (guid TEXT);
                CREATE TABLE message (ROWID INTEGER PRIMARY KEY, guid TEXT, text TEXT, date INTEGER, is_from_me INTEGER,
                    service TEXT, cache_has_attachments INTEGER, is_read INTEGER, handle_id INTEGER);
                CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER);
                CREATE TABLE handle (id TEXT);
                CREATE TABLE message_attachment_join (message_id INTEGER, attachment_id INTEGER);
                CREATE TABLE attachment (ROWID INTEGER PRIMARY KEY, guid TEXT, filename TEXT, mime_type TEXT, transfer_name TEXT, total_bytes INTEGER);
            """)
            for number, body in enumerate(['Before', 'Missing', 'After', 'Last body', 'Bad source', 'Lost record'], 1):
                db.execute("INSERT INTO message VALUES (NULL, ?, ?, ?, 0, 'SMS', 1, 1, NULL)", (f'm{number}', body, number))
                db.execute("INSERT INTO chat_message_join VALUES (1, ?)", (number,))
            records = [(1, 'good.png'), (1, 'hidden.pluginPayloadAttachment'), (2, 'missing.jpg'),
                       (3, 'IMG_5448.jpg'), (5, 'bad.jpg')] + [(4, f'missing-{i}.jpg') for i in range(50)]
            for number, name in records:
                path = None if number == 3 else f'~/Library/SMS/Attachments/{name}'
                result = db.execute("INSERT INTO attachment VALUES (NULL, ?, ?, 'image/png', ?, 0)", (name, path, name))
                db.execute('INSERT INTO message_attachment_join VALUES (?, ?)', (number, result.lastrowid))
            db.executescript("""
                ALTER TABLE message ADD COLUMN reply_to_guid TEXT;
                ALTER TABLE message ADD COLUMN thread_originator_guid TEXT;
            """)
            thread = [('Thread root', None, None), ('Reply alone', 'm7', None), ('Missing target', 'm7', 'm999'),
                      ('Self reference', 'm7', 'p:0/m10'), ('True reply', 'm8', ' bp:0/m7 '), ('Blank', 'm7', ' ')]
            for number, (body, reply, origin) in enumerate(thread, 7):
                db.execute("INSERT INTO message VALUES (NULL, ?, ?, ?, 1, 'iMessage', 0, 1, NULL, ?, ?)",
                           (f'm{number}', body, number, reply, origin))
                db.execute("INSERT INTO chat_message_join VALUES (2, ?)", (number,))
        with sqlite3.connect(folder / 'damaged.db') as db:
            db.execute("CREATE TABLE message (guid TEXT)")
        def blob(name: str) -> Path:
            digest = hashlib.sha1(f'MediaDomain-Library/SMS/Attachments/{name}'.encode()).hexdigest()
            return folder / digest[:2] / digest
        good = blob('good.png')
        good.parent.mkdir(exist_ok=True)
        shutil.copyfile(root / 'Resources/banner.png', good)
        blob('bad.jpg').mkdir(parents=True)
        probe = folder / 'Probe.swift'
        probe.write_text(PROBE)
        src = root / 'Sources/Phosphor'
        util = src / 'Utilities'
        files = [src / 'Services/MessageExporter.swift', src / 'Models/Message.swift']
        files.extend(util / f'{name}.swift' for name in [
            'SQLiteReader', 'MessageAttachmentExporter', 'MessageExportBundleWriter',
            'MessageExportTransaction', 'PDFTranscriptWriter', 'CSVExport', 'HTMLEscaping',
            'MessageAttributedBodyDecoder',
        ])
        files.extend(sorted((util / 'MessageTypedStream').glob('*.swift')))
        binary = folder / 'Probe'
        subprocess.run(['swiftc', '-whole-module-optimization', '-j', '2', '-parse-as-library',
                        *files, probe, '-o', binary], check=True, timeout=180)
        subprocess.run([binary, folder, good], check=True, timeout=60)
