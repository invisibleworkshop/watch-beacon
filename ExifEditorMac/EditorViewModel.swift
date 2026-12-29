import AppKit
import Foundation
import SwiftUI

@MainActor
final class EditorViewModel: ObservableObject {
    @Published var directory: URL?
    @Published var recursive = false
    @Published var photos: [PhotoRecord] = []
    @Published var catalog = FilterCatalog()
    @Published var filter = PhotoFilter()
    @Published var selectedIDs = Set<PhotoRecord.ID>()
    @Published var missingOffsetFallback = TimeZoneChoice.system
    @Published var targetTimeZone = TimeZoneChoice.system
    @Published var isLoading = false
    @Published var isWriting = false
    @Published var statusLine = "請選擇照片目錄"
    @Published var logText = ""
    @Published var lastError: String?
    @Published var exiftoolStatus = ""
    @Published var previewLines: [String] = []

    var matchingPhotos: [PhotoRecord] {
        photos.filter { filter.matches($0) }
    }

    var actionPhotos: [PhotoRecord] {
        let matching = matchingPhotos
        if selectedIDs.isEmpty { return matching }
        return matching.filter { selectedIDs.contains($0.id) }
    }

    func refreshExifToolStatus() {
        if let path = ExifToolClient.resolvedPath() {
            do {
                let version = try ExifToolClient.version()
                exiftoolStatus = "exiftool \(version)（\(path)）"
            } catch {
                exiftoolStatus = error.localizedDescription
            }
        } else {
            exiftoolStatus = "找不到 exiftool，請先安裝：brew install exiftool"
        }
    }

    func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "選擇目錄"
        panel.message = "選擇要讀取 JPG、NEF、XMP 的目錄"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        directory = url
        Task { await reload() }
    }

    func reload() async {
        guard let directory else { return }
        isLoading = true
        lastError = nil
        statusLine = "正在讀取 metadata…"
        let recursive = self.recursive
        do {
            let loaded = try await Task.detached(priority: .userInitiated) {
                try PhotoScanner.loadPhotos(in: directory, recursive: recursive)
            }.value
            photos = loaded
            catalog = FilterCatalog.build(from: loaded)
            pruneFilterSelections()
            if let minClock = catalog.minClock, let maxClock = catalog.maxClock {
                if filter.timeStart == nil { filter.timeStart = minClock }
                if filter.timeEnd == nil { filter.timeEnd = maxClock }
            }
            selectedIDs = selectedIDs.intersection(Set(loaded.map(\.id)))
            statusLine = "已載入 \(loaded.count) 個檔案，符合條件 \(matchingPhotos.count) 個"
        } catch {
            lastError = error.localizedDescription
            statusLine = "讀取失敗"
        }
        isLoading = false
    }

    func clearFilters() {
        filter = PhotoFilter()
        if let minClock = catalog.minClock { filter.timeStart = minClock }
        if let maxClock = catalog.maxClock { filter.timeEnd = maxClock }
        selectedIDs.removeAll()
    }

    func previewTimezoneChange() {
        let items = TimezoneWriter.preview(
            photos: actionPhotos,
            missingOffsetFallback: missingOffsetFallback,
            target: targetTimeZone
        )
        previewLines = items.map(\.summary)
        let missingTime = actionPhotos.count - items.count
        statusLine = "預覽 \(items.count) 個檔案" + (missingTime > 0 ? "，\(missingTime) 個沒有拍攝時間" : "")
        logText = previewLines.joined(separator: "\n")
        if missingTime > 0 {
            logText += "\n略過沒有拍攝牆上時間的檔案：\(missingTime) 個\n"
        }
    }

    func applyTimezoneChange() {
        let items = TimezoneWriter.preview(
            photos: actionPhotos,
            missingOffsetFallback: missingOffsetFallback,
            target: targetTimeZone
        )
        guard !items.isEmpty else {
            lastError = "沒有可寫入的檔案"
            return
        }
        isWriting = true
        lastError = nil
        logText = ""
        statusLine = "正在寫入…"
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                TimezoneWriter.apply(previews: items) { line in
                    Task { @MainActor in
                        self.logText += line + "\n"
                    }
                }
            }.value
            logText += "\n完成：更新 \(result.updated)，改名 \(result.renamed)，略過 \(result.skipped)，失敗 \(result.failed)\n"
            statusLine = "寫入完成：更新 \(result.updated)，改名 \(result.renamed)，失敗 \(result.failed)"
            isWriting = false
            await reload()
        }
    }

    private func pruneFilterSelections() {
        filter.makes = filter.makes.intersection(Set(catalog.makes))
        filter.isos = filter.isos.intersection(Set(catalog.isos))
        filter.fNumbers = filter.fNumbers.intersection(Set(catalog.fNumbers))
        filter.exposureTimes = filter.exposureTimes.intersection(Set(catalog.exposureTimes))
        filter.exposureCompensations = filter.exposureCompensations.intersection(Set(catalog.exposureCompensations))
        filter.focalLengths = filter.focalLengths.intersection(Set(catalog.focalLengths))
        filter.exposurePrograms = filter.exposurePrograms.intersection(Set(catalog.exposurePrograms))
        filter.meteringModes = filter.meteringModes.intersection(Set(catalog.meteringModes))
        filter.flashes = filter.flashes.intersection(Set(catalog.flashes))
        filter.whiteBalances = filter.whiteBalances.intersection(Set(catalog.whiteBalances))
    }
}
