import CloudKit
import Foundation

struct CloudTrackItem: Identifiable, Hashable {
    var id: String { recordName }
    let recordName: String
    let fileName: String
    let createdAt: Date?
    let pointCount: Int
    let checksumSHA256: String?
    /// Set when iPhone confirmed Watch deleted its local copy.
    let watchDeletedAt: Date?

    var isWatchDeleted: Bool { watchDeletedAt != nil }
}           

struct MergedCloudTrackItem: Identifiable, Hashable {
    var id: String { recordName }
    let recordName: String
    let fileName: String
    let createdAt: Date?
    let mergedAt: Date?
    let pointCount: Int
    let sourceFileCount: Int
    let checksumSHA256: String?
    let sourceFileNames: [String]
}

/// One row in the combined iCloud list (fragment or merged).
struct CloudTrackRow: Identifiable, Hashable {
    enum Kind: String, Hashable {
        case fragment
        case merged
    }

    var id: String { "\(kind.rawValue):\(recordName)" }
    let kind: Kind
    let recordName: String
    let fileName: String
    let createdAt: Date?
    let pointCount: Int
    let checksumSHA256: String?
    /// Fragment: 手錶未刪／手錶已刪. Merged: 已合併.
    let statusText: String
    let isWatchDeleted: Bool

    var isFragment: Bool { kind == .fragment }
    var isMerged: Bool { kind == .merged }
}

@MainActor
final class CloudKitTracksStore: ObservableObject {
    @Published private(set) var items: [CloudTrackItem] = []
    @Published private(set) var mergedItems: [MergedCloudTrackItem] = []
    @Published private(set) var cloudRows: [CloudTrackRow] = []
    @Published private(set) var isLoading = false
    /// True only after a CloudKit list query finished without a transport/query failure.
    /// Index sync must not treat a failed refresh (`items == []`) as “cloud is empty”.
    @Published private(set) var lastRefreshSucceeded = false
    /// False when MergedTrackFile could not be queried (missing index / schema). An empty
    /// `mergedItems` in that case is not proof the merged records were deleted.
    @Published private(set) var lastMergedRefreshSucceeded = false
    @Published var lastError: String?
    @Published var statusLine = ""

    private let container = CKContainer(identifier: CloudKitTracks.containerID)
    private var database: CKDatabase { container.privateCloudDatabase }

    func refresh() async {
        isLoading = true
        lastRefreshSucceeded = false
        lastMergedRefreshSucceeded = false
        lastError = nil
        defer { isLoading = false }
        do {
            // Paginate past the 200-record page cap. Sort client-side by custom `createdAt`
            // (do not sort on _createTime unless Console has a Sortable index).
            async let fragments = CloudKitTracks.fetchAllTrackRecords(from: database)
            async let merged = fetchMergedItemsToleratingMissingType()
            let cloudRecords = try await fragments
            let mergedList = try await merged

            var next: [CloudTrackItem] = []
            for record in cloudRecords {
                let fileName = (record[CloudKitTracks.Field.fileName.rawValue] as? String)
                    ?? record.recordID.recordName
                let created = record[CloudKitTracks.Field.createdAt.rawValue] as? Date
                    ?? record.creationDate
                let count = record[CloudKitTracks.Field.pointCount.rawValue] as? Int ?? 0
                let checksum = record[CloudKitTracks.Field.checksumSHA256.rawValue] as? String
                let watchDeleted = record[CloudKitTracks.Field.watchDeletedAt.rawValue] as? Date
                next.append(
                    CloudTrackItem(
                        recordName: record.recordID.recordName,
                        fileName: fileName,
                        createdAt: created,
                        pointCount: count,
                        checksumSHA256: checksum,
                        watchDeletedAt: watchDeleted
                    )
                )
            }
            items = next.sorted { ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast) }
            mergedItems = mergedList
            rebuildCloudRows()
            lastRefreshSucceeded = true
            // fetchMergedItemsToleratingMissingType leaves this false when the merged
            // query is not indexable; a missing record type is treated as an empty list.
            if lastError == nil {
                lastMergedRefreshSucceeded = true
            }
            if cloudRows.isEmpty {
                statusLine = "尚無雲端軌跡（手錶上傳後會出現）"
            } else {
                statusLine = "雲端軌跡 \(cloudRows.count) 檔"
            }
        } catch {
            // Development schema is created on first Watch save. Query before that → unknown record type.
            if Self.isMissingRecordType(error) {
                items = []
                mergedItems = []
                rebuildCloudRows()
                lastRefreshSucceeded = true
                lastMergedRefreshSucceeded = true
                lastError = nil
                statusLine = "尚無 TrackFile（請先用手錶上傳一筆軌跡，或到 CloudKit Console → Development 建立 record type TrackFile）"
                return
            }
            lastError = Self.friendlyCloudKitError(error)
            statusLine = "載入失敗"
        }
    }

    func download(_ item: CloudTrackItem, to directory: URL) async throws {
        let data = try await loadGPXData(item)
        let dest = directory.appendingPathComponent(item.fileName)
        let tmp = dest.appendingPathExtension("tmp")
        try data.write(to: tmp, options: .atomic)
        _ = try FileManager.default.replaceItemAt(dest, withItemAt: tmp)
        statusLine = "已下載 \(item.fileName)"
    }

    func downloadMerged(_ item: MergedCloudTrackItem, to directory: URL) async throws {
        let record = try await database.record(for: CKRecord.ID(recordName: item.recordName))
        guard let asset = record[CloudKitTracks.Field.gpxAsset.rawValue] as? CKAsset,
              let assetURL = asset.fileURL
        else {
            throw NSError(domain: "CloudKitTracks", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "找不到合併 GPX asset"
            ])
        }
        let data = try Data(contentsOf: assetURL)
        if let expected = item.checksumSHA256 {
            let actual = FileChecksum.sha256Hex(of: data)
            guard actual.lowercased() == expected.lowercased() else {
                throw NSError(domain: "CloudKitTracks", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "合併檔 Checksum 不符，已取消寫入"
                ])
            }
        }
        let dest = directory.appendingPathComponent(item.fileName)
        let tmp = dest.appendingPathExtension("tmp")
        try data.write(to: tmp, options: .atomic)
        _ = try FileManager.default.replaceItemAt(dest, withItemAt: tmp)
        statusLine = "已下載合併檔 \(item.fileName)"
    }

    /// Load merged GPX bytes (checksum checked).
    func loadMergedGPXData(_ item: MergedCloudTrackItem) async throws -> Data {
        let record = try await database.record(for: CKRecord.ID(recordName: item.recordName))
        guard let asset = record[CloudKitTracks.Field.gpxAsset.rawValue] as? CKAsset,
              let assetURL = asset.fileURL
        else {
            throw NSError(domain: "CloudKitTracks", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "找不到合併 GPX asset（\(item.fileName)）"
            ])
        }
        let data = try Data(contentsOf: assetURL)
        if let expected = item.checksumSHA256 {
            let actual = FileChecksum.sha256Hex(of: data)
            guard actual.lowercased() == expected.lowercased() else {
                throw NSError(domain: "CloudKitTracks", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "合併檔 Checksum 不符（\(item.fileName)）"
                ])
            }
        }
        return data
    }

    func deleteFromCloud(_ item: CloudTrackItem) async throws {
        try await database.deleteRecord(withID: CKRecord.ID(recordName: item.recordName))
        items.removeAll { $0.recordName == item.recordName }
        rebuildCloudRows()
        statusLine = "已從 iCloud 刪除 \(item.fileName)"
    }

    func deleteMergedFromCloud(_ item: MergedCloudTrackItem) async throws {
        try await database.deleteRecord(withID: CKRecord.ID(recordName: item.recordName))
        mergedItems.removeAll { $0.recordName == item.recordName }
        rebuildCloudRows()
        statusLine = "已從 iCloud 刪除合併檔 \(item.fileName)"
    }

    /// Load GPX bytes for a cloud item (with checksum check).
    func loadGPXData(_ item: CloudTrackItem) async throws -> Data {
        let record = try await database.record(for: CKRecord.ID(recordName: item.recordName))
        guard let asset = record[CloudKitTracks.Field.gpxAsset.rawValue] as? CKAsset,
              let assetURL = asset.fileURL
        else {
            throw NSError(domain: "CloudKitTracks", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "找不到 GPX asset（\(item.fileName)）"
            ])
        }
        let data = try Data(contentsOf: assetURL)
        if let expected = item.checksumSHA256 {
            let actual = FileChecksum.sha256Hex(of: data)
            guard actual.lowercased() == expected.lowercased() else {
                throw NSError(domain: "CloudKitTracks", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "Checksum 不符（\(item.fileName)）"
                ])
            }
        }
        return data
    }

    /// Merge selected watch-deleted fragments → upload `MergedTrackFile` → verify → delete sources.
    @discardableResult
    func mergeWatchDeletedTracksToCloud(_ items: [CloudTrackItem]) async throws -> MergedCloudTrackItem {
        guard items.count >= 2 else {
            throw NSError(domain: "CloudKitTracks", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "請至少選 2 個檔案合併"
            ])
        }
        let notReady = items.filter { !$0.isWatchDeleted }
        guard notReady.isEmpty else {
            let names = notReady.map(\.fileName).joined(separator: "、")
            throw NSError(domain: "CloudKitTracks", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "手錶尚未刪本地檔，不可合併：\(names)"
            ])
        }

        statusLine = "合併中（下載來源）…"
        let orderedFiles = items.sorted { ($0.createdAt ?? .distantPast) < ($1.createdAt ?? .distantPast) }
        var allPoints: [GPSPoint] = []
        for item in orderedFiles {
            let data = try await loadGPXData(item)
            let points = try GPXCodec.decode(data: data)
            allPoints.append(contentsOf: points)
        }
        allPoints.sort { $0.timestamp < $1.timestamp }

        // Name by earliest source time, not the moment of merge.
        let earliest = orderedFiles.compactMap(\.createdAt).min()
            ?? allPoints.first?.timestamp
            ?? Date()
        let stamp = ISO8601DateFormatter().string(from: earliest).replacingOccurrences(of: ":", with: "-")
        let baseName = "merged-\(stamp)"
        let fileName = baseName + ".gpx"
        let created = earliest
        let gpxData = GPXCodec.encodeData(points: allPoints, name: baseName, createdAt: created)
        let checksum = FileChecksum.sha256Hex(of: gpxData)
        let sourceFileNames = orderedFiles.map(\.fileName)
        let sourceRecordNames = orderedFiles.map(\.recordName)

        statusLine = "上傳合併檔到 iCloud…"
        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(fileName)
        try gpxData.write(to: tmpURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        let recordID = CKRecord.ID(recordName: CloudKitTracks.mergedRecordName(forFileName: fileName))
        let record = CKRecord(recordType: CloudKitTracks.mergedRecordType, recordID: recordID)
        record[CloudKitTracks.Field.fileName.rawValue] = fileName as CKRecordValue
        record[CloudKitTracks.Field.createdAt.rawValue] = created as CKRecordValue
        record[CloudKitTracks.Field.mergedAt.rawValue] = Date() as CKRecordValue
        record[CloudKitTracks.Field.pointCount.rawValue] = allPoints.count as CKRecordValue
        record[CloudKitTracks.Field.checksumSHA256.rawValue] = checksum as CKRecordValue
        record[CloudKitTracks.Field.source.rawValue] = CloudKitTracks.sourceMacMerge as CKRecordValue
        record[CloudKitTracks.Field.schemaVersion.rawValue] = 1 as CKRecordValue
        record[CloudKitTracks.Field.sourceFileCount.rawValue] = sourceFileNames.count as CKRecordValue
        record[CloudKitTracks.Field.sourceFileNames.rawValue] = sourceFileNames.joined(separator: "\n") as CKRecordValue
        record[CloudKitTracks.Field.sourceRecordNames.rawValue] = sourceRecordNames.joined(separator: "\n") as CKRecordValue
        record[CloudKitTracks.Field.gpxAsset.rawValue] = CKAsset(fileURL: tmpURL)

        let saved: CKRecord
        do {
            saved = try await database.save(record)
        } catch {
            throw NSError(domain: "CloudKitTracks", code: 5, userInfo: [
                NSLocalizedDescriptionKey: Self.friendlyMergeUploadError(error)
            ])
        }

        statusLine = "核對合併檔…"
        try await verifyMergedRecord(
            recordID: saved.recordID,
            expectedChecksum: checksum,
            expectedSourceFileNames: sourceFileNames,
            expectedSourceRecordNames: sourceRecordNames,
            expectedPointCount: allPoints.count
        )

        statusLine = "刪除已合併的來源片段…"
        var deleted = 0
        var deleteErrors: [String] = []
        for source in orderedFiles {
            do {
                try await database.deleteRecord(withID: CKRecord.ID(recordName: source.recordName))
                self.items.removeAll { $0.recordName == source.recordName }
                deleted += 1
                rebuildCloudRows()
            } catch {
                deleteErrors.append("\(source.fileName)：\(error.localizedDescription)")
            }
        }

        let mergedItem = MergedCloudTrackItem(
            recordName: saved.recordID.recordName,
            fileName: fileName,
            createdAt: created,
            mergedAt: Date(),
            pointCount: allPoints.count,
            sourceFileCount: sourceFileNames.count,
            checksumSHA256: checksum,
            sourceFileNames: sourceFileNames
        )
        mergedItems.insert(mergedItem, at: 0)
        rebuildCloudRows()

        if deleteErrors.isEmpty {
            lastError = nil
            statusLine = "已合併 \(orderedFiles.count) 檔 → \(allPoints.count) 點，寫入 MergedTrackFile，並刪除 \(deleted) 個來源片段"
        } else {
            lastError = "合併檔已上傳並核對，但部分來源未刪：\n" + deleteErrors.joined(separator: "\n")
            statusLine = "合併完成（來源刪除 \(deleted)/\(orderedFiles.count)）"
        }
        return mergedItem
    }

    private func verifyMergedRecord(
        recordID: CKRecord.ID,
        expectedChecksum: String,
        expectedSourceFileNames: [String],
        expectedSourceRecordNames: [String],
        expectedPointCount: Int
    ) async throws {
        let record = try await database.record(for: recordID)
        guard let actualChecksum = record[CloudKitTracks.Field.checksumSHA256.rawValue] as? String,
              actualChecksum.lowercased() == expectedChecksum.lowercased()
        else {
            throw NSError(domain: "CloudKitTracks", code: 6, userInfo: [
                NSLocalizedDescriptionKey: "合併檔核對失敗：checksum 不符，未刪來源軌跡"
            ])
        }
        let pointCount = record[CloudKitTracks.Field.pointCount.rawValue] as? Int ?? -1
        guard pointCount == expectedPointCount else {
            throw NSError(domain: "CloudKitTracks", code: 7, userInfo: [
                NSLocalizedDescriptionKey: "合併檔核對失敗：點數不符（雲端 \(pointCount)，預期 \(expectedPointCount)），未刪來源"
            ])
        }
        let cloudSources = Set(
            ((record[CloudKitTracks.Field.sourceFileNames.rawValue] as? String) ?? "")
                .split(separator: "\n", omittingEmptySubsequences: true)
                .map(String.init)
        )
        let expectedSources = Set(expectedSourceFileNames)
        guard cloudSources == expectedSources else {
            throw NSError(domain: "CloudKitTracks", code: 8, userInfo: [
                NSLocalizedDescriptionKey: "合併檔核對失敗：來源檔名清單不符，未刪來源軌跡"
            ])
        }
        let cloudRecords = Set(
            ((record[CloudKitTracks.Field.sourceRecordNames.rawValue] as? String) ?? "")
                .split(separator: "\n", omittingEmptySubsequences: true)
                .map(String.init)
        )
        guard cloudRecords == Set(expectedSourceRecordNames) else {
            throw NSError(domain: "CloudKitTracks", code: 9, userInfo: [
                NSLocalizedDescriptionKey: "合併檔核對失敗：來源 record 清單不符，未刪來源軌跡"
            ])
        }
        guard let asset = record[CloudKitTracks.Field.gpxAsset.rawValue] as? CKAsset,
              let assetURL = asset.fileURL
        else {
            throw NSError(domain: "CloudKitTracks", code: 10, userInfo: [
                NSLocalizedDescriptionKey: "合併檔核對失敗：找不到 GPX asset，未刪來源軌跡"
            ])
        }
        let assetData = try Data(contentsOf: assetURL)
        let assetChecksum = FileChecksum.sha256Hex(of: assetData)
        guard assetChecksum.lowercased() == expectedChecksum.lowercased() else {
            throw NSError(domain: "CloudKitTracks", code: 11, userInfo: [
                NSLocalizedDescriptionKey: "合併檔核對失敗：GPX asset checksum 不符，未刪來源軌跡"
            ])
        }
    }

    private func fetchMergedItemsToleratingMissingType() async throws -> [MergedCloudTrackItem] {
        do {
            let records = try await CloudKitTracks.fetchAllMergedTrackRecords(from: database)
            return records.map { record in
                let fileName = (record[CloudKitTracks.Field.fileName.rawValue] as? String)
                    ?? record.recordID.recordName
                let sources = ((record[CloudKitTracks.Field.sourceFileNames.rawValue] as? String) ?? "")
                    .split(separator: "\n", omittingEmptySubsequences: true)
                    .map(String.init)
                return MergedCloudTrackItem(
                    recordName: record.recordID.recordName,
                    fileName: fileName,
                    createdAt: record[CloudKitTracks.Field.createdAt.rawValue] as? Date
                        ?? record.creationDate,
                    mergedAt: record[CloudKitTracks.Field.mergedAt.rawValue] as? Date,
                    pointCount: record[CloudKitTracks.Field.pointCount.rawValue] as? Int ?? 0,
                    sourceFileCount: record[CloudKitTracks.Field.sourceFileCount.rawValue] as? Int
                        ?? sources.count,
                    checksumSHA256: record[CloudKitTracks.Field.checksumSHA256.rawValue] as? String,
                    sourceFileNames: sources
                )
            }
            .sorted {
                ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast)
            }
        } catch {
            // Missing type / not queryable yet — keep TrackFile list usable; surface hint via lastError.
            if Self.isMissingRecordType(error) {
                return []
            }
            if Self.isNotIndexable(error) {
                lastError = Self.friendlyCloudKitError(error)
                lastMergedRefreshSucceeded = false
                return mergedItems
            }
            throw error
        }
    }

    private static func isNotIndexable(_ error: Error) -> Bool {
        let text = error.localizedDescription
        return text.localizedCaseInsensitiveContains("not marked indexable")
            || text.localizedCaseInsensitiveContains("not queryable")
    }

    private func rebuildCloudRows() {
        let fragments = items.map { item in
            CloudTrackRow(
                kind: .fragment,
                recordName: item.recordName,
                fileName: item.fileName,
                createdAt: item.createdAt,
                pointCount: item.pointCount,
                checksumSHA256: item.checksumSHA256,
                statusText: item.isWatchDeleted ? "手錶已刪" : "手錶未刪",
                isWatchDeleted: item.isWatchDeleted
            )
        }
        let merged = mergedItems.map { item in
            CloudTrackRow(
                kind: .merged,
                recordName: item.recordName,
                fileName: item.fileName,
                createdAt: item.createdAt,
                pointCount: item.pointCount,
                checksumSHA256: item.checksumSHA256,
                statusText: "已合併",
                isWatchDeleted: true
            )
        }
        cloudRows = (fragments + merged).sorted {
            ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast)
        }
    }

    private static func isMissingRecordType(_ error: Error) -> Bool {
        let text = error.localizedDescription
        if text.localizedCaseInsensitiveContains("Did not find record type") { return true }
        if text.localizedCaseInsensitiveContains("Unknown item type") { return true }
        let ns = error as NSError
        if ns.domain == CKError.errorDomain, ns.code == CKError.unknownItem.rawValue { return true }
        return false
    }

    private static func friendlyMergeUploadError(_ error: Error) -> String {
        let text = error.localizedDescription
        if text.localizedCaseInsensitiveContains("create new type")
            && text.localizedCaseInsensitiveContains("production")
        {
            return """
            無法建立 MergedTrackFile（Production 不可自動建 type）。
            請到 CloudKit Console → 容器 \(CloudKitTracks.containerID) → Development 建立 record type MergedTrackFile（欄位同 TrackFile，另加 sourceFileNames / sourceRecordNames / sourceFileCount / mergedAt），再 Deploy 到 Production。
            原文：\(text)
            """
        }
        if text.localizedCaseInsensitiveContains("Did not find record type")
            || text.localizedCaseInsensitiveContains("Unknown item type")
        {
            return """
            CloudKit 尚無 MergedTrackFile。Debug 首次儲存通常會自動建立；Production 請先在 Development 建好後 Deploy。
            原文：\(text)
            """
        }
        return "上傳合併檔失敗：\(text)"
    }

    private static func friendlyCloudKitError(_ error: Error) -> String {
        let text = error.localizedDescription
        if text.localizedCaseInsensitiveContains("Invalid Bundle ID for container")
            || text.localizedCaseInsensitiveContains("Invalid bundle ID for container")
        {
            return """
            CloudKit：Invalid Bundle ID for container。
            Debug 需用 Development 環境（已寫入 entitlements）。請在 Xcode 選 PreciseGeotagMac → Clean Build Folder 後重跑；若仍失敗，到 developer.apple.com 對 …geotag 取消再勾選容器 iCloud.com.invisibleworkshop.watchgpsbridge 並讓 Automatic signing 重抓 Mac profile。
            """
        }
        if text.localizedCaseInsensitiveContains("not marked indexable")
            || text.localizedCaseInsensitiveContains("not queryable")
        {
            return """
            CloudKit：MergedTrackFile（或相關 type）尚未可查詢。
            請到 Console → 容器 \(CloudKitTracks.containerID) → Development → Schema → Record Types → MergedTrackFile → Indexes，新增 Queryable index（建議欄位 recordName）。儲存後重新整理 Mac；若正式版也要用，再 Deploy Schema 到 Production。
            原文：\(text)
            """
        }
        return "CloudKit 載入失敗：\(text)"
    }
}
