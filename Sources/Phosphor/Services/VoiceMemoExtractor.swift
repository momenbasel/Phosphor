import Foundation

/// Lists and exports Voice Memos recordings from an iOS backup.
///
/// - Older iOS: MediaDomain, Media/Recordings with Recordings.db or CloudRecordings.db
/// - Newer iOS: AppDomainGroup-group.com.apple.VoiceMemos.shared, Recordings with CloudRecordings.db
///
/// Audio files drive the listing and the databases only describe them, so a
/// recording is still exported when its row is missing or unreadable.
struct VoiceMemoExtractor {

    struct Library: Sendable {
        var memos: [VoiceMemo] = []
        /// Recordings the database lists without audio in this backup, for
        /// example ones that exist only in iCloud.
        var missingAudioCount = 0
    }

    struct ExportOutcome: Sendable {
        var exported = 0
        var total = 0
        var cancelled = false
        var failures: [String] = []
    }

    /// Matches the device paths of everything `library()` reads. The app group
    /// folder is a random UUID on the device, so only its tail is stable; files
    /// of other apps that slip through are dropped by domain when listing.
    static let devicePathRegex = "/Recordings/[^/]+$"

    private static let audioExtensions: Set<String> = ["m4a", "qta", "caf", "wav", "aac"]

    private let manifest: BackupManifest

    init(backupPath: String) throws {
        manifest = try BackupManifest(backupPath: backupPath)
    }

    // MARK: - Listing

    func library() throws -> Library {
        let entries = try manifest.files(matching: "%Recordings/%")
            .filter { $0.isFile && Self.isRecordingsFolder(of: $0) }
        let audio = manifest.resolvingSizes(for: entries.filter { Self.audioExtensions.contains($0.fileExtension) })

        let legacy = entries.filter { $0.fileName == "Recordings.db" }.flatMap(metadata(in:))
        let current = entries.filter { $0.fileName == "CloudRecordings.db" }.flatMap(metadata(in:))

        // Later rows win, so the current database overrides the legacy one.
        var byFilename: [String: (row: VoiceMemoMetadata, folder: String?)] = [:]
        for item in legacy + current {
            if let filename = item.row.filename { byFilename[filename] = item }
        }

        var library = Library()
        library.memos = audio.map { entry in
            let match = byFilename[entry.fileName]
            return VoiceMemo(
                id: entry.id,
                domain: entry.domain,
                relativePath: entry.relativePath,
                title: match?.row.title ?? (entry.fileName as NSString).deletingPathExtension,
                date: match?.row.date ?? VoiceMemoMetadata.date(fromFilename: entry.fileName),
                duration: match?.row.duration,
                folder: match?.folder,
                size: entry.size
            )
        }
        .sorted { ($0.date ?? .distantPast, $0.filename) > ($1.date ?? .distantPast, $1.filename) }

        let available = Set(audio.map(\.fileName))
        library.missingAudioCount = (current.isEmpty ? legacy : current).filter { item in
            guard let filename = item.row.filename else { return true }
            return !available.contains(filename)
        }.count
        return library
    }

    /// Only direct children of the app's Recordings folder. Edited memos keep
    /// partial takes in nested .composition folders, which are not recordings.
    private static func isRecordingsFolder(of entry: BackupManifest.FileEntry) -> Bool {
        let folder = (entry.relativePath as NSString).deletingLastPathComponent
        if entry.domain == "MediaDomain" { return folder == "Media/Recordings" }
        return entry.domain.contains("com.apple.VoiceMemos")
            && (folder as NSString).lastPathComponent == "Recordings"
    }

    private func metadata(in database: BackupManifest.FileEntry) -> [(row: VoiceMemoMetadata, folder: String?)] {
        guard let path = try? manifest.readablePath(for: database),
              let reader = try? SQLiteReader(path: path),
              let tables = try? reader.tableNames(),
              let table = ["ZCLOUDRECORDING", "ZRECORDING"].first(where: tables.contains),
              let rows = try? reader.query("SELECT * FROM \(table)") else { return [] }

        var folders: [Int: String] = [:]
        if tables.contains("ZFOLDER"), let folderRows = try? reader.query("SELECT * FROM ZFOLDER") {
            for row in folderRows {
                if let id = row["Z_PK"] as? Int, let name = row["ZENCRYPTEDNAME"] as? String {
                    folders[id] = name
                }
            }
        }
        return rows.map { row in
            let item = VoiceMemoMetadata(row: row)
            return (item, item.folderID.flatMap { folders[$0] })
        }
    }

    // MARK: - Export

    /// Copies the original audio without re-encoding. Existing files are never
    /// overwritten.
    func export(_ memos: [VoiceMemo], to directory: URL, onProgress: (Int) -> Void) -> ExportOutcome {
        var outcome = ExportOutcome(total: memos.count)
        for (index, memo) in memos.enumerated() {
            let entry = BackupManifest.FileEntry(
                id: memo.id, domain: memo.domain, relativePath: memo.relativePath,
                flags: 1, size: memo.size
            )
            do {
                try Task.checkCancellation()
                _ = try CollisionSafeFilePublisher.publish(
                    preferredFilename: memo.exportFilename,
                    in: directory
                ) { staging in
                    try manifest.extractFile(entry, to: staging.path)
                    if let date = memo.date {
                        try? FileManager.default.setAttributes(
                            [.creationDate: date, .modificationDate: date],
                            ofItemAtPath: staging.path
                        )
                    }
                }
                outcome.exported += 1
            } catch is CancellationError {
                outcome.cancelled = true
                return outcome
            } catch {
                outcome.failures.append("\(memo.title): \(error.localizedDescription)")
            }
            onProgress(index + 1)
        }
        return outcome
    }
}
