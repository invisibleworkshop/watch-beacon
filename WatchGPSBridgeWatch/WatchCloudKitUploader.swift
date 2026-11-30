import CloudKit
import Foundation

/// Uploads sealed watch GPX files to CloudKit with SHA-256.
/// Local deletion happens only after the phone confirms cloud copy + checksum.
@MainActor
final class WatchCloudKitUploader: ObservableObject {
    static let shared = WatchCloudKitUploader()

    struct UploadBatchResult: Equatable {
        var uploadedFiles: Int = 0
        var uploadedPoints: Int = 0
        var remainingFiles: Int = 0
        var errorMessage: String?

        var isSuccess: Bool { uploadedFiles > 0 && errorMessage == nil }
        var isPartial: Bool { uploadedFiles > 0 && errorMessage != nil }
        var isEmpty: Bool { uploadedFiles == 0 && remainingFiles == 0 && errorMessage == nil }
    }

    @Published private(set) var lastUploadAt: Date?
    @Published private(set) var isUploading = false
    @Published private(set) var lastBatchResult: UploadBatchResult?
    @Published var lastError: String?

    private let archive = WatchTrackArchive.shared
    private let container = CKContainer(identifier: CloudKitTracks.containerID)
    private var database: CKDatabase { container.privateCloudDatabase }
    /// Debounce only — never wrap CloudKit work, so reschedule cannot cancel an in-flight save.
    private var debounceTask: Task<Void, Never>?
    /// Continuations waiting for the in-flight `uploadPending` to finish.
    private var uploadWaiters: [CheckedContinuation<UploadBatchResult, Never>] = []

    private init() {}

    func scheduleUploadSoon() {
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            guard let self else { return }
            // Unstructured: later debounce cancels must not abort CloudKit.
            Task { @MainActor in
                _ = await self.uploadPending()
            }
        }
    }

    /// Drop deferred wait and upload now (joins any in-flight batch; does not cancel it).
    @discardableResult
    func uploadNow() async -> UploadBatchResult {
        debounceTask?.cancel()
        debounceTask = nil
        return await uploadPending()
    }

    @discardableResult
    func uploadPending() async -> UploadBatchResult {
        if isUploading {
            return await withCheckedContinuation { cont in
                uploadWaiters.append(cont)
            }
        }
        isUploading = true
        defer {
            isUploading = false
            let waiters = uploadWaiters
            uploadWaiters = []
            // Waiters get the same batch result we just produced.
            let shared = lastBatchResult ?? UploadBatchResult()
            for waiter in waiters {
                waiter.resume(returning: shared)
            }
        }

        do {
            try await ensureiCloudReady()
        } catch {
            let message = Self.friendlyCloudKitError(error)
            lastError = message
            let failed = UploadBatchResult(errorMessage: message)
            lastBatchResult = failed
            return failed
        }

        let pending = archive.filesPendingUpload()
        guard !pending.isEmpty else {
            lastError = nil
            let empty = UploadBatchResult()
            lastBatchResult = empty
            return empty
        }

        var result = UploadBatchResult()
        for item in pending {
            do {
                let attrs = try FileManager.default.attributesOfItem(atPath: item.url.path)
                let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
                guard size > 32 else {
                    throw NSError(
                        domain: "WatchCloudKitUploader",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "GPX 檔過小或空白（\(item.meta.fileName)）"]
                    )
                }
                let checksum = try FileChecksum.sha256Hex(ofFileAt: item.url)
                let recordName = try await uploadOne(url: item.url, meta: item.meta, checksum: checksum)
                archive.markUploaded(
                    fileName: item.meta.fileName,
                    recordName: recordName,
                    checksumSHA256: checksum
                )
                result.uploadedFiles += 1
                result.uploadedPoints += max(item.meta.pointCount, 0)
                lastUploadAt = Date()
                lastError = nil
            } catch {
                if Self.isCancellation(error) {
                    // Soft: another schedule stole the debounce; retry shortly — don't scare the phone.
                    result.remainingFiles = archive.filesPendingUpload().count
                    lastBatchResult = result
                    scheduleUploadSoon()
                    return result
                }
                let message = Self.friendlyCloudKitError(error)
                lastError = message
                result.errorMessage = message
                break
            }
        }
        result.remainingFiles = archive.filesPendingUpload().count
        if result.uploadedFiles == 0,
           result.errorMessage == nil,
           result.remainingFiles > 0
        {
            result.errorMessage = "未上傳任何檔（仍有 \(result.remainingFiles) 檔待傳）"
            lastError = result.errorMessage
        }
        lastBatchResult = result
        return result
    }

    private func ensureiCloudReady() async throws {
        let status = try await container.accountStatus()
        switch status {
        case .available:
            return
        case .noAccount:
            throw NSError(
                domain: "WatchCloudKitUploader",
                code: 10,
                userInfo: [NSLocalizedDescriptionKey: "手錶未登入 iCloud。請在手錶「設定 →帳號」登入與 iPhone 相同的 Apple ID。"]
            )
        case .restricted:
            throw NSError(
                domain: "WatchCloudKitUploader",
                code: 11,
                userInfo: [NSLocalizedDescriptionKey: "iCloud 受限制，無法使用 CloudKit。"]
            )
        case .couldNotDetermine:
            throw NSError(
                domain: "WatchCloudKitUploader",
                code: 12,
                userInfo: [NSLocalizedDescriptionKey: "無法確認 iCloud 狀態，請稍後再試。"]
            )
        case .temporarilyUnavailable:
            throw NSError(
                domain: "WatchCloudKitUploader",
                code: 13,
                userInfo: [NSLocalizedDescriptionKey: "iCloud 暫時無法使用，請稍後再試。"]
            )
        @unknown default:
            throw NSError(
                domain: "WatchCloudKitUploader",
                code: 14,
                userInfo: [NSLocalizedDescriptionKey: "iCloud 狀態異常（\(status.rawValue)）。"]
            )
        }
    }

    private func uploadOne(url: URL, meta: WatchTrackFileMeta, checksum: String) async throws -> String {
        let recordID = CKRecord.ID(recordName: CloudKitTracks.recordName(forFileName: meta.fileName))
        let record: CKRecord
        if let existing = try? await database.record(for: recordID) {
            record = existing
        } else {
            record = CKRecord(recordType: CloudKitTracks.recordType, recordID: recordID)
        }

        record[CloudKitTracks.Field.fileName.rawValue] = meta.fileName as CKRecordValue
        record[CloudKitTracks.Field.createdAt.rawValue] = meta.createdAt as CKRecordValue
        record[CloudKitTracks.Field.pointCount.rawValue] = meta.pointCount as CKRecordValue
        record[CloudKitTracks.Field.checksumSHA256.rawValue] = checksum as CKRecordValue
        record[CloudKitTracks.Field.source.rawValue] = CloudKitTracks.sourceWatch as CKRecordValue
        record[CloudKitTracks.Field.schemaVersion.rawValue] = 1 as CKRecordValue
        record[CloudKitTracks.Field.gpxAsset.rawValue] = CKAsset(fileURL: url)

        do {
            let saved = try await database.save(record)
            return saved.recordID.recordName
        } catch let error as CKError where error.code == .serverRecordChanged {
            // Overwrite conflicting server record with our payload.
            if let server = error.serverRecord {
                server[CloudKitTracks.Field.fileName.rawValue] = meta.fileName as CKRecordValue
                server[CloudKitTracks.Field.createdAt.rawValue] = meta.createdAt as CKRecordValue
                server[CloudKitTracks.Field.pointCount.rawValue] = meta.pointCount as CKRecordValue
                server[CloudKitTracks.Field.checksumSHA256.rawValue] = checksum as CKRecordValue
                server[CloudKitTracks.Field.source.rawValue] = CloudKitTracks.sourceWatch as CKRecordValue
                server[CloudKitTracks.Field.schemaVersion.rawValue] = 1 as CKRecordValue
                server[CloudKitTracks.Field.gpxAsset.rawValue] = CKAsset(fileURL: url)
                let saved = try await database.save(server)
                return saved.recordID.recordName
            }
            throw error
        }
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let ck = error as? CKError, ck.code == .operationCancelled { return true }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain, ns.code == NSURLErrorCancelled { return true }
        return false
    }

    private static func friendlyCloudKitError(_ error: Error) -> String {
        if let ck = error as? CKError {
            let ns = ck as NSError
            let server = (ns.userInfo["CKErrorDescription"] as? String)
                ?? (ns.userInfo[NSLocalizedDescriptionKey] as? String)
                ?? ck.localizedDescription
            switch ck.code {
            case .notAuthenticated:
                return "CloudKit：未登入 iCloud（手錶請用與 iPhone 相同 Apple ID）。"
            case .permissionFailure:
                return Self.friendlyServerMessage(server)
            case .networkUnavailable, .networkFailure:
                return "CloudKit：網路不可用，請稍後再立刻傳送。"
            case .quotaExceeded:
                return "CloudKit：iCloud 容量不足。"
            case .operationCancelled:
                return "CloudKit：上傳被中斷，稍後會自動重試。"
            case .invalidArguments:
                return Self.friendlyServerMessage(server)
            case .serverRejectedRequest:
                return Self.friendlyServerMessage(server)
            default:
                return Self.friendlyServerMessage(server, code: ck.code.rawValue)
            }
        }

        return Self.friendlyServerMessage(error.localizedDescription)
    }

    private static func friendlyServerMessage(_ server: String, code: Int? = nil) -> String {
        let lower = server.lowercased()
        // Only map the real "create type" Production failure — keep raw text so we don't hide new errors.
        if lower.contains("create new type") && lower.contains("production") {
            return """
            CloudKit：\(server)
            → App 使用容器 \(CloudKitTracks.containerID)。Console 請選這個容器（不要選 LedgerApp／有一堆 CD_ 的那個），再切 Production 看有無 TrackFile；沒有就在該容器 Development 建好後 Deploy。
            """
        }
        if lower.contains("invalid bundle id") {
            return "CloudKit：Invalid Bundle ID。請確認 Watch App ID 已勾選容器 iCloud.com.invisibleworkshop.watchgpsbridge，並重簽。原文：\(server)"
        }
        if let code {
            return "CloudKit 失敗(\(code))：\(server)"
        }
        return "CloudKit 上傳失敗：\(server)"
    }
}
