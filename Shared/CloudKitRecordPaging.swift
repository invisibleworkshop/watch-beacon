import CloudKit
import Foundation

/// CloudKit queries return at most one page unless the cursor is followed.
/// Phone verify and Mac listing must see every TrackFile, including after 100+ uploads.
enum CloudKitRecordPaging {
    static let pageSize = 100
    /// Hard stop so a stuck cursor cannot loop forever.
    static let maxPages = 10_000

    static func fetchAllRecords(
        matching query: CKQuery,
        from database: CKDatabase,
        desiredKeys: [CKRecord.FieldKey]? = nil,
        resultsLimit: Int = pageSize
    ) async throws -> [CKRecord] {
        var collected: [CKRecord] = []
        var cursor: CKQueryOperation.Cursor?
        var pages = 0

        repeat {
            pages += 1
            if pages > maxPages {
                throw NSError(
                    domain: "CloudKitRecordPaging",
                    code: 1,
                    userInfo: [
                        NSLocalizedDescriptionKey: "CloudKit 查詢分頁超過上限（\(maxPages)），已停止以免漏載軌跡。"
                    ]
                )
            }

            let matchResults: [(CKRecord.ID, Result<CKRecord, Error>)]
            let nextCursor: CKQueryOperation.Cursor?
            if let cursor {
                let page = try await database.records(
                    continuingMatchFrom: cursor,
                    desiredKeys: desiredKeys,
                    resultsLimit: resultsLimit
                )
                matchResults = page.matchResults
                nextCursor = page.queryCursor
            } else {
                let page = try await database.records(
                    matching: query,
                    inZoneWith: nil,
                    desiredKeys: desiredKeys,
                    resultsLimit: resultsLimit
                )
                matchResults = page.matchResults
                nextCursor = page.queryCursor
            }

            for (_, result) in matchResults {
                if let record = try? result.get() {
                    collected.append(record)
                }
            }
            cursor = nextCursor
        } while cursor != nil

        return collected
    }
}
