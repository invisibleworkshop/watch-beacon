import SwiftUI

struct MultiSelectFilter: View {
    let title: String
    let options: [String]
    @Binding var selection: Set<String>

    var body: some View {
        DisclosureGroup {
            if options.isEmpty {
                Text("目前目錄沒有這個欄位")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                HStack {
                    Button("全選") { selection = Set(options) }
                    Button("清除") { selection.removeAll() }
                    Spacer()
                    Text(selection.isEmpty ? "未過濾" : "已選 \(selection.count)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(options, id: \.self) { option in
                            Toggle(option, isOn: binding(for: option))
                                .toggleStyle(.checkbox)
                        }
                    }
                }
                .frame(maxHeight: 140)
            }
        } label: {
            HStack {
                Text(title)
                Spacer()
                if !selection.isEmpty {
                    Text("\(selection.count)")
                        .font(.caption)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(.quaternary, in: Capsule())
                }
            }
        }
    }

    private func binding(for option: String) -> Binding<Bool> {
        Binding(
            get: { selection.contains(option) },
            set: { isOn in
                if isOn { selection.insert(option) } else { selection.remove(option) }
            }
        )
    }
}

struct TimeRangeFilter: View {
    @Binding var enabled: Bool
    @Binding var start: WallClock?
    @Binding var end: WallClock?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("以拍攝牆上時間區間過濾", isOn: $enabled)
                .toggleStyle(.checkbox)
            DatePicker(
                "從",
                selection: dateBinding($start, second: 0),
                displayedComponents: [.date, .hourAndMinute]
            )
            .disabled(!enabled)
            DatePicker(
                "到",
                selection: dateBinding($end, second: 59),
                displayedComponents: [.date, .hourAndMinute]
            )
            .disabled(!enabled)
        }
    }

    private func dateBinding(_ clock: Binding<WallClock?>, second: Int) -> Binding<Date> {
        Binding(
            get: { (clock.wrappedValue ?? WallClock(year: 1970, month: 1, day: 1, hour: 0, minute: 0, second: 0)).dateForPicker() },
            set: {
                var next = WallClock.fromPicker($0)
                next.second = second
                clock.wrappedValue = next
            }
        )
    }
}
