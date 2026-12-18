import BackgroundTasks
import UIKit

// Register in AppDelegate.application(_:didFinishLaunchingWithOptions:)
// BGTaskScheduler.shared.register calls must happen before app finishes launching.

let kBGSyncTaskId       = "com.obsidianvault.sync"
let kBGProcessingTaskId = "com.obsidianvault.processing"

final class BackgroundTaskManager {

    static let shared = BackgroundTaskManager()
    var syncEngine: SyncEngine?

    // MARK: - Registration (call once at launch)

    func registerTasks() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: kBGSyncTaskId, using: nil) { task in
            self.handleAppRefresh(task: task as! BGAppRefreshTask)
        }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: kBGProcessingTaskId, using: nil) { task in
            self.handleProcessing(task: task as! BGProcessingTask)
        }
    }

    // MARK: - Scheduling

    func scheduleAppRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: kBGSyncTaskId)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60) // 15 min minimum
        try? BGTaskScheduler.shared.submit(request)
    }

    func scheduleProcessing() {
        let request = BGProcessingTaskRequest(identifier: kBGProcessingTaskId)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        request.earliestBeginDate = Date(timeIntervalSinceNow: 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    // MARK: - Handlers

    private func handleAppRefresh(task: BGAppRefreshTask) {
        scheduleAppRefresh() // reschedule immediately

        let syncTask = Task {
            await syncEngine?.runFullSync()
            task.setTaskCompleted(success: true)
        }
        task.expirationHandler = {
            syncTask.cancel()
            task.setTaskCompleted(success: false)
        }
    }

    private func handleProcessing(task: BGProcessingTask) {
        scheduleProcessing()

        let syncTask = Task {
            await syncEngine?.runFullSync()
            task.setTaskCompleted(success: true)
        }
        task.expirationHandler = {
            syncTask.cancel()
            task.setTaskCompleted(success: false)
        }
    }
}

// MARK: - NSFilePresenter-based file change watcher (iOS foreground)
// Watches the vault folder via NSFileCoordinator for real-time triggers

final class VaultFilePresenter: NSObject, NSFilePresenter {
    let presentedItemURL: URL?
    let presentedItemOperationQueue = OperationQueue.main
    var syncEngine: SyncEngine?

    init(vaultURL: URL) {
        self.presentedItemURL = vaultURL
        super.init()
        NSFileCoordinator.addFilePresenter(self)
    }

    deinit { NSFileCoordinator.removeFilePresenter(self) }

    func presentedSubitemDidChange(at url: URL) {
        guard url.pathExtension == "md" else { return }
        Task { await syncEngine?.syncFile(absPath: url.path) }
    }
}
