import Foundation
import SwiftUI

@MainActor
final class PhotoViewModel: ObservableObject {
    enum Source: Hashable {
        case device(String)
        case backup(String, Date?)
    }

    @Published private(set) var items: [MediaItem] = []
    @Published private(set) var isLoading = true
    @Published private(set) var loadError: String?
    @Published private(set) var isRemote = false
    @Published var alertMessage: String?

    let library = PhotoLibrary()
    let extractor = PhotoExtractor()
    private let live = LiveDeviceBrowser()
    private var isExtracting = false
    private var hasClosed = false

    func load(_ source: Source) async {
        isLoading = true
        hasClosed = false
        loadError = nil
        defer {
            isLoading = false
            if Task.isCancelled || hasClosed { close() }
        }
        do {
            let loaded: [MediaItem]
            switch source {
            case .device(let udid):
                if !live.isMounted {
                    guard await live.mount(udid: udid) else {
                        loadError = live.lastError
                        return
                    }
                }
                try Task.checkCancellation()
                await live.scanPhotos()
                loadError = live.lastError
                isRemote = live.mountPath == nil
                loaded = try await library.loadDevice(live.photos, mount: live.mountPath)
            case .backup(let path, _):
                loaded = try await library.loadBackup(at: path)
            }
            try Task.checkCancellation()
            items = loaded
        } catch is CancellationError {
            return
        } catch {
            loadError = error.localizedDescription
        }
    }

    func close() {
        hasClosed = true
        guard !isLoading, !isExtracting, live.mountPath != nil else { return }
        Task { await live.unmount() }
    }

    func extract(_ requested: [MediaItem], source: Source, to folder: URL) async {
        guard !isExtracting, !requested.isEmpty else { return }
        isExtracting = true
        extractor.extractionProgress = 0
        defer {
            isExtracting = false
            if hasClosed { close() }
        }
        let count: Int
        let error: String?
        switch source {
        case .device:
            let ids = Set(requested.map(\.id))
            count = await live.exportPhotos(live.photos.filter { ids.contains($0.id) }, to: folder.path) {
                self.extractor.extractionProgress = $0
            }
            error = live.lastError
        case .backup(let path, _):
            count = await extractor.extractMedia(items: requested, from: path, to: folder.path)
            error = extractor.lastError
        }
        if count > 0 { NSWorkspace.shared.open(folder) }
        let summary = String(localized: "Extracted \(count) of \(requested.count) files.")
        alertMessage = error.map { "\(summary)\n\($0)" } ?? summary
    }
}
