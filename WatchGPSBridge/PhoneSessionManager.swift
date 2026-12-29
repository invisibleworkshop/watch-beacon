import Foundation
import UIKit
import WatchConnectivity

/// Phone observes Watch recording over WatchConnectivity; tracks live in CloudKit (Watch uploads).
/// Does **not** start/stop/wake the Watch — user controls recording on the Watch.
/// Intentionally NOT an NSObject subclass — combining NSObject + ObservableObject breaks SwiftUI updates.
@MainActor
final class PhoneSessionManager: ObservableObject {
    static let shared = PhoneSessionManager()

    @Published private(set) var isWatchPaired = false
    @Published private(set) var isWatchAppInstalled = false
    @Published private(set) var isReachable = false
    /// Live proof only: system reports installed **or** Watch is reachable right now.
    /// Never latched from stale WC applicationContext (that survives uninstall/reinstall).
    @Published private(set) var hasWatchCompanion = false
    /// Last time we got a WC payload while reachable (or a fresh status reply).
    @Published private(set) var lastCompanionContactAt: Date?
    @Published private(set) var watchStatus = WatchStatus()
    /// Mirrored from Watch status — CloudKit /「立刻傳送」errors while WC is live.
    @Published private(set) var watchCloudError: String?
    @Published private(set) var watchTransmitStatus: String?
    @Published private(set) var lastReceivedAt: Date?
    /// Last live WatchConnectivity contact (status/ack/points). Used for heartbeat while tracks use CloudKit.
    @Published private(set) var lastWatchContactAt: Date?
    @Published private(set) var isExpectingTracking = false
    /// When the phone began expecting Watch GPS (used so we don't treat "no points yet" as stale).
    @Published private(set) var expectingSince: Date?
    @Published var lastError: String?
    /// One-line “what’s happening now” for the UI while connecting / waiting for GPS.
    @Published private(set) var progress: ConnectionProgress = .idle
    /// Bumped on each connectivity / points refresh so SwiftUI windows always redraw.
    @Published private(set) var uiEpoch: UInt64 = 0

    /// Points older than this no longer count as “記錄中，持續接收”.
    static let freshPointThreshold: TimeInterval = 60

    fileprivate let session: WCSession?
    private let recorder = LocationRecorder.shared
    private let wcBridge = PhoneWCSessionBridge()

    var onPointsReceived: (([GPSPoint]) -> Void)?

    private enum PersistenceKey {
        static let expecting = "watchgpsbridge.expectingTracking"
        static let expectingSince = "watchgpsbridge.expectingSince"
        static let lastReceivedAt = "watchgpsbridge.lastReceivedAt"
    }

    private init() {
        if WCSession.isSupported() {
            session = WCSession.default
        } else {
            session = nil
        }
        wcBridge.owner = self
        restoreExpectation()
        session?.delegate = wcBridge
        session?.activate()
        reconcileAfterLaunch()
    }

    private func reconcileAfterLaunch() {
        recorder.prepareStorage()
        if isExpectingTracking {
            reconcileProgressWithReality(allowBusyOverride: true)
        } else {
            progress = .idle
        }
        bumpUI()
    }

    enum ConnectionProgress: Equatable {
        case idle
        case activatingConnectivity
        case requestingHealthPermission
        case wakingWatch
        case startingWatchTracking
        case waitingForFirstFix
        case receiving
        /// Phone still wants points, but none recently (watch dead / reinstall / not reachable).
        case expectingNoSignal
        case staleRewaking
        case failed(String)

        var line: String {
            switch self {
            case .idle:
                return "待命（請在手錶上開始／停止記錄）"
            case .activatingConnectivity:
                return "正在啟用 WatchConnectivity…"
            case .requestingHealthPermission, .wakingWatch, .startingWatchTracking, .staleRewaking:
                return "正在查詢手錶狀態…"
            case .waitingForFirstFix:
                return "已確認手錶記錄中，等待狀態回報…"
            case .receiving:
                return "手錶運作中"
            case .expectingNoSignal:
                return "先前手錶在記錄，但已久未收到狀態（請檢查手錶）"
            case .failed(let message):
                return message
            }
        }

        var isBusy: Bool {
            switch self {
            case .idle, .receiving, .expectingNoSignal, .failed:
                return false
            default:
                return true
            }
        }
    }

    var hasFreshPoints: Bool {
        guard let lastReceivedAt else { return false }
        return Date().timeIntervalSince(lastReceivedAt) < Self.freshPointThreshold
    }

    /// Watch still answering control-plane messages (CloudKit carries the track bytes).
    var hasFreshWatchContact: Bool {
        guard let lastWatchContactAt else { return false }
        return Date().timeIntervalSince(lastWatchContactAt) < Self.freshPointThreshold
    }

    /// Reference for stale monitoring: prefer WC heartbeat, then last GPS ingest.
    var signalReferenceDate: Date? {
        [lastWatchContactAt, lastReceivedAt].compactMap { $0 }.max()
    }

    /// Align progress / Watch-tracking UI with live WC + recent points (not persisted history alone).
    func reconcileProgressWithReality(allowBusyOverride: Bool = false) {
        guard isExpectingTracking else {
            if case .failed = progress { return }
            if progress != .idle { setProgress(.idle) }
            return
        }

        if !allowBusyOverride {
            switch progress {
            case .activatingConnectivity, .requestingHealthPermission, .wakingWatch,
                 .startingWatchTracking, .staleRewaking:
                return
            default:
                break
            }
        }

        if hasFreshPoints || hasFreshWatchContact {
            setProgress(.receiving)
        } else if signalReferenceDate == nil {
            setProgress(.waitingForFirstFix)
        } else {
            setProgress(.expectingNoSignal)
            // Don't clear watchStatus.isTracking here — a live status reply may still say tracking.
            // Clearing happens when companion is gone (see refreshWatchConnectivityState).
        }
    }

    private func clearOptimisticWatchTracking() {
        guard watchStatus.isTracking else { return }
        var status = watchStatus
        status.isTracking = false
        watchStatus = status
    }

    /// Result of asking the Watch whether it is actively recording.
    enum WatchRecordingCheckResult: Equatable {
        case recording
        case notRecording
        case unreachable
        case notPaired
        case companionMissing
        case connectivityFailed(String)

        var isOK: Bool {
            if case .recording = self { return true }
            return false
        }

        var alertTitle: String {
            switch self {
            case .recording: return "手錶記錄中"
            case .notRecording: return "手錶未在記錄"
            case .unreachable: return "無法連線手錶"
            case .notPaired: return "未配對手錶"
            case .companionMissing: return "找不到手錶 App"
            case .connectivityFailed: return "連線檢查失敗"
            }
        }

        var alertMessage: String {
            switch self {
            case .recording:
                return "手錶回報正在定位記錄中。"
            case .notRecording:
                return "手錶可連線，但目前未在記錄。請在手錶上打開「精確定位」並按下開始。"
            case .unreachable:
                return """
                手錶未回應狀態查詢。請確認手錶已解鎖、Companion 已安裝，並靠近 iPhone。
                若已在可通訊範圍內仍無法連線（換錶或重設後常見），請在 iPhone 與手錶都關閉再開啟「藍牙」後再試。
                """
            case .notPaired:
                return "此 iPhone 尚未配對 Apple Watch。"
            case .companionMissing:
                return "系統回報手錶未安裝「精確定位」。請在手錶上安裝 Companion App。"
            case .connectivityFailed(let detail):
                return """
                \(detail)
                若已在可通訊範圍內仍無法連線，請在 iPhone 與手錶都關閉再開啟「藍牙」後再試。
                """
            }
        }
    }

    /// Ping Watch and classify recording / connectivity. Starts phone-side monitoring only when Watch is tracking.
    ///
    /// Only a **live** status reply in this call may return `.recording`. Cached `watchStatus.isTracking`
    /// is ignored — background Shortcuts often get no WC reply and previously reported false OK.
    /// Does not run CloudKit (callers that need verify should sync after handling the result / notification).
    @discardableResult
    func checkWatchRecordingStatus(waitForReply: TimeInterval = 2.5) async -> WatchRecordingCheckResult {
        lastError = nil
        guard await prepareForWatchConnectivity() else {
            let detail = lastError ?? "WatchConnectivity 尚未啟用"
            setProgress(.failed(detail))
            return .connectivityFailed(detail)
        }

        refreshWatchConnectivityState()
        if !isWatchPaired {
            endMonitoringWatchRecording()
            return .notPaired
        }
        if !isWatchAppInstalled && !isReachable {
            endMonitoringWatchRecording()
            return .companionMissing
        }

        let contactBefore = lastWatchContactAt
        sendCommand(.requestStatus)
        sendCommand(.ping)

        let deadline = Date().addingTimeInterval(waitForReply)
        while Date() < deadline {
            if lastWatchContactAt != contactBefore { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }

        let gotFreshContact = lastWatchContactAt != contactBefore
        if gotFreshContact {
            if watchStatus.isTracking {
                beginMonitoringWatchRecording()
                reconcileProgressWithReality(allowBusyOverride: true)
                return .recording
            }
            endMonitoringWatchRecording()
            setProgress(.idle)
            return .notRecording
        }

        // No live reply this check — do not trust in-memory isTracking (common when automation
        // wakes a warm process after the Watch stopped without pushing status).
        setProgress(.expectingNoSignal)
        return .unreachable
    }

    /// Shortcuts / BG refresh: verify Watch is recording (no HealthKit wake).
    @discardableResult
    func ensureTrackingHealthy(staleThreshold: TimeInterval = 60) async -> WatchRecordingCheckResult {
        _ = staleThreshold
        return await checkWatchRecordingStatus()
    }

    func beginMonitoringWatchRecording() {
        isExpectingTracking = true
        if expectingSince == nil {
            expectingSince = Date()
        }
        persistExpectation()
        BackgroundRefreshCoordinator.scheduleIfNeeded()
        bumpUI()
    }

    func endMonitoringWatchRecording() {
        guard isExpectingTracking else { return }
        isExpectingTracking = false
        expectingSince = nil
        persistExpectation()
        BackgroundRefreshCoordinator.scheduleIfNeeded()
        bumpUI()
    }

    private func setProgress(_ value: ConnectionProgress) {
        progress = value
        bumpUI()
    }

    /// Called when the (single) UI becomes active — including Shortcuts「打開 App」.
    /// Prefer that over「打開 URL」, which is what spawned a second window on this app.
    @discardableResult
    func handleSceneBecameActive() async -> WatchRecordingCheckResult {
        let result = await checkWatchRecordingStatus()
        bumpUI()
        return result
    }

    @discardableResult
    func prepareForWatchConnectivity(timeout: TimeInterval = 12) async -> Bool {
        guard let session else { return false }
        if session.activationState != .activated {
            setProgress(.activatingConnectivity)
        }
        session.delegate = wcBridge
        if session.activationState == .notActivated {
            session.activate()
        }

        let deadline = Date().addingTimeInterval(timeout)
        while session.activationState != .activated, Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }

        guard session.activationState == .activated else {
            let message = "WatchConnectivity 尚未啟用（捷徑剛開啟時常見，請再試一次）"
            lastError = message
            setProgress(.failed(message))
            return false
        }

        refreshWatchConnectivityState()
        drainReceivedApplicationContext()
        bumpUI()
        return true
    }

    private func drainReceivedApplicationContext() {
        guard let session, session.activationState == .activated else { return }
        let context = session.receivedApplicationContext
        guard !context.isEmpty else { return }
        // Stale applicationContext survives watch uninstall/reinstall — never treat it as live proof.
        handleIncoming(context, source: .staleApplicationContext)
    }

    /// Legacy no-op stop for old Shortcuts/URLs — phone no longer stops the Watch.
    func stopTrackingOnWatch() {
        endMonitoringWatchRecording()
        clearOptimisticWatchTracking()
        setProgress(.idle)
    }

    func pingWatch() async {
        _ = await prepareForWatchConnectivity()
        sendCommand(.ping)
        sendCommand(.requestStatus)
        bumpUI()
    }

    func refreshWatchConnectivityState() {
        guard let session else {
            isWatchPaired = false
            isWatchAppInstalled = false
            isReachable = false
            hasWatchCompanion = false
            clearOptimisticWatchTracking()
            reconcileProgressWithReality()
            bumpUI()
            return
        }
        guard session.activationState == .activated else { return }

        isWatchPaired = session.isPaired
        isReachable = session.isReachable
        // Trust WCSession only — do not latch from old payloads.
        isWatchAppInstalled = session.isPaired && session.isWatchAppInstalled
        hasWatchCompanion = isWatchAppInstalled || isReachable

        if !hasWatchCompanion {
            clearOptimisticWatchTracking()
        }
        reconcileProgressWithReality()
        bumpUI()
    }

    fileprivate enum IncomingSource {
        case liveMessage
        case staleApplicationContext
    }

    private func noteWatchCommunication(source: IncomingSource) {
        guard source == .liveMessage else { return }
        // Only count as live contact when the watch is actually reachable, or system says installed.
        refreshWatchConnectivityState()
        if isReachable || isWatchAppInstalled {
            lastCompanionContactAt = Date()
            hasWatchCompanion = true
        }
        bumpUI()
    }

    fileprivate func bumpUI() {
        uiEpoch &+= 1
    }

    private func restoreExpectation() {
        let defaults = UserDefaults.standard
        isExpectingTracking = defaults.bool(forKey: PersistenceKey.expecting)
        if let since = defaults.object(forKey: PersistenceKey.expectingSince) as? Date {
            expectingSince = since
        }
        if let last = defaults.object(forKey: PersistenceKey.lastReceivedAt) as? Date {
            lastReceivedAt = last
        }
    }

    private func persistExpectation() {
        let defaults = UserDefaults.standard
        defaults.set(isExpectingTracking, forKey: PersistenceKey.expecting)
        defaults.set(expectingSince, forKey: PersistenceKey.expectingSince)
        defaults.set(lastReceivedAt, forKey: PersistenceKey.lastReceivedAt)
    }

    func pushSettingsToWatch() {
        sendCommand(.updateSettings)
    }

    /// After CloudKit checksum verification — authorize Watch to delete matching local GPX files.
    func confirmTracksToWatch(fileNames: [String]) {
        guard !fileNames.isEmpty else { return }
        sendCommand(.confirmCloudTracks, confirmedTrackFileNames: fileNames)
    }

    fileprivate func sendCommand(
        _ command: BridgeCommand,
        confirmedTrackFileNames: [String]? = nil
    ) {
        guard let session, session.activationState == .activated else {
            lastError = "WatchConnectivity 尚未啟用"
            bumpUI()
            return
        }

        let settings = AppSettings.shared
        let envelope = BridgeEnvelope(
            kind: .command,
            command: command,
            recordIntervalSeconds: settings.recordInterval.rawValue,
            quietHours: settings.quietHours,
            confirmedTrackFileNames: confirmedTrackFileNames
        )
        do {
            let data = try JSONEncoder().encode(envelope)
            let payload: [String: Any] = [BridgeKeys.payload: data]

            if session.isReachable {
                session.sendMessage(payload, replyHandler: { [weak self] _ in
                    Task { @MainActor in
                        self?.lastError = nil
                        self?.bumpUI()
                    }
                }, errorHandler: { [weak self] _ in
                    Task { @MainActor in
                        self?.lastError = nil
                        self?.bumpUI()
                    }
                })
            }
            // Queue userInfo whenever sendMessage may be dropped (Watch suspended / automation wake)
            // or for confirms. Watch handlers are idempotent.
            let needsQueuedDelivery =
                command == .confirmCloudTracks
                || command == .requestStatus
                || command == .ping
                || !session.isReachable
            if needsQueuedDelivery {
                session.transferUserInfo(payload)
            }
            if !session.isReachable, command != .confirmCloudTracks {
                // Avoid stamping confirm lists into applicationContext (sticky / replace-only).
                try? session.updateApplicationContext(payload)
            }
            lastError = nil
        } catch {
            lastError = error.localizedDescription
            bumpUI()
        }
    }

    fileprivate func handleIncoming(_ payload: [String: Any], source: IncomingSource = .liveMessage) {
        guard let data = payload[BridgeKeys.payload] as? Data,
              let envelope = try? JSONDecoder().decode(BridgeEnvelope.self, from: data)
        else { return }

        // Background WC wakes are short — finish GPX write before suspension.
        let bgTask = UIApplication.shared.beginBackgroundTask(withName: "WatchGPS.incoming") 
        defer {
            if bgTask != .invalid {
                UIApplication.shared.endBackgroundTask(bgTask)
            }
        }

        noteWatchCommunication(source: source)

        switch envelope.kind {
        case .points:
            // Legacy WC point path (pre–CloudKit). Still accepted; primary track path is CloudKit.
            guard source == .liveMessage else { return }
            guard isExpectingTracking else { return }
            guard let points = envelope.points, !points.isEmpty else { return }

            lastReceivedAt = Date()
            lastWatchContactAt = Date()
            lastCompanionContactAt = Date()
            lastError = nil
            persistExpectation()
            recorder.append(points)
            onPointsReceived?(points)
            if let latest = points.last {
                var status = watchStatus
                status.isTracking = true
                status.lastFixAt = latest.timestamp
                status.lastAccuracy = latest.horizontalAccuracy
                watchStatus = status
            }
            setProgress(.receiving)
            case .status:
            guard source == .liveMessage else { return }
            if let status = envelope.status {
                watchStatus = status
                watchCloudError = status.cloudError
                watchTransmitStatus = status.transmitStatus
                lastWatchContactAt = Date()
                lastCompanionContactAt = Date()
                if status.isTracking {
                    beginMonitoringWatchRecording()
                    // Heartbeat: watch reports a recent fix while tracking → treat as healthy signal.
                    if let fix = status.lastFixAt,
                       Date().timeIntervalSince(fix) < Self.freshPointThreshold * 3 {
                        lastReceivedAt = Date()
                        persistExpectation()
                        setProgress(.receiving)
                    }
                } else if isExpectingTracking {
                    endMonitoringWatchRecording()
                    setProgress(.idle)
                }
                bumpUI()
            }
            reconcileProgressWithReality()
        case .ack:
            if source == .liveMessage {
                lastWatchContactAt = Date()
                if envelope.command == .confirmCloudTracks,
                   let deleted = envelope.deletedTrackFileNames,
                   !deleted.isEmpty
                {
                    Task {
                        await CloudKitTrackSync.shared.markWatchDeleted(fileNames: deleted)
                    }
                }
                bumpUI()
            }
        case .command:
            break
        }
    }
}

/// WCSessionDelegate must be NSObject; keep it off the ObservableObject to preserve SwiftUI updates.
private final class PhoneWCSessionBridge: NSObject, WCSessionDelegate {
    weak var owner: PhoneSessionManager?

    func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        Task { @MainActor in
            owner?.refreshWatchConnectivityState()
            owner?.drainReceivedApplicationContextFromBridge()
            if let error {
                owner?.lastError = error.localizedDescription
            } else if activationState == .activated {
                owner?.lastError = nil
            }
            owner?.bumpUI()
        }
    }

    func sessionDidBecomeInactive(_ session: WCSession) {}

    func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in
            owner?.refreshWatchConnectivityState()
        }
    }

    func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in
            owner?.refreshWatchConnectivityState()
        }
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        Task { @MainActor in
            owner?.handleIncoming(message)
        }
    }

    func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        // Reply first — delayed handlers make Watch sendMessage time out.
        replyHandler(["ok": true])
        Task { @MainActor in
            owner?.handleIncoming(message)
        }
    }

    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        Task { @MainActor in
            owner?.handleIncoming(userInfo)
        }
    }

    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        Task { @MainActor in
            // Context persists across uninstall; only trust it when the watch is reachable now.
            let source: PhoneSessionManager.IncomingSource =
                session.isReachable ? .liveMessage : .staleApplicationContext
            owner?.handleIncoming(applicationContext, source: source)
        }
    }
}

private extension PhoneSessionManager {
    func drainReceivedApplicationContextFromBridge() {
        drainReceivedApplicationContext()
    }
}
