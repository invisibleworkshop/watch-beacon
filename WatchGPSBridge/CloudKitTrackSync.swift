import CloudKit
import Foundation

/// Verifies Watch uploads in CloudKit (asset exists + SHA-256 matches).
/// Does **not** keep GPX on the phone. After verification, asks the Watch to delete local copies.
/// When Watch ACKs deletion, stamps `watchDeletedAt` on the cloud record so confirms are not re-sent.
/// Mac Geotag downloads directly from CloudKit.
@MainActor
final class CloudKitTrackSync: ObservableObject {
    static let shared = CloudKitTrackSync()

    @Published private(set) var lastSyncAt: Date?
    /// Newly verified this run (checksum OK, not yet marked watch-deleted).
    @Published private(set) var lastVerifiedCount = 0
    /// Confirm-delete commands sent to Watch this run.
    @Published private(set) var lastConfirmedToWatchCount = 0
    /// Cloud records stamped `watchDeletedAt` after Watch ACK this run.
    @Published private(set) var lastMarkedWatchDeletedCount = 0
    /// Diagnostics from the latest query (so 「0 待刪」is explainable when Mac still shows files).
    @Published private(set) var lastCloudRecordCount = 0
    @Published private(set) var lastSkippedWatchDeletedCount = 0
    @Published private(set) var lastSkippedIncompleteCount = 0
    @Published var lastError: String?
    /// One-line summary for the phone UI (not an error).
    @Published private(set) var lastSyncSummary: String?

    private let container = CKContainer(identifier: CloudKitTracks.containerID)
    private var database: CKDatabase { container.privateCloudDatabase }
    private var isSyncing = false

    /// Backward-compatible name used by UI / BG refresh.
    var lastDownloadedCount: Int { lastVerifiedCount }

    private init() {}

    func syncNow() async {
        await verifyCloudAndConfirmWatchDeletes()
    }

    func verifyCloudAndConfirmWatchDeletes() async {
        guard !isSyncing else { return }
        isSyncing = true
        defer { isSyncing = false }

        do {
            var pendingConfirmFileNames: [String] = []
            var verifiedNew = 0
            var seen = 0
            var skippedDeleted = 0
            var skippedIncomplete = 0

            // Follow query cursor — a single 200-record page hid newer uploads (e.g. after 12/14).
            let cloudRecords = try await CloudKitTracks.fetchAllTrackRecords(from: database)
            let ordered = cloudRecords.sorted { lhs, rhs in
                let l = lhs[CloudKitTracks.Field.createdAt.rawValue] as? Date ?? .distantPast
                let r = rhs[CloudKitTracks.Field.createdAt.rawValue] as? Date ?? .distantPast
                return l < r
            }

            for record in ordered {
                seen += 1

                // Watch already ACKed local delete — do not re-send confirm.
                if record[CloudKitTracks.Field.watchDeletedAt.rawValue] as? Date != nil {
                    skippedDeleted += 1
                    continue
                }

                let prepared = await prepareRecordForChecksum(record)
                guard let expected = prepared.checksum,
                      let fileName = prepared.fileName,
                      let assetURL = prepared.assetURL
                else {
                    skippedIncomplete += 1
                    continue
                }

                let actual = try FileChecksum.sha256Hex(ofFileAt: assetURL)
                guard actual.lowercased() == expected.lowercased() else {
                    lastError = "Checksum 不符：\(fileName)"
                    continue
                }

                pendingConfirmFileNames.append(fileName)
                verifiedNew += 1
            }

            if !pendingConfirmFileNames.isEmpty {
                PhoneSessionManager.shared.confirmTracksToWatch(fileNames: pendingConfirmFileNames)
            }

            lastCloudRecordCount = seen
            lastSkippedWatchDeletedCount = skippedDeleted
            lastSkippedIncompleteCount = skippedIncomplete
            lastVerifiedCount = verifiedNew
            lastConfirmedToWatchCount = pendingConfirmFileNames.count
            lastSyncAt = Date()
            lastSyncSummary = """
            雲端 \(seen) 檔；可驗證 \(verifiedNew)；已標手錶刪 \(skippedDeleted)；缺欄位/asset \(skippedIncomplete)
            """
            if lastError?.localizedCaseInsensitiveContains("Checksum") != true {
                lastError = nil
            }
            // Mac 看得到、手機 0：常見是 Dev/Prod 環境不一致（seen==0）。
            if seen == 0 {
                lastError = """
                手機 CloudKit 查到 0 筆 TrackFile。若 Mac「iCloud 軌跡」有檔，多半是環境不一致：Mac/手錶 Debug＝Development，手機正式版＝Production。請兩邊都用同種建置，或把 Development schema Deploy 到 Production。
                """
            } else if verifiedNew == 0, skippedIncomplete > 0, skippedDeleted + skippedIncomplete == seen {
                lastError = "雲端有 \(seen) 檔，但無法讀取 GPX asset／欄位（\(skippedIncomplete)），故未通知手錶刪除。"
            }
        } catch {
            let text = error.localizedDescription
            lastCloudRecordCount = 0
            lastSkippedWatchDeletedCount = 0
            lastSkippedIncompleteCount = 0
            lastVerifiedCount = 0
            lastConfirmedToWatchCount = 0
            lastSyncAt = Date()
            lastSyncSummary = nil
            if text.localizedCaseInsensitiveContains("Did not find record type")
                || text.localizedCaseInsensitiveContains("Unknown item type")
            {
                lastError = """
                此環境沒有 TrackFile（常見：手機打 Production、檔在 Development）。請在 CloudKit Console 確認環境，或 Deploy Schema 到 Production。
                """
                return
            }
            if text.localizedCaseInsensitiveContains("Field")
                && text.localizedCaseInsensitiveContains("watchDeletedAt")
            {
                lastError = """
                CloudKit 缺少欄位 watchDeletedAt。請在 Console（Development）為 TrackFile 新增 DATE/TIME 欄位 watchDeletedAt 後 Deploy 到 Production。
                """
                return
            }
            if text.localizedCaseInsensitiveContains("Invalid Bundle ID for container")
                || text.localizedCaseInsensitiveContains("invalid bundle id") {
                lastError = """
                CloudKit：Invalid Bundle ID for container。請在 developer.apple.com 為此 Bundle ID 啟用 iCloud／CloudKit，並勾選共用容器 iCloud.com.invisibleworkshop.watchgpsbridge 後重簽。
                """
            } else {
                lastError = "CloudKit 驗證失敗：\(text)"
            }
        }
    }

    /// Query results sometimes omit a hydrated asset URL — re-fetch that record once.
    private func prepareRecordForChecksum(_ record: CKRecord) async -> (
        fileName: String?,
        checksum: String?,
        assetURL: URL?
    ) {
        func extract(_ record: CKRecord) -> (String?, String?, URL?) {
            let fileName = record[CloudKitTracks.Field.fileName.rawValue] as? String
            let checksum = record[CloudKitTracks.Field.checksumSHA256.rawValue] as? String
            let url = (record[CloudKitTracks.Field.gpxAsset.rawValue] as? CKAsset)?.fileURL
            return (fileName, checksum, url)
        }

        let first = extract(record)
        if first.0 != nil, first.1 != nil, first.2 != nil {
            return first
        }
        guard let refreshed = try? await database.record(for: record.recordID) else {
            return first
        }
        return extract(refreshed)
    }

    /// Watch ACKed local deletion — stamp cloud records so we stop re-sending confirms.
    func markWatchDeleted(fileNames: [String]) async {
        let unique = Array(Set(fileNames)).filter { !$0.isEmpty }
        guard !unique.isEmpty else { return }

        var marked = 0
        var lastMarkError: String?
        for fileName in unique {
            do {
                try await stampWatchDeletedAt(fileName: fileName)
                marked += 1
            } catch let error as CKError where error.code == .unknownItem {
                // Record already gone from cloud — treat as done.
                marked += 1
            } catch {
                lastMarkError = "標記手錶已刪失敗（\(fileName)）：\(error.localizedDescription)"
            }
        }
        lastMarkedWatchDeletedCount = marked
        lastSyncAt = Date()
        if let lastMarkError {
            lastError = lastMarkError
        } else if marked > 0 {
            lastError = nil
        }
    }

    /// Fetch → set `watchDeletedAt` → save with conflict retry (oplock / serverRecordChanged).
    private func stampWatchDeletedAt(fileName: String) async throws {
        let recordID = CKRecord.ID(recordName: CloudKitTracks.recordName(forFileName: fileName))
        var record = try await database.record(for: recordID)
        if record[CloudKitTracks.Field.watchDeletedAt.rawValue] as? Date != nil {
            return
        }

        for attempt in 0..<3 {
            record[CloudKitTracks.Field.watchDeletedAt.rawValue] = Date() as CKRecordValue
            do {
                try await saveRecordAllowingOverwrite(record)
                return
            } catch let error as CKError where Self.isOptimisticLockError(error) {
                if let server = Self.serverRecord(from: error, preferredID: recordID) {
                    if server[CloudKitTracks.Field.watchDeletedAt.rawValue] as? Date != nil {
                        return
                    }
                    record = server
                    continue
                }
                // No server copy in error — re-fetch and retry.
                record = try await database.record(for: recordID)
                if record[CloudKitTracks.Field.watchDeletedAt.rawValue] as? Date != nil {
                    return
                }
                if attempt == 2 { throw error }
            }
        }
    }

    private func saveRecordAllowingOverwrite(_ record: CKRecord) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let op = CKModifyRecordsOperation(recordsToSave: [record], recordIDsToDelete: nil)
            // Only push changed keys; still retry on oplock below via caller.
            op.savePolicy = .changedKeys
            op.isAtomic = false
            op.modifyRecordsResultBlock = { result in
                switch result {
                case .success:
                    cont.resume()
                case .failure(let error):
                    cont.resume(throwing: error)
                }
            }
            database.add(op)
        }
    }

    private static func isOptimisticLockError(_ error: CKError) -> Bool {
        if error.code == .serverRecordChanged { return true }
        if error.code == .partialFailure,
           let partials = error.partialErrorsByItemID?.values
        {
            return partials.contains { err in
                (err as? CKError).map(isOptimisticLockError) ?? false
            }
        }
        let text = error.localizedDescription.lowercased()
        return text.contains("oplock") || text.contains("client oplock")
    }

    private static func serverRecord(from error: CKError, preferredID: CKRecord.ID) -> CKRecord? {
        if let server = error.serverRecord { return server }
        if error.code == .partialFailure,
           let partials = error.partialErrorsByItemID
        {
            for (_, err) in partials {
                if let ck = err as? CKError, let server = ck.serverRecord {
                    return server
                }
            }
            // Fall through — caller will re-fetch preferredID.
            _ = preferredID
        }
        return nil
    }
}
