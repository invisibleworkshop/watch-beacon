import Foundation
import ImageIO
import UniformTypeIdentifiers

struct FixedOffsetTZ: Hashable, Identifiable {
    let id: String
    let label: String
    let secondsFromGMT: Int

    var timeZone: TimeZone { TimeZone(secondsFromGMT: secondsFromGMT)! }

    var exifOffset: String {
        let sign = secondsFromGMT >= 0 ? "+" : "-"
        let absSec = abs(secondsFromGMT)
        let h = absSec / 3600
        let m = (absSec % 3600) / 60
        if m == 0 { return String(format: "%@%02d:00", sign, h) }
        return String(format: "%@%02d:%02d", sign, h, m)
    }

    static let common: [FixedOffsetTZ] = [
        .init(id: "0", label: "GMT+0 / UTC", secondsFromGMT: 0),
        .init(id: "7", label: "GMT+7（曼谷等）", secondsFromGMT: 7 * 3600),
        .init(id: "8", label: "GMT+8（台北／新加坡等）", secondsFromGMT: 8 * 3600),
        .init(id: "9", label: "GMT+9（東京／首爾等）", secondsFromGMT: 9 * 3600),
        .init(id: "10", label: "GMT+10", secondsFromGMT: 10 * 3600),
        .init(id: "-5", label: "GMT-5", secondsFromGMT: -5 * 3600),
        .init(id: "-7", label: "GMT-7", secondsFromGMT: -7 * 3600),
        .init(id: "-8", label: "GMT-8", secondsFromGMT: -8 * 3600),
    ]

    static func parse(_ text: String) throws -> FixedOffsetTZ {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
            .replacingOccurrences(of: "UTC", with: "GMT")
            .replacingOccurrences(of: " ", with: "")
        let pattern = #"^(?:GMT)?([+-]?)(\d{1,2})(?::?(\d{2}))?$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
              match.numberOfRanges >= 3
        else {
            throw GeotagError.message("無法解析時區：\(text)（例：GMT+8）")
        }
        let ns = raw as NSString
        let sign = ns.substring(with: match.range(at: 1)) == "-" ? -1 : 1
        let hours = Int(ns.substring(with: match.range(at: 2))) ?? 0
        let minutes = match.range(at: 3).location != NSNotFound
            ? Int(ns.substring(with: match.range(at: 3))) ?? 0
            : 0
        let seconds = sign * (hours * 3600 + minutes * 60)
        return FixedOffsetTZ(id: "custom-\(seconds)", label: "GMT\(sign >= 0 ? "+" : "")\(hours)\(minutes > 0 ? String(format: ":%02d", minutes) : "")", secondsFromGMT: seconds)
    }
}

struct TrackPointLite: Equatable, Sendable {
    var timestamp: Date
    var latitude: Double
    var longitude: Double
    var altitude: Double
    var horizontalAccuracy: Double
}

enum GeotagMatchMode: String, CaseIterable, Identifiable {
    case withinMaxDelta
    case bracketRegardlessOfDelta
    case mapPin

    var id: String { rawValue }

    var title: String {
        switch self {
        case .withinMaxDelta: return "依最大時間差插點"
        case .bracketRegardlessOfDelta: return "不論時間差，取前後兩點插點"
        case .mapPin: return "指定地圖地點"
        }
    }
}

/// EXIF wall clock plus optional camera offset (`OffsetTimeOriginal`).
struct PhotoCaptureStamp: Hashable {
    var wall: DateComponents
    var offsetSeconds: Int?

    var offsetLabel: String? {
        guard let offsetSeconds else { return nil }
        let sign = offsetSeconds >= 0 ? "+" : "-"
        let absSec = abs(offsetSeconds)
        let h = absSec / 3600
        let m = (absSec % 3600) / 60
        if m == 0 { return String(format: "GMT%@%d", sign, h) }
        return String(format: "GMT%@%d:%02d", sign, h, m)
    }
}

enum GeotagError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        if case .message(let s) = self { return s }
        return nil
    }
}

enum GeotagEngine {
    static let photoExtensions: Set<String> = ["jpg", "jpeg", "tif", "tiff", "heic", "heif"]

    static func loadTracks(from directory: URL) throws -> [TrackPointLite] {
        let files = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        let trackFiles = files.filter {
            let e = $0.pathExtension.lowercased()
            return e == "gpx" || e == "json"
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }

        guard !trackFiles.isEmpty else {
            throw GeotagError.message("在 \(directory.path) 找不到 .gpx／.json 軌跡檔")
        }

        var points: [TrackPointLite] = []
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        for url in trackFiles {
            let data = try Data(contentsOf: url)
            let gps: [GPSPoint]
            if url.pathExtension.lowercased() == "gpx" {
                gps = try GPXCodec.decode(data: data)
            } else {
                gps = try decoder.decode(TrackChunkFile.self, from: data).points
            }
            for p in gps {
                points.append(
                    TrackPointLite(
                        timestamp: p.timestamp,
                        latitude: p.latitude,
                        longitude: p.longitude,
                        altitude: p.altitude,
                        horizontalAccuracy: p.horizontalAccuracy
                    )
                )
            }
        }

        points.sort { $0.timestamp < $1.timestamp }
        var deduped: [TrackPointLite] = []
        for p in points {
            if let last = deduped.last, last.timestamp == p.timestamp {
                if p.horizontalAccuracy >= 0,
                   last.horizontalAccuracy < 0 || p.horizontalAccuracy < last.horizontalAccuracy {
                    deduped[deduped.count - 1] = p
                }
                continue
            }
            deduped.append(p)
        }
        return deduped
    }

    static func iterPhotos(in directory: URL, recursive: Bool) -> [URL] {
        var results: [URL] = []
        let keys: [URLResourceKey] = [.isRegularFileKey]
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: keys,
            options: recursive ? [.skipsHiddenFiles] : [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        ) else { return [] }

        for case let url as URL in enumerator {
            if photoExtensions.contains(url.pathExtension.lowercased()) {
                results.append(url)
            }
        }
        return results.sorted { $0.path < $1.path }
    }

    static func processPhotos(
        tracksDir: URL,
        photosDir: URL,
        maxDeltaSeconds: Int,
        recursive: Bool,
        write: Bool,
        log: (String) -> Void
    ) throws -> (matched: Int, skipped: Int, failed: Int) {
        let tracks = try loadTracks(from: tracksDir)
        let photos = iterPhotos(in: photosDir, recursive: recursive)
        return processPhotos(
            tracks: tracks,
            photos: photos,
            maxDeltaSeconds: maxDeltaSeconds,
            matchMode: .withinMaxDelta,
            write: write,
            log: log
        )
    }

    static func trackPoints(from gps: [GPSPoint]) -> [TrackPointLite] {
        var points = gps.map {
            TrackPointLite(
                timestamp: $0.timestamp,
                latitude: $0.latitude,
                longitude: $0.longitude,
                altitude: $0.altitude,
                horizontalAccuracy: $0.horizontalAccuracy
            )
        }
        points.sort { $0.timestamp < $1.timestamp }
        var deduped: [TrackPointLite] = []
        for p in points {
            if let last = deduped.last, last.timestamp == p.timestamp {
                if p.horizontalAccuracy >= 0,
                   last.horizontalAccuracy < 0 || p.horizontalAccuracy < last.horizontalAccuracy {
                    deduped[deduped.count - 1] = p
                }
                continue
            }
            deduped.append(p)
        }
        return deduped
    }

    static func processPhotos(
        tracks: [TrackPointLite],
        photos: [URL],
        maxDeltaSeconds: Int,
        matchMode: GeotagMatchMode = .withinMaxDelta,
        fixedPoint: TrackPointLite? = nil,
        fallbackTimeZone: TimeZone = .current,
        write: Bool,
        log: (String) -> Void
    ) -> (matched: Int, skipped: Int, failed: Int) {
        if matchMode == .mapPin {
            if let fixedPoint {
                log(String(format: "指定地點：%.5f, %.5f", fixedPoint.latitude, fixedPoint.longitude))
            } else {
                log("尚未指定地圖地點")
            }
        } else {
            log("已載入 \(tracks.count) 個軌跡點")
        }
        log("找到 \(photos.count) 張照片")
        log("對點方式：\(matchMode.title)")

        var matched = 0
        var skipped = 0
        var failed = 0
        let ignoreMaxDelta = matchMode == .bracketRegardlessOfDelta
        let maxDelta = ignoreMaxDelta ? TimeInterval.greatestFiniteMagnitude : TimeInterval(maxDeltaSeconds)

        for photo in photos {
            do {
                let stamp = readCaptureStamp(from: photo)
                if matchMode != .mapPin {
                    guard let stamp else {
                        log("略過（無 EXIF 時間）：\(photo.lastPathComponent)")
                        skipped += 1
                        continue
                    }
                }
                let utc = stamp.map { captureUTC(stamp: $0, fallbackTimeZone: fallbackTimeZone) } ?? Date()

                let match: (point: TrackPointLite, delta: TimeInterval)?
                if matchMode == .mapPin {
                    guard var point = fixedPoint else {
                        log("略過（尚未指定地圖地點）：\(photo.lastPathComponent)")
                        skipped += 1
                        continue
                    }
                    point.timestamp = utc
                    match = (point, 0)
                } else {
                    match = matchedPoint(in: tracks, whenUTC: utc, maxDelta: maxDelta, ignoreMaxDelta: ignoreMaxDelta)
                }

                guard let match else {
                    let stampText = stamp.map(describe) ?? photo.lastPathComponent
                    let nearestAny = nearestPoint(in: tracks, whenUTC: utc, maxDelta: .greatestFiniteMagnitude)
                    if let nearestAny {
                        log("略過（無對應 GPS）：\(photo.lastPathComponent) 照片 \(stampText)，最近軌跡 Δ\(Int(nearestAny.delta))s")
                    } else {
                        log("略過（無對應 GPS）：\(photo.lastPathComponent) 照片 \(stampText)")
                    }
                    skipped += 1
                    continue
                }

                let stampText = stamp.map(describe) ?? "無 EXIF 時間"
                if write {
                    try writeGPS(to: photo, point: match.point)
                    if matchMode == .mapPin {
                        log("已寫入 GPS \(photo.lastPathComponent)（\(stampText)，指定地點）")
                    } else {
                        log("已寫入 GPS \(photo.lastPathComponent)（\(stampText)，Δ \(Int(match.delta))s）")
                    }
                } else if matchMode == .mapPin {
                    log("預覽 \(photo.lastPathComponent) \(stampText) → \(String(format: "%.5f,%.5f", match.point.latitude, match.point.longitude)) 指定地點")
                } else {
                    log("預覽 \(photo.lastPathComponent) \(stampText) → \(String(format: "%.5f,%.5f", match.point.latitude, match.point.longitude)) Δ\(Int(match.delta))s")
                }
                matched += 1
            } catch {
                failed += 1
                log("失敗 \(photo.lastPathComponent)：\(error.localizedDescription)")
            }
        }
        return (matched, skipped, failed)
    }

    /// Write previously computed match coordinates without rematching.
    static func writeStoredMatches(
        photos: [(url: URL, point: TrackPointLite)],
        log: (String) -> Void
    ) -> (matched: Int, skipped: Int, failed: Int) {
        log("寫入已對應的照片：\(photos.count) 張")
        var matched = 0
        var skipped = 0
        var failed = 0
        for item in photos {
            do {
                try writeGPS(to: item.url, point: item.point)
                log("已寫入 GPS \(item.url.lastPathComponent)")
                matched += 1
            } catch {
                failed += 1
                log("失敗 \(item.url.lastPathComponent)：\(error.localizedDescription)")
            }
        }
        return (matched, skipped, failed)
    }

    /// Instant used to look up GPS. Prefer the photo's own EXIF offset.
    /// Photos without `OffsetTimeOriginal` use `fallbackTimeZone` (the Geotag photo timezone),
    /// not silently the Mac clock — travel shots are often geotagged after returning home.
    static func captureUTC(stamp: PhotoCaptureStamp, fallbackTimeZone: TimeZone = .current) -> Date {
        var cal = Calendar(identifier: .gregorian)
        if let offset = stamp.offsetSeconds, let tz = TimeZone(secondsFromGMT: offset) {
            cal.timeZone = tz
        } else {
            cal.timeZone = fallbackTimeZone
        }
        return cal.date(from: stamp.wall) ?? Date()
    }

    static func nearestPoint(
        in points: [TrackPointLite],
        whenUTC: Date,
        maxDelta: TimeInterval
    ) -> (point: TrackPointLite, delta: TimeInterval)? {
        guard !points.isEmpty else { return nil }
        let timestamps = points.map(\.timestamp)
        let idx = timestamps.firstIndex { $0 >= whenUTC } ?? timestamps.count
        var candidates: [TrackPointLite] = []
        if idx < points.count { candidates.append(points[idx]) }
        if idx > 0 { candidates.append(points[idx - 1]) }
        guard let best = candidates.min(by: { abs($0.timestamp.timeIntervalSince(whenUTC)) < abs($1.timestamp.timeIntervalSince(whenUTC)) }) else {
            return nil
        }
        let delta = abs(best.timestamp.timeIntervalSince(whenUTC))
        guard delta <= maxDelta else { return nil }
        return (best, delta)
    }

    /// Snap to a sample when the photo is on a point or outside the track.
    /// Between two samples, interpolate lat/lon/alt by capture-time ratio.
    /// `points` must already be sorted by timestamp.
    static func matchedPoint(
        in points: [TrackPointLite],
        whenUTC: Date,
        maxDelta: TimeInterval,
        ignoreMaxDelta: Bool = false
    ) -> (point: TrackPointLite, delta: TimeInterval)? {
        let limit = ignoreMaxDelta ? TimeInterval.greatestFiniteMagnitude : maxDelta
        guard let nearest = nearestPoint(in: points, whenUTC: whenUTC, maxDelta: limit) else {
            return nil
        }
        guard points.count >= 2 else { return nearest }

        let idx = points.firstIndex { $0.timestamp >= whenUTC } ?? points.count
        guard idx > 0, idx < points.count else { return nearest }

        let before = points[idx - 1]
        let after = points[idx]
        if before.timestamp == whenUTC || after.timestamp == whenUTC {
            return nearest
        }
        let span = after.timestamp.timeIntervalSince(before.timestamp)
        guard span > 0 else { return nearest }

        let ratio = whenUTC.timeIntervalSince(before.timestamp) / span
        var interpolated = before
        interpolated.timestamp = whenUTC
        interpolated.latitude = before.latitude + (after.latitude - before.latitude) * ratio
        interpolated.longitude = before.longitude + (after.longitude - before.longitude) * ratio
        interpolated.altitude = before.altitude + (after.altitude - before.altitude) * ratio
        return (interpolated, nearest.delta)
    }

    static func readCaptureStamp(from url: URL) -> PhotoCaptureStamp? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return nil }

        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let raw = (exif?[kCGImagePropertyExifDateTimeOriginal] as? String)
            ?? (exif?[kCGImagePropertyExifDateTimeDigitized] as? String)
            ?? (tiff?[kCGImagePropertyTIFFDateTime] as? String)
        guard let raw, let wall = parseExifDate(raw) else { return nil }
        let offsetText = (exif?[kCGImagePropertyExifOffsetTimeOriginal] as? String)
            ?? (exif?[kCGImagePropertyExifOffsetTimeDigitized] as? String)
            ?? (exif?[kCGImagePropertyExifOffsetTime] as? String)
        return PhotoCaptureStamp(wall: wall, offsetSeconds: offsetText.flatMap(parseExifOffset))
    }

    static func describe(_ stamp: PhotoCaptureStamp) -> String {
        let y = stamp.wall.year ?? 0
        let mo = stamp.wall.month ?? 0
        let d = stamp.wall.day ?? 0
        let h = stamp.wall.hour ?? 0
        let mi = stamp.wall.minute ?? 0
        let s = stamp.wall.second ?? 0
        let clock = String(format: "%04d/%d/%d %02d:%02d:%02d", y, mo, d, h, mi, s)
        if let label = stamp.offsetLabel {
            return "\(clock) \(label)"
        }
        return clock
    }

    static func parseExifOffset(_ text: String) -> Int? {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let pattern = #"^([+-])(\d{2}):?(\d{2})$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
              match.numberOfRanges >= 4
        else { return nil }
        let ns = raw as NSString
        let sign = ns.substring(with: match.range(at: 1)) == "-" ? -1 : 1
        let hours = Int(ns.substring(with: match.range(at: 2))) ?? 0
        let minutes = Int(ns.substring(with: match.range(at: 3))) ?? 0
        return sign * (hours * 3600 + minutes * 60)
    }

    private static func parseExifDate(_ text: String) -> DateComponents? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for format in ["yyyy:MM:dd HH:mm:ss", "yyyy-MM-dd HH:mm:ss"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) {
                var cal = Calendar(identifier: .gregorian)
                cal.timeZone = TimeZone(secondsFromGMT: 0)!
                return cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
            }
        }
        return nil
    }

    /// Writes GPS coordinates only. Capture time and timezone tags stay unchanged.
    /// ImageIO writes into the app temp folder first, then the original file is overwritten.
    /// Sandboxed apps cannot create sibling temp files next to user-selected photos.
    private static func writeGPS(to url: URL, point: TrackPointLite) throws {
        var gps: [CFString: Any] = [
            kCGImagePropertyGPSLatitudeRef: point.latitude >= 0 ? "N" : "S",
            kCGImagePropertyGPSLatitude: abs(point.latitude),
            kCGImagePropertyGPSLongitudeRef: point.longitude >= 0 ? "E" : "W",
            kCGImagePropertyGPSLongitude: abs(point.longitude),
            kCGImagePropertyGPSAltitudeRef: point.altitude >= 0 ? 0 : 1,
            kCGImagePropertyGPSAltitude: abs(point.altitude),
        ]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy:MM:dd"
        gps[kCGImagePropertyGPSDateStamp] = formatter.string(from: point.timestamp)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let c = cal.dateComponents([.hour, .minute, .second], from: point.timestamp)
        gps[kCGImagePropertyGPSTimeStamp] = String(
            format: "%02d:%02d:%02d",
            c.hour ?? 0,
            c.minute ?? 0,
            c.second ?? 0
        )

        let ext = url.pathExtension.isEmpty ? "jpg" : url.pathExtension
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("geotag-\(UUID().uuidString)")
            .appendingPathExtension(ext)
        defer { try? FileManager.default.removeItem(at: tmp) }

        do {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let uti = CGImageSourceGetType(source)
            else {
                throw GeotagError.message("無法讀取影像")
            }

            var props = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]) ?? [:]
            props[kCGImagePropertyGPSDictionary] = gps

            guard let dest = CGImageDestinationCreateWithURL(tmp as CFURL, uti, 1, nil) else {
                throw GeotagError.message("無法建立寫入目標")
            }
            CGImageDestinationAddImageFromSource(dest, source, 0, props as CFDictionary)
            guard CGImageDestinationFinalize(dest) else {
                throw GeotagError.message("寫入 GPS 失敗")
            }
        }

        let data = try Data(contentsOf: tmp)
        do {
            try data.write(to: url, options: [])
        } catch {
            throw GeotagError.message("無法寫回照片：\(error.localizedDescription)")
        }
    }
}
