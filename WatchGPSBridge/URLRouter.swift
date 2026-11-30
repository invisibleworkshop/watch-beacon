import Foundation

/// Shared entry for Shortcuts / Live Activity / onOpenURL — independent of which UIWindowScene is active.
enum URLRouter {
    @MainActor
    static func handle(_ url: URL) {
        guard url.scheme == BridgeKeys.urlScheme else { return }
        let session = PhoneSessionManager.shared
        let host = (url.host ?? url.path).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        switch host {
        case "start", "open", "ensure", "maintain", "check", "status", "stop":
            // All routes only check Watch recording — phone no longer wakes/starts/stops the Watch.
            Task { _ = await session.checkWatchRecordingStatus() }
        default:
            Task { _ = await session.checkWatchRecordingStatus() }
        }
    }
}
