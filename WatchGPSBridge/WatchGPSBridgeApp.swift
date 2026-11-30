import SwiftUI

/// Same pattern as 方圓記帳 (LedgerApp): SwiftUI `@main` + `WindowGroup`.
/// Prefer Shortcuts App Intent over「打開 URL」to avoid a second window.
@main
struct WatchGPSBridgeApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var monitor = StaleSignalMonitor.shared

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(PhoneSessionManager.shared)
                .environmentObject(LocationRecorder.shared)
                .environmentObject(monitor)
                .environmentObject(NotificationManager.shared)
                .environmentObject(AppSettings.shared)
                .onOpenURL { url in
                    URLRouter.handle(url)
                }
                .onChange(of: scenePhase) { _, phase in
                    switch phase {
                    case .active:
                        // Do not evaluate stale wall-clock here — sleep looks like “no signal”.
                        StaleSignalMonitor.shared.noteAppWillEnterForeground()
                        Task {
                            await CloudKitTrackSync.shared.syncNow()
                            BackgroundRefreshCoordinator.scheduleIfNeeded()
                        }
                    case .background:
                        StaleSignalMonitor.shared.noteAppEnteredBackground()
                        BackgroundRefreshCoordinator.scheduleIfNeeded()
                    default:
                        break
                    }
                }
        }
        .handlesExternalEvents(matching: Set(["*"]))
    }
}
