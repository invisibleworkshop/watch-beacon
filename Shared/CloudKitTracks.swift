import CloudKit
import Foundation

/// Shared CloudKit schema for Watch → cloud → Mac (phone verifies, does not keep copies).
public enum CloudKitTracks {
    public static let containerID = StorageKeys.iCloudContainer
    /// Watch-uploaded GPX fragments (phone verifies checksum, then confirms watch delete).
    public static let recordType = "TrackFile"
    /// Mac-merged GPX (separate from fragments so merge can delete source TrackFiles safely).
    public static let mergedRecordType = "MergedTrackFile"
    /// Watch seals a file after this many points (smaller than phone-era 10k for watch storage).
    public static let pointsPerFile = 1_000
    /// Page size for TrackFile queries. Must paginate — a single page caps visibility
    /// (Mac list + phone verify previously stopped at 200 and missed newer uploads).
    public static let queryPageSize = 200

    public enum Field: String {
        case fileName
        case createdAt
        case pointCount
        case checksumSHA256 = "checksumSHA256"
        case gpxAsset = "gpx"
        case source
        case schemaVersion
        /// Set by phone after Watch ACKs local delete — stops re-sending confirm deletes.
        case watchDeletedAt
        /// Newline-separated source TrackFile file names (MergedTrackFile only).
        case sourceFileNames
        /// Newline-separated source TrackFile record names (MergedTrackFile only).
        case sourceRecordNames
        case sourceFileCount
        case mergedAt
    }

    public static let sourceWatch = "watch"
    public static let sourceMacMerge = "mac-merge"

    /// Must match WatchCloudKitUploader record IDs.
    public static func recordName(forFileName fileName: String) -> String {
        let base = fileName
            .replacingOccurrences(of: ".gpx", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "/", with: "-")
        return "track-\(base)"
    }

    public static func mergedRecordName(forFileName fileName: String) -> String {
        let base = fileName
            .replacingOccurrences(of: ".gpx", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "/", with: "-")
        return "merged-\(base)"
    }

    /// Fetches **all** TrackFile records by following the query cursor (not just the first page).
    public static func fetchAllTrackRecords(
        from database: CKDatabase,
        desiredKeys: [CKRecord.FieldKey]? = nil
    ) async throws -> [CKRecord] {
        try await fetchAllRecords(ofType: recordType, from: database, desiredKeys: desiredKeys)
    }

    public static func fetchAllMergedTrackRecords(
        from database: CKDatabase,
        desiredKeys: [CKRecord.FieldKey]? = nil
    ) async throws -> [CKRecord] {
        try await fetchAllRecords(ofType: mergedRecordType, from: database, desiredKeys: desiredKeys)
    }

    public static func fetchAllRecords(
        ofType recordType: String,
        from database: CKDatabase,
        desiredKeys: [CKRecord.FieldKey]? = nil
    ) async throws -> [CKRecord] {
        let query = CKQuery(recordType: recordType, predicate: NSPredicate(value: true))
        var records: [CKRecord] = []
        var cursor: CKQueryOperation.Cursor?

        let (firstPage, firstCursor) = try await database.records(
            matching: query,
            inZoneWith: nil,
            desiredKeys: desiredKeys,
            resultsLimit: queryPageSize
        )
        appendSuccessfulRecords(from: firstPage, into: &records)
        cursor = firstCursor

        while let current = cursor {
            let (page, next) = try await database.records(
                continuingMatchFrom: current,
                desiredKeys: desiredKeys,
                resultsLimit: queryPageSize
            )
            appendSuccessfulRecords(from: page, into: &records)
            cursor = next
        }
        return records
    }

    private static func appendSuccessfulRecords(
        from page: [(CKRecord.ID, Result<CKRecord, Error>)],
        into records: inout [CKRecord]
    ) {
        for (_, result) in page {
            if case .success(let record) = result {
                records.append(record)
            }
        }
    }
}

/// Sidecar metadata for a local watch track file (Application Support, never tmp-only).
public struct WatchTrackFileMeta: Codable, Equatable, Sendable {
    public var fileName: String
    public var createdAt: Date
    public var pointCount: Int
    public var isActive: Bool
    public var checksumSHA256: String?
    public var cloudKitRecordName: String?
    public var uploadedAt: Date?
    /// Set when iPhone verified CloudKit copy + checksum and authorized deletion.
    public var phoneConfirmedAt: Date?

    public var isUploaded: Bool { uploadedAt != nil && cloudKitRecordName != nil }
    public var isPhoneConfirmed: Bool { phoneConfirmedAt != nil }

    public init(
        fileName: String,
        createdAt: Date = Date(),
        pointCount: Int = 0,
        isActive: Bool = true,
        checksumSHA256: String? = nil,
        cloudKitRecordName: String? = nil,
        uploadedAt: Date? = nil,
        phoneConfirmedAt: Date? = nil
    ) {
        self.fileName = fileName
        self.createdAt = createdAt
        self.pointCount = pointCount
        self.isActive = isActive
        self.checksumSHA256 = checksumSHA256
        self.cloudKitRecordName = cloudKitRecordName
        self.uploadedAt = uploadedAt
        self.phoneConfirmedAt = phoneConfirmedAt
    }
}
