import SwiftUI
import UniformTypeIdentifiers

struct TrackLibraryView: View {
    @EnvironmentObject private var store: CloudKitTracksStore
    @EnvironmentObject private var indexStore: WaypointIndexStore
    @State private var cloudSelection = Set<CloudTrackRow.ID>()
    @State private var isMerging = false
    @State private var lastError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("軌跡")
                .font(.title2.bold())
            Text("這裡管理 iCloud 軌跡與匯入的本機 GPX。建立索引後，照片頁會直接用本機 Waypoint 對點。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            toolbar
            cloudTable
            sourceTable
            statusFooter
        }
        .padding(.trailing, 8)
    }

    private var toolbar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button("重新整理 iCloud") {
                    Task {
                        await store.refresh()
                        await indexStore.syncFromCloud(store)
                    }
                }
                .disabled(store.isLoading || indexStore.isIndexing || isMerging)
                Button("更新索引") {
                    Task { await indexStore.syncFromCloud(store) }
                }
                .disabled(store.isLoading || indexStore.isIndexing || isMerging)
                Button("匯入本機 GPX…") { importLocalGPX() }
                    .disabled(indexStore.isIndexing)
                Spacer()
                if store.isLoading || indexStore.isIndexing || isMerging {
                    ProgressView().controlSize(.small)
                }
            }
            HStack {
                Button("下載所選…") { downloadSelectedCloud() }
                    .disabled(selectedCloudRows.isEmpty || isMerging)
                Button("合併所選到 iCloud") { mergeSelected() }
                    .disabled(!canMergeSelection || isMerging)
                Button("刪除所選", role: .destructive) { deleteSelectedCloud() }
                    .disabled(selectedCloudRows.isEmpty || isMerging)
                Spacer()
            }
            if !selectedCloudRows.isEmpty, !canMergeSelection {
                Text(mergeBlockedReason)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    private var cloudTable: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("iCloud 軌跡")
                .font(.headline)
            Table(store.cloudRows, selection: $cloudSelection) {
                TableColumn("檔名") { Text($0.fileName).font(.system(.caption, design: .monospaced)) }
                TableColumn("日期") { item in
                    dateText(item.createdAt)
                }
                TableColumn("點數") { Text("\($0.pointCount)") }
                TableColumn("狀態") { item in
                    Text(item.statusText)
                        .foregroundStyle(item.statusText == "手錶未刪" ? Color.orange : Color.primary)
                }
                TableColumn("索引") { item in
                    let sourceID = item.isFragment
                        ? WaypointIndexStore.cloudFragmentID(item.recordName)
                        : WaypointIndexStore.cloudMergedID(item.recordName)
                    Text(indexStore.indexedSource(id: sourceID) == nil ? "未索引" : "已索引")
                        .foregroundStyle(indexStore.indexedSource(id: sourceID) == nil ? Color.orange : Color.secondary)
                }
            }
            .frame(minHeight: 220)
        }
    }

    private var sourceTable: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("本機索引來源")
                .font(.headline)
            if indexStore.sources.isEmpty {
                Text("尚未建立索引。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Table(indexStore.sources) {
                    TableColumn("檔名") { Text($0.fileName).font(.system(.caption, design: .monospaced)) }
                    TableColumn("種類") { item in
                        Text(kindText(item.kind))
                    }
                    TableColumn("日期") { item in
                        dateText(item.createdAt)
                    }
                    TableColumn("點數") { Text("\($0.pointCount)") }
                }
                .frame(minHeight: 140)
            }
        }
    }

    private var statusFooter: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(indexStore.statusLine.isEmpty ? " " : indexStore.statusLine)
                .font(.caption)
                .foregroundStyle(.secondary)
            if !store.statusLine.isEmpty {
                Text(store.statusLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let lastError {
                Text(lastError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
            if let error = indexStore.lastError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
            if let error = store.lastError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
        }
    }

    private var selectedCloudRows: [CloudTrackRow] {
        store.cloudRows.filter { cloudSelection.contains($0.id) }
    }

    private var selectedFragments: [CloudTrackItem] {
        let names = Set(selectedCloudRows.filter(\.isFragment).map(\.recordName))
        return store.items.filter { names.contains($0.recordName) }
    }

    private var selectedMerged: [MergedCloudTrackItem] {
        let names = Set(selectedCloudRows.filter(\.isMerged).map(\.recordName))
        return store.mergedItems.filter { names.contains($0.recordName) }
    }

    private var canMergeSelection: Bool {
        let rows = selectedCloudRows
        guard rows.count >= 2 else { return false }
        return rows.allSatisfy { $0.isFragment && $0.isWatchDeleted }
    }

    private var mergeBlockedReason: String {
        let rows = selectedCloudRows
        if rows.contains(where: \.isMerged) {
            return "合併只能選手錶片段，不可包含已合併檔。"
        }
        if rows.count < 2 {
            return "合併需選至少 2 個檔，且狀態皆為「手錶已刪」。"
        }
        let blocked = rows.filter { !$0.isWatchDeleted }.map(\.fileName)
        if blocked.isEmpty { return "" }
        return "不可合併（手錶尚未刪本地）：" + blocked.joined(separator: "、")
    }

    @ViewBuilder
    private func dateText(_ date: Date?) -> some View {
        if let date {
            Text(GPSTimeFormat.string(for: date, timeZone: .current))
                .font(.caption2)
        } else {
            Text("無日期")
                .foregroundStyle(.secondary)
        }
    }

    private func kindText(_ kind: IndexedSource.Kind) -> String {
        switch kind {
        case .cloudFragment: return "iCloud 片段"
        case .cloudMerged: return "iCloud 合併"
        case .local: return "本機 GPX"
        }
    }

    private func importLocalGPX() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.init(filenameExtension: "gpx") ?? .xml]
        panel.prompt = "匯入"
        guard panel.runModal() == .OK else { return }

        var urls: [URL] = []
        for url in panel.urls {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                let files = (try? FileManager.default.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: nil,
                    options: [.skipsHiddenFiles]
                )) ?? []
                urls.append(contentsOf: files.filter { $0.pathExtension.lowercased() == "gpx" })
            } else if url.pathExtension.lowercased() == "gpx" {
                urls.append(url)
            }
        }
        indexStore.importLocalGPX(urls: urls)
    }

    private func downloadSelectedCloud() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "下載到此資料夾"
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        let fragments = selectedFragments
        let merged = selectedMerged
        Task {
            for item in fragments {
                do {
                    try await store.download(item, to: dir)
                } catch {
                    store.lastError = error.localizedDescription
                }
            }
            for item in merged {
                do {
                    try await store.downloadMerged(item, to: dir)
                } catch {
                    store.lastError = error.localizedDescription
                }
            }
        }
    }

    private func mergeSelected() {
        let items = selectedFragments
        isMerging = true
        Task {
            defer { isMerging = false }
            do {
                _ = try await store.mergeWatchDeletedTracksToCloud(items)
                cloudSelection.removeAll()
                await indexStore.syncFromCloud(store)
            } catch {
                store.lastError = error.localizedDescription
            }
        }
    }

    private func deleteSelectedCloud() {
        let fragments = selectedFragments
        let merged = selectedMerged
        Task {
            for item in fragments {
                do {
                    try await store.deleteFromCloud(item)
                    cloudSelection.remove("fragment:\(item.recordName)")
                } catch {
                    store.lastError = error.localizedDescription
                }
            }
            for item in merged {
                do {
                    try await store.deleteMergedFromCloud(item)
                    cloudSelection.remove("merged:\(item.recordName)")
                } catch {
                    store.lastError = error.localizedDescription
                }
            }
            await indexStore.syncFromCloud(store)
        }
    }
}
