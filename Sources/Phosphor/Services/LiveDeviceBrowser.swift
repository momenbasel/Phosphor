import Foundation
import Darwin

/// Browse device content LIVE without needing a backup.
/// Primary: pymobiledevice3 AFC (no FUSE needed). Fallback: ifuse.
@MainActor
final class LiveDeviceBrowser: ObservableObject {

    @Published var photos: [LivePhoto] = []
    @Published var isLoading = false
    @Published var isMounted = false
    @Published var lastError: String?
    @Published var mountPath: String?
    @Published var photoCount: Int = 0

    private var deviceUDID: String?
    private var usesAFC = false
    private var cachedDCIMFolders: [String] = []

    struct LivePhoto: Identifiable, Hashable, Sendable {
        let id: String
        let name: String
        let path: String
        let size: UInt64
        let modified: Date?
        let isVideo: Bool

        var sizeString: String { size.formattedFileSize }

        var sfSymbol: String {
            let ext = (name as NSString).pathExtension.lowercased()
            switch ext {
            case "mov", "mp4", "m4v": return "video.fill"
            case "png": return "photo"
            default: return "photo"
            }
        }

        var isScreenshot: Bool {
            name.lowercased().contains("screenshot") || name.hasPrefix("IMG_") && name.contains("PNG")
        }
    }

    // MARK: - Connect

    /// Connect to device via pymobiledevice3 AFC (primary) or ifuse (fallback).
    func mount(udid: String) async -> Bool {
        deviceUDID = udid

        // Primary: pymobiledevice3 AFC - scan DCIM structure first
        if PyMobileDevice.available() {
            // List DCIM subfolders to count photos before downloading
            let dcimContents = await PyMobileDevice.afcList(path: "/DCIM", udid: udid)
            if !dcimContents.isEmpty {
                usesAFC = true
                isMounted = true

                cachedDCIMFolders = dcimContents
                    .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
                    .sorted()
                photoCount = 0
                return true
            }
        }

        guard Shell.which("ifuse") != nil else {
            lastError = "Could not access device photos. Install or repair pymobiledevice3 with: pipx install pymobiledevice3"
            return false
        }

        // Optional legacy fallback: ifuse mount
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("phosphor-live-\(UUID().uuidString)").path
        let fm = FileManager.default
        do {
            try fm.createDirectory(atPath: tmpDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch {
            lastError = error.localizedDescription
            return false
        }

        let ifuseResult = await Shell.runAsync("ifuse", arguments: ["-u", udid, tmpDir])
        if ifuseResult.succeeded {
            mountPath = tmpDir
            usesAFC = false
            isMounted = true
            return true
        }

        _ = Darwin.rmdir(tmpDir)
        lastError = "Could not access device. Install pymobiledevice3: pipx install pymobiledevice3"
        return false
    }

    func unmount() async {
        if let mount = mountPath, !usesAFC {
            let result = await Shell.runAsync("umount", arguments: [mount])
            guard result.succeeded else {
                lastError = result.stderr
                return
            }
            _ = Darwin.rmdir(mount)
        }
        mountPath = nil
        deviceUDID = nil
        isMounted = false
        usesAFC = false
        cachedDCIMFolders = []
        photos = []
        photoCount = 0
    }

    // MARK: - Photo Scanning

    /// Scan and selectively pull photos from device.
    func scanPhotos() async {
        isLoading = true
        lastError = nil
        photos = []

        if usesAFC {
            await scanPhotosViaAFC()
        } else {
            await scanPhotosViaMount()
        }

        isLoading = false
    }

    /// Scan photos via pymobiledevice3 AFC - list only, no download until export.
    private func scanPhotosViaAFC() async {
        guard let udid = deviceUDID else { return }

        let photoExtensions = Set(["jpg", "jpeg", "heic", "heif", "png", "gif", "webp",
                                    "mov", "mp4", "m4v", "3gp"])

        let dcimContents = cachedDCIMFolders.isEmpty
            ? await PyMobileDevice.afcList(path: "/DCIM", udid: udid).sorted()
            : cachedDCIMFolders
        var found: [LivePhoto] = []

        for subfolder in dcimContents {
            guard !Task.isCancelled else { return }
            guard !subfolder.isEmpty, subfolder != ".", subfolder != "..", !subfolder.contains("/") else { continue }

            // Just list files - don't download them yet
            let listing = await PyMobileDevice.afcListRaw(path: "/DCIM/\(subfolder)", udid: udid)
            guard listing.succeeded else {
                lastError = String(localized: "Some folders could not be read.")
                continue
            }

            for file in listing.entries where !file.contains("/") {
                let ext = (file as NSString).pathExtension.lowercased()
                guard photoExtensions.contains(ext) else { continue }

                let remotePath = "/DCIM/\(subfolder)/\(file)"
                let isVideo = ["mov", "mp4", "m4v", "3gp"].contains(ext)

                found.append(LivePhoto(
                    id: remotePath, name: file, path: remotePath,
                    size: 0, modified: nil, isVideo: isVideo
                ))
            }
        }

        var seen = Set<String>()
        photos = found.filter { seen.insert($0.id).inserted }
        photoCount = photos.count
    }

    /// Pull a single photo from device to local temp for viewing/export.
    func pullPhoto(_ photo: LivePhoto) async -> String? {
        guard let udid = deviceUDID else { return nil }
        let tmpDir = NSTemporaryDirectory() + "phosphor-photos-\(udid.prefix(8))"
        let fm = FileManager.default
        try? fm.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)

        let localPath = (tmpDir as NSString).appendingPathComponent(uniqueLocalName(for: photo))
        if fm.fileExists(atPath: localPath) { return localPath } // Already downloaded

        let success = await PyMobileDevice.afcPull(remotePath: photo.path, localPath: localPath, udid: udid)
        return success ? localPath : nil
    }

    /// Scan photos via ifuse mount (legacy).
    private func scanPhotosViaMount() async {
        guard let mount = mountPath else { return }

        do {
            photos = try await Self.mountedPhotos(at: mount)
            photoCount = photos.count
        } catch is CancellationError {
            return
        } catch {
            lastError = error.localizedDescription
        }
    }

    nonisolated private static func mountedPhotos(at mount: String) async throws -> [LivePhoto] {
        let root = URL(fileURLWithPath: mount, isDirectory: true).appendingPathComponent("DCIM")
        let fm = FileManager.default
        let directories = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        var found: [LivePhoto] = []
        for directory in directories {
            try Task.checkCancellation()
            let flags = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard flags.isDirectory == true, flags.isSymbolicLink != true else { continue }
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
            let files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
            for file in files {
                try Task.checkCancellation()
                let type = MediaItem.mediaType(for: file.lastPathComponent)
                guard type != .unknown else { continue }
                let values = try file.resourceValues(forKeys: keys)
                guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                found.append(LivePhoto(
                    id: file.path, name: file.lastPathComponent, path: file.path,
                    size: UInt64(clamping: values.fileSize ?? 0),
                    modified: values.contentModificationDate, isVideo: type == .video
                ))
            }
        }
        return found.sorted { ($0.modified ?? .distantPast) > ($1.modified ?? .distantPast) }
    }

    // MARK: - Export

    private func uniqueLocalName(for photo: LivePhoto) -> String {
        let path = mountPath.map { mount in
            photo.path.hasPrefix(mount + "/") ? String(photo.path.dropFirst(mount.count)) : photo.path
        } ?? photo.path
        let stem = path
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .replacingOccurrences(of: "/", with: "_")
        return stem.isEmpty ? photo.name : stem
    }

    func exportPhoto(_ photo: LivePhoto, to destination: String) async throws {
        let fm = FileManager.default
        let destDir = (destination as NSString).deletingLastPathComponent
        try fm.createDirectory(atPath: destDir, withIntermediateDirectories: true)

        if usesAFC {
            // AFC mode: pull from device directly to destination
            guard let udid = deviceUDID else { throw CocoaError(.fileNoSuchFile) }
            let success = await PyMobileDevice.afcPull(remotePath: photo.path, localPath: destination, udid: udid)
            if !success { throw CocoaError(.fileWriteUnknown) }
        } else {
            // Mount mode: local copy
            if fm.fileExists(atPath: destination) { try fm.removeItem(atPath: destination) }
            try fm.copyItem(atPath: photo.path, toPath: destination)
        }
    }

    func exportPhotos(_ selectedPhotos: [LivePhoto], to directory: String, progress: (Double) -> Void) async -> Int {
        let root = URL(fileURLWithPath: directory, isDirectory: true)
        var count = 0
        lastError = nil
        for (index, photo) in selectedPhotos.enumerated() {
            do {
                let reservation = try FlatPhotoExportReservation.reserve(
                    filename: uniqueLocalName(for: photo), stableID: photo.name, root: root
                )
                defer { reservation.discard() }
                try await exportPhoto(photo, to: reservation.stagingURL.path)
                try reservation.publish()
                count += 1
            } catch {
                lastError = error.localizedDescription
            }
            progress(Double(index + 1) / Double(selectedPhotos.count))
        }
        return count
    }

    /// Convert HEIC photos to JPG using macOS sips.
    func convertHEICtoJPG(inputPath: String, outputPath: String) async -> Bool {
        let result = await Shell.runAsync("sips", arguments: [
            "--setProperty", "format", "jpeg", inputPath, "--out", outputPath
        ])
        return result.succeeded
    }

    // MARK: - General File Listing

    func listFiles(at relativePath: String) -> [(name: String, isDir: Bool, size: UInt64)] {
        guard let mount = mountPath else { return [] }
        let fullPath = (mount as NSString).appendingPathComponent(relativePath)
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(atPath: fullPath) else { return [] }
        return contents.sorted().compactMap { name in
            let itemPath = (fullPath as NSString).appendingPathComponent(name)
            var isDir: ObjCBool = false
            fm.fileExists(atPath: itemPath, isDirectory: &isDir)
            let attrs = try? fm.attributesOfItem(atPath: itemPath)
            let size = (attrs?[.size] as? UInt64) ?? 0
            return (name: name, isDir: isDir.boolValue, size: size)
        }
    }

    func getTopLevelFolders() -> [String] {
        guard let mount = mountPath else { return [] }
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(atPath: mount) else { return [] }
        return contents.sorted().filter { name in
            var isDir: ObjCBool = false
            let path = (mount as NSString).appendingPathComponent(name)
            return fm.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        }
    }
}
