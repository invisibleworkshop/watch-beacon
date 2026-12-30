import Foundation

/// Durable GPX archive on Apple Watch (Application Support — not tmp).
/// Active file rotates every `CloudKitTracks.pointsPerFile` points; sealed files await CloudKit upload.
@MainActor
final class WatchTrackArchive: ObservableObject {
    static let shared = WatchTrackArchive()

    @Published private(set) var activePointCount = 0
    @Published private(set) var pendingUploadFileCount = 0
    @Published private(set) var storedFileCount = 0
    @Published var lastError: String?

    private var metas: [WatchTrackFileMeta] = []
    private var activePoints: [GPSPoint] = []
    private let folder: URL
    private let metaURL: URL

    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return e
    }()
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        folder = base.appendingPathComponent("WatchGPSBridge/Tracks", isDirectory: true)
        metaURL = folder.appendingPathComponent("manifest.json")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        loadManifest()
        ensureActiveFile()
        refreshPublished()
    }

    /// Import leftover WC queue points into the durable archive once.
    func ingestLegacyPendingPoints(_ points: [GPSPoint]) {
        guard !points.isEmpty else { return }
        append(points)
    }

    func append(_ batch: [GPSPoint]) {
        guard !batch.isEmpty else { return }
        ensureActiveFile()
        for point in batch {
            if let last = activePoints.last,
               abs(point.timestamp.timeIntervalSince(last.timestamp)) < 0.05,
               abs(point.latitude - last.latitude) < 1e-7,
               abs(point.longitude - last.longitude) < 1e-7 {
                continue
            }
            activePoints.append(point)
            if activePoints.count >= CloudKitTracks.pointsPerFile {
                sealActiveFile()
            }
        }
        persistActiveFile()
        updateActiveMetaPointCount()
        saveManifest()
        refreshPublished()
    }

    /// Seal the in-progress file so it can upload (e.g. on stop). Keeps data; does not delete.
    func sealActiveIfHasPoints() {
        guard !activePoints.isEmpty else { return }
        sealActiveFile()
        refreshPublished()
    }

    /// Sealed (inactive) files that still need CloudKit upload.
    func filesPendingUpload() -> [(url: URL, meta: WatchTrackFileMeta)] {
        metas
            .filter { !$0.isActive && !$0.isUploaded }
            .compactMap { meta in
                let url = folder.appendingPathComponent(meta.fileName)
                guard FileManager.default.fileExists(atPath: url.path) else { return nil }
                return (url, meta)
            }
    }

    /// Real point count in sealed files not yet uploaded (not `files × 1000`).
    var pendingUploadPointCount: Int {
        filesPendingUpload().reduce(0) { $0 + max($1.meta.pointCount, 0) }
    }

    /// Uploaded to CloudKit, still on watch until phone confirms checksum.
    var uploadedAwaitingPhoneConfirm: [(fileName: String, pointCount: Int)] {
        metas
            .filter { !$0.isActive && $0.isUploaded && !$0.isPhoneConfirmed }
            .map { ($0.fileName, max($0.pointCount, 0)) }
    }

    var uploadedAwaitingPhoneConfirmPointCount: Int {
        uploadedAwaitingPhoneConfirm.reduce(0) { $0 + $1.pointCount }
    }

    func markUploaded(
        fileName: String,
        recordName: String,
        checksumSHA256: String,
        at date: Date = Date()
    ) {
        guard let idx = metas.firstIndex(where: { $0.fileName == fileName }) else { return }
        metas[idx].cloudKitRecordName = recordName
        metas[idx].checksumSHA256 = checksumSHA256
        metas[idx].uploadedAt = date
        saveManifest()
        refreshPublished()
    }

    /// Phone verified CloudKit + checksum — safe to remove local copies (active file never deleted).
    @discardableResult
    func deleteFilesConfirmedByPhone(_ fileNames: [String], at date: Date = Date()) -> Int {
        let allowed = Set(fileNames)
        guard !allowed.isEmpty else { return 0 }
        var deleted = 0
        var kept: [WatchTrackFileMeta] = []
        for meta in metas {
            if meta.isActive || !allowed.contains(meta.fileName) {
                kept.append(meta)
                continue
            }
            // Only delete if we believe it was uploaded (avoid wiping never-synced files).
            guard meta.isUploaded else {
                kept.append(meta)
                continue
            }
            let url = folder.appendingPathComponent(meta.fileName)
            try? FileManager.default.removeItem(at: url)
            deleted += 1
        }
        if deleted > 0 {
            metas = kept
            saveManifest()
            refreshPublished()
        }
        return deleted
    }

    private func ensureActiveFile() {
        if let active = metas.first(where: \.isActive) {
            if activePoints.isEmpty {
                let url = folder.appendingPathComponent(active.fileName)
                if let data = try? Data(contentsOf: url),
                   let points = try? GPXCodec.decode(data: data) {
                    activePoints = points
                }
            }
            return
        }
        startNewActiveFile()
    }

    private func startNewActiveFile() {
        let name = uniqueTrackFileName()
        let meta = WatchTrackFileMeta(fileName: name, createdAt: Date(), pointCount: 0, isActive: true)
        metas.append(meta)
        activePoints = []
        persistActiveFile()
        saveManifest()
    }

    /// Second-resolution stamps collide when two files start in the same UTC second
    /// (legacy queue ingest, seal +「立刻傳送」, or relaunch). A suffix keeps GPX paths unique
    /// so a new active file cannot overwrite a just-sealed track.
    private func uniqueTrackFileName(at date: Date = Date()) -> String {
        let stamp = ISO8601DateFormatter().string(from: date).replacingOccurrences(of: ":", with: "-")
        for _ in 0..<8 {
            let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased()
            let name = "watch-\(stamp)-\(suffix).gpx"
            let url = folder.appendingPathComponent(name)
            if !metas.contains(where: { $0.fileName == name }),
               !FileManager.default.fileExists(atPath: url.path) {
                return name
            }
        }
        return "watch-\(stamp)-\(UUID().uuidString.lowercased()).gpx"
    }

    private func sealActiveFile() {
        guard let idx = metas.firstIndex(where: \.isActive) else { return }
        persistActiveFile()
        metas[idx].pointCount = activePoints.count
        metas[idx].isActive = false
        activePoints = []
        startNewActiveFile()
    }

    private func updateActiveMetaPointCount() {
        guard let idx = metas.firstIndex(where: \.isActive) else { return }
        metas[idx].pointCount = activePoints.count
    }

    private func persistActiveFile() {
        guard let meta = metas.first(where: \.isActive) else { return }
        let url = folder.appendingPathComponent(meta.fileName)
        let data = GPXCodec.encodeData(points: activePoints, name: meta.fileName, createdAt: meta.createdAt)
        let tmp = url.appendingPathExtension("tmp")
        do {
            try data.write(to: tmp, options: .atomic)
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
            lastError = nil
        } catch {
            try? data.write(to: url, options: .atomic)
            lastError = "手錶寫檔失敗：\(error.localizedDescription)"
        }
    }

    private func loadManifest() {
        guard let data = try? Data(contentsOf: metaURL),
              let decoded = try? decoder.decode([WatchTrackFileMeta].self, from: data)
        else {
            metas = []
            return
        }
        metas = decoded
    }

    private func saveManifest() {
        do {
            let data = try encoder.encode(metas)
            let tmp = metaURL.appendingPathExtension("tmp")
            try data.write(to: tmp, options: .atomic)
            _ = try FileManager.default.replaceItemAt(metaURL, withItemAt: tmp)
        } catch {
            try? encoder.encode(metas).write(to: metaURL, options: .atomic)
        }
    }

    private func refreshPublished() {
        activePointCount = activePoints.count
        pendingUploadFileCount = metas.filter { !$0.isActive && !$0.isUploaded }.count
        storedFileCount = metas.count
    }
}
