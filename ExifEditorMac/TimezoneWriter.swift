import Foundation

struct TimezonePreview: Identifiable, Hashable {
    var id: String { photo.id }
    let photo: PhotoRecord
    let source: TimeZoneChoice
    let target: TimeZoneChoice
    let oldClock: WallClock
    let newClock: WallClock
    let assignedMissingOffset: Bool
    let newFileName: String?

    var summary: String {
        let offsetNote = assignedMissingOffset ? "（原檔無 OffsetTimeOriginal，以 \(source.label) 解讀）" : ""
        let renameNote = newFileName.map { "，檔名 → \($0)" } ?? ""
        return "\(photo.fileName)：\(oldClock.displayString) \(source.label) → \(newClock.displayString) \(target.label)\(offsetNote)\(renameNote)"
    }
}

enum TimezoneWriter {
    static func preview(
        photos: [PhotoRecord],
        missingOffsetFallback: TimeZoneChoice,
        target: TimeZoneChoice
    ) -> [TimezonePreview] {
        photos.compactMap { photo in
            guard let oldClock = photo.wallClock else { return nil }
            let source = photo.resolvedSourceTimeZone(fallback: missingOffsetFallback)
            let newClock = oldClock.shifted(from: source, to: target)
            return TimezonePreview(
                photo: photo,
                source: source,
                target: target,
                oldClock: oldClock,
                newClock: newClock,
                assignedMissingOffset: photo.offsetOriginal == nil,
                newFileName: TimestampFileName.renamed(photo.fileName, to: newClock)
            )
        }
    }

    static func apply(
        previews: [TimezonePreview],
        log: (String) -> Void
    ) -> (updated: Int, renamed: Int, skipped: Int, failed: Int) {
        var updated = 0
        var renamed = 0
        var skipped = 0
        var failed = 0
        var handledSidecars = Set<String>()

        let imageFirst = previews.sorted { lhs, rhs in
            if lhs.photo.kind == .xmp && rhs.photo.kind != .xmp { return false }
            if lhs.photo.kind != .xmp && rhs.photo.kind == .xmp { return true }
            return lhs.photo.fileName < rhs.photo.fileName
        }

        for item in imageFirst {
            if item.photo.kind == .xmp, handledSidecars.contains(item.photo.url.path) {
                skipped += 1
                log("略過已隨影像更新的 sidecar：\(item.photo.fileName)")
                continue
            }
            do {
                try writeOne(item, handledSidecars: &handledSidecars, log: log)
                updated += 1
                if item.newFileName != nil, item.newFileName != item.photo.fileName {
                    renamed += 1
                }
            } catch {
                failed += 1
                log("失敗 \(item.photo.fileName)：\(error.localizedDescription)")
            }
        }
        return (updated, renamed, skipped, failed)
    }

    private static func writeOne(
        _ item: TimezonePreview,
        handledSidecars: inout Set<String>,
        log: (String) -> Void
    ) throws {
        try ExifToolClient.writeTimezone(url: item.photo.url, wallClock: item.newClock, offset: item.target)

        var currentURL = item.photo.url
        var sidecarURLs = item.photo.sidecarURLs
        for sidecar in sidecarURLs {
            try ExifToolClient.writeTimezone(url: sidecar, wallClock: item.newClock, offset: item.target)
            handledSidecars.insert(sidecar.path)
        }

        if let newName = item.newFileName, newName != currentURL.lastPathComponent {
            currentURL = try rename(currentURL, to: newName)
            sidecarURLs = try sidecarURLs.map { sidecar in
                let newSidecarName = Self.renamedSidecar(
                    sidecar.lastPathComponent,
                    imageNewName: newName,
                    clock: item.newClock
                )
                let moved = try rename(sidecar, to: newSidecarName)
                handledSidecars.insert(sidecar.path)
                handledSidecars.insert(moved.path)
                return moved
            }
            log("已更新並改名 \(item.photo.fileName) → \(currentURL.lastPathComponent)")
        } else {
            log("已更新 \(item.photo.fileName)")
        }
    }

    private static func renamedSidecar(_ sidecarName: String, imageNewName: String, clock: WallClock) -> String {
        if let renamed = TimestampFileName.renamed(sidecarName, to: clock) {
            return renamed
        }
        let lower = sidecarName.lowercased()
        if lower.hasSuffix(".xmp") {
            let withoutXMP = (sidecarName as NSString).deletingPathExtension
            let sidecarExt = (withoutXMP as NSString).pathExtension.lowercased()
            if ["nef", "jpg", "jpeg"].contains(sidecarExt) {
                return imageNewName + ".xmp"
            }
            return (imageNewName as NSString).deletingPathExtension + ".xmp"
        }
        return sidecarName
    }

    private static func rename(_ url: URL, to newName: String) throws -> URL {
        let dest = url.deletingLastPathComponent().appendingPathComponent(newName)
        if dest.path == url.path { return url }
        if FileManager.default.fileExists(atPath: dest.path) {
            throw ExifToolError.failed("無法改名，目標已存在：\(newName)")
        }
        try FileManager.default.moveItem(at: url, to: dest)
        return dest
    }
}
