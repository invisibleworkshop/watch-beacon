import Foundation

struct TimeZoneChoice: Hashable, Identifiable {
    let secondsFromGMT: Int

    var id: Int { secondsFromGMT }

    var timeZone: TimeZone {
        TimeZone(secondsFromGMT: secondsFromGMT) ?? TimeZone(secondsFromGMT: 0)!
    }

    var exifOffset: String {
        let sign = secondsFromGMT >= 0 ? "+" : "-"
        let absSec = abs(secondsFromGMT)
        let hours = absSec / 3600
        let minutes = (absSec % 3600) / 60
        return String(format: "%@%02d:%02d", sign, hours, minutes)
    }

    var label: String {
        let sign = secondsFromGMT >= 0 ? "+" : "-"
        let absSec = abs(secondsFromGMT)
        let hours = absSec / 3600
        let minutes = (absSec % 3600) / 60
        if minutes == 0 {
            return "GMT\(sign)\(hours)"
        }
        return String(format: "GMT%@%d:%02d", sign, hours, minutes)
    }

    static var system: TimeZoneChoice {
        TimeZoneChoice(secondsFromGMT: TimeZone.current.secondsFromGMT())
    }

    static let common: [TimeZoneChoice] = [
        TimeZoneChoice(secondsFromGMT: 0),
        TimeZoneChoice(secondsFromGMT: 7 * 3600),
        TimeZoneChoice(secondsFromGMT: 8 * 3600),
        TimeZoneChoice(secondsFromGMT: 9 * 3600),
        TimeZoneChoice(secondsFromGMT: 10 * 3600),
        TimeZoneChoice(secondsFromGMT: -5 * 3600),
        TimeZoneChoice(secondsFromGMT: -7 * 3600),
        TimeZoneChoice(secondsFromGMT: -8 * 3600),
    ]

    static func choicesIncludingSystem() -> [TimeZoneChoice] {
        var items = common
        let system = TimeZoneChoice.system
        if !items.contains(system) {
            items.append(system)
        }
        return items.sorted { $0.secondsFromGMT < $1.secondsFromGMT }
    }

    static func parseExifOffset(_ text: String?) -> TimeZoneChoice? {
        guard var raw = text?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        raw = raw.uppercased()
            .replacingOccurrences(of: "UTC", with: "")
            .replacingOccurrences(of: "GMT", with: "")
            .replacingOccurrences(of: " ", with: "")
        let pattern = #"^([+-])(\d{1,2})(?::?(\d{2}))?(?::?\d{2})?$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
              match.numberOfRanges >= 3
        else { return nil }
        let ns = raw as NSString
        let sign = ns.substring(with: match.range(at: 1)) == "-" ? -1 : 1
        let hours = Int(ns.substring(with: match.range(at: 2))) ?? 0
        let minutes = match.range(at: 3).location != NSNotFound
            ? Int(ns.substring(with: match.range(at: 3))) ?? 0
            : 0
        guard hours <= 14, minutes <= 59 else { return nil }
        return TimeZoneChoice(secondsFromGMT: sign * (hours * 3600 + minutes * 60))
    }
}
