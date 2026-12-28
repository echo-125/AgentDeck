import SwiftUI

struct HistoryCardView: View {
    @EnvironmentObject private var store: AppStore

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                HStack(spacing: 6) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.secondary)
                    Text("最近记录")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.secondary)
                }
                Spacer()
                if !store.history.isEmpty {
                    Button {
                        HapticsManager.shared.keyTap()
                        store.showHistorySheet = true
                    } label: {
                        HStack(spacing: 3) {
                            Text("全部 (\(store.history.count))")
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.accentColor)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 8)

            Divider()
                .padding(.horizontal, 14)
                .opacity(0.6)

            if store.history.isEmpty {
                VStack(spacing: 8) {
                    Spacer(minLength: 8)
                    Image(systemName: "waveform.circle")
                        .font(.system(size: 32, weight: .light))
                        .foregroundColor(.secondary.opacity(0.35))
                    Text("按住底部按钮开始说话")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(.secondary)
                    Text("识别结果会实时显示在这里，轻点即可复制")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary.opacity(0.75))
                    Spacer(minLength: 8)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 16)
            } else {
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 0) {
                        ForEach(Array(store.history.prefix(6).enumerated()), id: \.element.id) { index, item in
                            Button {
                                store.copyToClipboard(item.displayText, label: "已复制")
                            } label: {
                                HStack(alignment: .center, spacing: 10) {
                                    Image(systemName: item.symbolName)
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundColor(item.ok ? (index == 0 ? .accentColor : .secondary) : .orange)
                                        .frame(width: 24, height: 24)
                                        .background(
                                            (item.ok ? (index == 0 ? Color.accentColor : Color.secondary) : Color.orange)
                                                .opacity(0.1)
                                        )
                                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.displayText)
                                            .font(.system(size: index == 0 ? 15 : 14, weight: index == 0 ? .medium : .regular))
                                            .foregroundColor(index == 0 ? .primary : .primary.opacity(0.82))
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)

                                        HStack(spacing: 8) {
                                            Text(Self.timeFormatter.string(from: item.timestamp))
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundColor(.secondary)
                                            if item.kind == .image {
                                                Text(item.pasted ? "已贴到输入区" : "已存剪贴板")
                                                    .font(.system(size: 10, weight: .medium))
                                                    .foregroundColor(.secondary)
                                            } else if item.ms > 0 {
                                                Text("\(item.ms) ms")
                                                    .font(.system(size: 10, design: .monospaced))
                                                    .foregroundColor(.secondary)
                                            }
                                        }
                                    }

                                    Spacer(minLength: 4)

                                    Image(systemName: "doc.on.doc")
                                        .font(.system(size: 11))
                                        .foregroundColor(.secondary.opacity(0.45))
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            if index < min(store.history.count, 6) - 1 {
                                Divider()
                                    .padding(.leading, 48)
                                    .padding(.trailing, 14)
                                    .opacity(0.5)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Color.primary.opacity(0.06), lineWidth: 0.5)
        )
        .shadow(color: Color.black.opacity(0.04), radius: 8, y: 2)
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
