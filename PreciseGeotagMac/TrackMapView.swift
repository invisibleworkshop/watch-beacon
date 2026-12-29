import AppKit
import CoreLocation
import SwiftUI
import UniformTypeIdentifiers

struct TrackMapView: View {
    @EnvironmentObject private var indexStore: WaypointIndexStore
    @StateObject private var placeSearch = MapPlaceSearch()
    @State private var photoItems: [MapPhotoItem] = []
    @State private var photoSelection = Set<MapPhotoItem.ID>()
    @State private var photoSelectionAnchor: MapPhotoItem.ID?
    @State private var overlays: [MapTrackOverlay] = []
    @State private var annotations: [MapPhotoAnnotation] = []
    @State private var gpsRows: [MapGPSRow] = []
    @State private var matchTrack: [TrackPointLite] = []
    @State private var gpsSelection: MapGPSRow.ID?
    @State private var photoFocusHighlight: MapHighlightPoint?
    /// Empty = follow Mac system time zone.
    @State private var gpsTimeZoneChoice = ""
    /// Used when a photo has DateTimeOriginal but no OffsetTimeOriginal.
    @State private var photoTimeZoneChoice = ""
    @State private var fitToken = 0
    @State private var searchFocus: MapSearchFocus?
    @State private var mapStyle: MapDisplayStyle = .standard
    @State private var previewPhotoID: MapPhotoItem.ID?
    @State private var previewImage: NSImage?
    @State private var photoDateFilterOn = false
    @State private var photoDateFilter = Date()
    @State private var gpsRangeStart = Date()
    @State private var gpsRangeEnd = Date()
    @State private var gpsSelectedDays: Set<Date> = []
    @State private var gpsDayAnchor: Date?
    @State private var gpsWaypointDays: [Date] = []
    @State private var gpsStatsIDs: Set<MapGPSRow.ID> = []
    @State private var gpsStatsAnchor: MapGPSRow.ID?
    @State private var waypointStats: WaypointTrackStats?
    @State private var isCalculatingStats = false
    @State private var gpsJumpTime = Date()
    @State private var gpsJumpScrollToken = 0
    @State private var photoMatchFilter: PhotoMatchFilter = .all
    @State private var photoGPSFilter: PhotoGPSFilter = .all
    @State private var isLoading = false
    @State private var statusLine = ""
    @State private var lastError: String?

    @State private var maxDelta = "300"
    @State private var matchMode: GeotagMatchMode = .withinMaxDelta
    @State private var pinnedLocation: MapPinnedLocation?
    @State private var didMapPhotos = false
    @State private var logText = ""
    @State private var isGeotagging = false
    @State private var photoAccessURLs: [URL] = []
    @State private var matchTrackRevision = -1
    @State private var gpsRangeCustomized = false

    private let palette: [NSColor] = [
        .systemBlue, .systemRed, .systemGreen, .systemPurple,
        .systemTeal, .systemIndigo, .systemPink, .systemBrown
    ]

    var body: some View {
        HSplitView {
            GeometryReader { proxy in
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("照片與地圖")
                            .font(.title2.bold())
                        Text("這一頁使用已建立本機索引的 GPS Waypoint。按「開始 Geotag」才會對點；按「寫入 Geotag」只寫入已對點的結果。軌跡清單與狀態在「軌跡」頁。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        photoToolbar
                        photoSection
                        HStack(alignment: .top, spacing: 10) {
                            geotagSection
                                .frame(maxWidth: .infinity, alignment: .topLeading)
                            photoPreviewSection
                                .frame(minWidth: 220, idealWidth: 260, maxWidth: 320)
                        }
                        statusFooter
                    }
                    .padding(.trailing, 8)
                    .frame(width: max(proxy.size.width, 0), alignment: .topLeading)
                }
            }
            .frame(minWidth: 760, idealWidth: 800)

            VSplitView {
                mapPane
                    .frame(minWidth: 320, minHeight: 240)
                gpsPointSection
                    .frame(minHeight: 220)
            }
        }
        .task { await reloadIndexedWaypoints() }
        .onChange(of: indexStore.revision) { _, _ in
            Task { await reloadIndexedWaypoints() }
        }
        .onChange(of: photoSelection) { oldSelection, newSelection in
            refreshPhotoAnnotations()
            updatePreviewPhoto(from: oldSelection, to: newSelection)
            if newSelection.count == 1, let photoID = newSelection.first {
                focusPhotoMatch(photoID)
            } else {
                photoFocusHighlight = nil
            }
        }
        .onChange(of: previewPhotoID) { _, _ in
            loadPreviewImage()
        }
        .onChange(of: photoItems) { oldItems, newItems in
            let oldIDs = Set(oldItems.map(\.id))
            let newIDs = Set(newItems.map(\.id))
            if oldIDs != newIDs {
                photoSelection = newIDs
            }
        }
        .onChange(of: photoDateFilterOn) { _, _ in applyPhotoFilters() }
        .onChange(of: photoDateFilter) { _, _ in applyPhotoFilters() }
        .onChange(of: photoMatchFilter) { _, _ in applyPhotoFilters() }
        .onChange(of: photoGPSFilter) { _, _ in applyPhotoFilters() }
        .onChange(of: gpsTimeZoneChoice) { _, _ in
            applyPhotoFilters()
            applyGPSFilters()
            Task { await reloadIndexedWaypoints() }
        }
        .onChange(of: photoTimeZoneChoice) { _, _ in
            applyPhotoFilters()
            if didMapPhotos {
                rematchPhotosToTracks(only: Set(photoItems.map(\.id)))
            }
        }
        .onChange(of: gpsRangeStart) { oldValue, newValue in
            guard !gpsCalendar.isDate(oldValue, inSameDayAs: newValue) else { return }
            if !gpsRangeMatchesDefault() {
                gpsRangeCustomized = true
            }
            gpsSelectedDays = gpsSelectedDays.filter { gpsRangeContains($0) }
            Task { await reloadIndexedWaypoints() }
        }
        .onChange(of: gpsRangeEnd) { oldValue, newValue in
            guard !gpsCalendar.isDate(oldValue, inSameDayAs: newValue) else { return }
            if !gpsRangeMatchesDefault() {
                gpsRangeCustomized = true
            }
            gpsSelectedDays = gpsSelectedDays.filter { gpsRangeContains($0) }
            Task { await reloadIndexedWaypoints() }
        }
        .onChange(of: gpsSelectedDays) { _, _ in
            Task { await reloadIndexedWaypoints() }
        }
        .onChange(of: gpsRows) { _, _ in applyGPSFilters() }
        .onChange(of: indexStore.waypointCount) { _, _ in
            clearPhotoMatches()
        }
    }

    private var mapPane: some View {
        ZStack(alignment: .topLeading) {
            AppleMapView(
                tracks: overlays,
                photos: annotations,
                highlight: selectedHighlight,
                fitToken: fitToken,
                style: mapStyle,
                onSelectTrackPoint: { rowID in
                    photoFocusHighlight = nil
                    gpsSelection = rowID
                    if matchMode == .mapPin {
                        assignPinFromGPSRow(rowID)
                    }
                },
                onSelectPhoto: { photoID in
                    photoSelection = [photoID]
                    focusPhotoMatch(photoID)
                },
                pickLocationOnClick: matchMode == .mapPin,
                onPickLocation: { coordinate in
                    setPinnedLocation(
                        latitude: coordinate.latitude,
                        longitude: coordinate.longitude,
                        altitude: 0,
                        sourceRowID: nil
                    )
                },
                searchFocus: searchFocus,
                onRegionChange: { region in
                    placeSearch.region = region
                }
            )
            if matchMode == .mapPin {
                Text(pinnedLocation == nil ? "點地圖指定地點" : "已指定地點")
                    .font(.caption)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                    .padding(.top, 48)
                    .padding(.leading, 10)
            }
            Picker("地圖樣式", selection: $mapStyle) {
                ForEach(MapDisplayStyle.allCases) { style in
                    Text(style.title).tag(style)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 168)
            .padding(8)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            .padding(10)

            mapSearchBox
                .padding(10)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var mapSearchBox: some View {
        VStack(alignment: .trailing, spacing: 6) {
            HStack(spacing: 6) {
                TextField("搜尋地點", text: Binding(
                    get: { placeSearch.query },
                    set: { placeSearch.updateQuery($0) }
                ))
                .textFieldStyle(.roundedBorder)
                .frame(width: 200)
                .onSubmit {
                    Task { await moveMapToSearchResult(await placeSearch.submitQuery()) }
                }
                Button(placeSearch.isSearching ? "搜尋中…" : "搜尋") {
                    Task { await moveMapToSearchResult(await placeSearch.submitQuery()) }
                }
                .disabled(placeSearch.isSearching || placeSearch.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let error = placeSearch.lastError {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .frame(width: 268, alignment: .leading)
            }
            if !placeSearch.suggestions.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(placeSearch.suggestions.prefix(6)) { suggestion in
                        Button {
                            Task { await moveMapToSearchResult(await placeSearch.choose(suggestion)) }
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(suggestion.title)
                                    .font(.caption)
                                    .foregroundStyle(.primary)
                                if !suggestion.subtitle.isEmpty {
                                    Text(suggestion.subtitle)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .frame(width: 268)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
    }

    private func moveMapToSearchResult(_ focus: MapSearchFocus?) async {
        guard var focus else { return }
        focus.token = (searchFocus?.token ?? 0) + 1
        searchFocus = focus
    }

    private var gpsPointSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("GPS 地點")
                    .font(.headline)
                if !gpsRows.isEmpty {
                    Text("顯示 \(gpsRows.count)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text("區間")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                gpsRangeDatePicker(selection: $gpsRangeStart)
                Text("至")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                gpsRangeDatePicker(selection: $gpsRangeEnd)
                Text("時區")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("", selection: $gpsTimeZoneChoice) {
                    Text(systemTimeZoneLabel).tag("")
                    ForEach(FixedOffsetTZ.common) { tz in
                        Text(tz.label).tag("offset:\(tz.secondsFromGMT)")
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 220)
            }
            HSplitView {
                gpsDateList
                    .frame(minWidth: 128, idealWidth: 148, maxWidth: 180)
                gpsWaypointList
            }
        }
        .padding(.top, 6)
    }

    private func gpsRangeDatePicker(selection: Binding<Date>) -> some View {
        DatePicker(
            "",
            selection: selection,
            displayedComponents: .date
        )
        .labelsHidden()
        .controlSize(.small)
        .environment(\.timeZone, gpsDisplayTimeZone)
        .environment(\.calendar, gpsCalendar)
        .environment(\.locale, Locale(identifier: "zh_TW"))
    }

    private var gpsDateList: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("日期")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(gpsSelectedDays.isEmpty ? "未選日期：列出區間全部" : "Shift 可選連續日期")
                .font(.caption2)
                .foregroundStyle(.secondary)
            if gpsWaypointDays.isEmpty {
                Text("區間內沒有 Waypoint 日期。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(gpsWaypointDays, id: \.self) { day in
                            Text(gpsDayText(day))
                                .font(.caption)
                                .padding(.vertical, 3)
                                .padding(.horizontal, 6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(gpsDayIsSelected(day) ? Color.accentColor.opacity(0.18) : Color.clear)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    handleGPSDayClick(day)
                                }
                        }
                    }
                }
            }
        }
    }

    private var gpsWaypointList: some View {
        VStack(alignment: .leading, spacing: 4) {
            gpsJumpBar
            gpsColumnHeader
            if gpsRows.isEmpty {
                Text(indexStore.waypointCount == 0
                     ? "請先到「軌跡」頁建立本機索引。完成後，這裡會列出已索引的 GPS Waypoint。"
                     : (gpsSelectedDays.isEmpty
                        ? "目前區間沒有已索引的 GPS Waypoint。可改日期區間後再查看。"
                        : "目前日期沒有已索引的 GPS Waypoint。可改選其他日期，或取消選取以列出區間內全部。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(gpsRows) { row in
                                HStack(spacing: 8) {
                                    Text(GPSTimeFormat.string(for: row.timestamp, timeZone: gpsDisplayTimeZone))
                                        .font(.caption)
                                        .frame(width: 280, alignment: .leading)
                                    Text(String(format: "%.6f", row.latitude))
                                        .font(.system(.caption, design: .monospaced))
                                        .frame(width: 88, alignment: .trailing)
                                    Text(String(format: "%.6f", row.longitude))
                                        .font(.system(.caption, design: .monospaced))
                                        .frame(width: 88, alignment: .trailing)
                                    Text(String(format: "%.1f", row.altitude))
                                        .font(.system(.caption, design: .monospaced))
                                        .frame(width: 52, alignment: .trailing)
                                }
                                .padding(.vertical, 3)
                                .padding(.horizontal, 8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(gpsRowBackground(row.id))
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    handleGPSRowClick(row.id)
                                }
                                .id(row.id)
                            }
                        }
                    }
                    .onChange(of: gpsSelection) { _, newID in
                        guard let newID else { return }
                        withAnimation {
                            proxy.scrollTo(newID, anchor: .center)
                        }
                    }
                    .onChange(of: gpsJumpScrollToken) { _, _ in
                        guard let gpsSelection else { return }
                        withAnimation {
                            proxy.scrollTo(gpsSelection, anchor: .center)
                        }
                    }
                }
            }
            waypointStatsSection
        }
    }

    private var waypointStatsSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let stats = waypointStats {
                Text("點數 \(stats.pointCount)・開始 \(GPSTimeFormat.string(for: stats.start, timeZone: gpsDisplayTimeZone))・結束 \(GPSTimeFormat.string(for: stats.end, timeZone: gpsDisplayTimeZone))")
                    .font(.caption)
                Text("經過時間 \(stats.elapsedText)・最高 \(String(format: "%.1f", stats.maxAltitude)) m・最低 \(String(format: "%.1f", stats.minAltitude)) m")
                    .font(.caption)
                Text("最大爬升 \(String(format: "%.1f", stats.maxClimb)) m・總爬升 \(String(format: "%.1f", stats.totalAscent)) m・總下降 \(String(format: "%.1f", stats.totalDescent)) m")
                    .font(.caption)
            } else {
                Text(gpsStatsIDs.count >= 2 ? "Shift 已選連續 Waypoint。按「計算」顯示統計。" : "按「計算」顯示目前列出 Waypoint 的統計。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Button(isCalculatingStats ? "計算中…" : "計算") {
                calculateWaypointStats()
            }
            .disabled(gpsRows.isEmpty || isCalculatingStats)
        }
        .padding(.top, 4)
    }

    private var gpsJumpBar: some View {
        HStack(spacing: 8) {
            Text("跳到時分")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            DatePicker(
                "",
                selection: $gpsJumpTime,
                displayedComponents: .hourAndMinute
            )
            .labelsHidden()
            .controlSize(.small)
            .environment(\.timeZone, gpsDisplayTimeZone)
            .environment(\.calendar, gpsCalendar)
            .environment(\.locale, Locale(identifier: "zh_TW"))
            Button("跳到") {
                jumpToSelectedHourMinute()
            }
            .disabled(gpsRows.isEmpty)
            Text("先選日期，再跳到當天最接近的 Waypoint。")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
    }

    private var gpsColumnHeader: some View {
        HStack(spacing: 8) {
            Text("時間")
                .frame(width: 280, alignment: .leading)
            Text("緯度").frame(width: 88, alignment: .trailing)
            Text("經度").frame(width: 88, alignment: .trailing)
            Text("高度").frame(width: 52, alignment: .trailing)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
    }

    private var gpsListSelection: Binding<MapGPSRow.ID?> {
        Binding(
            get: { gpsSelection },
            set: { newValue in
                photoFocusHighlight = nil
                gpsSelection = newValue
                if matchMode == .mapPin, let newValue {
                    assignPinFromGPSRow(newValue)
                }
            }
        )
    }

    private var selectedHighlight: MapHighlightPoint? {
        if let photoFocusHighlight { return photoFocusHighlight }
        if matchMode == .mapPin, let pin = pinnedLocation {
            return MapHighlightPoint(
                id: "map-pin",
                title: String(format: "指定地點 %.5f, %.5f", pin.latitude, pin.longitude),
                coordinate: CLLocationCoordinate2D(latitude: pin.latitude, longitude: pin.longitude)
            )
        }
        guard let gpsSelection,
              let row = gpsRows.first(where: { $0.id == gpsSelection })
        else { return nil }
        return MapHighlightPoint(
            id: row.id,
            title: GPSTimeFormat.shortTime(for: row.timestamp, timeZone: gpsDisplayTimeZone),
            coordinate: CLLocationCoordinate2D(latitude: row.latitude, longitude: row.longitude)
        )
    }

    private var photoToolbar: some View {
        HStack {
            Button("選擇照片…") { pickPhotos() }
            Button("對準地圖") { fitToken += 1 }
            Spacer()
            if isLoading || indexStore.isIndexing {
                ProgressView().controlSize(.small)
            }
            Text(indexStore.waypointCount == 0 ? "尚未建立 Waypoint 索引" : "已索引 \(indexStore.waypointCount) 點")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var photoSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("照片")
                    .font(.headline)
                if !photoItems.isEmpty {
                    Text("顯示 \(filteredPhotoItems.count)／\(photoItems.count)・已選 \(selectedPhotos.count)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("清除過濾") { clearPhotoFilters() }
                    .disabled(!hasPhotoFilters)
                Button("清空照片清單") { clearPhotoList() }
                    .disabled(filteredPhotoItems.isEmpty)
            }
            if photoItems.isEmpty {
                Text("尚未選擇照片。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                photoTable
            }
        }
    }

    private var photoTable: some View {
        VStack(alignment: .leading, spacing: 0) {
            photoTableHeader
            if filteredPhotoItems.isEmpty {
                Text("目前過濾條件沒有符合的照片。清除過濾後可繼續處理其餘照片。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(filteredPhotoItems) { item in
                            photoRow(item)
                        }
                    }
                }
                .frame(height: 240)
                .background(PhotoSelectAllKeyView(onSelectAll: selectAllVisiblePhotos))
            }
        }
        .frame(minHeight: 240)
        .background(Color(nsColor: .textBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private func photoRow(_ item: MapPhotoItem) -> some View {
        HStack(spacing: 8) {
            Text(item.fileName)
                .font(.system(.caption, design: .monospaced))
                .lineLimit(1)
                .frame(minWidth: 120, maxWidth: .infinity, alignment: .leading)
            Group {
                if let stamp = item.captureStamp {
                    Text(photoTimeText(stamp))
                        .font(.caption2)
                } else {
                    Text("無 EXIF 時間")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 280, alignment: .leading)
            photoMatchText(item)
                .frame(width: 200, alignment: .leading)
            Group {
                if let lat = item.latitude, let lon = item.longitude {
                    Text(String(format: "%.5f, %.5f", lat, lon))
                        .font(.system(.caption2, design: .monospaced))
                } else {
                    Text("無")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 140, alignment: .leading)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(photoSelection.contains(item.id) ? Color.accentColor.opacity(0.18) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            handlePhotoClick(item.id)
        }
    }

    @ViewBuilder
    private func photoMatchText(_ item: MapPhotoItem) -> some View {
        if let lat = item.matchedLatitude, let lon = item.matchedLongitude {
            if item.matchUsedMapPin {
                Text(String(format: "指定地點  %.5f, %.5f", lat, lon))
                    .font(.system(.caption2, design: .monospaced))
            } else if let delta = item.matchDelta {
                Text(String(format: "Δ%ds  %.5f, %.5f", Int(delta), lat, lon))
                    .font(.system(.caption2, design: .monospaced))
            }
        } else if !item.matchAttempted {
            Text("尚未對點")
                .foregroundStyle(.secondary)
        } else if matchMode == .mapPin, pinnedLocation == nil {
            Text("先指定地點")
                .foregroundStyle(.secondary)
        } else if matchMode == .mapPin {
            Text("無對應")
                .foregroundStyle(.orange)
        } else if indexStore.waypointCount == 0 {
            Text("先建立索引")
                .foregroundStyle(.secondary)
        } else {
            Text("無對應")
                .foregroundStyle(.orange)
        }
    }

    private var photoTableHeader: some View {
        HStack(spacing: 8) {
            Text("檔名")
                .frame(minWidth: 120, maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 4) {
                Text("拍攝時間")
                Toggle("依日期", isOn: $photoDateFilterOn)
                    .toggleStyle(.checkbox)
                    .font(.caption2)
                DatePicker(
                    "",
                    selection: $photoDateFilter,
                    displayedComponents: .date
                )
                .labelsHidden()
                .disabled(!photoDateFilterOn)
                .controlSize(.small)
                .environment(\.timeZone, gpsDisplayTimeZone)
                .environment(\.calendar, gpsCalendar)
                .environment(\.locale, Locale(identifier: "zh_TW"))
            }
            .frame(width: 280, alignment: .leading)
            HStack(spacing: 4) {
                Text("對應軌跡")
                Picker("對應軌跡", selection: $photoMatchFilter) {
                    ForEach(PhotoMatchFilter.allCases) { filter in
                        Text(filter.title).tag(filter)
                    }
                }
                .labelsHidden()
                .frame(width: 88)
            }
            .frame(width: 200, alignment: .leading)
            HStack(spacing: 4) {
                Text("GPS")
                Picker("GPS", selection: $photoGPSFilter) {
                    ForEach(PhotoGPSFilter.allCases) { filter in
                        Text(filter.title).tag(filter)
                    }
                }
                .labelsHidden()
                .frame(width: 78)
            }
            .frame(width: 140, alignment: .leading)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var geotagSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("照片 Geotag")
                .font(.headline)
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    Text("「開始 Geotag」才重新對點：有選取時只處理選取的檔案，沒有選取時只處理尚未對應軌跡的照片。「寫入 Geotag」只寫入已有對應的結果。只寫入 GPS，拍攝時間與時區維持原樣。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("取點方式", selection: $matchMode) {
                        ForEach(GeotagMatchMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.menu)
                    HStack {
                        Text("照片時區")
                        Picker("", selection: $photoTimeZoneChoice) {
                            Text(systemTimeZoneLabel).tag("")
                            ForEach(FixedOffsetTZ.common) { tz in
                                Text(tz.label).tag("offset:\(tz.secondsFromGMT)")
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 220)
                    }
                    Text("照片沒有 EXIF OffsetTimeOriginal 時，用此時區把拍攝時間換成 UTC 再對軌跡。出國照片請選拍攝地時區。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if matchMode == .withinMaxDelta {
                        HStack {
                            Text("最大時間差（秒）")
                            TextField("300", text: $maxDelta)
                                .frame(width: 80)
                        }
                    }
                    if matchMode == .mapPin {
                        if let pin = pinnedLocation {
                            Text(String(format: "指定地點：%.5f, %.5f", pin.latitude, pin.longitude))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("請在地圖上點選地點，或從 GPS 地點清單選一點。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    HStack {
                        Button(isGeotagging ? "處理中…" : "開始 Geotag") {
                            runGeotag(write: false)
                        }
                        .disabled(!canStartGeotag)
                        Button("寫入 Geotag") {
                            runGeotag(write: true)
                        }
                        .disabled(!canWriteGeotag)
                    }
                }
                .padding(6)
            }
            Text(logText.isEmpty ? "目前動作：尚無" : "目前動作：\(logText)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
    }

    private var photoPreviewSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("照片預覽")
                .font(.headline)
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    if let previewImage {
                        Image(nsImage: previewImage)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: .infinity, minHeight: 180, maxHeight: 280)
                    } else {
                        Text(previewPlaceholder)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 180, alignment: .center)
                    }
                    if let photo = previewPhoto {
                        Text(photo.fileName)
                            .font(.system(.caption, design: .monospaced))
                            .lineLimit(2)
                        if let stamp = photo.captureStamp {
                            Text(photoTimeText(stamp))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
    }

    private var previewPhoto: MapPhotoItem? {
        guard let previewPhotoID else { return nil }
        return photoItems.first(where: { $0.id == previewPhotoID })
    }

    private var previewPlaceholder: String {
        if photoItems.isEmpty { return "尚未選擇照片。" }
        if photoSelection.isEmpty { return "點選照片以預覽。" }
        return "無法讀取這張照片。"
    }

    private var statusFooter: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(statusLine.isEmpty ? " " : statusLine)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !indexStore.statusLine.isEmpty {
                Text(indexStore.statusLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let lastError {
                Text(lastError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = indexStore.lastError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var filteredPhotoItems: [MapPhotoItem] {
        photoItems.filter(matchesPhotoFilters)
    }

    private var hasPhotoFilters: Bool {
        photoDateFilterOn || photoMatchFilter != .all || photoGPSFilter != .all
    }

    /// Photos currently visible and selected in the list.
    private var selectedPhotos: [MapPhotoItem] {
        filteredPhotoItems.filter { photoSelection.contains($0.id) }
    }

    /// Start Geotag rematches selected photos. With no selection, only unmatched photos.
    private var geotagPreviewTargets: [MapPhotoItem] {
        if selectedPhotos.isEmpty {
            return filteredPhotoItems.filter { !$0.hasTrackMatch }
        }
        return selectedPhotos
    }

    /// Write only photos that already have match results. Never rematches.
    private var geotagWriteTargets: [MapPhotoItem] {
        let pool = selectedPhotos.isEmpty ? filteredPhotoItems : selectedPhotos
        return pool.filter(\.hasTrackMatch)
    }

    private var canStartGeotag: Bool {
        canRunGeotag(targets: geotagPreviewTargets)
    }

    private var canWriteGeotag: Bool {
        !isGeotagging && !geotagWriteTargets.isEmpty
    }

    private func canRunGeotag(targets: [MapPhotoItem]) -> Bool {
        guard !isGeotagging, !targets.isEmpty else { return false }
        if matchMode == .mapPin { return pinnedLocation != nil }
        return indexStore.waypointCount > 0
    }

    @MainActor
    private func reloadIndexedWaypoints() async {
        isLoading = true
        lastError = nil
        defer { isLoading = false }

        applyDefaultGPSRangeIfNeeded()

        if matchTrackRevision != indexStore.revision {
            matchTrack = await indexStore.loadMatchTrack()
            matchTrackRevision = indexStore.revision
        }

        let rangeStart = gpsCalendar.startOfDay(for: min(gpsRangeStart, gpsRangeEnd))
        let rangeEnd = gpsCalendar.startOfDay(for: max(gpsRangeStart, gpsRangeEnd))
        let timeZone = gpsDisplayTimeZone
        gpsWaypointDays = await indexStore.loadWaypointDays(from: rangeStart, through: rangeEnd, timeZone: timeZone)
        gpsSelectedDays = gpsSelectedDays.filter { day in
            gpsWaypointDays.contains { gpsCalendar.isDate($0, inSameDayAs: day) }
        }
        let points: [IndexedWaypoint]
        if let first = gpsSelectedDays.min(), let last = gpsSelectedDays.max() {
            let loaded = await indexStore.loadWaypoints(from: first, through: last, timeZone: timeZone)
            points = loaded.filter { point in
                gpsSelectedDays.contains { gpsCalendar.isDate(point.timestamp, inSameDayAs: $0) }
            }
        } else {
            points = await indexStore.loadWaypoints(from: rangeStart, through: rangeEnd, timeZone: timeZone)
        }
        var grouped: [String: [IndexedWaypoint]] = [:]
        for point in points {
            grouped[point.sourceID, default: []].append(point)
        }

        var next: [MapTrackOverlay] = []
        var colorIndex = 0
        for sourceID in grouped.keys.sorted() {
            let sourcePoints = grouped[sourceID] ?? []
            let coords = sourcePoints.map {
                CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
            }
            let color = palette[colorIndex % palette.count]
            colorIndex += 1
            next.append(MapTrackOverlay(id: sourceID, name: sourceID, coordinates: coords, color: color))
        }

        overlays = next.filter { !$0.coordinates.isEmpty }
        gpsRows = points.map {
            MapGPSRow(
                id: $0.id,
                trackName: "",
                timestamp: $0.timestamp,
                latitude: $0.latitude,
                longitude: $0.longitude,
                altitude: $0.altitude
            )
        }
        if let gpsSelection, !gpsRows.contains(where: { $0.id == gpsSelection }) {
            self.gpsSelection = nil
        }
        gpsStatsIDs = gpsStatsIDs.intersection(Set(gpsRows.map(\.id)))
        waypointStats = nil
        photoFocusHighlight = nil
        refreshPhotoAnnotations()
        fitToken += 1
        statusLine = "地圖：Waypoint \(gpsRows.count)・照片 \(annotations.count)"
    }

    private var gpsCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = gpsDisplayTimeZone
        calendar.locale = Locale(identifier: "zh_TW")
        return calendar
    }

    private func gpsDayIsSelected(_ day: Date) -> Bool {
        gpsSelectedDays.contains { gpsCalendar.isDate($0, inSameDayAs: day) }
    }

    private func handleGPSDayClick(_ day: Date) {
        let normalized = gpsCalendar.startOfDay(for: day)
        let flags = NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.shift) {
            let anchor = gpsDayAnchor ?? gpsSelectedDays.min() ?? normalized
            guard let start = gpsWaypointDays.firstIndex(where: { gpsCalendar.isDate($0, inSameDayAs: anchor) }),
                  let end = gpsWaypointDays.firstIndex(where: { gpsCalendar.isDate($0, inSameDayAs: normalized) })
            else { return }
            gpsSelectedDays = Set(gpsWaypointDays[min(start, end)...max(start, end)].map { gpsCalendar.startOfDay(for: $0) })
            return
        }
        if gpsSelectedDays.count == 1, gpsDayIsSelected(normalized) {
            gpsSelectedDays = []
            gpsDayAnchor = nil
            return
        }
        gpsSelectedDays = [normalized]
        gpsDayAnchor = normalized
    }

    private func gpsRowBackground(_ id: MapGPSRow.ID) -> Color {
        if gpsStatsIDs.contains(id) { return Color.accentColor.opacity(0.18) }
        if gpsSelection == id { return Color.accentColor.opacity(0.18) }
        return Color.clear
    }

    private func handleGPSRowClick(_ id: MapGPSRow.ID) {
        photoFocusHighlight = nil
        let flags = NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.shift) {
            let anchor = gpsStatsAnchor ?? gpsSelection ?? id
            guard let start = gpsRows.firstIndex(where: { $0.id == anchor }),
                  let end = gpsRows.firstIndex(where: { $0.id == id })
            else { return }
            gpsStatsIDs = Set(gpsRows[min(start, end)...max(start, end)].map(\.id))
            gpsSelection = id
            waypointStats = nil
            return
        }
        gpsStatsIDs = []
        gpsStatsAnchor = id
        gpsSelection = id
        waypointStats = nil
        if matchMode == .mapPin {
            assignPinFromGPSRow(id)
        }
    }

    private func jumpToSelectedHourMinute() {
        guard !gpsRows.isEmpty else { return }
        guard let day = jumpTargetDay() else {
            statusLine = "請先點選日期，再跳到時分。"
            return
        }

        var parts = gpsCalendar.dateComponents([.hour, .minute], from: gpsJumpTime)
        let dayParts = gpsCalendar.dateComponents([.year, .month, .day], from: day)
        parts.year = dayParts.year
        parts.month = dayParts.month
        parts.day = dayParts.day
        parts.second = 0
        guard let target = gpsCalendar.date(from: parts) else { return }

        let sameDayRows = gpsRows.filter { gpsCalendar.isDate($0.timestamp, inSameDayAs: day) }
        let pool = sameDayRows.isEmpty ? gpsRows : sameDayRows
        guard let nearest = nearestGPSRow(whenUTC: target, in: pool) else { return }

        photoFocusHighlight = nil
        gpsStatsIDs = []
        gpsStatsAnchor = nearest.id
        waypointStats = nil
        gpsSelection = nearest.id
        gpsJumpScrollToken += 1
        if matchMode == .mapPin {
            assignPinFromGPSRow(nearest.id)
        }
        statusLine = "已跳到 \(GPSTimeFormat.string(for: nearest.timestamp, timeZone: gpsDisplayTimeZone))"
    }

    private func jumpTargetDay() -> Date? {
        if gpsSelectedDays.count == 1, let only = gpsSelectedDays.first {
            return gpsCalendar.startOfDay(for: only)
        }
        if let gpsSelection,
           let row = gpsRows.first(where: { $0.id == gpsSelection })
        {
            let selectedDay = gpsCalendar.startOfDay(for: row.timestamp)
            if gpsSelectedDays.isEmpty || gpsDayIsSelected(selectedDay) {
                return selectedDay
            }
        }
        if let anchor = gpsDayAnchor, gpsDayIsSelected(anchor) {
            return gpsCalendar.startOfDay(for: anchor)
        }
        if let firstSelected = gpsSelectedDays.min() {
            return gpsCalendar.startOfDay(for: firstSelected)
        }
        let listedDays = Set(gpsRows.map { gpsCalendar.startOfDay(for: $0.timestamp) })
        if listedDays.count == 1 {
            return listedDays.first
        }
        return nil
    }

    private func nearestGPSRow(whenUTC: Date, in rows: [MapGPSRow]) -> MapGPSRow? {
        guard !rows.isEmpty else { return nil }
        let idx = rows.firstIndex { $0.timestamp >= whenUTC } ?? rows.count
        var candidates: [MapGPSRow] = []
        if idx < rows.count { candidates.append(rows[idx]) }
        if idx > 0 { candidates.append(rows[idx - 1]) }
        return candidates.min { lhs, rhs in
            abs(lhs.timestamp.timeIntervalSince(whenUTC)) < abs(rhs.timestamp.timeIntervalSince(whenUTC))
        }
    }

    private func calculateWaypointStats() {
        let rows: [MapGPSRow]
        if gpsStatsIDs.count >= 2 {
            rows = gpsRows.filter { gpsStatsIDs.contains($0.id) }
        } else {
            rows = gpsRows
        }
        guard !rows.isEmpty else { return }
        isCalculatingStats = true
        Task {
            let stats = await Task.detached(priority: .userInitiated) {
                WaypointTrackStats.compute(from: rows)
            }.value
            waypointStats = stats
            isCalculatingStats = false
        }
    }

    private func gpsDayText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = gpsCalendar
        formatter.timeZone = gpsDisplayTimeZone
        formatter.locale = Locale(identifier: "zh_TW")
        formatter.dateFormat = "yyyy/M/d"
        return formatter.string(from: date)
    }

    private func gpsRangeContains(_ date: Date) -> Bool {
        let day = gpsCalendar.startOfDay(for: date)
        let start = gpsCalendar.startOfDay(for: min(gpsRangeStart, gpsRangeEnd))
        let end = gpsCalendar.startOfDay(for: max(gpsRangeStart, gpsRangeEnd))
        return day >= start && day <= end
    }

    private func gpsRangeMatchesDefault() -> Bool {
        guard let earliest = indexStore.earliestWaypointDay(timeZone: gpsDisplayTimeZone),
              let latest = indexStore.latestWaypointDay(timeZone: gpsDisplayTimeZone)
        else { return false }
        return gpsCalendar.isDate(gpsRangeStart, inSameDayAs: earliest)
            && gpsCalendar.isDate(gpsRangeEnd, inSameDayAs: latest)
    }

    private func applyDefaultGPSRangeIfNeeded() {
        guard !gpsRangeCustomized,
              let earliest = indexStore.earliestWaypointDay(timeZone: gpsDisplayTimeZone),
              let latest = indexStore.latestWaypointDay(timeZone: gpsDisplayTimeZone)
        else { return }
        if !gpsCalendar.isDate(gpsRangeStart, inSameDayAs: earliest) {
            gpsRangeStart = earliest
        }
        if !gpsCalendar.isDate(gpsRangeEnd, inSameDayAs: latest) {
            gpsRangeEnd = latest
        }
        gpsSelectedDays = gpsSelectedDays.filter { gpsRangeContains($0) }
    }

    private var gpsDisplayTimeZone: TimeZone {
        if gpsTimeZoneChoice.isEmpty { return .current }
        if gpsTimeZoneChoice.hasPrefix("offset:"),
           let seconds = Int(gpsTimeZoneChoice.dropFirst("offset:".count)),
           let tz = TimeZone(secondsFromGMT: seconds) {
            return tz
        }
        return TimeZone(identifier: gpsTimeZoneChoice) ?? .current
    }

    private var photoFallbackTimeZone: TimeZone {
        if photoTimeZoneChoice.isEmpty { return .current }
        if photoTimeZoneChoice.hasPrefix("offset:"),
           let seconds = Int(photoTimeZoneChoice.dropFirst("offset:".count)),
           let tz = TimeZone(secondsFromGMT: seconds) {
            return tz
        }
        return TimeZone(identifier: photoTimeZoneChoice) ?? .current
    }

    private func photoCaptureUTC(_ stamp: PhotoCaptureStamp) -> Date {
        GeotagEngine.captureUTC(stamp: stamp, fallbackTimeZone: photoFallbackTimeZone)
    }

    private var systemTimeZoneLabel: String {
        let tz = TimeZone.current
        let offset = tz.secondsFromGMT()
        let sign = offset >= 0 ? "+" : "-"
        let hours = abs(offset) / 3600
        return "系統時區（GMT\(sign)\(hours)）"
    }

    private func refreshPhotoAnnotations() {
        annotations = selectedPhotos.compactMap { item in
            guard let lat = item.displayLatitude, let lon = item.displayLongitude else { return nil }
            return MapPhotoAnnotation(
                id: item.id,
                title: item.fileName,
                coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon)
            )
        }
        statusLine = "地圖：Waypoint \(gpsRows.count)・照片 \(annotations.count)"
    }

    /// Move the map highlight to the photo's matched position and scroll the GPS list to the nearest sample.
    private func focusPhotoMatch(_ photoID: MapPhotoItem.ID) {
        guard let photo = photoItems.first(where: { $0.id == photoID }) else { return }
        if let lat = photo.matchedLatitude, let lon = photo.matchedLongitude {
            photoFocusHighlight = MapHighlightPoint(
                id: "photo-match-\(photo.id)",
                title: photo.fileName,
                coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon)
            )
            if let rowID = photo.matchedGPSRowID, gpsRows.contains(where: { $0.id == rowID }) {
                gpsSelection = rowID
            }
            return
        }
        if let lat = photo.displayLatitude, let lon = photo.displayLongitude {
            photoFocusHighlight = MapHighlightPoint(
                id: "photo-gps-\(photo.id)",
                title: photo.fileName,
                coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon)
            )
            if gpsRows.count <= 20000, let row = nearestGPSRow(latitude: lat, longitude: lon) {
                gpsSelection = row.id
            }
            return
        }

        photoFocusHighlight = nil
        gpsSelection = nil
        guard let stamp = photo.captureStamp else { return }
        let utc = photoCaptureUTC(stamp)
        Task { await focusNearestWaypoint(for: photo.id, whenUTC: utc) }
    }

    @MainActor
    private func focusNearestWaypoint(for photoID: MapPhotoItem.ID, whenUTC: Date) async {
        let day = gpsCalendar.startOfDay(for: whenUTC)
        guard let nearest = await indexStore.loadNearestWaypoint(
            whenUTC: whenUTC,
            on: day,
            timeZone: gpsDisplayTimeZone
        ) else { return }
        guard photoSelection.count == 1, photoSelection.first == photoID else { return }
        photoFocusHighlight = MapHighlightPoint(
            id: "nearby-waypoint-\(nearest.id)",
            title: GPSTimeFormat.string(for: nearest.timestamp, timeZone: gpsDisplayTimeZone),
            coordinate: CLLocationCoordinate2D(latitude: nearest.latitude, longitude: nearest.longitude)
        )
        if gpsRows.contains(where: { $0.id == nearest.id }) {
            gpsSelection = nearest.id
        }
    }

    private func nearestGPSRow(latitude: Double, longitude: Double) -> MapGPSRow? {
        gpsRows.min { lhs, rhs in
            let dl = hypot(lhs.latitude - latitude, lhs.longitude - longitude)
            let dr = hypot(rhs.latitude - latitude, rhs.longitude - longitude)
            return dl < dr
        }
    }

    private func nearestGPSRow(whenUTC: Date, maxDelta: TimeInterval) -> (row: MapGPSRow, delta: TimeInterval)? {
        guard !gpsRows.isEmpty else { return nil }
        let idx = gpsRows.firstIndex { $0.timestamp >= whenUTC } ?? gpsRows.count
        var candidates: [MapGPSRow] = []
        if idx < gpsRows.count { candidates.append(gpsRows[idx]) }
        if idx > 0 { candidates.append(gpsRows[idx - 1]) }
        guard let best = candidates.min(by: {
            abs($0.timestamp.timeIntervalSince(whenUTC)) < abs($1.timestamp.timeIntervalSince(whenUTC))
        }) else { return nil }
        let delta = abs(best.timestamp.timeIntervalSince(whenUTC))
        guard delta <= maxDelta else { return nil }
        return (best, delta)
    }

    private func pickPhotos() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "選擇"
        guard panel.runModal() == .OK else { return }

        releasePhotoAccess()
        retainPhotoAccess(panel.urls)

        var urls: [URL] = []
        for url in panel.urls {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                urls.append(contentsOf: PhotoGPSReader.photos(in: url, recursive: true))
            } else if PhotoGPSReader.photoExtensions.contains(url.pathExtension.lowercased()) {
                urls.append(url)
            }
        }

        photoItems = urls.sorted { $0.path < $1.path }.map { url in
            let pin = PhotoGPSReader.readPin(from: url)
            let stamp = PhotoGPSReader.readCaptureStamp(from: url)
            return MapPhotoItem(
                url: url,
                latitude: pin?.latitude,
                longitude: pin?.longitude,
                captureStamp: stamp
            )
        }
        photoSelection = Set(photoItems.map(\.id))
        didMapPhotos = false
        applyEarliestPhotoDateDefault()
        applyPhotoFilters()
        previewPhotoID = filteredPhotoItems.first?.id
        loadPreviewImage()
        let withGPS = photoItems.filter(\.hasFileGPS).count
        statusLine = "照片 \(photoItems.count)・有 GPS \(withGPS)"
    }

    private func clearPhotoList() {
        let removeIDs = Set(filteredPhotoItems.map(\.id))
        photoItems.removeAll { removeIDs.contains($0.id) }
        photoSelection.subtract(removeIDs)
        if photoItems.isEmpty {
            previewPhotoID = nil
            previewImage = nil
            annotations = []
            releasePhotoAccess()
            statusLine = "已清空照片清單"
        } else {
            applyPhotoFilters()
            previewPhotoID = filteredPhotoItems.first?.id ?? photoItems.first?.id
            loadPreviewImage()
            statusLine = "已從清單移除 \(removeIDs.count) 張過濾中的照片，其餘 \(photoItems.count) 張仍保留"
        }
    }

    private func retainPhotoAccess(_ urls: [URL]) {
        for url in urls where url.startAccessingSecurityScopedResource() {
            photoAccessURLs.append(url)
        }
    }

    private func releasePhotoAccess() {
        for url in photoAccessURLs {
            url.stopAccessingSecurityScopedResource()
        }
        photoAccessURLs = []
    }

    private func applyGPSFilters() {
        let visibleIDs = Set(gpsRows.map(\.id))
        if let gpsSelection, !visibleIDs.contains(gpsSelection) {
            self.gpsSelection = nil
        }
    }

    private func clearPhotoFilters() {
        photoDateFilterOn = false
        photoMatchFilter = .all
        photoGPSFilter = .all
        applyPhotoFilters()
    }

    private func selectAllVisiblePhotos() {
        photoSelection = Set(filteredPhotoItems.map(\.id))
        photoSelectionAnchor = filteredPhotoItems.first?.id
    }

    private func handlePhotoClick(_ id: MapPhotoItem.ID) {
        let flags = NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let visibleIDs = filteredPhotoItems.map(\.id)
        let additive = flags.contains(.control) || flags.contains(.command)

        if flags.contains(.shift) {
            let anchor = photoSelectionAnchor ?? visibleIDs.first(where: { photoSelection.contains($0) }) ?? id
            guard let start = visibleIDs.firstIndex(of: anchor),
                  let end = visibleIDs.firstIndex(of: id)
            else { return }
            let range = Set(visibleIDs[min(start, end)...max(start, end)])
            if additive {
                photoSelection.formUnion(range)
            } else {
                photoSelection = range
            }
            return
        }

        if additive {
            if photoSelection.contains(id) {
                photoSelection.remove(id)
            } else {
                photoSelection.insert(id)
            }
            photoSelectionAnchor = id
            return
        }

        if photoSelection == [id] {
            photoSelection.remove(id)
            photoSelectionAnchor = nil
            return
        }
        photoSelection = [id]
        photoSelectionAnchor = id
    }

    private func applyPhotoFilters() {
        let visibleIDs = Set(filteredPhotoItems.map(\.id))
        photoSelection = photoSelection.intersection(visibleIDs)
        if let previewPhotoID, !visibleIDs.contains(previewPhotoID) {
            self.previewPhotoID = selectedPhotos.first?.id ?? filteredPhotoItems.first?.id
        } else if previewPhotoID == nil {
            previewPhotoID = selectedPhotos.first?.id ?? filteredPhotoItems.first?.id
        }
        refreshPhotoAnnotations()
    }

    /// Date filters start on the earliest capture day in the photo list.
    private func applyEarliestPhotoDateDefault() {
        guard let earliest = earliestPhotoCaptureDay() else { return }
        photoDateFilter = earliest
    }

    private func earliestPhotoCaptureDay() -> Date? {
        let stamps = photoItems.compactMap(\.captureStamp)
        guard let earliestUTC = stamps.map({ photoCaptureUTC($0) }).min() else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = gpsDisplayTimeZone
        return calendar.startOfDay(for: earliestUTC)
    }

    private func matchesPhotoFilters(_ item: MapPhotoItem) -> Bool {
        if photoDateFilterOn {
            guard let stamp = item.captureStamp else { return false }
            let utc = photoCaptureUTC(stamp)
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = gpsDisplayTimeZone
            if !calendar.isDate(utc, inSameDayAs: photoDateFilter) {
                return false
            }
        }
        switch photoMatchFilter {
        case .all:
            break
        case .matched:
            if item.matchDelta == nil { return false }
        case .unmatched:
            if item.matchDelta != nil { return false }
        }
        switch photoGPSFilter {
        case .all:
            break
        case .hasGPS:
            if !item.hasFileGPS { return false }
        case .noGPS:
            if item.hasFileGPS { return false }
        }
        return true
    }

    private func updatePreviewPhoto(from oldSelection: Set<MapPhotoItem.ID>, to newSelection: Set<MapPhotoItem.ID>) {
        if newSelection.isEmpty {
            previewPhotoID = nil
            return
        }
        let added = newSelection.subtracting(oldSelection)
        if let addedID = added.first {
            previewPhotoID = addedID
            return
        }
        if newSelection.count == 1 {
            previewPhotoID = newSelection.first
            return
        }
        if let previewPhotoID, newSelection.contains(previewPhotoID) {
            return
        }
        previewPhotoID = newSelection.first ?? filteredPhotoItems.first?.id
    }

    private func loadPreviewImage() {
        guard let photo = previewPhoto else {
            previewImage = nil
            return
        }
        previewImage = PhotoGPSReader.previewImage(from: photo.url)
    }

    private func runGeotag(write: Bool) {
        isGeotagging = true
        logText = write ? "開始寫入 Geotag" : "開始對點"
        let delta = Int(maxDelta) ?? 300
        let mode = matchMode
        let pin = pinnedLocation?.trackPoint
        let doWrite = write
        let targets = write ? geotagWriteTargets : geotagPreviewTargets
        let targetIDs = Set(targets.map(\.id))
        let photos = targets.map(\.url)
        let storedWrites: [(url: URL, point: TrackPointLite)] = targets.compactMap { item in
            guard let lat = item.matchedLatitude, let lon = item.matchedLongitude else { return nil }
            let stamp = item.captureStamp
            let utc = stamp.map(photoCaptureUTC) ?? Date()
            return (
                item.url,
                TrackPointLite(
                    timestamp: utc,
                    latitude: lat,
                    longitude: lon,
                    altitude: item.matchedAltitude ?? 0,
                    horizontalAccuracy: -1
                )
            )
        }

        Task {
            let sink = GeotagLogSink()
            let flusher = Task { @MainActor in
                while !Task.isCancelled {
                    let snap = sink.snapshot()
                    if snap != logText {
                        logText = snap
                    }
                    try? await Task.sleep(for: .milliseconds(150))
                }
            }
            defer { flusher.cancel() }

            do {
                let result: (matched: Int, skipped: Int, failed: Int)
                if doWrite {
                    result = await Task.detached(priority: .userInitiated) {
                        var scoped: [URL] = []
                        for url in photos {
                            if url.startAccessingSecurityScopedResource() {
                                scoped.append(url)
                            }
                        }
                        defer {
                            for url in scoped { url.stopAccessingSecurityScopedResource() }
                        }
                        return GeotagEngine.writeStoredMatches(photos: storedWrites) { line in
                            sink.append(line)
                        }
                    }.value
                } else {
                    let tracks: [TrackPointLite]
                    if mode == .mapPin {
                        guard pin != nil else {
                            throw GeotagError.message("請先在地圖上指定地點")
                        }
                        tracks = []
                    } else {
                        logText = "正在讀取 Waypoint 索引"
                        tracks = await indexStore.loadMatchTrack()
                        matchTrack = tracks
                        guard !tracks.isEmpty else {
                            throw GeotagError.message("請先到「軌跡」頁建立本機 Waypoint 索引")
                        }
                    }
                    let fallbackTZ = photoFallbackTimeZone
                    result = await Task.detached(priority: .userInitiated) {
                        var scoped: [URL] = []
                        for url in photos {
                            if url.startAccessingSecurityScopedResource() {
                                scoped.append(url)
                            }
                        }
                        defer {
                            for url in scoped { url.stopAccessingSecurityScopedResource() }
                        }
                        return GeotagEngine.processPhotos(
                            tracks: tracks,
                            photos: photos,
                            maxDeltaSeconds: delta,
                            matchMode: mode,
                            fixedPoint: pin,
                            fallbackTimeZone: fallbackTZ,
                            write: false
                        ) { line in
                            sink.append(line)
                        }
                    }.value
                }
                logText = "完成：成功 \(result.matched)，略過 \(result.skipped)，失敗 \(result.failed)"
                if doWrite {
                    refreshPhotoItemsGPS()
                    applyPhotoFilters()
                    refreshPhotoAnnotations()
                } else {
                    rematchPhotosToTracks(only: targetIDs)
                }
            } catch {
                logText = "錯誤：\(error.localizedDescription)"
            }
            isGeotagging = false
        }
    }

    private func refreshPhotoItemsGPS() {
        photoItems = photoItems.map { item in
            let accessed = item.url.startAccessingSecurityScopedResource()
            defer { if accessed { item.url.stopAccessingSecurityScopedResource() } }
            let pin = PhotoGPSReader.readPin(from: item.url)
            var next = item
            next.latitude = pin?.latitude
            next.longitude = pin?.longitude
            next.captureStamp = PhotoGPSReader.readCaptureStamp(from: item.url)
            return next
        }
    }

    private func rematchPhotosToTracks(only targetIDs: Set<MapPhotoItem.ID>) {
        let ignoreDelta = matchMode == .bracketRegardlessOfDelta
        let delta = ignoreDelta
            ? TimeInterval.greatestFiniteMagnitude
            : TimeInterval(Int(maxDelta) ?? 300)
        let pin = pinnedLocation
        let mode = matchMode
        photoItems = photoItems.map { item in
            guard targetIDs.contains(item.id) else { return item }
            var next = item
            next.matchedLatitude = nil
            next.matchedLongitude = nil
            next.matchedAltitude = nil
            next.matchDelta = nil
            next.matchedGPSRowID = nil
            next.matchUsedMapPin = false
            next.matchAttempted = true
            if mode == .mapPin {
                guard let pin else { return next }
                next.matchedLatitude = pin.latitude
                next.matchedLongitude = pin.longitude
                next.matchedAltitude = pin.altitude
                next.matchDelta = 0
                next.matchUsedMapPin = true
                next.matchedGPSRowID = pin.sourceRowID ?? nearestGPSRow(latitude: pin.latitude, longitude: pin.longitude)?.id
                return next
            }
            guard let stamp = item.captureStamp, !matchTrack.isEmpty else { return next }
            let utc = photoCaptureUTC(stamp)
            if let matched = GeotagEngine.matchedPoint(
                in: matchTrack,
                whenUTC: utc,
                maxDelta: delta,
                ignoreMaxDelta: ignoreDelta
            ) {
                next.matchedLatitude = matched.point.latitude
                next.matchedLongitude = matched.point.longitude
                next.matchedAltitude = matched.point.altitude
                next.matchDelta = matched.delta
                next.matchedGPSRowID = nearestGPSRow(whenUTC: utc, maxDelta: delta)?.row.id
            }
            return next
        }
        didMapPhotos = photoItems.contains(where: \.hasTrackMatch)
        applyPhotoFilters()
        refreshPhotoAnnotations()
        if photoSelection.count == 1, let photoID = photoSelection.first {
            focusPhotoMatch(photoID)
        } else {
            photoFocusHighlight = nil
        }
    }

    private func clearPhotoMatches() {
        guard didMapPhotos || photoItems.contains(where: { $0.matchDelta != nil || $0.matchedLatitude != nil }) else { return }
        didMapPhotos = false
        photoItems = photoItems.map { item in
            var next = item
            next.matchedLatitude = nil
            next.matchedLongitude = nil
            next.matchedAltitude = nil
            next.matchDelta = nil
            next.matchedGPSRowID = nil
            next.matchUsedMapPin = false
            next.matchAttempted = false
            return next
        }
        photoFocusHighlight = nil
        applyPhotoFilters()
        refreshPhotoAnnotations()
    }

    private func photoTimeText(_ stamp: PhotoCaptureStamp) -> String {
        let utc = photoCaptureUTC(stamp)
        return GPSTimeFormat.string(for: utc, timeZone: gpsDisplayTimeZone)
    }

    private func assignPinFromGPSRow(_ rowID: MapGPSRow.ID) {
        guard let row = gpsRows.first(where: { $0.id == rowID }) else { return }
        setPinnedLocation(
            latitude: row.latitude,
            longitude: row.longitude,
            altitude: row.altitude,
            sourceRowID: row.id
        )
    }

    private func setPinnedLocation(
        latitude: Double,
        longitude: Double,
        altitude: Double,
        sourceRowID: MapGPSRow.ID?
    ) {
        photoFocusHighlight = nil
        pinnedLocation = MapPinnedLocation(
            latitude: latitude,
            longitude: longitude,
            altitude: altitude,
            sourceRowID: sourceRowID
        )
    }
}

struct MapPinnedLocation: Equatable {
    var latitude: Double
    var longitude: Double
    var altitude: Double
    var sourceRowID: MapGPSRow.ID?

    var trackPoint: TrackPointLite {
        TrackPointLite(
            timestamp: Date(),
            latitude: latitude,
            longitude: longitude,
            altitude: altitude,
            horizontalAccuracy: -1
        )
    }
}

struct WaypointTrackStats: Sendable {
    var pointCount: Int
    var start: Date
    var end: Date
    var maxAltitude: Double
    var minAltitude: Double
    var maxClimb: Double
    var totalAscent: Double
    var totalDescent: Double

    var elapsedText: String {
        let seconds = max(0, Int(end.timeIntervalSince(start).rounded()))
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        let remain = seconds % 60
        if hours >= 24 {
            return "\(hours / 24) 天 \(hours % 24) 小時 \(minutes) 分"
        }
        return String(format: "%d:%02d:%02d", hours, minutes, remain)
    }

    static func compute(from rows: [MapGPSRow]) -> WaypointTrackStats? {
        guard let first = rows.first, let last = rows.last else { return nil }
        var maxAltitude = first.altitude
        var minAltitude = first.altitude
        var totalAscent = 0.0
        var totalDescent = 0.0
        var currentClimb = 0.0
        var maxClimb = 0.0
        if rows.count >= 2 {
            for index in 1..<rows.count {
                let altitude = rows[index].altitude
                maxAltitude = max(maxAltitude, altitude)
                minAltitude = min(minAltitude, altitude)
                let delta = altitude - rows[index - 1].altitude
                if delta > 0 {
                    totalAscent += delta
                    currentClimb += delta
                    maxClimb = max(maxClimb, currentClimb)
                } else if delta < 0 {
                    totalDescent += -delta
                    currentClimb = 0
                }
            }
        }
        return WaypointTrackStats(
            pointCount: rows.count,
            start: first.timestamp,
            end: last.timestamp,
            maxAltitude: maxAltitude,
            minAltitude: minAltitude,
            maxClimb: maxClimb,
            totalAscent: totalAscent,
            totalDescent: totalDescent
        )
    }
}

struct MapGPSRow: Identifiable, Hashable, Sendable {
    let id: String
    let trackName: String
    let timestamp: Date
    let latitude: Double
    let longitude: Double
    let altitude: Double
}

struct MapPhotoItem: Identifiable, Hashable {
    var id: String { url.path }
    let url: URL
    var latitude: Double?
    var longitude: Double?
    var captureStamp: PhotoCaptureStamp?
    var matchedLatitude: Double?
    var matchedLongitude: Double?
    var matchedAltitude: Double?
    var matchDelta: TimeInterval?
    var matchedGPSRowID: MapGPSRow.ID?
    var matchUsedMapPin = false
    var matchAttempted = false

    var fileName: String { url.lastPathComponent }
    var hasFileGPS: Bool { latitude != nil && longitude != nil }
    var hasTrackMatch: Bool { matchedLatitude != nil && matchedLongitude != nil }
    var hasGPS: Bool { hasFileGPS }
    /// File GPS only. Match preview stays in 對應軌跡 until 寫入 Geotag.
    var displayLatitude: Double? { latitude }
    var displayLongitude: Double? { longitude }
}

enum PhotoMatchFilter: String, CaseIterable, Identifiable {
    case all
    case matched
    case unmatched
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: return "全部"
        case .matched: return "有對應"
        case .unmatched: return "無對應"
        }
    }
}

enum PhotoGPSFilter: String, CaseIterable, Identifiable {
    case all
    case hasGPS
    case noGPS
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: return "全部"
        case .hasGPS: return "有 GPS"
        case .noGPS: return "無 GPS"
        }
    }
}

private final class GeotagLogSink: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""

    func append(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lock.lock()
        text = trimmed
        lock.unlock()
    }

    func snapshot() -> String {
        lock.lock()
        defer { lock.unlock() }
        return text
    }
}

/// Catches Command+A for the photo list without stealing shortcuts from text fields.
private struct PhotoSelectAllKeyView: NSViewRepresentable {
    var onSelectAll: () -> Void

    func makeNSView(context: Context) -> PhotoSelectAllNSView {
        let view = PhotoSelectAllNSView()
        view.onSelectAll = onSelectAll
        return view
    }

    func updateNSView(_ nsView: PhotoSelectAllNSView, context: Context) {
        nsView.onSelectAll = onSelectAll
    }
}

private final class PhotoSelectAllNSView: NSView {
    var onSelectAll: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard Self.isSelectAll(event), !Self.isEditingText(in: window) else {
            return super.performKeyEquivalent(with: event)
        }
        onSelectAll?()
        return true
    }

    private static func isSelectAll(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.command) else { return false }
        guard !flags.contains(.control), !flags.contains(.option), !flags.contains(.shift) else { return false }
        return event.charactersIgnoringModifiers?.lowercased() == "a"
    }

    private static func isEditingText(in window: NSWindow?) -> Bool {
        guard let responder = window?.firstResponder else { return false }
        return responder is NSTextView || responder is NSTextField
    }
}
