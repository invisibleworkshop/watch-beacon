import Foundation

enum GPSTimeFormat {
    private static let lock = NSLock()
    private static var formatters: [String: DateFormatter] = [:]

    static func string(for date: Date, timeZone: TimeZone) -> String {
        "\(formatter(timeZone: timeZone, format: "yyyy/M/d HH:mm:ss").string(from: date)) \(gmtLabel(for: date, timeZone: timeZone))"
    }

    static func shortTime(for date: Date, timeZone: TimeZone) -> String {
        formatter(timeZone: timeZone, format: "HH:mm:ss").string(from: date)
    }

    private static func formatter(timeZone: TimeZone, format: String) -> DateFormatter {
        let key = "\(timeZone.identifier)|\(timeZone.secondsFromGMT())|\(format)"
        lock.lock()
        defer { lock.unlock() }
        if let existing = formatters[key] {
            existing.timeZone = timeZone
            return existing
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_TW")
        formatter.timeZone = timeZone
        formatter.dateFormat = format
        formatters[key] = formatter
        return formatter
    }

    private static func gmtLabel(for date: Date, timeZone: TimeZone) -> String {
        let offset = timeZone.secondsFromGMT(for: date)
        let sign = offset >= 0 ? "+" : "-"
        let absSec = abs(offset)
        let hours = absSec / 3600
        let minutes = (absSec % 3600) / 60
        if minutes == 0 {
            return String(format: "GMT%@%d", sign, hours)
        }
        return String(format: "GMT%@%d:%02d", sign, hours, minutes)
    }
}
