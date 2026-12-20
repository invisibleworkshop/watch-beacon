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

@MainActor
final class CloudKitTracksStore: ObservableObject {
    @Published private(set) var items: [CloudTrackItem] = []
    @Published private(set) var isLoading = false
    @Published var lastError: String?
    @Published var statusLine = ""

    private let container = CKContainer(identifier: CloudKitTracks.containerID)
    private var database: CKDatabase { container.privateCloudDatabase }

    func refresh() async {
        isLoading = true
        defer { isLoading = false }
        do {
            // Sort client-side by custom `createdAt`. Do not sort on system creationDate /
            // createdTimestamp unless Console has a Sortable index (error: "_createTime is not sortable").
            let query = CKQuery(recordType: CloudKitTracks.recordType, predicate: NSPredicate(value: true))
            // List metadata only; download(_:) fetches the GPX asset on demand.
            let records = try await CloudKitRecordPaging.fetchAllRecords(
                matching: query,
                from: database,
                desiredKeys: [
                    CloudKitTracks.Field.fileName.rawValue,
                    CloudKitTracks.Field.createdAt.rawValue,
                    CloudKitTracks.Field.pointCount.rawValue,
                    CloudKitTracks.Field.checksumSHA256.rawValue,
                    CloudKitTracks.Field.watchDeletedAt.rawValue,
                ]
            )
            var next: [CloudTrackItem] = []
            for record in records {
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
            lastError = nil
            statusLine = items.isEmpty
                ? "尚無雲端軌跡（手錶上傳後會出現）"
                : "已載入 \(items.count) 個雲端軌跡"
        } catch {
            // Development schema is created on first Watch save. Query before that → unknown record type.
            if Self.isMissingRecordType(error) {
                items = []
                lastError = nil
                statusLine = "尚無 TrackFile（請先用手錶上傳一筆軌跡，或到 CloudKit Console → Development 建立 record type TrackFile）"
                return
            }
            lastError = Self.friendlyCloudKitError(error)
            statusLine = "載入失敗"
        }
    }

    func download(_ item: CloudTrackItem, to directory: URL) async throws {
        let record = try await database.record(for: CKRecord.ID(recordName: item.recordName))
        guard let asset = record[CloudKitTracks.Field.gpxAsset.rawValue] as? CKAsset,
              let assetURL = asset.fileURL
        else {
            throw NSError(domain: "CloudKitTracks", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "找不到 GPX asset"
            ])
        }
        let data = try Data(contentsOf: assetURL)
        if let expected = item.checksumSHA256 {
            let actual = FileChecksum.sha256Hex(of: data)
            guard actual.lowercased() == expected.lowercased() else {
                throw NSError(domain: "CloudKitTracks", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "Checksum 不符，已取消寫入"
                ])
            }
        }
        let dest = directory.appendingPathComponent(item.fileName)
        let tmp = dest.appendingPathExtension("tmp")
        try data.write(to: tmp, options: .atomic)
        _ = try FileManager.default.replaceItemAt(dest, withItemAt: tmp)
        statusLine = "已下載 \(item.fileName)"
    }

    func deleteFromCloud(_ item: CloudTrackItem) async throws {
        try await database.deleteRecord(withID: CKRecord.ID(recordName: item.recordName))
        items.removeAll { $0.recordName == item.recordName }
        statusLine = "已從 iCloud 刪除 \(item.fileName)"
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

    /// Merge selected cloud tracks (must all be watch-deleted) into one GPX by point time order.
    func mergeWatchDeletedTracks(_ items: [CloudTrackItem]) async throws -> (data: Data, pointCount: Int, name: String) {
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

        // Fetch in file createdAt order, then sort all points by GPS timestamp.
        let orderedFiles = items.sorted { ($0.createdAt ?? .distantPast) < ($1.createdAt ?? .distantPast) }
        var allPoints: [GPSPoint] = []
        for item in orderedFiles {
            let data = try await loadGPXData(item)
            let points = try GPXCodec.decode(data: data)
            allPoints.append(contentsOf: points)
        }
        allPoints.sort { $0.timestamp < $1.timestamp }

        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let name = "merged-\(orderedFiles.count)files-\(stamp)"
        let created = orderedFiles.first?.createdAt ?? Date()
        let data = GPXCodec.encodeData(points: allPoints, name: name, createdAt: created)
        return (data, allPoints.count, name + ".gpx")
    }

    private static func isMissingRecordType(_ error: Error) -> Bool {
        let text = error.localizedDescription
        if text.localizedCaseInsensitiveContains("Did not find record type") { return true }
        if text.localizedCaseInsensitiveContains("Unknown item type") { return true }
        let ns = error as NSError
        if ns.domain == CKError.errorDomain, ns.code == CKError.unknownItem.rawValue { return true }
        return false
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
        return "CloudKit 載入失敗：\(text)"
    }
}
