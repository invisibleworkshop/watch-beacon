import SwiftUI

struct ContentView: View {
    @StateObject private var model = EditorViewModel()

    var body: some View {
        HSplitView {
            filterPane
                .frame(minWidth: 280, idealWidth: 320, maxWidth: 380)
            resultPane
                .frame(minWidth: 640)
        }
        .padding(12)
        .onAppear { model.refreshExifToolStatus() }
        .onChange(of: model.recursive) { _, _ in
            Task { await model.reload() }
        }
        .onChange(of: model.filter) { _, _ in
            model.statusLine = "已載入 \(model.photos.count) 個檔案，符合條件 \(model.matchingPhotos.count) 個"
        }
    }

    private var filterPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("EXIF 編輯器")
                    .font(.title2.bold())
                Text("讀取目錄中的 JPG、NEF、XMP。先用廠牌、攝影參數與拍攝牆上時間過濾，再把符合條件的檔案改到新時區。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack {
                    Button("選擇目錄") { model.chooseDirectory() }
                    Button("重新掃描") { Task { await model.reload() } }
                        .disabled(model.directory == nil || model.isLoading)
                }
                if let directory = model.directory {
                    Text(directory.path)
                        .font(.caption)
                        .textSelection(.enabled)
                }
                Toggle("包含子目錄", isOn: $model.recursive)
                    .toggleStyle(.checkbox)
                Text(model.exiftoolStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Divider()
                HStack {
                    Text("過濾器")
                        .font(.headline)
                    Spacer()
                    Button("清除過濾") { model.clearFilters() }
                        .buttonStyle(.borderless)
                }

                MultiSelectFilter(title: "廠牌", options: model.catalog.makes, selection: $model.filter.makes)

                Text("攝影參數")
                    .font(.subheadline.bold())
                MultiSelectFilter(title: "ISO", options: model.catalog.isos, selection: $model.filter.isos)
                MultiSelectFilter(title: "光圈", options: model.catalog.fNumbers, selection: $model.filter.fNumbers)
                MultiSelectFilter(title: "快門", options: model.catalog.exposureTimes, selection: $model.filter.exposureTimes)
                MultiSelectFilter(title: "曝光補償", options: model.catalog.exposureCompensations, selection: $model.filter.exposureCompensations)
                MultiSelectFilter(title: "焦距", options: model.catalog.focalLengths, selection: $model.filter.focalLengths)
                MultiSelectFilter(title: "曝光程式", options: model.catalog.exposurePrograms, selection: $model.filter.exposurePrograms)
                MultiSelectFilter(title: "測光模式", options: model.catalog.meteringModes, selection: $model.filter.meteringModes)
                MultiSelectFilter(title: "閃燈", options: model.catalog.flashes, selection: $model.filter.flashes)
                MultiSelectFilter(title: "白平衡", options: model.catalog.whiteBalances, selection: $model.filter.whiteBalances)

                TimeRangeFilter(
                    enabled: $model.filter.useTimeRange,
                    start: $model.filter.timeStart,
                    end: $model.filter.timeEnd
                )
            }
            .padding(.trailing, 8)
        }
    }

    private var resultPane: some View {
        VStack(alignment: .leading, spacing: 10) {
            timezoneBar
            Text(model.statusLine)
                .font(.caption)
                .foregroundStyle(.secondary)
            if let lastError = model.lastError {
                Text(lastError)
                    .foregroundStyle(.red)
                    .font(.caption)
            }

            Table(model.matchingPhotos, selection: $model.selectedIDs) {
                TableColumn("檔名") { photo in
                    Text(photo.fileName)
                }
                .width(min: 160, ideal: 220)
                TableColumn("格式") { photo in
                    Text(photo.kind.label)
                }
                .width(50)
                TableColumn("廠牌") { photo in
                    Text(photo.make ?? "—")
                }
                .width(min: 80, ideal: 120)
                TableColumn("型號") { photo in
                    Text(photo.model ?? "—")
                }
                .width(min: 80, ideal: 120)
                TableColumn("拍攝牆上時間") { photo in
                    Text(photo.wallClock?.displayString ?? "—")
                }
                .width(min: 140, ideal: 160)
                TableColumn("時區") { photo in
                    Text(photo.offsetOriginal?.exifOffset ?? "未標")
                }
                .width(60)
                TableColumn("ISO") { photo in
                    Text(photo.iso ?? "—")
                }
                .width(50)
                TableColumn("光圈") { photo in
                    Text(photo.fNumber ?? "—")
                }
                .width(60)
                TableColumn("快門") { photo in
                    Text(photo.exposureTime ?? "—")
                }
                .width(70)
                TableColumn("焦距") { photo in
                    Text(photo.focalLength ?? "—")
                }
                .width(70)
            }
            .frame(minHeight: 240)

            Text(model.selectedIDs.isEmpty
                 ? "未勾選列時，會處理目前清單中的全部檔案。"
                 : "已選 \(model.selectedIDs.count) 列；寫入只處理這些檔案。")
                .font(.caption)
                .foregroundStyle(.secondary)

            ScrollView {
                Text(model.logText.isEmpty ? "預覽或寫入結果會顯示在這裡。" : model.logText)
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(minHeight: 120)
        }
    }

    private var timezoneBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("拍攝時區")
                .font(.headline)
            Text("沒有 OffsetTimeOriginal 的檔案，會先用下面的來源時區解讀牆上時間。改到新時區時，會同時改 OffsetTimeOriginal 與拍攝時間。例如 08:00 GMT+8 改成 GMT+9 後會變成 09:00 GMT+9。檔名若以 yyyymmdd_hhmiss_ 開頭，也會改成新的拍攝時間。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Picker("缺少時區時視為", selection: $model.missingOffsetFallback) {
                    ForEach(TimeZoneChoice.choicesIncludingSystem()) { zone in
                        Text(zone == .system ? "\(zone.label)（系統時區）" : zone.label).tag(zone)
                    }
                }
                Picker("改成", selection: $model.targetTimeZone) {
                    ForEach(TimeZoneChoice.choicesIncludingSystem()) { zone in
                        Text(zone.label).tag(zone)
                    }
                }
            }
            HStack {
                Button("預覽") { model.previewTimezoneChange() }
                    .disabled(model.actionPhotos.isEmpty || model.isWriting)
                Button("寫入 EXIF 並視需要改檔名") { model.applyTimezoneChange() }
                    .disabled(model.actionPhotos.isEmpty || model.isWriting || model.isLoading)
                    .keyboardShortcut(.defaultAction)
                if model.isLoading || model.isWriting {
                    ProgressView()
                        .controlSize(.small)
                }
            }
        }
    }
}
