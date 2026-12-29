import Foundation

/// Encode / decode GPS tracks as GPX 1.1 track files.
public enum GPXCodec {
    public static let fileExtension = "gpx"

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// myTracks and others write `2026-07-24T22:40:24.00000Z` (fractional seconds).
    private static let isoFractionalFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    public static func encode(
        points: [GPSPoint],
        name: String = "精確定位",
        createdAt: Date = Date()
    ) -> String {
        var xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" creator="精確定位" xmlns="http://www.topografix.com/GPX/1/1">
          <metadata>
            <name>\(escape(name))</name>
            <time>\(isoFormatter.string(from: createdAt))</time>
          </metadata>
          <trk>
            <name>\(escape(name))</name>
            <trkseg>

        """
        for point in points {
            xml += "      <trkpt lat=\"\(point.latitude)\" lon=\"\(point.longitude)\">\n"
            xml += "        <ele>\(point.altitude)</ele>\n"
            xml += "        <time>\(isoFormatter.string(from: point.timestamp))</time>\n"
            if point.speed >= 0 {
                xml += "        <speed>\(point.speed)</speed>\n"
            }
            if point.course >= 0 {
                xml += "        <course>\(point.course)</course>\n"
            }
            var extensions: [String] = []
            if point.horizontalAccuracy >= 0 {
                // Non-standard but useful; ignored by most readers.
                extensions.append("<horizontalAccuracy>\(point.horizontalAccuracy)</horizontalAccuracy>")
            }
            if point.verticalAccuracy >= 0 {
                extensions.append("<verticalAccuracy>\(point.verticalAccuracy)</verticalAccuracy>")
            }
            if !extensions.isEmpty {
                xml += "        <extensions>\(extensions.joined())</extensions>\n"
            }
            xml += "      </trkpt>\n"
        }
        xml += """
            </trkseg>
          </trk>
        </gpx>

        """
        return xml
    }

    public static func encodeData(points: [GPSPoint], name: String = "精確定位", createdAt: Date = Date()) -> Data {
        Data(encode(points: points, name: name, createdAt: createdAt).utf8)
    }

    /// Fast point count without building `[GPSPoint]` (safe for launch / disk totals).
    public static func countTrackPoints(in data: Data) -> Int {
        data.withUnsafeBytes { raw -> Int in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress, raw.count >= 6 else { return 0 }
            // Match ASCII "<trkpt" / "<TRKPT" case-insensitively.
            let needle: [UInt8] = [0x3C, 0x74, 0x72, 0x6B, 0x70, 0x74] // <trkpt
            var count = 0
            var i = 0
            let n = raw.count
            while i <= n - 6 {
                var matched = true
                for j in 0..<6 {
                    let b = base[i + j]
                    let lower = (b >= 65 && b <= 90) ? b + 32 : b
                    if lower != needle[j] {
                        matched = false
                        break
                    }
                }
                if matched {
                    count += 1
                    i += 6
                } else {
                    i += 1
                }
            }
            return count
        }
    }

    public static func decode(data: Data) throws -> [GPSPoint] {
        guard let xml = String(data: data, encoding: .utf8) else {
            throw GPXError.invalidEncoding
        }
        return try decode(xml: xml)
    }

    public static func decode(xml: String) throws -> [GPSPoint] {
        let pattern = #"<trkpt\s+lat="([^"]+)"\s+lon="([^"]+)"\s*>(.*?)</trkpt>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators, .caseInsensitive]) else {
            throw GPXError.parseFailed
        }
        let ns = xml as NSString
        let matches = regex.matches(in: xml, options: [], range: NSRange(location: 0, length: ns.length))
        var points: [GPSPoint] = []
        for match in matches {
            guard match.numberOfRanges >= 4,
                  let lat = Double(ns.substring(with: match.range(at: 1))),
                  let lon = Double(ns.substring(with: match.range(at: 2)))
            else { continue }
            let body = ns.substring(with: match.range(at: 3))
            let ele = firstDouble(in: body, tag: "ele") ?? 0
            let timeText = firstTag(in: body, tag: "time")
            let timestamp = timeText.flatMap(parseGPXTime) ?? Date()
            let accuracy = firstDouble(in: body, tag: "horizontalAccuracy") ?? -1
            let verticalAccuracy = firstDouble(in: body, tag: "verticalAccuracy") ?? -1
            let speed = firstDouble(in: body, tag: "speed") ?? -1
            let course = firstDouble(in: body, tag: "course") ?? -1
            points.append(
                GPSPoint(
                    latitude: lat,
                    longitude: lon,
                    altitude: ele,
                    horizontalAccuracy: accuracy,
                    verticalAccuracy: verticalAccuracy,
                    speed: speed,
                    course: course,
                    timestamp: timestamp
                )
            )
        }
        return points.sorted { $0.timestamp < $1.timestamp }
    }

    /// Convert geotag JSON chunk ↔ GPX.
    public static func gpxData(from chunk: TrackChunkFile, name: String = "精確定位") -> Data {
        encodeData(points: chunk.points, name: name, createdAt: chunk.createdAt)
    }

    public static func trackChunk(fromGPX data: Data, createdAt: Date = Date()) throws -> TrackChunkFile {
        let points = try decode(data: data)
        return TrackChunkFile(createdAt: createdAt, points: points)
    }

    /// Accepts `...T22:40:24Z` and fractional forms like `...T22:40:24.00000Z`.
    static func parseGPXTime(_ text: String) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let date = isoFormatter.date(from: trimmed) { return date }
        if let date = isoFractionalFormatter.date(from: trimmed) { return date }
        // `.00000` (5 digits) is valid ISO-8601; normalize to millis then retry.
        let stripped = trimmed.replacingOccurrences(
            of: #"\.\d+"#,
            with: "",
            options: .regularExpression
        )
        return isoFormatter.date(from: stripped)
    }

    private static func firstTag(in body: String, tag: String) -> String? {
        let pattern = "<\(tag)>([^<]*)</\(tag)>"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: body, options: [], range: NSRange(location: 0, length: (body as NSString).length)),
              match.numberOfRanges >= 2
        else { return nil }
        return (body as NSString).substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func firstDouble(in body: String, tag: String) -> Double? {
        firstTag(in: body, tag: tag).flatMap(Double.init)
    }

    private static func escape(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}

public enum GPXError: Error {
    case invalidEncoding
    case parseFailed
}
