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
    @Published var lastError: String?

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

            let query = CKQuery(recordType: CloudKitTracks.recordType, predicate: NSPredicate(value: true))
            // Metadata only — GPX assets are fetched per unverified record so paging the
            // full history does not download every historical track on each sync.
            let listed = try await CloudKitRecordPaging.fetchAllRecords(
                matching: query,
                from: database,
                desiredKeys: [
                    CloudKitTracks.Field.fileName.rawValue,
                    CloudKitTracks.Field.createdAt.rawValue,
                    CloudKitTracks.Field.checksumSHA256.rawValue,
                    CloudKitTracks.Field.watchDeletedAt.rawValue,
                ]
            )
            let ordered = listed.sorted { lhs, rhs in
                let l = lhs[CloudKitTracks.Field.createdAt.rawValue] as? Date ?? .distantPast
                let r = rhs[CloudKitTracks.Field.createdAt.rawValue] as? Date ?? .distantPast
                return l < r
            }

            for listedRecord in ordered {
                // Watch already ACKed local delete — do not re-send confirm.
                if listedRecord[CloudKitTracks.Field.watchDeletedAt.rawValue] as? Date != nil {
                    continue
                }

                let record: CKRecord
                do {
                    record = try await database.record(for: listedRecord.recordID)
                } catch {
                    continue
                }

                guard let expected = record[CloudKitTracks.Field.checksumSHA256.rawValue] as? String,
                      let fileName = record[CloudKitTracks.Field.fileName.rawValue] as? String,
                      let asset = record[CloudKitTracks.Field.gpxAsset.rawValue] as? CKAsset,
                      let assetURL = asset.fileURL
                else { continue }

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

            lastVerifiedCount = verifiedNew
            lastConfirmedToWatchCount = pendingConfirmFileNames.count
            lastSyncAt = Date()
            if lastError?.localizedCaseInsensitiveContains("Checksum") != true {
                lastError = nil
            }
        } catch {
            let text = error.localizedDescription
            if text.localizedCaseInsensitiveContains("Did not find record type")
                || text.localizedCaseInsensitiveContains("Unknown item type")
            {
                lastVerifiedCount = 0
                lastConfirmedToWatchCount = 0
                lastSyncAt = Date()
                lastError = nil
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
