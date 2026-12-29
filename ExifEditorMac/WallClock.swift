import Foundation

struct WallClock: Hashable, Comparable, Codable {
    var year: Int
    var month: Int
    var day: Int
    var hour: Int
    var minute: Int
    var second: Int

    var exifString: String {
        String(format: "%04d:%02d:%02d %02d:%02d:%02d", year, month, day, hour, minute, second)
    }

    var filePrefix: String {
        String(format: "%04d%02d%02d_%02d%02d%02d", year, month, day, hour, minute, second)
    }

    var displayString: String {
        String(format: "%04d/%02d/%02d %02d:%02d:%02d", year, month, day, hour, minute, second)
    }

    static func parse(_ text: String?) -> WallClock? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let patterns = [
            #"^(\d{4}):(\d{2}):(\d{2})[ T](\d{2}):(\d{2}):(\d{2})"#,
            #"^(\d{4})-(\d{2})-(\d{2})[ T](\d{2}):(\d{2}):(\d{2})"#,
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
                  match.numberOfRanges == 7
            else { continue }
            let ns = trimmed as NSString
            let values = (1...6).compactMap { Int(ns.substring(with: match.range(at: $0))) }
            guard values.count == 6 else { continue }
            return WallClock(
                year: values[0], month: values[1], day: values[2],
                hour: values[3], minute: values[4], second: values[5]
            )
        }
        return nil
    }

    static func < (lhs: WallClock, rhs: WallClock) -> Bool {
        lhs.tuple < rhs.tuple
    }

    private var tuple: (Int, Int, Int, Int, Int, Int) {
        (year, month, day, hour, minute, second)
    }

    func dateForPicker() -> Date {
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar.date(from: components) ?? Date()
    }

    static func fromPicker(_ date: Date) -> WallClock {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return WallClock(
            year: c.year ?? 1970,
            month: c.month ?? 1,
            day: c.day ?? 1,
            hour: c.hour ?? 0,
            minute: c.minute ?? 0,
            second: c.second ?? 0
        )
    }

    func shifted(from source: TimeZoneChoice, to target: TimeZoneChoice) -> WallClock {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = source.timeZone
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second
        guard let instant = calendar.date(from: components) else { return self }
        calendar.timeZone = target.timeZone
        let shifted = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: instant)
        return WallClock(
            year: shifted.year ?? year,
            month: shifted.month ?? month,
            day: shifted.day ?? day,
            hour: shifted.hour ?? hour,
            minute: shifted.minute ?? minute,
            second: shifted.second ?? second
        )
    }
}

enum TimestampFileName {
    static let pattern = try! NSRegularExpression(pattern: #"^(\d{8})_(\d{6})_(.+)$"#)

    static func matches(_ fileName: String) -> Bool {
        let stem = (fileName as NSString).deletingPathExtension
        return pattern.firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem)) != nil
            || pattern.firstMatch(in: fileName, range: NSRange(fileName.startIndex..., in: fileName)) != nil
    }

    static func renamed(_ fileName: String, to clock: WallClock) -> String? {
        let ns = fileName as NSString
        let range = NSRange(location: 0, length: ns.length)
        guard let match = pattern.firstMatch(in: fileName, range: range), match.numberOfRanges == 4 else {
            return nil
        }
        let rest = ns.substring(with: match.range(at: 3))
        return "\(clock.filePrefix)_\(rest)"
    }
}
