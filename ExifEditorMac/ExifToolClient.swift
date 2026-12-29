import Foundation

enum ExifToolError: LocalizedError {
    case notFound
    case failed(String)
    case invalidJSON

    var errorDescription: String? {
        switch self {
        case .notFound:
            return "找不到 exiftool。請安裝：brew install exiftool"
        case .failed(let message):
            return message
        case .invalidJSON:
            return "exiftool 回傳的 JSON 無法解析"
        }
    }
}

enum ExifToolClient {
    static let candidatePaths = [
        "/opt/homebrew/bin/exiftool",
        "/usr/local/bin/exiftool",
        "/usr/bin/exiftool",
    ]

    static func resolvedPath() -> String? {
        candidatePaths.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func version() throws -> String {
        try run(arguments: ["-ver"]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func readMetadata(urls: [URL]) throws -> [[String: Any]] {
        guard !urls.isEmpty else { return [] }
        var rows: [[String: Any]] = []
        let chunkSize = 60
        var index = 0
        while index < urls.count {
            let end = min(index + chunkSize, urls.count)
            let chunk = Array(urls[index..<end])
            var arguments = [
                "-json",
                "-q",
                "-q",
                "-charset", "utf8",
                "-Make",
                "-Model",
                "-ISO",
                "-FNumber",
                "-ExposureTime",
                "-ExposureCompensation",
                "-FocalLength",
                "-ExposureProgram",
                "-MeteringMode",
                "-Flash",
                "-WhiteBalance",
                "-DateTimeOriginal",
                "-CreateDate",
                "-ModifyDate",
                "-OffsetTimeOriginal",
                "-OffsetTimeDigitized",
                "-OffsetTime",
            ]
            arguments.append(contentsOf: chunk.map(\.path))
            let output = try run(arguments: arguments)
            guard let data = output.data(using: .utf8),
                  let json = try JSONSerialization.jsonObject(with: data) as? [[String: Any]]
            else {
                throw ExifToolError.invalidJSON
            }
            rows.append(contentsOf: json)
            index = end
        }
        return rows
    }

    static func writeTimezone(url: URL, wallClock: WallClock, offset: TimeZoneChoice) throws {
        let dateTime = wallClock.exifString
        let offsetText = offset.exifOffset
        let xmpDateTime = dateTime + offsetText
        _ = try run(arguments: [
            "-overwrite_original",
            "-charset", "utf8",
            "-AllDates=\(dateTime)",
            "-OffsetTime=\(offsetText)",
            "-OffsetTimeOriginal=\(offsetText)",
            "-OffsetTimeDigitized=\(offsetText)",
            "-XMP:DateTimeOriginal=\(xmpDateTime)",
            "-XMP:CreateDate=\(xmpDateTime)",
            "-XMP:ModifyDate=\(xmpDateTime)",
            url.path,
        ])
    }

    @discardableResult
    static func run(arguments: [String]) throws -> String {
        guard let path = resolvedPath() else { throw ExifToolError.notFound }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        let outData = stdout.fileHandleForReading.readDataToEndOfFile()
        let errData = stderr.fileHandleForReading.readDataToEndOfFile()
        let outText = String(data: outData, encoding: .utf8) ?? ""
        let errText = String(data: errData, encoding: .utf8) ?? ""
        if process.terminationStatus != 0 {
            let message = errText.trimmingCharacters(in: .whitespacesAndNewlines)
            throw ExifToolError.failed(message.isEmpty ? "exiftool 結束代碼 \(process.terminationStatus)" : message)
        }
        return outText
    }
}
