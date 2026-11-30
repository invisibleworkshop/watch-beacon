import Foundation

/// Continuously records Watch GPS into rotating GPX files on iCloud Drive
/// (one new file every ``TrackChunkFile.pointsPerFile`` points) so a Mac can process them later.
@MainActor
final class LocationRecorder: ObservableObject {
    static let shared = LocationRecorder()

    static var pointsPerFile: Int { TrackChunkFile.pointsPerFile }

    @Published private(set) var recentPoints: [GPSPoint] = []
    @Published private(set) var currentFilePointCount = 0
    @Published private(set) var completedFileCount = 0
    @Published private(set) var totalPointsRecorded: Int = 0
    @Published private(set) var currentFileName: String?
    @Published private(set) var storageDescription = "尚未就緒"
    @Published private(set) var isUsingiCloud = false
    @Published var lastError: String?

    private var currentBatch: [GPSPoint] = []
    private var tracksDirectory: URL?
    private var currentFileURL: URL?
    private var currentFileCreatedAt = Date()
    private var iCloudRetryAttempts = 0

    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    private enum PersistenceKey {
        static let activeFileName = "watchgpsbridge.activeTrackFileName"
        static let totalPoints = "watchgpsbridge.totalPointsRecorded"
    }

    var points: [GPSPoint] { recentPoints }

    private init() {
        totalPointsRecorded = UserDefaults.standard.integer(forKey: PersistenceKey.totalPoints)
        resolveStorageDirectory()
        if !resumeOpenFileIfPossible() {
            startNewFile()
        }
        // Never fully decode every track on the main thread during launch — that caused
        // 0x8BADF00D scene-create watchdog kills when Shortcuts opened the app in background.
        refreshFileCountsLightweight()
        scheduleBackgroundTotalsReconcile()
        if !isUsingiCloud {
            scheduleiCloudRetry()
        }
    }

    func prepareStorage() {
        let wasLocal = !isUsingiCloud
        let oldURL = currentFileURL
        let hadOnlyEmptyLocal = wasLocal && currentBatch.isEmpty
        resolveStorageDirectory()
        if wasLocal, isUsingiCloud, let oldURL {
            if !currentBatch.isEmpty {
                persistCurrentFile()
            }
            try? FileManager.default.removeItem(at: oldURL)
            if hadOnlyEmptyLocal || currentBatch.isEmpty {
                currentFileURL = nil
                currentFileName = nil
                if !resumeOpenFileIfPossible() {
                    startNewFile()
                }
            }
        } else if currentFileURL == nil {
            if !resumeOpenFileIfPossible() {
                startNewFile()
            }
        }
        refreshFileCountsLightweight()
        scheduleBackgroundTotalsReconcile()
    }

    func append(_ batch: [GPSPoint]) {
        guard !batch.isEmpty else { return }
        if tracksDirectory == nil {
            prepareStorage()
        }

        var knownIDs = Set(currentBatch.map(\.id)).union(Set(recentPoints.map(\.id)))

        for point in batch {
            if knownIDs.contains(point.id) { continue }
            if let last = currentBatch.last,
               abs(point.timestamp.timeIntervalSince(last.timestamp)) < 0.05,
               abs(point.latitude - last.latitude) < 1e-7,
               abs(point.longitude - last.longitude) < 1e-7 {
                continue
            }
            knownIDs.insert(point.id)

            currentBatch.append(point)
            totalPointsRecorded += 1
            currentFilePointCount = currentBatch.count
            recentPoints.append(point)
            if recentPoints.count > 40 {
                recentPoints.removeFirst(recentPoints.count - 40)
            }

            if currentBatch.count >= Self.pointsPerFile {
                rotateFile()
            } else {
                persistCurrentFile()
            }
        }
        UserDefaults.standard.set(totalPointsRecorded, forKey: PersistenceKey.totalPoints)
    }

    func clearRecentBuffer() {
        recentPoints.removeAll()
    }

    func clear() {
        clearRecentBuffer()
    }

    private func resolveStorageDirectory() {
        lastError = nil
        if let iCloudRoot = FileManager.default.url(
            forUbiquityContainerIdentifier: StorageKeys.iCloudContainer
        ) {
            let tracks = iCloudRoot
                .appendingPathComponent("Documents", isDirectory: true)
                .appendingPathComponent(StorageKeys.tracksFolderName, isDirectory: true)
            ensureDirectory(tracks)
            tracksDirectory = tracks
            isUsingiCloud = true
            storageDescription = "iCloud Drive → 精確定位 → Documents → Tracks（GPX）"
            return
        }

        let local = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(StorageKeys.tracksFolderName, isDirectory: true)
        ensureDirectory(local)
        tracksDirectory = local
        isUsingiCloud = false
        storageDescription = "本機 Documents/Tracks（GPX；等待 iCloud）"
    }

    private func scheduleiCloudRetry() {
        guard iCloudRetryAttempts < 5 else { return }
        iCloudRetryAttempts += 1
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !isUsingiCloud else { return }
            prepareStorage()
            if !isUsingiCloud {
                scheduleiCloudRetry()
            }
        }
    }

    @discardableResult
    private func resumeOpenFileIfPossible() -> Bool {
        guard let tracksDirectory else { return false }

        let defaults = UserDefaults.standard
        if let savedName = defaults.string(forKey: PersistenceKey.activeFileName) {
            let url = tracksDirectory.appendingPathComponent(savedName)
            if FileManager.default.fileExists(atPath: url.path), loadFileForResume(url) {
                return true
            }
        }

        guard let files = try? FileManager.default.contentsOfDirectory(
            at: tracksDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return false }

        let trackFiles = files.filter {
            let ext = $0.pathExtension.lowercased()
            return ext == "gpx" || ext == "json"
        }
        let sorted = trackFiles.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }

        for url in sorted {
            if loadFileForResume(url) {
                return true
            }
        }
        return false
    }

    private func loadFileForResume(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        let points: [GPSPoint]
        let createdAt: Date

        if ext == "gpx" {
            guard let data = try? Data(contentsOf: url),
                  let decoded = try? GPXCodec.decode(data: data)
            else { return false }
            points = decoded
            createdAt = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
        } else if ext == "json" {
            // Legacy geotag JSON — resume then rewrite as GPX on next persist.
            guard let data = try? Data(contentsOf: url),
                  let document = try? decoder.decode(TrackChunkFile.self, from: data)
            else { return false }
            points = document.points
            createdAt = document.createdAt
        } else {
            return false
        }

        guard points.count < Self.pointsPerFile else { return false }

        // If resuming legacy JSON, switch active file to GPX path.
        if ext == "json" {
            let gpxName = url.deletingPathExtension().lastPathComponent + ".gpx"
            let gpxURL = url.deletingLastPathComponent().appendingPathComponent(gpxName)
            currentFileURL = gpxURL
            currentFileName = gpxName
        } else {
            currentFileURL = url
            currentFileName = url.lastPathComponent
        }
        currentFileCreatedAt = createdAt
        currentBatch = points
        currentFilePointCount = points.count
        recentPoints = Array(points.suffix(40))
        UserDefaults.standard.set(currentFileName, forKey: PersistenceKey.activeFileName)
        // Do not rewrite the whole GPX on every cold start — that blocked scene-create.
        return true
    }

    /// Directory listing only — no GPX parsing.
    private func refreshFileCountsLightweight() {
        guard let tracksDirectory,
              let files = try? FileManager.default.contentsOfDirectory(
                at: tracksDirectory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
              )
        else { return }

        let trackFiles = files.filter {
            let ext = $0.pathExtension.lowercased()
            return ext == "gpx" || ext == "json"
        }
        completedFileCount = trackFiles.reduce(0) { count, url in
            url.lastPathComponent == currentFileName ? count : count + 1
        }
    }

    private func scheduleBackgroundTotalsReconcile() {
        guard let tracksDirectory else { return }
        let directory = tracksDirectory
        let activeName = currentFileName
        Task.detached(priority: .utility) {
            let totals = Self.reconcileTotalsOffMain(directory: directory, activeFileName: activeName)
            await MainActor.run {
                self.totalPointsRecorded = totals.total
                self.completedFileCount = totals.completed
                UserDefaults.standard.set(totals.total, forKey: PersistenceKey.totalPoints)
            }
        }
    }

    /// Count points without building GPSPoint arrays (regex decode was OOM / watchdog on launch).
    private nonisolated static func reconcileTotalsOffMain(
        directory: URL,
        activeFileName: String?
    ) -> (total: Int, completed: Int) {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return (0, 0) }

        var total = 0
        var completed = 0
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        for url in files {
            let ext = url.pathExtension.lowercased()
            let count: Int?
            switch ext {
            case "gpx":
                if let data = try? Data(contentsOf: url) {
                    count = GPXCodec.countTrackPoints(in: data)
                } else {
                    count = nil
                }
            case "json":
                // Prefer cheap key peek; fall back to decode only for legacy files.
                if let data = try? Data(contentsOf: url),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let pointCount = obj["pointCount"] as? Int {
                    count = pointCount
                } else if let data = try? Data(contentsOf: url),
                          let document = try? decoder.decode(TrackChunkFile.self, from: data) {
                    count = document.points.count
                } else {
                    count = nil
                }
            default:
                count = nil
            }
            guard let count else { continue }
            total += count
            if url.lastPathComponent != activeFileName {
                completed += 1
            }
        }
        return (total, completed)
    }

    private func startNewFile() {
        guard let tracksDirectory else { return }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let stamp = formatter.string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let name = "track-\(stamp)-part\(String(format: "%04d", completedFileCount + 1)).gpx"
        let url = tracksDirectory.appendingPathComponent(name)
        currentFileURL = url
        currentFileName = name
        currentFileCreatedAt = Date()
        currentBatch = []
        currentFilePointCount = 0
        UserDefaults.standard.set(name, forKey: PersistenceKey.activeFileName)
        persistCurrentFile()
    }

    private func rotateFile() {
        persistCurrentFile()
        completedFileCount += 1
        startNewFile()
    }

    private func persistCurrentFile() {
        guard let currentFileURL else { return }
        do {
            let data = GPXCodec.encodeData(
                points: currentBatch,
                name: currentFileName ?? "精確定位",
                createdAt: currentFileCreatedAt
            )
            try data.write(to: currentFileURL, options: [.atomic])
        } catch {
            lastError = "寫入失敗：\(error.localizedDescription)"
        }
    }

    private func ensureDirectory(_ url: URL) {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
}
