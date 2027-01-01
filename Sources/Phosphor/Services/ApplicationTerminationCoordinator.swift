import AppKit
import Foundation

/// AppKit termination bridge for every BackupManager owner in the process.
/// Quit is deferred until each managed backup/restore process group has been
/// cancelled and reaped; new operations are refused once draining begins.
@MainActor
final class ApplicationTerminationCoordinator {
    static let shared = ApplicationTerminationCoordinator()

    private final class WeakManager {
        weak var value: BackupManager?
        init(_ value: BackupManager) { self.value = value }
    }

    private var managers: [ObjectIdentifier: WeakManager] = [:]
    /// Work that outlives a single backup, with the way to stop it on Quit.
    private var activities: [UUID: @MainActor () async -> Void] = [:]
    private(set) var isDraining = false

    private init() {}

    var hasActiveOperations: Bool {
        removeReleasedManagers()
        return !managers.isEmpty || !activities.isEmpty
    }

    /// Keep the app running until `endActivity`, even without a window. Needed
    /// when work continues after its backup finishes: otherwise the app exits as
    /// soon as the backup unregisters. Returns nil while quitting.
    func beginActivity(cancel: @escaping @MainActor () async -> Void) -> UUID? {
        guard !isDraining else { return nil }
        let token = UUID()
        activities[token] = cancel
        NotificationCenter.default.post(name: .backupOperationStateDidChange, object: nil)
        return token
    }

    func endActivity(_ token: UUID) {
        if activities.removeValue(forKey: token) != nil {
            NotificationCenter.default.post(name: .backupOperationStateDidChange, object: nil)
        }
    }

    func register(_ manager: BackupManager) -> Bool {
        removeReleasedManagers()
        guard !isDraining else { return false }
        managers[ObjectIdentifier(manager)] = WeakManager(manager)
        NotificationCenter.default.post(name: .backupOperationStateDidChange, object: nil)
        return true
    }

    func unregister(_ manager: BackupManager) {
        if managers.removeValue(forKey: ObjectIdentifier(manager)) != nil {
            NotificationCenter.default.post(name: .backupOperationStateDidChange, object: nil)
        }
    }

    func applicationShouldTerminate() -> NSApplication.TerminateReply {
        removeReleasedManagers()
        guard !managers.isEmpty || !activities.isEmpty else { return .terminateNow }
        guard !isDraining else { return .terminateLater }

        isDraining = true
        let activeManagers = managers.values.compactMap(\.value)
        let cancellations = Array(activities.values)
        Task { @MainActor [weak self] in
            await withTaskGroup(of: Void.self) { group in
                for manager in activeManagers {
                    group.addTask {
                        await manager.cancelForApplicationTermination()
                    }
                }
                for cancel in cancellations {
                    group.addTask { await cancel() }
                }
                await group.waitForAll()
            }
            self?.removeReleasedManagers()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func removeReleasedManagers() {
        managers = managers.filter { $0.value.value != nil }
    }
}
