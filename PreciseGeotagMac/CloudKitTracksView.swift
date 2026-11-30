import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct CloudKitTracksView: View {
    @StateObject private var store = CloudKitTracksStore()
    @State private var selection = Set<CloudTrackItem.ID>()
    @State private var isMerging = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("iCloud 軌跡（CloudKit）")
                .font(.title2.bold())
            Text("手錶上傳的 GPX。僅當「手錶已刪」後才可多選合併成單一 GPX（依點位時間排序）。未刪本地檔的記錄不可合併。")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Button("重新整理") {
                    Task { await store.refresh() }
                }
                .disabled(store.isLoading || isMerging)
                Button("下載所選…") { downloadSelected() }
                    .disabled(selection.isEmpty || isMerging)
                Button("合併所選…") { mergeSelected() }
                    .disabled(!canMergeSelection || isMerging)
                Button("刪除所選（雲端）", role: .destructive) { deleteSelected() }
                    .disabled(selection.isEmpty || isMerging)
                Spacer()
                if store.isLoading || isMerging {
                    ProgressView().controlSize(.small)
                }
            }

            if !selection.isEmpty, !canMergeSelection {
                Text(mergeBlockedReason)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            Table(store.items, selection: $selection) {
                TableColumn("檔名") { Text($0.fileName).font(.system(.body, design: .monospaced)) }
                TableColumn("點數") { Text("\($0.pointCount)") }
                TableColumn("建立") { item in
                    Text(item.createdAt?.formatted(date: .abbreviated, time: .shortened) ?? "—")
                }
                TableColumn("手錶已刪") { item in
                    Text(item.isWatchDeleted ? "是" : "否")
                        .foregroundStyle(item.isWatchDeleted ? Color.primary : Color.orange)
                }
                TableColumn("Checksum") { item in
                    Text(item.checksumSHA256.map { String($0.prefix(12)) + "…" } ?? "—")
                        .font(.system(.caption, design: .monospaced))
                }
            }
            .frame(minHeight: 280)

            Text(store.statusLine.isEmpty ? " " : store.statusLine)
                .font(.caption)
                .foregroundStyle(.secondary)
            if let error = store.lastError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .task { await store.refresh() }
    }

    private var selectedItems: [CloudTrackItem] {
        store.items.filter { selection.contains($0.id) }
    }

    private var canMergeSelection: Bool {
        let items = selectedItems
        guard items.count >= 2 else { return false }
        return items.allSatisfy(\.isWatchDeleted)
    }

    private var mergeBlockedReason: String {
        let items = selectedItems
        if items.count < 2 {
            return "合併需選至少 2 個檔，且皆為「手錶已刪」。"
        }
        let blocked = items.filter { !$0.isWatchDeleted }.map(\.fileName)
        if blocked.isEmpty { return "" }
        return "不可合併（手錶尚未刪本地）：" + blocked.joined(separator: "、")
    }

    private func downloadSelected() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "下載到此資料夾"
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        let items = selectedItems
        Task {
            for item in items {
                do {
                    try await store.download(item, to: dir)
                } catch {
                    store.lastError = error.localizedDescription
                }
            }
        }
    }

    private func mergeSelected() {
        let items = selectedItems
        guard canMergeSelection else {
            store.lastError = mergeBlockedReason
            return
        }
        isMerging = true
        Task {
            defer { isMerging = false }
            do {
                let merged = try await store.mergeWatchDeletedTracks(items)
                let panel = NSSavePanel()
                panel.allowedContentTypes = [UTType(filenameExtension: "gpx") ?? .xml]
                panel.nameFieldStringValue = merged.name
                panel.canCreateDirectories = true
                panel.title = "儲存合併 GPX"
                guard panel.runModal() == .OK, let url = panel.url else {
                    store.statusLine = "已取消儲存合併檔"
                    return
                }
                var dest = url
                if dest.pathExtension.lowercased() != "gpx" {
                    dest = dest.appendingPathExtension("gpx")
                }
                try merged.data.write(to: dest, options: .atomic)
                store.lastError = nil
                store.statusLine = "已合併 \(items.count) 檔 → \(merged.pointCount) 點：\(dest.lastPathComponent)"
            } catch {
                store.lastError = error.localizedDescription
                store.statusLine = "合併失敗"
            }
        }
    }

    private func deleteSelected() {
        let items = selectedItems
        Task {
            for item in items {
                do {
                    try await store.deleteFromCloud(item)
                    selection.remove(item.id)
                } catch {
                    store.lastError = error.localizedDescription
                }
            }
        }
    }
}
