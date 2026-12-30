import AppKit
import Foundation

/// Owned by the app rather than the view: an export from the iPhone can take
/// an hour and has to survive switching sections.
@MainActor
final class VoiceMemosViewModel: ObservableObject {

    enum Activity: Equatable {
        case idle
        /// Receiving the backup; zero until the device reports progress.
        case readingDevice(Double)
        case waitingForPassword
        case exporting(done: Int, total: Int)
    }

    @Published private(set) var library = VoiceMemoExtractor.Library()
    @Published private(set) var isLoading = false
    @Published private(set) var loadError: String?
    @Published private(set) var activity: Activity = .idle
    @Published private(set) var passwordError: String?
    /// Data already received from an iPhone whose export did not finish.
    @Published private(set) var unfinishedExport: String?
    @Published var selection: Set<String> = []
    @Published var exportMessage: String?

    private var backupPath: String?
    private var loadTask: Task<Void, Never>?
    private var exportTask: Task<Void, Never>?
    private var passwordRequest: CheckedContinuation<String?, Never>?
    private let deviceBackup = BackupManager()
    private var ranOutOfSpace = false

    /// Space that always stays free on the Mac during an export from the iPhone.
    private static let reservedSpace: Int64 = 3_000_000_000

    var selectedMemos: [VoiceMemo] {
        library.memos.filter { selection.contains($0.id) }
    }

    // MARK: - Backup library

    func load(_ backup: BackupInfo?) {
        loadTask?.cancel()
        library = VoiceMemoExtractor.Library()
        selection = []
        loadError = nil
        isLoading = false
        backupPath = backup?.path
        guard let backup else { return }
        guard backup.hasManifest else {
            loadError = BackupInfo.incompleteBackupMessage
            return
        }

        isLoading = true
        let path = backup.path
        loadTask = Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try VoiceMemoExtractor(backupPath: path).library() }
            }.value
            guard !Task.isCancelled else { return }
            switch result {
            case .success(let library): self.library = library
            case .failure(let error): loadError = error.localizedDescription
            }
            isLoading = false
        }
    }

    func export(_ memos: [VoiceMemo], to directory: URL) {
        guard activity == .idle, !memos.isEmpty, let path = backupPath else { return }
        start(.exporting(done: 0, total: memos.count)) {
            _ = await self.copy(memos, fromBackup: path, to: directory)
        }
    }

    /// Runs an export and keeps the app alive until it is done, including the
    /// steps after the backup itself.
    private func start(_ first: Activity, _ work: @escaping @MainActor () async -> Void) {
        let coordinator = ApplicationTerminationCoordinator.shared
        guard let token = coordinator.beginActivity(cancel: { [weak self] in
            self?.cancelExport()
            await self?.exportTask?.value
        }) else { return }
        activity = first
        exportTask = Task {
            let wakeLock = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled],
                reason: "Exporting voice memos"
            )
            await work()
            ProcessInfo.processInfo.endActivity(wakeLock)
            activity = .idle
            findUnfinishedExport()
            if !coordinator.isDraining { await BackgroundExecutionController.shared.showWindowIfClosed() }
            coordinator.endActivity(token)
        }
    }

    // MARK: - Export from iPhone

    /// A fixed place, so data received before the app closed can be found again.
    private static let deviceRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("phosphor-voice-memos", isDirectory: true)

    /// Receiving the data takes as long as a full backup, so it is kept until the
    /// recordings are safely exported or the user discards it.
    func findUnfinishedExport() {
        guard activity == .idle else { return }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: Self.deviceRoot.path)) ?? []
        unfinishedExport = names
            .map { Self.deviceRoot.appendingPathComponent($0).path }
            .first { path in
                ["Manifest.db", "Manifest.plist"].allSatisfy { BackupManager.isNonEmptyFile("\(path)/\($0)") }
            }
    }

    func resumeUnfinishedExport(to directory: URL) {
        guard activity == .idle, let path = unfinishedExport else { return }
        start(.exporting(done: 0, total: 0)) {
            await self.exportReceived(path, to: directory)
        }
    }

    func discardUnfinishedExport() {
        guard activity == .idle else { return }
        removeReceivedData()
        unfinishedExport = nil
    }

    private func removeReceivedData() {
        try? FileManager.default.removeItem(at: Self.deviceRoot)
    }

    /// Export every recording without a stored backup. iOS exposes Voice Memos
    /// only through its backup service, so this takes a temporary backup that
    /// keeps nothing but recordings and deletes it afterwards.
    func exportFromDevice(udid: String, to directory: URL) {
        guard activity == .idle else { return }
        start(.readingDevice(0)) {
            await self.runDeviceExport(udid: udid, to: directory)
        }
    }

    private func runDeviceExport(udid: String, to directory: URL) async {
        let root = Self.deviceRoot
        let path = BackupManager.backupPath(for: udid, in: root.path)
        var received = false
        defer { if !received { removeReceivedData() } }
        do {
            removeReceivedData()
            try FileManager.default.createDirectory(
                at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
        } catch {
            exportMessage = error.localizedDescription
            return
        }

        if let problem = await PyMobileDevice.filteredBackupProblem() {
            exportMessage = Task.isCancelled ? "Export was cancelled." : problem
            return
        }
        guard !Task.isCancelled else {
            exportMessage = "Export was cancelled."
            return
        }

        guard Self.hasFreeSpace(at: root) else {
            exportMessage = Self.lowSpaceMessage
            return
        }

        // iOS is told there is plenty of room, so watch the real disk here.
        ranOutOfSpace = false
        let spaceMonitor = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if !Task.isCancelled, !Self.hasFreeSpace(at: root) {
                    ranOutOfSpace = true
                    deviceBackup.cancelBackup()
                    return
                }
            }
        }
        defer { spaceMonitor.cancel() }

        received = await deviceBackup.createFilteredBackup(
            udid: udid,
            directory: root.path,
            onlyRegex: VoiceMemoExtractor.devicePathRegex
        ) { [weak self] percent in
            guard let self, case .readingDevice = self.activity else { return }
            self.activity = .readingDevice(percent)
        }
        spaceMonitor.cancel()
        guard received else {
            if ranOutOfSpace {
                exportMessage = Self.lowSpaceMessage
            } else if deviceBackup.lastOperationWasCancelled {
                exportMessage = "Export was cancelled."
            } else {
                exportMessage = deviceBackup.lastError ?? "The iPhone could not be read."
            }
            return
        }
        await exportReceived(path, to: directory)
    }

    /// Everything after the transfer. The received data is deleted only once all
    /// of it was exported, so a mistyped folder or password costs no second transfer.
    private func exportReceived(_ path: String, to directory: URL) async {
        defer { BackupUnlockStore.shared.forget(path) }
        if PlistParser.parseManifest(path)?.isEncrypted == true {
            await BackgroundExecutionController.shared.showWindowIfClosed()
            guard await unlock(path) else {
                exportMessage = "Export was cancelled. The data received from the iPhone was kept."
                return
            }
        }

        activity = .exporting(done: 0, total: 0)
        let result = await Task.detached(priority: .userInitiated) {
            Result { try VoiceMemoExtractor(backupPath: path).library() }
        }.value
        switch result {
        case .failure(let error):
            exportMessage = error.localizedDescription
        case .success(let found) where found.memos.isEmpty:
            exportMessage = found.missingAudioCount > 0
                ? "The iPhone lists \(found.missingAudioCount) voice memos but did not provide their audio. They may be stored only in iCloud."
                : "No voice memos were found in the data from this iPhone."
        case .success(let found):
            activity = .exporting(done: 0, total: found.memos.count)
            if await copy(found.memos, fromBackup: path, to: directory, missing: found.missingAudioCount) {
                removeReceivedData()
            }
        }
    }

    private static let lowSpaceMessage = "Export stopped: less than 3 GB is free on this Mac. The temporary data was deleted."

    private static func hasFreeSpace(at url: URL) -> Bool {
        // A fresh URL, because resource values are cached per instance.
        let values = try? URL(fileURLWithPath: url.path)
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let available = values?.volumeAvailableCapacityForImportantUsage else { return true }
        return available > reservedSpace
    }

    /// Ask until the password works or the user cancels.
    private func unlock(_ path: String) async -> Bool {
        passwordError = nil
        while !Task.isCancelled {
            activity = .waitingForPassword
            let answer = await withCheckedContinuation { passwordRequest = $0 }
            guard let password = answer else { return false }
            activity = .exporting(done: 0, total: 0)
            let failure = await Task.detached(priority: .userInitiated) { () -> String? in
                do {
                    try BackupUnlockStore.shared.unlock(backupPath: path, password: password)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value
            guard let failure else { return true }
            passwordError = failure
        }
        return false
    }

    /// Answer the password prompt; nil cancels the export.
    func submitPassword(_ password: String?) {
        let request = passwordRequest
        passwordRequest = nil
        request?.resume(returning: password)
    }

    // MARK: - Shared

    /// Returns true when every recording was exported.
    private func copy(_ memos: [VoiceMemo], fromBackup path: String, to directory: URL, missing: Int = 0) async -> Bool {
        let worker = Task.detached(priority: .userInitiated) {
            Result {
                try VoiceMemoExtractor(backupPath: path).export(memos, to: directory) { done in
                    Task { @MainActor in
                        if case .exporting = self.activity {
                            self.activity = .exporting(done: done, total: memos.count)
                        }
                    }
                }
            }
        }
        let result = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        switch result {
        case .success(let outcome):
            exportMessage = Self.summary(of: outcome, missing: missing)
            if outcome.exported > 0 { NSWorkspace.shared.open(directory) }
            return outcome.exported == outcome.total
        case .failure(let error):
            exportMessage = error.localizedDescription
            return false
        }
    }

    func cancelExport() {
        exportTask?.cancel()
        if case .readingDevice = activity { deviceBackup.cancelBackup() }
        submitPassword(nil)
    }

    private static func summary(of outcome: VoiceMemoExtractor.ExportOutcome, missing: Int) -> String {
        var lines = ["\(outcome.exported) of \(outcome.total) voice memos exported."]
        if outcome.cancelled { lines.append("Export was cancelled.") }
        if missing > 0 { lines.append("\(missing) more have no audio on this iPhone. They may be stored only in iCloud.") }
        lines += outcome.failures.prefix(5)
        if outcome.failures.count > 5 { lines.append("...and \(outcome.failures.count - 5) more errors.") }
        return lines.joined(separator: "\n")
    }
}
