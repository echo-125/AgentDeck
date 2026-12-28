import SwiftUI

struct HistoryCardView: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("最近记录")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.secondary)
                Spacer()
                if !store.history.isEmpty {
                    Button {
                        HapticsManager.shared.keyTap()
                        store.showHistorySheet = true
                    } label: {
                        HStack(spacing: 3) {
                            Text("展开 (\(store.history.count))")
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.accentColor)
                    }
                    .buttonStyle(.plain)
                }
            }

            if store.history.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "waveform")
                        .font(.caption)
                        .foregroundColor(.secondary.opacity(0.6))
                    Text("按住底部说话，或点击下方功能发送内容")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.vertical, 6)
            } else {
                ForEach(store.history.prefix(2)) { item in
                    Button {
                        store.copyToClipboard(item.displayText, label: "已复制")
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: item.symbolName)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(item.ok ? .accentColor : .orange)
                                .frame(width: 16)
                            Text(item.displayText)
                                .font(.system(size: 13))
                                .foregroundColor(.primary)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            if item.kind == .image {
                                Text(item.pasted ? "已贴" : "剪贴板")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundColor(.secondary)
                            } else if item.ms > 0 {
                                Text("\(item.ms)ms")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundColor(.secondary)
                            }
                        }
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.primary.opacity(0.06), lineWidth: 1)
        )
    }
}

struct HistorySheetView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.presentationMode) private var presentationMode
    @State private var searchText: String = ""

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        let filtered = store.history.filter { item in
            let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if q.isEmpty { return true }
            return item.displayText.lowercased().contains(q) ||
                item.summary.lowercased().contains(q) ||
                item.kindLabel.contains(q)
        }

        return NavigationView {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundColor(.secondary)
                    TextField("搜索历史记录…", text: $searchText)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color(UIColor.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                if filtered.isEmpty {
                    Spacer()
                    Text("没有找到记录")
                        .foregroundColor(.secondary)
                    Spacer()
                } else {
                    List {
                        ForEach(filtered) { item in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Label(item.kindLabel, systemImage: item.symbolName)
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundColor(item.ok ? .accentColor : .orange)
                                    Spacer()
                                    Text(Self.timeFormatter.string(from: item.timestamp))
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundColor(.secondary)
                                }

                                Text(item.displayText)
                                    .font(.system(size: 15))
                                    .foregroundColor(.primary)

                                if !item.summary.isEmpty && item.summary != item.displayText {
                                    Text(item.summary)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }

                                HStack(spacing: 16) {
                                    Button {
                                        store.copyToClipboard(item.displayText, label: "已复制")
                                    } label: {
                                        Label("复制", systemImage: "doc.on.doc")
                                            .font(.caption)
                                    }
                                    .buttonStyle(.borderless)

                                    if item.kind != .image && !item.text.isEmpty {
                                        Button {
                                            store.sendText(item.text, enter: false)
                                            presentationMode.wrappedValue.dismiss()
                                        } label: {
                                            Label("重发到 PC", systemImage: "paperplane")
                                                .font(.caption)
                                        }
                                        .buttonStyle(.borderless)
                                    }
                                }
                                .padding(.top, 2)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("识别历史 (\(store.history.count))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        presentationMode.wrappedValue.dismiss()
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    if !store.history.isEmpty {
                        Button("清空") {
                            store.clearHistory()
                        }
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}
