from __future__ import annotations

import subprocess
import tempfile
from pathlib import Path


PROBE = r'''
import Foundation
import ImageIO

extension Int { var formattedFileSize: String { String(self) } }
extension UInt64 { var formattedFileSize: String { String(self) } }

enum PyMobileDevice {
    static func available() -> Bool { true }
    static func afcList(path: String, udid: String) async -> [String] { ["100APPLE", "101APPLE"] }
    static func afcListRaw(path: String, udid: String) async -> (succeeded: Bool, entries: [String]) {
        (true, ["IMG_1.JPG", "IMG_1.JPG", "bad/name.png", "IMG_10.3gp"])
    }
    static func afcPull(remotePath: String, localPath: String, udid: String) async -> Bool {
        guard remotePath.hasPrefix("/DCIM/100APPLE/") else { return false }
        do {
            try remotePath.write(toFile: localPath, atomically: true, encoding: .utf8)
            return true
        } catch { return false }
    }
}

enum Shell {
    static func which(_ name: String) -> String? { nil }
    static func runAsync(_ name: String, arguments: [String]) async -> (succeeded: Bool, stderr: String) {
        fatalError("No subprocesses allowed")
    }
}

struct BackupManifest {
    let backupPath: String
    init(backupPath: String) throws { self.backupPath = backupPath }
    var isDecrypting: Bool { false }
    struct FileEntry {
        let id, domain, relativePath: String
        let flags, size: Int
        var fileName: String { relativePath }
        func diskPath(backupRoot: String) -> String { backupRoot + "/" + id }
    }
    func cameraRollPhotos() throws -> [FileEntry] {
        ["test.png", "missing.png", "outside.png", "invalid.png"].map {
            FileEntry(id: $0, domain: "CameraRollDomain", relativePath: $0, flags: 1, size: 0)
        }
    }
    func fileSize(for entry: FileEntry) -> Int { entry.size }
    func fileData(for entry: FileEntry) throws -> Data { fatalError("Use direct local reads") }
}

@main
struct Probe {
    static func item(_ id: String, _ name: String, _ size: Int) -> MediaItem {
        MediaItem(id: id, filename: name, relativePath: name, size: size, domain: "",
                  mediaType: MediaItem.mediaType(for: name))
    }

    @MainActor
    static func main() async throws {
        let items = [
            item("b", "IMG_2.JPG", 10), item("a", "IMG_2.JPG", 10),
            item("c", "IMG_10.mov", 200), item("d", "Screenshot_9.PNG", 20),
            item("e", "IMG_19.jpg", 0)
        ]
        let all = try await PhotoQuery().results(in: items)
        precondition(all.items == items && all.bytes == nil)
        let photos = try await PhotoQuery(filter: .photos, sort: .largest).results(in: items)
        precondition(photos.items.map(\.id) == ["d", "a", "b", "e"])
        precondition(photos.extractionItems(selection: ["a", "c"]).map(\.id) == ["a"])
        precondition(photos.extractionItems(selection: ["c"]).isEmpty)
        precondition(photos.extractionItems(selection: []).count == 4)
        let small = try await PhotoQuery(sort: .smallest).results(in: items)
        precondition(small.items.map(\.id) == ["a", "b", "d", "c", "e"])
        let screenshots = try await PhotoQuery(filter: .screenshots).results(in: items)
        precondition(screenshots.items.map(\.id) == ["d"])
        let videos = try await PhotoQuery(filter: .videos, search: " IMG_ ").results(in: items)
        precondition(videos.items.map(\.id) == ["c"] && videos.bytes == 200)
        let byName = try await PhotoQuery(sort: .name, search: "img").results(in: items)
        precondition(byName.items.map(\.id) == ["a", "b", "c", "e"])
        let byType = try await PhotoQuery(sort: .fileType).results(in: items)
        precondition(byType.items.map(\.id) == ["a", "b", "e", "c", "d"])
        let overflow = try await PhotoQuery().results(in: [item("x", "x.jpg", Int.max), items[0]])
        precondition(overflow.bytes == nil)

        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let library = PhotoLibrary()
        let media = try await library.loadBackup(at: root.path)
        let preview = await library.thumbnail(for: media[0])
        precondition(preview?.width == 360 && preview?.height == 180)
        for file in media.dropFirst() {
            let image = await library.thumbnail(for: file)
            precondition(image == nil)
        }
        let live = LiveDeviceBrowser()
        let mounted = await live.mount(udid: "fixture")
        precondition(mounted)
        await live.scanPhotos()
        let remote = PhotoLibrary()
        let files = try await remote.loadDevice(live.photos, mount: nil)
        precondition(files.count == 4 && files[1].mediaType == .video)
        let unavailable = await remote.thumbnail(for: files[0])
        precondition(unavailable == nil)
        let prior = root.appendingPathComponent("DCIM_100APPLE_IMG_1.JPG")
        try "prior".write(to: prior, atomically: true, encoding: .utf8)
        var progress = 0.0
        let count = await live.exportPhotos(live.photos, to: root.path) { progress = $0 }
        let original = try String(contentsOf: prior, encoding: .utf8)
        precondition(count == 2 && progress == 1 && original == "prior")
        let outputs = try FileManager.default.contentsOfDirectory(atPath: root.path)
        precondition(!outputs.contains { $0.contains("phosphor-partial") || $0.contains("101APPLE") })
        print("PASS")
    }
}
'''


def test_photo_queries_previews_and_live_exports(root: Path) -> None:
    with tempfile.TemporaryDirectory() as temp_dir:
        temp = Path(temp_dir)
        backup = temp / "backup"
        backup.mkdir()
        image = backup / "test.png"
        subprocess.run(["sips", "-z", "400", "800", str(root / "Resources/banner.png"), "--out", str(image)],
                       check=True, capture_output=True, timeout=30)
        (temp / "external.png").write_bytes(image.read_bytes())
        (backup / "outside.png").symlink_to(temp / "external.png")
        (backup / "invalid.png").write_bytes(b"not an image")
        probe = temp / "Probe.swift"
        probe.write_text(PROBE)
        executable = temp / "photo-gallery-probe"
        sources = root / "Sources/Phosphor"
        files = ["Models/PhotoQuery.swift", "Models/MediaItem.swift", "Services/PhotoLibrary.swift",
                 "Services/LiveDeviceBrowser.swift", "Utilities/FlatPhotoExportReservation.swift"]
        compiled = subprocess.run(
            ["swiftc", "-parse-as-library", *[str(sources / path) for path in files], str(probe), "-o", str(executable)],
            capture_output=True, text=True, timeout=120
        )
        assert compiled.returncode == 0, compiled.stderr
        result = subprocess.run([str(executable), str(backup)], capture_output=True, text=True, timeout=30)
        assert result.returncode == 0, result.stderr
        assert "PASS" in result.stdout, result.stdout
