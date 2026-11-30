import Foundation
import UserNotifications

@MainActor
final class NotificationManager: NSObject, ObservableObject {
    static let shared = NotificationManager()

    @Published private(set) var isAuthorized = false
    @Published private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined

    private let center = UNUserNotificationCenter.current()

    private override init() {
        super.init()
        center.delegate = self
        Task { await refreshAuthorizationStatus() }
    }

    func requestAuthorization() async {
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
            isAuthorized = granted
            await refreshAuthorizationStatus()
        } catch {
            isAuthorized = false
            await refreshAuthorizationStatus()
        }
    }

    func refreshAuthorizationStatus() async {
        let settings = await center.notificationSettings()
        authorizationStatus = settings.authorizationStatus
        isAuthorized = settings.authorizationStatus == .authorized
            || settings.authorizationStatus == .provisional
            || settings.authorizationStatus == .ephemeral
    }

    func notifyStaleSignal(
        secondsWithoutData: TimeInterval,
        autoRewaking: Bool = false,
        detail: String? = nil
    ) {
        let content = UNMutableNotificationContent()
        content.title = "手錶 GPS 中斷"
        if let detail {
            content.body = detail
        } else if autoRewaking {
            content.body = String(
                format: "已超過 %.0f 秒未收到定位，正在嘗試重新喚醒手錶上的「精確定位」。",
                secondsWithoutData
            )
        } else {
            content.body = String(
                format: "已超過 %.0f 秒未收到手錶精確定位。請檢查手錶是否佩戴、電量、定位權限，以及 App 是否仍在定位中。",
                secondsWithoutData
            )
        }
        content.sound = .default
        post(content, idPrefix: "watch-gps-stale")
    }

    func notifyWatchWakeFailed(message: String) {
        let content = UNMutableNotificationContent()
        content.title = "無法喚醒手錶"
        content.body = message
        content.sound = .default
        post(content, idPrefix: "watch-wake-failed")
    }

    /// Live status check failed (BG refresh or explicit check) — not wall-clock while phone slept.
    func notifyWatchRecordingCheck(_ result: PhoneSessionManager.WatchRecordingCheckResult) {
        guard !result.isOK else { return }
        let content = UNMutableNotificationContent()
        content.title = result.alertTitle
        content.body = result.alertMessage
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        // Unique id so a prior dismissed check cannot swallow a later automation alert.
        post(content, id: "watch-recording-check-\(Int(Date().timeIntervalSince1970))")
    }

    private func post(_ content: UNMutableNotificationContent, idPrefix: String) {
        post(content, id: idPrefix)
    }

    private func post(_ content: UNMutableNotificationContent, id: String) {
        let request = UNNotificationRequest(
            identifier: id,
            content: content,
            trigger: nil
        )
        center.add(request)
    }
}

extension NotificationManager: UNUserNotificationCenterDelegate {
    /// Without this, iOS suppresses banners while 精確定位 is in the foreground —
    /// so the UI can show「無法喚醒」while the user never sees a notification.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound, .badge]
    }
}
