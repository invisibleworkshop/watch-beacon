import Foundation

/// Shared CloudKit schema for Watch → cloud → Mac (phone verifies, does not keep copies).
public enum CloudKitTracks {
    public static let containerID = StorageKeys.iCloudContainer
    public static let recordType = "TrackFile"
    /// Watch seals a file after this many points (smaller than phone-era 10k for watch storage).
    public static let pointsPerFile = 1_000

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
    }

    public static let sourceWatch = "watch"

    /// Must match WatchCloudKitUploader record IDs.
    public static func recordName(forFileName fileName: String) -> String {
        let base = fileName
            .replacingOccurrences(of: ".gpx", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "/", with: "-")
        return "track-\(base)"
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
