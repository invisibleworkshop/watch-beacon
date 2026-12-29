import Foundation
import SQLite3

struct IndexedWaypoint: Identifiable, Hashable, Sendable {
    let id: String
    let sourceID: String
    let timestamp: Date
    let latitude: Double
    let longitude: Double
    let altitude: Double
    let horizontalAccuracy: Double
    let verticalAccuracy: Double
    let speed: Double
    let course: Double
}

struct IndexedSource: Identifiable, Hashable {
    enum Kind: String {
        case cloudFragment
        case cloudMerged
        case local
    }

    var id: String
    var kind: Kind
    var fileName: String
    var checksumSHA256: String?
    var createdAt: Date?
    var pointCount: Int
}

@MainActor
final class WaypointIndexStore: ObservableObject {
    @Published private(set) var sources: [IndexedSource] = []
    @Published private(set) var waypointCount = 0
    @Published private(set) var isIndexing = false
    @Published private(set) var revision = 0
    @Published var statusLine = ""
    @Published var lastError: String?

    private var db: OpaquePointer?
    private let iso = ISO8601DateFormatter()

    init() {
        iso.formatOptions = [.withInternetDateTime]
        openDatabase()
        reloadPublished()
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    func prepare() {
        openDatabase()
        reloadPublished()
    }

    func indexedSource(id: String) -> IndexedSource? {
        sources.first { $0.id == id }
    }

    func needsIndex(id: String, checksum: String?) -> Bool {
        guard let existing = indexedSource(id: id) else { return true }
        if let checksum, let existingChecksum = existing.checksumSHA256 {
            return existingChecksum.lowercased() != checksum.lowercased()
        }
        return existing.pointCount <= 0
    }

    func syncFromCloud(_ store: CloudKitTracksStore) async {
        guard !isIndexing else { return }
        isIndexing = true
        lastError = nil
        defer {
            isIndexing = false
            reloadPublished()
            revision += 1
        }

        // A failed CloudKit refresh leaves items/mergedItems empty. Purging then would
        // wipe the local waypoint index even though the GPX files are still in iCloud.
        guard store.lastRefreshSucceeded else {
            lastError = store.lastError ?? "尚未成功載入 iCloud 軌跡，略過索引同步以免清除本機 Waypoint"
            return
        }

        let liveIDs = Set(store.items.map { Self.cloudFragmentID($0.recordName) }
            + store.mergedItems.map { Self.cloudMergedID($0.recordName) })
        let staleCloud = sources.filter { source in
            switch source.kind {
            case .cloudFragment:
                return !liveIDs.contains(source.id)
            case .cloudMerged:
                return store.lastMergedRefreshSucceeded && !liveIDs.contains(source.id)
            default:
                return false
            }
        }
        for source in staleCloud {
            deleteSource(id: source.id)
        }

        let total = store.items.count + store.mergedItems.count
        var done = 0
        for item in store.items {
            done += 1
            let sourceID = Self.cloudFragmentID(item.recordName)
            if !needsIndex(id: sourceID, checksum: item.checksumSHA256) { continue }
            statusLine = "索引 iCloud \(done)／\(total)：\(item.fileName)"
            do {
                let data = try await store.loadGPXData(item)
                try cacheGPX(data, name: sourceID)
                let points = try GPXCodec.decode(data: data)
                try replaceSource(
                    IndexedSource(
                        id: sourceID,
                        kind: .cloudFragment,
                        fileName: item.fileName,
                        checksumSHA256: item.checksumSHA256,
                        createdAt: item.createdAt ?? points.map(\.timestamp).min(),
                        pointCount: points.count
                    ),
                    points: points
                )
            } catch {
                lastError = "索引失敗 \(item.fileName)：\(error.localizedDescription)"
            }
        }
        for item in store.mergedItems {
            done += 1
            let sourceID = Self.cloudMergedID(item.recordName)
            if !needsIndex(id: sourceID, checksum: item.checksumSHA256) { continue }
            statusLine = "索引 iCloud \(done)／\(total)：\(item.fileName)"
            do {
                let data = try await store.loadMergedGPXData(item)
                try cacheGPX(data, name: sourceID)
                let points = try GPXCodec.decode(data: data)
                try replaceSource(
                    IndexedSource(
                        id: sourceID,
                        kind: .cloudMerged,
                        fileName: item.fileName,
                        checksumSHA256: item.checksumSHA256,
                        createdAt: item.createdAt ?? points.map(\.timestamp).min(),
                        pointCount: points.count
                    ),
                    points: points
                )
            } catch {
                lastError = "索引失敗 \(item.fileName)：\(error.localizedDescription)"
            }
        }
        statusLine = "本機索引：來源 \(sources.count)・Waypoint \(waypointCount)"
    }

    func importLocalGPX(urls: [URL]) {
        guard !isIndexing else {
            lastError = "索引進行中，請稍後再匯入本機 GPX"
            return
        }
        isIndexing = true
        lastError = nil
        defer {
            isIndexing = false
            reloadPublished()
            revision += 1
        }

        var imported = 0
        for url in urls.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url)
                let checksum = FileChecksum.sha256Hex(of: data)
                let sourceID = Self.localID(checksum: checksum, fileName: url.lastPathComponent)
                if !needsIndex(id: sourceID, checksum: checksum) {
                    imported += 1
                    continue
                }
                statusLine = "索引本機 GPX：\(url.lastPathComponent)"
                try cacheGPX(data, name: sourceID)
                let points = try GPXCodec.decode(data: data)
                try replaceSource(
                    IndexedSource(
                        id: sourceID,
                        kind: .local,
                        fileName: url.lastPathComponent,
                        checksumSHA256: checksum,
                        createdAt: points.map(\.timestamp).min(),
                        pointCount: points.count
                    ),
                    points: points
                )
                imported += 1
            } catch {
                lastError = "無法索引 \(url.lastPathComponent)：\(error.localizedDescription)"
            }
        }
        statusLine = "已索引本機 GPX \(imported) 檔・Waypoint \(waypointCount)"
    }

    func waypoints(on day: Date?, timeZone: TimeZone) -> [IndexedWaypoint] {
        guard let day else {
            return waypoints(from: nil, through: nil, timeZone: timeZone)
        }
        return waypoints(from: day, through: day, timeZone: timeZone)
    }

    func waypoints(from startDay: Date?, through endDay: Date?, timeZone: TimeZone) -> [IndexedWaypoint] {
        Self.readWaypoints(
            databaseURL: Self.databaseURL(),
            startDay: startDay,
            endDay: endDay,
            timeZone: timeZone
        )
    }

    func loadWaypoints(from startDay: Date?, through endDay: Date?, timeZone: TimeZone) async -> [IndexedWaypoint] {
        let url = Self.databaseURL()
        return await Task.detached(priority: .userInitiated) {
            Self.readWaypoints(databaseURL: url, startDay: startDay, endDay: endDay, timeZone: timeZone)
        }.value
    }

    func loadWaypointDays(from startDay: Date?, through endDay: Date?, timeZone: TimeZone) async -> [Date] {
        let url = Self.databaseURL()
        return await Task.detached(priority: .userInitiated) {
            Self.readWaypointDays(databaseURL: url, startDay: startDay, endDay: endDay, timeZone: timeZone)
        }.value
    }

    func loadNearestWaypoint(whenUTC: Date, on day: Date, timeZone: TimeZone) async -> IndexedWaypoint? {
        let url = Self.databaseURL()
        return await Task.detached(priority: .userInitiated) {
            Self.readNearestWaypoint(databaseURL: url, whenUTC: whenUTC, day: day, timeZone: timeZone)
        }.value
    }

    func matchTrack() -> [TrackPointLite] {
        Self.makeMatchTrack(from: waypoints(on: nil, timeZone: .current))
    }

    func loadMatchTrack() async -> [TrackPointLite] {
        let url = Self.databaseURL()
        return await Task.detached(priority: .userInitiated) {
            Self.makeMatchTrack(
                from: Self.readWaypoints(databaseURL: url, startDay: nil, endDay: nil, timeZone: .current)
            )
        }.value
    }

    nonisolated private static func makeMatchTrack(from waypoints: [IndexedWaypoint]) -> [TrackPointLite] {
        let points = waypoints.map {
            GPSPoint(
                latitude: $0.latitude,
                longitude: $0.longitude,
                altitude: $0.altitude,
                horizontalAccuracy: $0.horizontalAccuracy,
                verticalAccuracy: $0.verticalAccuracy,
                speed: $0.speed,
                course: $0.course,
                timestamp: $0.timestamp
            )
        }
        return GeotagEngine.trackPoints(from: points)
    }

    nonisolated private static func readWaypoints(
        databaseURL: URL,
        startDay: Date?,
        endDay: Date?,
        timeZone: TimeZone
    ) -> [IndexedWaypoint] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            return []
        }
        defer { sqlite3_close(db) }

        var sql = """
        SELECT id, source_id, timestamp, latitude, longitude, altitude, horizontal_accuracy, vertical_accuracy, speed, course
        FROM waypoints
        """
        var start: Double?
        var end: Double?
        if let startDay, let endDay {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            let first = min(startDay, endDay)
            let last = max(startDay, endDay)
            let startDate = calendar.startOfDay(for: first)
            let lastStart = calendar.startOfDay(for: last)
            let endDate = calendar.date(byAdding: .day, value: 1, to: lastStart) ?? lastStart.addingTimeInterval(86400)
            start = startDate.timeIntervalSince1970
            end = endDate.timeIntervalSince1970
            sql += " WHERE timestamp >= ? AND timestamp < ?"
        }
        sql += " ORDER BY timestamp ASC, id ASC;"

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        if let start, let end {
            sqlite3_bind_double(statement, 1, start)
            sqlite3_bind_double(statement, 2, end)
        }

        var rows: [IndexedWaypoint] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            rows.append(indexedWaypoint(from: statement))
        }
        return rows
    }

    nonisolated private static func readWaypointDays(
        databaseURL: URL,
        startDay: Date?,
        endDay: Date?,
        timeZone: TimeZone
    ) -> [Date] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            return []
        }
        defer { sqlite3_close(db) }

        var sql = "SELECT timestamp FROM waypoints"
        var start: Double?
        var end: Double?
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        if let startDay, let endDay {
            let first = min(startDay, endDay)
            let last = max(startDay, endDay)
            let startDate = calendar.startOfDay(for: first)
            let lastStart = calendar.startOfDay(for: last)
            let endDate = calendar.date(byAdding: .day, value: 1, to: lastStart) ?? lastStart.addingTimeInterval(86400)
            start = startDate.timeIntervalSince1970
            end = endDate.timeIntervalSince1970
            sql += " WHERE timestamp >= ? AND timestamp < ?"
        }
        sql += " ORDER BY timestamp ASC;"

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        if let start, let end {
            sqlite3_bind_double(statement, 1, start)
            sqlite3_bind_double(statement, 2, end)
        }

        var days: [Date] = []
        var lastDay: Date?
        while sqlite3_step(statement) == SQLITE_ROW {
            let date = Date(timeIntervalSince1970: sqlite3_column_double(statement, 0))
            let day = calendar.startOfDay(for: date)
            if lastDay != day {
                days.append(day)
                lastDay = day
            }
        }
        return days
    }

    nonisolated private static func readNearestWaypoint(
        databaseURL: URL,
        whenUTC: Date,
        day: Date,
        timeZone: TimeZone
    ) -> IndexedWaypoint? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            return nil
        }
        defer { sqlite3_close(db) }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let startDate = calendar.startOfDay(for: day)
        let endDate = calendar.date(byAdding: .day, value: 1, to: startDate) ?? startDate.addingTimeInterval(86400)
        let start = startDate.timeIntervalSince1970
        let end = endDate.timeIntervalSince1970
        let target = whenUTC.timeIntervalSince1970

        let before = readWaypointNeighbor(
            db: db,
            sql: """
            SELECT id, source_id, timestamp, latitude, longitude, altitude, horizontal_accuracy, vertical_accuracy, speed, course
            FROM waypoints
            WHERE timestamp >= ? AND timestamp < ? AND timestamp <= ?
            ORDER BY timestamp DESC LIMIT 1;
            """,
            start: start,
            end: end,
            target: target
        )
        let after = readWaypointNeighbor(
            db: db,
            sql: """
            SELECT id, source_id, timestamp, latitude, longitude, altitude, horizontal_accuracy, vertical_accuracy, speed, course
            FROM waypoints
            WHERE timestamp >= ? AND timestamp < ? AND timestamp >= ?
            ORDER BY timestamp ASC LIMIT 1;
            """,
            start: start,
            end: end,
            target: target
        )
        switch (before, after) {
        case let (lhs?, rhs?):
            let leftDelta = abs(lhs.timestamp.timeIntervalSince(whenUTC))
            let rightDelta = abs(rhs.timestamp.timeIntervalSince(whenUTC))
            return leftDelta <= rightDelta ? lhs : rhs
        case let (lhs?, nil):
            return lhs
        case let (nil, rhs?):
            return rhs
        default:
            return nil
        }
    }

    nonisolated private static func readWaypointNeighbor(
        db: OpaquePointer,
        sql: String,
        start: Double,
        end: Double,
        target: Double
    ) -> IndexedWaypoint? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, start)
        sqlite3_bind_double(statement, 2, end)
        sqlite3_bind_double(statement, 3, target)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return indexedWaypoint(from: statement)
    }

    nonisolated private static func indexedWaypoint(from statement: OpaquePointer?) -> IndexedWaypoint {
        IndexedWaypoint(
            id: staticStringColumn(statement, 0),
            sourceID: staticStringColumn(statement, 1),
            timestamp: Date(timeIntervalSince1970: sqlite3_column_double(statement, 2)),
            latitude: sqlite3_column_double(statement, 3),
            longitude: sqlite3_column_double(statement, 4),
            altitude: sqlite3_column_double(statement, 5),
            horizontalAccuracy: sqlite3_column_double(statement, 6),
            verticalAccuracy: sqlite3_column_double(statement, 7),
            speed: sqlite3_column_double(statement, 8),
            course: sqlite3_column_double(statement, 9)
        )
    }

    nonisolated private static func staticStringColumn(_ statement: OpaquePointer?, _ index: Int32) -> String {
        guard let cString = sqlite3_column_text(statement, index) else { return "" }
        return String(cString: cString)
    }

    nonisolated private static func databaseURL() -> URL {
        indexFolderURL().appendingPathComponent("waypoints.sqlite")
    }

    func earliestWaypointDay(timeZone: TimeZone) -> Date? {
        waypointDayBound(sql: "SELECT MIN(timestamp) FROM waypoints;", timeZone: timeZone)
    }

    func latestWaypointDay(timeZone: TimeZone) -> Date? {
        waypointDayBound(sql: "SELECT MAX(timestamp) FROM waypoints;", timeZone: timeZone)
    }

    private func waypointDayBound(sql: String, timeZone: TimeZone) -> Date? {
        openDatabase()
        guard let db else { return nil }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            return nil
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, sqlite3_column_type(statement, 0) != SQLITE_NULL else {
            return nil
        }
        let date = Date(timeIntervalSince1970: sqlite3_column_double(statement, 0))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.startOfDay(for: date)
    }

    static func cloudFragmentID(_ recordName: String) -> String { "cloud-f:\(recordName)" }
    static func cloudMergedID(_ recordName: String) -> String { "cloud-m:\(recordName)" }
    static func localID(checksum: String, fileName: String) -> String { "local:\(checksum):\(fileName)" }

    private func openDatabase() {
        guard db == nil else { return }
        let folder = indexFolder()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("waypoints.sqlite")
        if sqlite3_open(url.path, &db) != SQLITE_OK {
            lastError = "無法開啟本機 Waypoint 索引"
            db = nil
            return
        }
        exec("""
        CREATE TABLE IF NOT EXISTS sources (
            id TEXT PRIMARY KEY,
            kind TEXT NOT NULL,
            file_name TEXT NOT NULL,
            checksum TEXT,
            created_at REAL,
            point_count INTEGER NOT NULL
        );
        """)
        exec("""
        CREATE TABLE IF NOT EXISTS waypoints (
            id TEXT PRIMARY KEY,
            source_id TEXT NOT NULL,
            timestamp REAL NOT NULL,
            latitude REAL NOT NULL,
            longitude REAL NOT NULL,
            altitude REAL NOT NULL,
            horizontal_accuracy REAL NOT NULL,
            vertical_accuracy REAL NOT NULL DEFAULT -1,
            speed REAL NOT NULL DEFAULT -1,
            course REAL NOT NULL DEFAULT -1
        );
        """)
        exec("CREATE INDEX IF NOT EXISTS idx_waypoints_time ON waypoints(timestamp);")
        exec("CREATE INDEX IF NOT EXISTS idx_waypoints_source ON waypoints(source_id);")
        ensureWaypointMetricColumns()
    }

    private func ensureWaypointMetricColumns() {
        let existing = waypointColumnNames()
        if !existing.contains("vertical_accuracy") {
            exec("ALTER TABLE waypoints ADD COLUMN vertical_accuracy REAL NOT NULL DEFAULT -1;")
        }
        if !existing.contains("speed") {
            exec("ALTER TABLE waypoints ADD COLUMN speed REAL NOT NULL DEFAULT -1;")
        }
        if !existing.contains("course") {
            exec("ALTER TABLE waypoints ADD COLUMN course REAL NOT NULL DEFAULT -1;")
        }
    }

    private func waypointColumnNames() -> Set<String> {
        guard let db else { return [] }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(waypoints);", -1, &statement, nil) == SQLITE_OK else {
            return []
        }
        defer { sqlite3_finalize(statement) }
        var names: Set<String> = []
        while sqlite3_step(statement) == SQLITE_ROW {
            names.insert(Self.staticStringColumn(statement, 1))
        }
        return names
    }

    private func replaceSource(_ source: IndexedSource, points: [GPSPoint]) throws {
        openDatabase()
        guard db != nil else {
            throw GeotagError.message("本機索引尚未就緒")
        }
        exec("BEGIN IMMEDIATE;")
        deleteSourceUnlocked(id: source.id)
        var insertSource: OpaquePointer?
        sqlite3_prepare_v2(
            db,
            "INSERT INTO sources (id, kind, file_name, checksum, created_at, point_count) VALUES (?, ?, ?, ?, ?, ?);",
            -1,
            &insertSource,
            nil
        )
        bindText(insertSource, 1, source.id)
        bindText(insertSource, 2, source.kind.rawValue)
        bindText(insertSource, 3, source.fileName)
        if let checksum = source.checksumSHA256 {
            bindText(insertSource, 4, checksum)
        } else {
            sqlite3_bind_null(insertSource, 4)
        }
        if let createdAt = source.createdAt {
            sqlite3_bind_double(insertSource, 5, createdAt.timeIntervalSince1970)
        } else {
            sqlite3_bind_null(insertSource, 5)
        }
        sqlite3_bind_int(insertSource, 6, Int32(points.count))
        sqlite3_step(insertSource)
        sqlite3_finalize(insertSource)

        var insertPoint: OpaquePointer?
        sqlite3_prepare_v2(
            db,
            "INSERT INTO waypoints (id, source_id, timestamp, latitude, longitude, altitude, horizontal_accuracy, vertical_accuracy, speed, course) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);",
            -1,
            &insertPoint,
            nil
        )
        for (index, point) in points.enumerated() {
            sqlite3_reset(insertPoint)
            bindText(insertPoint, 1, "\(source.id)#\(index)")
            bindText(insertPoint, 2, source.id)
            sqlite3_bind_double(insertPoint, 3, point.timestamp.timeIntervalSince1970)
            sqlite3_bind_double(insertPoint, 4, point.latitude)
            sqlite3_bind_double(insertPoint, 5, point.longitude)
            sqlite3_bind_double(insertPoint, 6, point.altitude)
            sqlite3_bind_double(insertPoint, 7, point.horizontalAccuracy)
            sqlite3_bind_double(insertPoint, 8, point.verticalAccuracy)
            sqlite3_bind_double(insertPoint, 9, point.speed)
            sqlite3_bind_double(insertPoint, 10, point.course)
            sqlite3_step(insertPoint)
        }
        sqlite3_finalize(insertPoint)
        exec("COMMIT;")
        reloadPublished()
    }

    private func deleteSource(id: String) {
        exec("BEGIN IMMEDIATE;")
        deleteSourceUnlocked(id: id)
        exec("COMMIT;")
    }

    private func deleteSourceUnlocked(id: String) {
        var deletePoints: OpaquePointer?
        sqlite3_prepare_v2(db, "DELETE FROM waypoints WHERE source_id = ?;", -1, &deletePoints, nil)
        bindText(deletePoints, 1, id)
        sqlite3_step(deletePoints)
        sqlite3_finalize(deletePoints)

        var deleteSource: OpaquePointer?
        sqlite3_prepare_v2(db, "DELETE FROM sources WHERE id = ?;", -1, &deleteSource, nil)
        bindText(deleteSource, 1, id)
        sqlite3_step(deleteSource)
        sqlite3_finalize(deleteSource)
    }

    private func reloadPublished() {
        sources = loadSources()
        waypointCount = countWaypoints()
        if statusLine.isEmpty {
            statusLine = waypointCount == 0
                ? "尚未建立本機 Waypoint 索引"
                : "本機索引：來源 \(sources.count)・Waypoint \(waypointCount)"
        }
    }

    private func loadSources() -> [IndexedSource] {
        openDatabase()
        guard let db else { return [] }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            db,
            "SELECT id, kind, file_name, checksum, created_at, point_count FROM sources ORDER BY created_at DESC;",
            -1,
            &statement,
            nil
        ) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        var rows: [IndexedSource] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let kind = IndexedSource.Kind(rawValue: stringColumn(statement, 1)) ?? .local
            let created: Date? = sqlite3_column_type(statement, 4) == SQLITE_NULL
                ? nil
                : Date(timeIntervalSince1970: sqlite3_column_double(statement, 4))
            let checksum: String? = sqlite3_column_type(statement, 3) == SQLITE_NULL
                ? nil
                : stringColumn(statement, 3)
            rows.append(
                IndexedSource(
                    id: stringColumn(statement, 0),
                    kind: kind,
                    fileName: stringColumn(statement, 2),
                    checksumSHA256: checksum,
                    createdAt: created,
                    pointCount: Int(sqlite3_column_int(statement, 5))
                )
            )
        }
        return rows
    }

    private func countWaypoints() -> Int {
        openDatabase()
        guard let db else { return 0 }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM waypoints;", -1, &statement, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int(statement, 0))
    }

    private func cacheGPX(_ data: Data, name: String) throws {
        let folder = indexFolder().appendingPathComponent("gpx", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let safe = name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        try data.write(to: folder.appendingPathComponent(safe + ".gpx"), options: .atomic)
    }

    private func indexFolder() -> URL {
        Self.indexFolderURL()
    }

    nonisolated private static func indexFolderURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("PreciseGeotag/WaypointIndex", isDirectory: true)
    }

    private func exec(_ sql: String) {
        guard let db else { return }
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    private func bindText(_ statement: OpaquePointer?, _ index: Int32, _ value: String) {
        _ = value.withCString { pointer in
            sqlite3_bind_text(statement, index, pointer, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
    }

    private func stringColumn(_ statement: OpaquePointer?, _ index: Int32) -> String {
        guard let cString = sqlite3_column_text(statement, index) else { return "" }
        return String(cString: cString)
    }
}
