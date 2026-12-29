import Foundation

enum PhotoScanner {
    static let supportedExtensions: Set<String> = ["jpg", "jpeg", "nef", "xmp"]

    static func listFiles(in directory: URL, recursive: Bool) -> [URL] {
        let keys: [URLResourceKey] = [.isRegularFileKey]
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: keys,
            options: recursive ? [.skipsHiddenFiles] : [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        ) else { return [] }

        var results: [URL] = []
        for case let url as URL in enumerator {
            if supportedExtensions.contains(url.pathExtension.lowercased()) {
                results.append(url)
            }
        }
        return results.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    static func loadPhotos(in directory: URL, recursive: Bool) throws -> [PhotoRecord] {
        let urls = listFiles(in: directory, recursive: recursive)
        let rows = try ExifToolClient.readMetadata(urls: urls)
        var byPath: [String: [String: Any]] = [:]
        for row in rows {
            if let source = row["SourceFile"] as? String {
                byPath[source] = row
            }
        }

        let urlByPath = Dictionary(uniqueKeysWithValues: urls.map { ($0.path, $0) })
        return urls.map { url in
            let row = byPath[url.path] ?? [:]
            return PhotoRecord(
                url: url,
                kind: PhotoKind.from(url: url),
                make: stringValue(row["Make"]),
                model: stringValue(row["Model"]),
                iso: stringValue(row["ISO"]),
                fNumber: formatFNumber(row["FNumber"]),
                exposureTime: formatExposureTime(row["ExposureTime"]),
                exposureCompensation: formatCompensation(row["ExposureCompensation"]),
                focalLength: formatFocalLength(row["FocalLength"]),
                exposureProgram: stringValue(row["ExposureProgram"]),
                meteringMode: stringValue(row["MeteringMode"]),
                flash: stringValue(row["Flash"]),
                whiteBalance: stringValue(row["WhiteBalance"]),
                wallClock: WallClock.parse(stringValue(row["DateTimeOriginal"]))
                    ?? WallClock.parse(stringValue(row["CreateDate"]))
                    ?? WallClock.parse(stringValue(row["ModifyDate"])),
                offsetOriginal: TimeZoneChoice.parseExifOffset(stringValue(row["OffsetTimeOriginal"]))
                    ?? TimeZoneChoice.parseExifOffset(stringValue(row["OffsetTime"]))
                    ?? TimeZoneChoice.parseExifOffset(stringValue(row["OffsetTimeDigitized"]))
                    ?? offsetFromDateTime(stringValue(row["DateTimeOriginal"]))
                    ?? offsetFromDateTime(stringValue(row["CreateDate"]))
                    ?? offsetFromDateTime(stringValue(row["ModifyDate"])),
                sidecarURLs: sidecarURLs(for: url, available: urlByPath)
            )
        }
    }

    static func sidecarURLs(for url: URL, available: [String: URL]) -> [URL] {
        guard PhotoKind.from(url: url) != .xmp else { return [] }
        let dir = url.deletingLastPathComponent()
        let wanted = Set([
            url.deletingPathExtension().lastPathComponent.lowercased() + ".xmp",
            url.lastPathComponent.lowercased() + ".xmp",
        ])
        let listed = (try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []
        var found: [URL] = []
        var seen = Set<String>()
        for candidate in listed {
            let name = candidate.lastPathComponent.lowercased()
            guard wanted.contains(name) else { continue }
            let key = candidate.standardizedFileURL.path.lowercased()
            if seen.insert(key).inserted {
                found.append(available[candidate.path] ?? candidate)
            }
        }
        return found.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func stringValue(_ any: Any?) -> String? {
        if let s = any as? String {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let n = any as? NSNumber { return n.stringValue }
        if let i = any as? Int { return String(i) }
        if let d = any as? Double { return String(d) }
        return nil
    }

    private static func formatFNumber(_ any: Any?) -> String? {
        guard let raw = stringValue(any) else { return nil }
        if raw.lowercased().hasPrefix("f/") { return raw }
        return "f/\(raw)"
    }

    private static func formatExposureTime(_ any: Any?) -> String? {
        stringValue(any)
    }

    private static func formatCompensation(_ any: Any?) -> String? {
        guard let raw = stringValue(any) else { return nil }
        if raw.hasPrefix("+") || raw.hasPrefix("-") || raw == "0" { return raw }
        if let value = Double(raw), value > 0 { return "+\(raw)" }
        return raw
    }

    private static func offsetFromDateTime(_ text: String?) -> TimeZoneChoice? {
        guard let text else { return nil }
        let pattern = #"([+-]\d{2}:?\d{2}|Z)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text)
        else { return nil }
        let token = String(text[range])
        if token == "Z" { return TimeZoneChoice(secondsFromGMT: 0) }
        return TimeZoneChoice.parseExifOffset(token)
    }

    private static func formatFocalLength(_ any: Any?) -> String? {
        guard let raw = stringValue(any) else { return nil }
        if raw.lowercased().contains("mm") { return raw }
        return "\(raw) mm"
    }
}
