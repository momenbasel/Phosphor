from __future__ import annotations

from pathlib import Path
import subprocess
import tempfile


def test_voice_memo_metadata_and_export_names(root: Path) -> None:
    probe = r"""
import Foundation

@main
struct Probe {
    static func memo(_ title: String, date: Date? = nil, path: String = "Recordings/a.m4a") -> VoiceMemo {
        VoiceMemo(id: "x", domain: "d", relativePath: path, title: title, date: date,
                  duration: 3725, folder: nil, size: 1)
    }

    static func main() {
        let modern = VoiceMemoMetadata(row: [
            "ZPATH": "20240501 143000-AB.m4a", "ZCUSTOMLABEL": "2024-05-01T14:30:00Z",
            "ZCUSTOMLABELFORSORTING": "Interview", "ZDATE": 1.5, "ZDURATION": 12, "ZFOLDER": 3,
        ])
        precondition(modern.title == "Interview" && modern.duration == 12 && modern.folderID == 3)
        precondition(modern.date == Date(timeIntervalSinceReferenceDate: 1.5))
        let legacy = VoiceMemoMetadata(row: [
            "ZPATH": "/var/mobile/Media/Recordings/old.m4a", "ZCUSTOMLABEL": "Old",
        ])
        precondition(legacy.filename == "old.m4a" && legacy.title == "Old" && legacy.date == nil)
        precondition(VoiceMemoMetadata(row: ["ZPATH": nil]).filename == nil)

        let date = VoiceMemoMetadata.date(fromFilename: "20240501 143000-AB.m4a")
        precondition(date != nil && VoiceMemoMetadata.date(fromFilename: "New Recording.m4a") == nil)
        precondition(memo("Interview", date: date).exportFilename == "2024-05-01 14-30 Interview.m4a")
        precondition(memo("../../a:b").exportFilename == "-..-a-b.m4a")
        precondition(memo("...").exportFilename == "Voice Memo.m4a")
        precondition(memo("x", path: "Recordings/a.QTA").exportFilename == "x.qta")
        precondition(memo(String(repeating: "я", count: 300), date: date).exportFilename.utf8.count < 220)
        precondition(memo("x").durationString == "1:02:05")
        print("PASS")
    }
}
"""
    model = root / "Sources/Phosphor/Models/VoiceMemo.swift"
    with tempfile.TemporaryDirectory() as temp_dir:
        source = Path(temp_dir) / "Probe.swift"
        source.write_text(probe)
        executable = Path(temp_dir) / "probe"
        build = subprocess.run(
            ["swiftc", "-parse-as-library", str(model), str(source), "-o", str(executable)],
            capture_output=True, text=True, timeout=120,
        )
        assert build.returncode == 0, build.stderr
        result = subprocess.run([str(executable)], capture_output=True, text=True, timeout=10)
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "PASS"


def test_voice_memos_section_is_reachable_and_never_overwrites(root: Path) -> None:
    sources = root / "Sources/Phosphor"
    assert "sidebarRow(.voiceMemos)" in (sources / "Views/SidebarView.swift").read_text()
    assert "VoiceMemosView()" in (sources / "Views/ContentView.swift").read_text()
    extractor = (sources / "Services/VoiceMemoExtractor.swift").read_text()
    assert "CollisionSafeFilePublisher.publish" in extractor


def test_device_export_uses_a_filtered_temporary_backup(root: Path) -> None:
    sources = root / "Sources/Phosphor"
    manager = (sources / "Services/BackupManager.swift").read_text()
    filtered = manager.split("func createFilteredBackup(", 1)[1].split("// MARK: - Backup Browsing", 1)[0]
    assert "beginCancellableOperation(udid: udid)" in filtered, "must own the device like any other backup"
    assert "activeBackupDir" not in filtered, "a filtered backup must never land in the user's backup folder"
    assert "idevicebackup2\"" not in filtered, "idevicebackup2 cannot filter and would store everything"

    model = (sources / "ViewModels/VoiceMemosViewModel.swift").read_text()
    assert "temporaryDirectory" in model
    assert "removeItem(at: Self.deviceRoot)" in model, "temporary recordings must be deleted after the export"
    assert "beginActivity(cancel:" in model and "endActivity(token)" in model, (
        "the app exits when a backup ends without a window, so the export must keep it alive"
    )
    assert "activeBackupDir" not in model
    assert '"--only-regex"' in (sources / "Utilities/PyMobileDevice.swift").read_text()


def test_filtered_backup_launcher_finds_the_installed_python(root: Path) -> None:
    probe = r"""
import Foundation

@main
struct Probe {
    static func main() {
        let find = FilteredBackupLauncher.interpreter(inHeader:)
        precondition(find("#!/Users/a/.local/pipx/venvs/p/bin/python\nimport sys") == "/Users/a/.local/pipx/venvs/p/bin/python")
        precondition(find("#!/bin/sh\n'''exec' \"/Users/a b/bin/python3.13\" \"$0\" \"$@\"\n' '''") == "/Users/a b/bin/python3.13")
        precondition(find("#!/bin/sh\n'''exec' '/Users/a/Library/Application Support/p/bin/python' \"$0\" \"$@\"\n' '''") == "/Users/a/Library/Application Support/p/bin/python")
        precondition(find("#!/bin/sh\n'''exec' /long/bin/python \"$0\" \"$@\"\n' '''") == "/long/bin/python")
        precondition(find("#!/bin/bash\necho") == nil && find("") == nil)
        print(FilteredBackupLauncher.script)
    }
}
"""
    launcher = root / "Sources/Phosphor/Utilities/FilteredBackupLauncher.swift"
    with tempfile.TemporaryDirectory() as temp_dir:
        source = Path(temp_dir) / "Probe.swift"
        source.write_text(probe)
        executable = Path(temp_dir) / "probe"
        build = subprocess.run(
            ["swiftc", "-parse-as-library", str(launcher), str(source), "-o", str(executable)],
            capture_output=True, text=True, timeout=120,
        )
        assert build.returncode == 0, build.stderr
        result = subprocess.run([str(executable)], capture_output=True, text=True, timeout=10)
    assert result.returncode == 0, result.stderr
    compile(result.stdout, "launcher", "exec")


def test_space_override_is_limited_to_filtered_backups_and_guarded(root: Path) -> None:
    sources = root / "Sources/Phosphor"
    manager = (sources / "Services/BackupManager.swift").read_text()
    assert manager.count("ignoringDeviceSpaceCheck") == 1
    assert "ignoringDeviceSpaceCheck: onlyRegex != nil" in manager, "full backups must keep the real check"
    model = (sources / "ViewModels/VoiceMemosViewModel.swift").read_text()
    assert model.count("hasFreeSpace(at: root)") == 2, "real free space must be checked before and during the export"
