import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var session: PhoneSessionManager
    @EnvironmentObject private var monitor: StaleSignalMonitor
    @EnvironmentObject private var notifications: NotificationManager
    @EnvironmentObject private var settings: AppSettings

    @Environment(\.scenePhase) private var scenePhase
    @State private var statusAlert: PhoneSessionManager.WatchRecordingCheckResult?
    @State private var isCheckingWatch = false
    @State private var lastWatchCheckAt: Date?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    hero
                    statusSection
                    .id(session.uiEpoch) // force redraw when WC/points update (Shortcuts window was freezing)
                    settingsSection
                    Text("版本 \(AppVersion.display) · CloudKit 軌跡")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity)
                        .padding(.bottom, 24)
                }
                .padding(20)
            }
            .background(PageBackground())
            .navigationTitle("精確定位")
            .alert(
                statusAlert?.alertTitle ?? "手錶狀態",
                isPresented: Binding(
                    get: { statusAlert != nil },
                    set: { if !$0 { statusAlert = nil } }
                )
            ) {
                Button("好", role: .cancel) { statusAlert = nil }
            } message: {
                Text(statusAlert?.alertMessage ?? "")
            }
            .task {
                await notifications.requestAuthorization()
                await notifications.refreshAuthorizationStatus()
                monitor.start(session: session)
                await runWatchStatusCheck(showAlertIfNotRecording: true)
            }
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return }
                Task { await runWatchStatusCheck(showAlertIfNotRecording: true) }
            }
        }
    }

    private var hero: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("精確定位")
                .font(.system(size: 40, weight: .bold, design: .serif))
                .foregroundStyle(Color("BrandInk"))
            Text("在手錶上開始／停止記錄；軌跡上傳 CloudKit。請用「捷徑」自動化定期執行「檢查手錶記錄狀態」以喚醒本 App 抽查（App 無法自行排程捷徑時間）。")
                .font(.system(.body, design: .rounded))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 8)
    }

    private var settingsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("設定")
                .font(.headline)
            Text("GPS 記錄間隔（活躍時段）")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Picker("GPS 記錄間隔", selection: $settings.recordInterval) {
                ForEach(AppSettings.allowedIntervals) { interval in
                    Text(interval.label).tag(interval)
                }
            }
            .pickerStyle(.segmented)
            Text("手錶依此間隔取點並寫入軌跡。變更後會同步到手錶。")
                .font(.caption)
                .foregroundStyle(.secondary)

            Toggle("啟用非活躍時段", isOn: Binding(
                get: { settings.quietHours.isEnabled },
                set: { enabled in
                    var next = settings.quietHours
                    next.isEnabled = enabled
                    settings.quietHours = next
                }
            ))

            if settings.quietHours.isEnabled {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("開始")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        DatePicker(
                            "開始",
                            selection: Binding(
                                get: { settings.quietStartDate },
                                set: { settings.quietStartDate = $0 }
                            ),
                            displayedComponents: .hourAndMinute
                        )
                        .labelsHidden()
                    }
                    Spacer()
                    VStack(alignment: .leading, spacing: 4) {
                        Text("結束")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        DatePicker(
                            "結束",
                            selection: Binding(
                                get: { settings.quietEndDate },
                                set: { settings.quietEndDate = $0 }
                            ),
                            displayedComponents: .hourAndMinute
                        )
                        .labelsHidden()
                    }
                }
                Text("非活躍時段（預設 \(QuietHoursSchedule.default.startLabel)–\(QuietHoursSchedule.default.endLabel)）改為每 \(settings.quietHours.intervalSeconds) 秒定位一次。可跨午夜。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            statusRow(
                title: "目前生效間隔",
                value: settings.isInQuietHours
                    ? "每 \(settings.effectiveRecordIntervalSeconds) 秒（非活躍）"
                    : "每 \(settings.effectiveRecordIntervalSeconds) 秒（活躍）",
                ok: true
            )
        }
    }

    private var statusSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("手錶狀態")
                .font(.headline)

            progressLine

            statusRow(
                title: "Companion",
                value: watchCompanionLabel,
                ok: session.isReachable || session.isWatchAppInstalled
            )
            statusRow(
                title: "運作中",
                value: watchTrackingLabel,
                ok: session.watchStatus.isTracking
            )
            statusRow(
                title: "上傳狀態",
                value: watchUploadStatusLabel,
                ok: watchUploadStatusOK
            )
            statusRow(
                title: "手機監看",
                value: session.isExpectingTracking ? "開啟" : "未監看",
                ok: session.isExpectingTracking
            )

            if let transmit = session.watchTransmitStatus, !transmit.isEmpty {
                Text(transmit)
                    .font(.footnote)
                    .foregroundStyle(
                        transmit.contains("失敗") || transmit.contains("未完成")
                            ? Color("AlertClay")
                            : Color("BrandInk")
                    )
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let cloudErr = session.watchCloudError, !cloudErr.isEmpty {
                Text("手錶 CloudKit：\(cloudErr)")
                    .font(.footnote)
                    .foregroundStyle(Color("AlertClay"))
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !notifications.isAuthorized {
                Text("通知權限未開啟：設定 → 通知 → 精確定位。開啟後才能在訊號中斷時提醒。")
                    .font(.footnote)
                    .foregroundStyle(Color("AlertClay"))
            }

            if let error = session.lastError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(Color("AlertClay"))
            }

            trackingControls

            storageSection
        }
    }

    private var trackingControls: some View {
        VStack(spacing: 12) {
            Button {
                Task { await runWatchStatusCheck(showAlertIfNotRecording: true) }
            } label: {
                Text(isCheckingWatch ? "檢查中…" : "檢查手錶是否在記錄")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(isCheckingWatch)
        }
        .padding(.top, 4)
    }

    @MainActor
    private func runWatchStatusCheck(showAlertIfNotRecording: Bool) async {
        guard !isCheckingWatch else { return }
        // Coalesce .task + scenePhase .active on first launch.
        if let lastWatchCheckAt, Date().timeIntervalSince(lastWatchCheckAt) < 2 {
            return
        }
        isCheckingWatch = true
        defer { isCheckingWatch = false }
        let result = await session.checkWatchRecordingStatus()
        lastWatchCheckAt = Date()
        if result.isOK {
            monitor.noteFreshWatchContact()
            statusAlert = nil // 運作正常：不跳訊息
        } else if showAlertIfNotRecording {
            // 無法連線或手錶未運作才警示
            statusAlert = result
        }
    }

    private var storageSection: some View {
        let cloud = CloudKitTrackSync.shared
        return VStack(alignment: .leading, spacing: 8) {
            Text("儲存")
                .font(.headline)
            Text("手錶 → CloudKit（含 checksum）。手機只驗證、通知手錶刪本地檔，不落地存 GPX。Mac「iCloud 軌跡」分頁可下載／刪除／保留雲端檔。")
                .font(.caption)
                .foregroundStyle(.secondary)
            statusRow(
                title: "CloudKit 驗證",
                value: cloud.lastSyncAt.map {
                    let f = RelativeDateTimeFormatter()
                    f.locale = Locale(identifier: "zh_TW")
                    f.unitsStyle = .short
                    return f.localizedString(for: $0, relativeTo: Date())
                } ?? "尚未驗證",
                ok: cloud.lastError == nil
            )
            statusRow(
                title: "本次驗證",
                value: "待手錶刪 \(cloud.lastConfirmedToWatchCount) 檔；雲端已標手錶刪 \(cloud.lastMarkedWatchDeletedCount)",
                ok: cloud.lastConfirmedToWatchCount == 0 && cloud.lastError == nil
            )
            if let summary = cloud.lastSyncSummary {
                Text(summary)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if let error = cloud.lastError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(Color("AlertClay"))
            }
            Button("立即驗證 CloudKit 並通知手錶") {
                Task { await CloudKitTrackSync.shared.syncNow() }
            }
            .font(.footnote)
        }
        .padding(.top, 8)
    }

    private var progressLine: some View {
        HStack(alignment: .top, spacing: 8) {
            if session.progress.isBusy {
                ProgressView()
                    .controlSize(.small)
            } else {
                Image(systemName: progressSymbol)
                    .foregroundStyle(progressColor)
            }
            Text(session.progress.line)
                .font(.subheadline)
                .foregroundStyle(progressColor)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 10)
        .background(progressColor.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var progressSymbol: String {
        switch session.progress {
        case .idle: return "pause.circle"
        case .receiving: return "antenna.radiowaves.left.and.right"
        case .expectingNoSignal, .failed: return "exclamationmark.triangle.fill"
        default: return "ellipsis.circle"
        }
    }

    private var progressColor: Color {
        switch session.progress {
        case .failed, .expectingNoSignal: return Color("AlertClay")
        case .receiving: return Color("BrandInk")
        case .idle: return .secondary
        default: return Color("BrandInk")
        }
    }

    private var watchCompanionLabel: String {
        if session.isReachable {
            return "可通訊"
        }
        if session.isWatchAppInstalled {
            return "已安裝（背景）"
        }
        if !session.isWatchPaired {
            return "未配對"
        }
        return "未安裝／無法通訊"
    }

    private var watchTrackingLabel: String {
        if session.watchStatus.isTracking {
            return session.watchStatus.workoutActive ? "是（運動工作階段中）" : "是"
        }
        return "否"
    }

    private var watchUploadStatusLabel: String {
        let pending = session.watchStatus.pendingUploadFileCount
        let awaiting = session.watchStatus.awaitingPhoneConfirmFileCount
        if pending == 0, awaiting == 0 {
            return "已同步"
        }
        var parts: [String] = []
        if pending > 0 {
            parts.append("待上雲 \(pending) 檔")
        }
        if awaiting > 0 {
            parts.append("待手機驗證 \(awaiting) 檔")
        }
        return parts.joined(separator: "；")
    }

    private var watchUploadStatusOK: Bool {
        session.watchStatus.pendingUploadFileCount == 0
            && session.watchStatus.awaitingPhoneConfirmFileCount == 0
    }

    private func statusRow(title: String, value: String, ok: Bool) -> some View {
        HStack {
            Text(title)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .fontWeight(.medium)
                .foregroundStyle(ok ? Color("BrandInk") : Color("AlertClay"))
        }
        .font(.subheadline)
    }

}

private struct PageBackground: View {
    var body: some View {
        LinearGradient(
            colors: [
                Color(red: 0.93, green: 0.96, blue: 0.94),
                Color(red: 0.86, green: 0.91, blue: 0.88),
                Color(red: 0.78, green: 0.86, blue: 0.90)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        .ignoresSafeArea()
    }
}

private struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .padding(.vertical, 14)
            .foregroundStyle(.white.opacity(isEnabled ? 1 : 0.85))
            .background(
                Color("BrandInk").opacity(
                    !isEnabled ? 0.35 : (configuration.isPressed ? 0.8 : 1)
                )
            )
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

private struct SecondaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(maxWidth: .infinity)
            .font(.subheadline.weight(.semibold))
            .padding(.vertical, 12)
            .foregroundStyle(Color("BrandInk").opacity(isEnabled ? 1 : 0.4))
            .background(
                Color.white.opacity(
                    !isEnabled ? 0.4 : (configuration.isPressed ? 0.5 : 0.75)
                )
            )
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
