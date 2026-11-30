import Foundation
import UIKit

/// Retained for app lifecycle hooks used by BG refresh / status checks.
/// No longer warns on “WC silence while phone is open” — Watch only pushes status on
/// operational changes (recording / upload queue), not a heartbeat stream.
@MainActor
final class StaleSignalMonitor: ObservableObject {
    static let shared = StaleSignalMonitor()

    @Published private(set) var isStale = false
    @Published private(set) var secondsSinceLastSignal: TimeInterval?

    private weak var session: PhoneSessionManager?

    private init() {
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.noteAppEnteredBackground() }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.noteAppWillEnterForeground() }
        }
    }

    func start(session: PhoneSessionManager) {
        ensureStarted(session: session)
    }

    func ensureStarted(session: PhoneSessionManager) {
        self.session = session
    }

    func noteFreshWatchContact() {
        isStale = false
        secondsSinceLastSignal = nil
    }

    func noteAppWillEnterForeground() {
        isStale = false
        secondsSinceLastSignal = nil
    }

    func noteAppEnteredBackground() {
        isStale = false
        secondsSinceLastSignal = nil
    }

    func evaluateNow() {
        // Passive WC silence monitoring removed.
    }

    func stop() {
        isStale = false
        secondsSinceLastSignal = nil
    }
}
