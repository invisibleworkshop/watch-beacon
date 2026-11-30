import BackgroundTasks
import Foundation
import UIKit

/// Schedules `BGAppRefreshTask` while the Watch was known to be recording, so stale-signal
/// checks and CloudKit verify can run without the user opening the app.
///
/// iOS decides the real cadence (often ~15–60+ minutes). This is best-effort — keep
/// Shortcuts「打開 App」as a backup for tighter intervals.
enum BackgroundRefreshCoordinator {
    static let refreshTaskID = "com.invisibleworkshop.watchgpsbridge.refresh"

    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: refreshTaskID, using: nil) { task in
            guard let refresh = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            handle(refresh)
        }
    }

    /// Submit (or cancel) the next refresh based on whether we expect Watch GPS.
    @MainActor
    static func scheduleIfNeeded() {
        guard PhoneSessionManager.shared.isExpectingTracking else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: refreshTaskID)
            return
        }

        let request = BGAppRefreshTaskRequest(identifier: refreshTaskID)
        // Earliest we ask for; the system may delay further.
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            // Duplicate submit / denied — ignore; next foreground/background will retry.
        }
    }

    private static func handle(_ task: BGAppRefreshTask) {
        // Always chain the next request first — Apple recommends this.
        Task { @MainActor in
            scheduleIfNeeded()
        }

        let work = Task { @MainActor in
            let session = PhoneSessionManager.shared
            guard session.isExpectingTracking else {
                task.setTaskCompleted(success: true)
                return
            }

            StaleSignalMonitor.shared.ensureStarted(session: session)
            // Live check only — do not use wall-clock silence (phone was suspended).
            let result = await session.checkWatchRecordingStatus(waitForReply: 8)
            if !result.isOK {
                NotificationManager.shared.notifyWatchRecordingCheck(result)
            } else {
                StaleSignalMonitor.shared.noteFreshWatchContact()
            }
            // After alert — CloudKit must not block the failure notification.
            await CloudKitTrackSync.shared.syncNow()
            scheduleIfNeeded()
            task.setTaskCompleted(success: true)
        }

        task.expirationHandler = {
            work.cancel()
            task.setTaskCompleted(success: false)
        }
    }
}
