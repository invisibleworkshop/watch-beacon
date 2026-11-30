import AppIntents
import UIKit

/// Runs from Shortcuts Automation **without** forcing the app UI open (avoids
/// “The request to open … was denied” when the phone is locked / Focus / unattended).
/// Success is silent; failure posts a local notification **before** CloudKit work
/// (background automations are short-lived — sync must not delay the alert).
struct CheckWatchRecordingIntent: AppIntent {
    static var title: LocalizedStringResource = "檢查手錶記錄狀態"
    static var description = IntentDescription(
        "在背景查詢手錶是否在運作，並驗證 CloudKit。僅在無法連線或未運作時發出通知。請用捷徑「自動化」排程；關閉「執行前詢問」。"
    )
    /// false = do not request to open the app UI (Shortcuts denials happen with true + lock screen).
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult {
        var bgTask = UIBackgroundTaskIdentifier.invalid
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "CheckWatchRecording") {
            if bgTask != .invalid {
                UIApplication.shared.endBackgroundTask(bgTask)
                bgTask = .invalid
            }
        }
        defer {
            if bgTask != .invalid {
                UIApplication.shared.endBackgroundTask(bgTask)
            }
        }

        _ = PhoneSessionManager.shared
        // Background WC wake is slow; allow more than a foreground tap.
        let result = await PhoneSessionManager.shared.checkWatchRecordingStatus(waitForReply: 8)
        if result.isOK {
            StaleSignalMonitor.shared.noteFreshWatchContact()
        } else {
            // Notify first — CloudKit below can exhaust the automation budget.
            await NotificationManager.shared.refreshAuthorizationStatus()
            NotificationManager.shared.notifyWatchRecordingCheck(result)
        }
        await CloudKitTrackSync.shared.syncNow()
        return .result()
    }
}

struct WatchGPSBridgeShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: CheckWatchRecordingIntent(),
            phrases: [
                "檢查 \(.applicationName) 手錶記錄",
                "查 \(.applicationName) 是否在記錄",
                "檢查 \(.applicationName) 記錄"
            ],
            shortTitle: "檢查記錄",
            systemImageName: "applewatch.radiowaves.left.and.right"
        )
    }
}
