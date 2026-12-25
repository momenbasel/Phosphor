import Foundation

struct PhotoQuery: Hashable, Sendable {
    enum Filter: String, CaseIterable, Sendable {
        case all = "All"
        case photos = "Photos"
        case videos = "Videos"
        case screenshots = "Screenshots"

        func includes(_ type: MediaItem.MediaType) -> Bool {
            switch self {
            case .all: return true
            case .photos: return type == .photo || type == .livePhoto || type == .screenshot
            case .videos: return type == .video
            case .screenshots: return type == .screenshot
            }
        }
    }

    enum Sort: String, CaseIterable, Sendable {
        case original = "Original Order"
        case largest = "Largest First"
        case smallest = "Smallest First"
        case fileType = "File Type"
        case name = "Name"

        var requiresSize: Bool { self == .largest || self == .smallest }
    }

    var filter = Filter.all
    var sort = Sort.original
    var search = ""

    struct Results: Sendable {
        let query: PhotoQuery
        let items: [MediaItem]
        let bytes: Int64?

        func extractionItems(selection: Set<String>) -> [MediaItem] {
            selection.isEmpty ? items : items.filter { selection.contains($0.id) }
        }
    }

    func results(in items: [MediaItem]) async throws -> Results {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        var bytes: Int64? = 0
        var matches = try items.filter { item in
            try Task.checkCancellation()
            guard filter.includes(item.mediaType),
                  term.isEmpty || item.filename.localizedStandardContains(term) else { return false }
            if let total = bytes {
                let (sum, overflow) = total.addingReportingOverflow(Int64(item.size))
                bytes = item.size > 0 && !overflow ? sum : nil
            }
            return true
        }

        if sort != .original {
            try matches.sort { lhs, rhs in
                try Task.checkCancellation()
                if sort.requiresSize && lhs.size != rhs.size {
                    if lhs.size == 0 { return false }
                    if rhs.size == 0 { return true }
                    return sort == .largest ? lhs.size > rhs.size : lhs.size < rhs.size
                }
                if sort == .fileType && lhs.fileExtension != rhs.fileExtension {
                    return lhs.fileExtension < rhs.fileExtension
                }
                let order = lhs.filename.localizedStandardCompare(rhs.filename)
                return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
            }
        }
        return Results(query: self, items: matches, bytes: bytes)
    }
}
