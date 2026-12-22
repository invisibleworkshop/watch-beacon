import SwiftUI

struct WatchContentView: View {
    @ObservedObject var location: WatchLocationManager
    @ObservedObject var session: WatchSessionManager
    @ObservedObject private var cloud = WatchCloudKitUploader.shared
    @ObservedObject private var archive = WatchTrackArchive.shared
    @State private var isTransmitting = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(location.isTracking ? "定位中" : "待命")
                    .font(.headline)

                Label(
                    session.isReachable ? "手機控制通道可達" : "手機控制通道背景中",
                    systemImage: session.isReachable ? "iphone" : "iphone.slash"
                )
                .font(.caption2)

                Text("軌跡經 CloudKit 上傳；手機驗證 checksum 後才刪本地檔")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Text(session.pendingUploadSummary)
                    .font(.caption2)
                    .foregroundStyle(session.pendingUploadCount > 0 ? .orange : .secondary)
                if archive.uploadedAwaitingPhoneConfirmPointCount > 0 {
                    Text("已上雲 \(archive.uploadedAwaitingPhoneConfirmPointCount) 點・\(archive.uploadedAwaitingPhoneConfirm.count) 檔（待手機驗證）")
                        .font(.caption2)
                        .foregroundStyle(.green)
                }

                if location.workoutActive {
                    Text("運動工作階段進行中（維持背景 GPS）")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Button(location.isTracking ? "停止" : "開始") {
                        if location.isTracking {
                            session.stopTrackingAndSeal()
                        } else {
                            location.startTracking()
                        }
                    }
                    .tint(location.isTracking ? .red : .green)

                    Button(isTransmitting || cloud.isUploading ? "傳送中…" : "立刻傳送") {
                        Task {
                            guard !isTransmitting else { return }
                            isTransmitting = true
                            defer { isTransmitting = false }
                            await session.transmitNow()
                        }
                    }
                    .tint(.blue)
                    .disabled(isTransmitting || cloud.isUploading)
                }

                if let status = session.lastTransmitStatus {
                    Text(status)
                        .font(.caption2)
                        .foregroundStyle(session.lastTransmitSucceeded ? .green : .red)
                        .fixedSize(horizontal: false, vertical: true)
                }

                // Prefer CloudKit / transmit error over GPS soft messages so failure reason is visible.
                if let transmitError = session.lastError ?? cloud.lastError,
                   session.lastTransmitStatus?.contains(transmitError) != true
                {
                    Text(transmitError)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let gpsError = location.lastError {
                    let acquiring = gpsError.contains("正在取得 GPS")
                    Text(gpsError)
                        .font(.caption2)
                        .foregroundStyle(acquiring ? Color.secondary : Color.red)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text("立刻傳送：封存目前軌跡並馬上上傳 CloudKit。失敗會用紅色顯示原因。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button("強制重啟") {
                    Task {
                        await session.forceRestartConnection()
                    }
                }
                .tint(.orange)

                Text("強制重啟：清傳送佇列卡點、重開運動／GPS（系統不允許 App 自行結束行程）")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Text("v\(AppVersion.display)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 8)
            }
            .padding(.horizontal, 4)
        }
        .onAppear {
            location.requestAuthorization()
            session.bind(locationManager: location)
            session.handleAppBecameActive()
        }
    }
}
