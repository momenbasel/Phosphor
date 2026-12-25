import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers

actor PhotoLibrary {
    private let thumbnails = NSCache<NSString, CGImage>()
    private var manifest: BackupManifest?
    private var mountRoot: URL?
    private var videoReaders = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init() {
        thumbnails.totalCostLimit = 32 * 1_024 * 1_024
        thumbnails.countLimit = 300
    }

    func loadBackup(at path: String) throws -> [MediaItem] {
        let backup = try BackupManifest(backupPath: path)
        let items = try backup.cameraRollPhotos().map { entry in
            try Task.checkCancellation()
            return MediaItem(
                id: entry.id, filename: entry.fileName, relativePath: entry.relativePath,
                size: backup.fileSize(for: entry), domain: entry.domain,
                mediaType: MediaItem.mediaType(for: entry.fileName)
            )
        }
        manifest = backup
        return items
    }

    func loadDevice(_ photos: [LiveDeviceBrowser.LivePhoto], mount: String?) throws -> [MediaItem] {
        mountRoot = mount.map { URL(fileURLWithPath: $0, isDirectory: true) }
        return try photos.map { photo in
            try Task.checkCancellation()
            return MediaItem(
                id: photo.id, filename: photo.name, relativePath: photo.path,
                size: Int(clamping: photo.size), domain: "",
                mediaType: MediaItem.mediaType(for: photo.name), modified: photo.modified
            )
        }
    }

    func thumbnail(for item: MediaItem) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        if let cached = thumbnails.object(forKey: item.id as NSString) { return cached }
        let url: URL
        var encryptedImage: Data?
        if let manifest {
            let entry = BackupManifest.FileEntry(
                id: item.id, domain: item.domain, relativePath: item.relativePath, flags: 1, size: item.size
            )
            let root = URL(fileURLWithPath: manifest.backupPath, isDirectory: true)
            url = URL(fileURLWithPath: entry.diskPath(backupRoot: manifest.backupPath))
            guard Self.isLocalFile(url, under: root) else { return nil }
            if manifest.isDecrypting {
                guard item.mediaType != .video,
                      let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                      size <= 32 * 1_024 * 1_024,
                      let data = try? manifest.fileData(for: entry) else { return nil }
                encryptedImage = data
            }
        } else if let mountRoot {
            url = URL(fileURLWithPath: item.relativePath)
            guard Self.isLocalFile(url, under: mountRoot.appendingPathComponent("DCIM")) else { return nil }
        } else {
            return nil
        }

        let image: CGImage?
        if item.mediaType == .video {
            image = await videoFrame(at: url, extension: item.fileExtension)
        } else {
            image = autoreleasepool {
                let source: CGImageSource?
                if let encryptedImage {
                    source = CGImageSourceCreateWithData(encryptedImage as CFData, nil)
                } else {
                    source = CGImageSourceCreateWithURL(url as CFURL, nil)
                }
                guard let source else { return nil }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: 360
                ]
                return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            }
        }
        guard !Task.isCancelled, let image else { return nil }
        thumbnails.setObject(image, forKey: item.id as NSString, cost: image.bytesPerRow * image.height)
        return image
    }

    private static func isLocalFile(_ url: URL, under root: URL) -> Bool {
        guard url.resolvingSymlinksInPath().path.hasPrefix(root.resolvingSymlinksInPath().path + "/"),
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        else { return false }
        return values.isRegularFile == true && values.isSymbolicLink != true
    }

    private func videoFrame(at url: URL, extension ext: String) async -> CGImage? {
        if videoReaders == 2 {
            await withCheckedContinuation { waiting.append($0) }
        } else {
            videoReaders += 1
        }
        defer {
            if waiting.isEmpty { videoReaders -= 1 }
            else { waiting.removeFirst().resume() }
        }
        guard !Task.isCancelled, let mime = UTType(filenameExtension: ext)?.preferredMIMEType else { return nil }
        let asset = AVURLAsset(url: url, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue,
            AVURLAssetOverrideMIMETypeKey: mime
        ])
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 360, height: 360)
        return try? await generator.image(at: .zero).image
    }
}
