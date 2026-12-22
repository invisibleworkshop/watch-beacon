import Foundation
import WatchConnectivity

/// Watch control plane via WatchConnectivity; track bytes go Watch → CloudKit (not WC point floods).
@MainActor
final class WatchSessionManager: NSObject, ObservableObject {
    static let shared = WatchSessionManager()

    @Published private(set) var isReachable = false
    @Published private(set) var lastSentAt: Date?
    @Published private(set) var pendingUploadCount = 0
    @Published private(set) var pendingUploadFileCount = 0
    @Published private(set) var awaitingPhoneConfirmFileCount = 0
    /// User-visible outcome of「立刻傳送」(success is not stored in lastError).
    @Published private(set) var lastTransmitStatus: String?
    @Published private(set) var lastTransmitSucceeded = false
    @Published var lastError: String?
    /// Avoid flooding the phone with per-fix status (phone only wants operation + upload files).
    private var lastOperationalStatusFingerprint: String?

    private let session: WCSession?
    private let archive = WatchTrackArchive.shared
    private let cloud = WatchCloudKitUploader.shared
    private let legacyPointsStore = WatchPointsStore.shared
    private(set) var locationManager: WatchLocationManager?
    private var cloudTimer: Timer?

    private override init() {
        if WCSession.isSupported() {
            session = WCSession.default
        } else {
            session = nil
        }
        super.init()
        migrateLegacyWCQueueIfNeeded()
        refreshPendingCount()
        activateIfNeeded()
        startCloudTimerIfNeeded()
    }

    func activateIfNeeded() {
        session?.delegate = self
        session?.activate()
    }

    func handleAppBecameActive() {
        activateIfNeeded()
        refreshPendingCount()
        cloud.scheduleUploadSoon()
        startCloudTimerIfNeeded()
    }

    /// Watch UI「停止」: end GPS, seal the active GPX, and upload. Phone no longer sends stopTracking.
    func stopTrackingAndSeal() {
        locationManager?.stopTracking()
        archive.sealActiveIfHasPoints()
        refreshPendingCount()
        cloud.scheduleUploadSoon()
        if let locationManager {
            sendStatus(enriched(locationManager.currentStatus()))
        }
    }

    /// Seal the in-progress file (if any) and upload all pending GPX to CloudKit now.
    func transmitNow() async {
        lastTransmitSucceeded = false
        lastTransmitStatus = cloud.isUploading ? "上傳進行中…" : "立刻傳送中…"
        lastError = nil
        activateIfNeeded()
        let pointsBeforeSeal = archive.activePointCount
        archive.sealActiveIfHasPoints()
        refreshPendingCount()
        let queuedPoints = archive.pendingUploadPointCount
        let queuedFiles = archive.pendingUploadFileCount
        let result = await cloud.uploadNow()
        refreshPendingCount()

        if result.uploadedFiles > 0 {
            lastSentAt = cloud.lastUploadAt ?? Date()
            lastTransmitSucceeded = result.errorMessage == nil
            var line = "已上傳 \(result.uploadedFiles) 檔・\(result.uploadedPoints) 點"
            if let err = result.errorMessage {
                line += "\n部分失敗：\(err)"
                lastError = err
            } else if result.remainingFiles > 0 {
                line += "（尚餘 \(result.remainingFiles) 檔未完成）"
                lastError = nil
            } else {
                line += "（待手機驗證後刪本地）"
                lastError = nil
            }
            lastTransmitStatus = line
        } else if let err = result.errorMessage ?? cloud.lastError {
            lastTransmitSucceeded = false
            lastTransmitStatus = "傳送失敗：\(err)"
            lastError = err
        } else if pointsBeforeSeal == 0, queuedPoints == 0, queuedFiles == 0 {
            lastTransmitSucceeded = false
            lastTransmitStatus = "沒有可傳送的點位（先開始記錄或等有點位再傳）"
            lastError = lastTransmitStatus
        } else {
            // Upload returned empty success but files remain — usually cancel/race.
            lastTransmitSucceeded = false
            let detail = archive.lastError
                ?? "佇列仍有 \(queuedFiles) 檔・\(queuedPoints) 點，但 CloudKit 未回傳錯誤（請再按一次立刻傳送）"
            lastTransmitStatus = "傳送未完成：\(detail)"
            lastError = detail
        }
        // Always notify iPhone while connected so Mac/phone can show the same CloudKit error.
        pushStatusToPhone(preferRealtime: true)
    }

    /// Clear CloudKit retry state path + hard-restart GPS/workout.
    func forceRestartConnection() async {
        lastError = "強制重啟中…"
        activateIfNeeded()
        if let locationManager {
            await locationManager.forceRestartTracking()
            sendStatus(enriched(locationManager.currentStatus()))
        }
        await cloud.uploadNow()
        refreshPendingCount()
        lastError = cloud.lastError ?? archive.lastError
        lastSentAt = Date()
    }

    func ensureLocationManager() -> WatchLocationManager {
        if let locationManager {
            return locationManager
        }
        let manager = WatchLocationManager()
        bind(locationManager: manager)
        return manager
    }

    func bind(locationManager: WatchLocationManager) {
        self.locationManager = locationManager
        locationManager.onPointsBatch = { [weak self] points in
            self?.ingestPoints(points)
        }
        locationManager.onStatusChange = { [weak self] status in
            // Only forward operational changes — not every GPS fix / point count tick.
            self?.sendOperationalStatusIfChanged(status)
        }
    }

    private func enriched(_ status: WatchStatus) -> WatchStatus {
        var next = status
        // Phone no longer displays live point estimates.
        next.pendingUploadCount = 0
        next.pendingUploadFileCount = pendingUploadFileCount
        next.awaitingPhoneConfirmFileCount = awaitingPhoneConfirmFileCount
        next.cloudError = lastError ?? cloud.lastError
        next.transmitStatus = lastTransmitStatus
        // Strip per-fix noise from the control-plane status.
        next.lastFixAt = nil
        next.lastAccuracy = nil
        return next
    }

    private func operationalFingerprint(_ status: WatchStatus) -> String {
        [
            status.isTracking ? "1" : "0",
            status.authorization,
            status.workoutActive ? "1" : "0",
            "\(status.pendingUploadFileCount)",
            "\(status.awaitingPhoneConfirmFileCount)",
            status.cloudError ?? "",
            status.transmitStatus ?? ""
        ].joined(separator: "|")
    }

    private func sendOperationalStatusIfChanged(_ status: WatchStatus) {
        let next = enriched(status)
        let fingerprint = operationalFingerprint(next)
        guard fingerprint != lastOperationalStatusFingerprint else { return }
        lastOperationalStatusFingerprint = fingerprint
        sendStatus(next)
    }

    /// Push enriched status to the phone (realtime when reachable).
    private func pushStatusToPhone(preferRealtime: Bool = true) {
        guard let locationManager else { return }
        let next = enriched(locationManager.currentStatus())
        lastOperationalStatusFingerprint = operationalFingerprint(next)
        let envelope = BridgeEnvelope(kind: .status, status: next)
        transmitControl(envelope, preferRealtime: preferRealtime)
    }

    private func ingestPoints(_ points: [GPSPoint]) {
        guard !points.isEmpty else { return }
        let filesBefore = archive.pendingUploadFileCount
        let confirmBefore = archive.uploadedAwaitingPhoneConfirm.count
        archive.append(points)
        refreshPendingCount()
        // Upload sealed files opportunistically; active file stays until full.
        if archive.pendingUploadFileCount > 0 {
            cloud.scheduleUploadSoon()
        }
        startCloudTimerIfNeeded()
        // Notify phone only when file queue changes (seal / upload state), not every point.
        if archive.pendingUploadFileCount != filesBefore
            || archive.uploadedAwaitingPhoneConfirm.count != confirmBefore
        {
            pushStatusToPhone(preferRealtime: false)
        }
    }

    func sendStatus(_ status: WatchStatus) {
        let envelope = BridgeEnvelope(kind: .status, status: status)
        transmitControl(envelope, preferRealtime: false)
    }

    func sendAck(command: BridgeCommand, deletedTrackFileNames: [String]? = nil) {
        let envelope = BridgeEnvelope(
            kind: .ack,
            command: command,
            deletedTrackFileNames: deletedTrackFileNames
        )
        transmitControl(envelope, preferRealtime: true)
    }

    private func refreshPendingCount() {
        pendingUploadFileCount = archive.pendingUploadFileCount
        awaitingPhoneConfirmFileCount = archive.uploadedAwaitingPhoneConfirm.count
        // Keep for Watch local UI summary only (not pushed to phone as live counts).
        pendingUploadCount = archive.pendingUploadPointCount + archive.activePointCount
    }

    /// Short inventory for Watch UI (files × points, not inflated estimates).
    var pendingUploadSummary: String {
        let sealedFiles = pendingUploadFileCount
        let sealedPoints = archive.pendingUploadPointCount
        let active = archive.activePointCount
        if sealedFiles == 0, active == 0 {
            return "無待上傳"
        }
        var parts: [String] = []
        if sealedFiles > 0 {
            parts.append("封存 \(sealedFiles) 檔・\(sealedPoints) 點")
        }
        if active > 0 {
            parts.append("進行中 \(active) 點")
        }
        return parts.joined(separator: "；")
    }

    private func migrateLegacyWCQueueIfNeeded() {
        let leftover = legacyPointsStore.points
        guard !leftover.isEmpty else { return }
        archive.ingestLegacyPendingPoints(leftover)
        legacyPointsStore.markDelivered(ids: Set(leftover.map(\.id)))
    }

    private func startCloudTimerIfNeeded() {
        guard cloudTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.cloud.uploadPending()
                self?.refreshPendingCount()
                self?.lastError = self?.cloud.lastError ?? self?.archive.lastError
                if let uploaded = self?.cloud.lastUploadAt {
                    self?.lastSentAt = uploaded
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        cloudTimer = timer
    }

    private func transmitControl(_ envelope: BridgeEnvelope, preferRealtime: Bool) {
        guard let session, session.activationState == .activated else {
            lastError = "WatchConnectivity 尚未啟用"
            return
        }

        do {
            let data = try JSONEncoder().encode(envelope)
            let payload: [String: Any] = [BridgeKeys.payload: data]

            if preferRealtime, session.isReachable {
                session.sendMessage(payload, replyHandler: { [weak self] _ in
                    Task { @MainActor in
                        self?.lastError = nil
                        self?.lastSentAt = Date()
                    }
                }, errorHandler: { [weak self] _ in
                    Task { @MainActor in
                        self?.session?.transferUserInfo(payload)
                        self?.lastError = nil
                        self?.lastSentAt = Date()
                    }
                })
            } else {
                session.transferUserInfo(payload)
                try? session.updateApplicationContext(payload)
                lastError = nil
                lastSentAt = Date()
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func handleIncoming(_ payload: [String: Any]) {
        guard let data = payload[BridgeKeys.payload] as? Data,
              let envelope = try? JSONDecoder().decode(BridgeEnvelope.self, from: data),
              envelope.kind == .command,
              let command = envelope.command
        else { return }

        if let seconds = envelope.recordIntervalSeconds {
            locationManager?.setRecordIntervalSeconds(seconds)
        }
        if let quietHours = envelope.quietHours {
            locationManager?.setQuietHours(quietHours)
        }

        switch command {
        case .startTracking:
            locationManager?.startTracking()
            sendAck(command: .startTracking)
            cloud.scheduleUploadSoon()
        case .stopTracking:
            locationManager?.stopTracking()
            archive.sealActiveIfHasPoints()
            cloud.scheduleUploadSoon()
            sendAck(command: .stopTracking)
        case .updateSettings:
            sendAck(command: .updateSettings)
        case .ping, .requestStatus:
            refreshPendingCount()
            if let status = locationManager?.currentStatus() {
                sendStatus(enriched(status))
            }
            sendAck(command: command)
            cloud.scheduleUploadSoon()
        case .confirmCloudTracks:
            let names = envelope.confirmedTrackFileNames ?? []
            let deleted = archive.deleteFilesConfirmedByPhone(names)
            refreshPendingCount()
            // Report every requested name that is no longer awaiting confirm (deleted or already gone).
            let stillAwaiting = Set(archive.uploadedAwaitingPhoneConfirm.map(\.fileName))
            let confirmedGone = names.filter { !stillAwaiting.contains($0) }
            sendAck(command: .confirmCloudTracks, deletedTrackFileNames: confirmedGone)
            if deleted > 0 {
                lastError = nil
                lastTransmitSucceeded = true
                lastTransmitStatus = "手機已驗證，刪除本地 \(deleted) 檔"
            } else if !confirmedGone.isEmpty {
                lastTransmitStatus = "手機確認已套用（\(confirmedGone.count) 檔本地已無）"
                lastTransmitSucceeded = true
            }
            pushStatusToPhone(preferRealtime: true)
        }
    }
}

extension WatchSessionManager: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        Task { @MainActor in
            isReachable = session.isReachable
            if let error {
                lastError = error.localizedDescription
            } else if activationState == .activated {
                lastError = nil
                cloud.scheduleUploadSoon()
            }
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in
            isReachable = session.isReachable
            if session.isReachable {
                cloud.scheduleUploadSoon()
            }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        Task { @MainActor in
            handleIncoming(message)
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        replyHandler(["ok": true])
        Task { @MainActor in
            handleIncoming(message)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        Task { @MainActor in
            handleIncoming(userInfo)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        Task { @MainActor in
            handleIncoming(applicationContext)
        }
    }
}
