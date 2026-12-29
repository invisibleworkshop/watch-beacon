import Foundation

enum PhotoKind: String, Hashable {
    case jpeg
    case nef
    case xmp
    case other

    var label: String {
        switch self {
        case .jpeg: return "JPG"
        case .nef: return "NEF"
        case .xmp: return "XMP"
        case .other: return "其他"
        }
    }

    static func from(url: URL) -> PhotoKind {
        switch url.pathExtension.lowercased() {
        case "jpg", "jpeg": return .jpeg
        case "nef": return .nef
        case "xmp": return .xmp
        default: return .other
        }
    }
}

struct PhotoRecord: Identifiable, Hashable {
    var id: String { url.path }
    let url: URL
    let kind: PhotoKind
    let make: String?
    let model: String?
    let iso: String?
    let fNumber: String?
    let exposureTime: String?
    let exposureCompensation: String?
    let focalLength: String?
    let exposureProgram: String?
    let meteringMode: String?
    let flash: String?
    let whiteBalance: String?
    let wallClock: WallClock?
    let offsetOriginal: TimeZoneChoice?
    let sidecarURLs: [URL]

    var fileName: String { url.lastPathComponent }

    var makeLabel: String { make?.nilIfEmpty ?? "（無廠牌）" }
    var isoLabel: String { iso?.nilIfEmpty ?? "（無）" }
    var fNumberLabel: String { fNumber?.nilIfEmpty ?? "（無）" }
    var exposureTimeLabel: String { exposureTime?.nilIfEmpty ?? "（無）" }
    var exposureCompensationLabel: String { exposureCompensation?.nilIfEmpty ?? "（無）" }
    var focalLengthLabel: String { focalLength?.nilIfEmpty ?? "（無）" }
    var exposureProgramLabel: String { exposureProgram?.nilIfEmpty ?? "（無）" }
    var meteringModeLabel: String { meteringMode?.nilIfEmpty ?? "（無）" }
    var flashLabel: String { flash?.nilIfEmpty ?? "（無）" }
    var whiteBalanceLabel: String { whiteBalance?.nilIfEmpty ?? "（無）" }

    func resolvedSourceTimeZone(fallback: TimeZoneChoice) -> TimeZoneChoice {
        offsetOriginal ?? fallback
    }
}

struct PhotoFilter: Equatable {
    var makes: Set<String> = []
    var isos: Set<String> = []
    var fNumbers: Set<String> = []
    var exposureTimes: Set<String> = []
    var exposureCompensations: Set<String> = []
    var focalLengths: Set<String> = []
    var exposurePrograms: Set<String> = []
    var meteringModes: Set<String> = []
    var flashes: Set<String> = []
    var whiteBalances: Set<String> = []
    var useTimeRange = false
    var timeStart: WallClock?
    var timeEnd: WallClock?

    func matches(_ photo: PhotoRecord) -> Bool {
        if !makes.isEmpty, !makes.contains(photo.makeLabel) { return false }
        if !isos.isEmpty, !isos.contains(photo.isoLabel) { return false }
        if !fNumbers.isEmpty, !fNumbers.contains(photo.fNumberLabel) { return false }
        if !exposureTimes.isEmpty, !exposureTimes.contains(photo.exposureTimeLabel) { return false }
        if !exposureCompensations.isEmpty, !exposureCompensations.contains(photo.exposureCompensationLabel) { return false }
        if !focalLengths.isEmpty, !focalLengths.contains(photo.focalLengthLabel) { return false }
        if !exposurePrograms.isEmpty, !exposurePrograms.contains(photo.exposureProgramLabel) { return false }
        if !meteringModes.isEmpty, !meteringModes.contains(photo.meteringModeLabel) { return false }
        if !flashes.isEmpty, !flashes.contains(photo.flashLabel) { return false }
        if !whiteBalances.isEmpty, !whiteBalances.contains(photo.whiteBalanceLabel) { return false }
        if useTimeRange {
            guard let clock = photo.wallClock else { return false }
            if let timeStart, clock < timeStart { return false }
            if let timeEnd, clock > timeEnd { return false }
        }
        return true
    }
}

struct FilterCatalog {
    var makes: [String] = []
    var isos: [String] = []
    var fNumbers: [String] = []
    var exposureTimes: [String] = []
    var exposureCompensations: [String] = []
    var focalLengths: [String] = []
    var exposurePrograms: [String] = []
    var meteringModes: [String] = []
    var flashes: [String] = []
    var whiteBalances: [String] = []
    var minClock: WallClock?
    var maxClock: WallClock?

    static func build(from photos: [PhotoRecord]) -> FilterCatalog {
        func unique(_ values: [String]) -> [String] {
            Array(Set(values)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        }
        let clocks = photos.compactMap(\.wallClock).sorted()
        return FilterCatalog(
            makes: unique(photos.map(\.makeLabel)),
            isos: unique(photos.map(\.isoLabel)),
            fNumbers: unique(photos.map(\.fNumberLabel)),
            exposureTimes: unique(photos.map(\.exposureTimeLabel)),
            exposureCompensations: unique(photos.map(\.exposureCompensationLabel)),
            focalLengths: unique(photos.map(\.focalLengthLabel)),
            exposurePrograms: unique(photos.map(\.exposureProgramLabel)),
            meteringModes: unique(photos.map(\.meteringModeLabel)),
            flashes: unique(photos.map(\.flashLabel)),
            whiteBalances: unique(photos.map(\.whiteBalanceLabel)),
            minClock: clocks.first,
            maxClock: clocks.last
        )
    }
}

private extension String {
    var nilIfEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
