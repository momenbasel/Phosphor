import Foundation

/// A Voice Memos recording stored in a backup.
struct VoiceMemo: Identifiable, Hashable, Sendable {
    let id: String // backup fileID
    let domain: String
    let relativePath: String
    let title: String
    let date: Date?
    let duration: TimeInterval?
    let folder: String?
    let size: Int

    var filename: String { (relativePath as NSString).lastPathComponent }
    var fileExtension: String { (filename as NSString).pathExtension.lowercased() }

    var durationString: String? {
        guard let duration, duration.isFinite, duration >= 0, duration < 1_000_000 else { return nil }
        let total = Int(duration.rounded())
        let (hours, minutes, seconds) = (total / 3600, total / 60 % 60, total % 60)
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
            : String(format: "%d:%02d", minutes, seconds)
    }

    /// "2024-05-01 14-30 Title.m4a": sorts by date and is valid on any volume.
    var exportFilename: String {
        var stem = Self.sanitized(title)
        if let date {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd HH-mm"
            stem = formatter.string(from: date) + " " + stem
        }
        return "\(stem).\(fileExtension.isEmpty ? "m4a" : fileExtension)"
    }

    /// Titles come from the device: drop path separators, characters FAT/exFAT
    /// rejects and leading dots, and leave room for a date and a suffix within
    /// the 255-byte filename limit.
    private static func sanitized(_ title: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|")
            .union(.controlCharacters)
            .union(.newlines)
        var name = title.components(separatedBy: forbidden).joined(separator: "-")
        while name.utf8.count > 180 { name.removeLast() }
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return name.isEmpty ? "Voice Memo" : name
    }
}

/// One recording row from CloudRecordings.db or the older Recordings.db.
struct VoiceMemoMetadata {
    /// Audio filename; nil when the row has no local file.
    let filename: String?
    let title: String?
    let date: Date?
    let duration: TimeInterval?
    let folderID: Int?

    /// Columns differ between iOS releases, so each one is optional.
    init(row: [String: Any?]) {
        func text(_ key: String) -> String? {
            guard let value = (row[key] ?? nil) as? String else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        func number(_ key: String) -> Double? {
            let value = row[key] ?? nil
            return (value as? Double) ?? (value as? Int).map(Double.init)
        }

        filename = text("ZPATH").map { ($0 as NSString).lastPathComponent }
        // From iOS 17 ZCUSTOMLABEL holds a timestamp and the visible title is in
        // ZCUSTOMLABELFORSORTING, so it is only the last resort.
        title = text("ZCUSTOMLABELFORSORTING") ?? text("ZENCRYPTEDTITLE") ?? text("ZCUSTOMLABEL")
        date = number("ZDATE").map(Date.init(timeIntervalSinceReferenceDate:))
        duration = number("ZDURATION")
        folderID = (row["ZFOLDER"] ?? nil) as? Int
    }

    /// Recording time from a name such as "20240501 143000-1A2B3C4D.m4a", used
    /// when the database has no row for the file.
    static func date(fromFilename filename: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd HHmmss"
        formatter.isLenient = false
        return formatter.date(from: String(filename.prefix(15)))
    }
}
