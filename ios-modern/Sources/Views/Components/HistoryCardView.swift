import SwiftUI

struct HistoryCardView: View {
    @EnvironmentObject private var store: AppStore

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    var body: some View {
        let latestItems = Array(store.history.prefix(2))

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
                        ADHapticManager.shared.keyTap()
                        store.showHistorySheet = true
                    } label: {
                        HStack(spacing: 3) {
                            Text("全部 (\(store.history.count))")
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(ADTheme.accent)
                    }
                    .buttonStyle(.adPressable)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 11)
            .padding(.bottom, 8)

            Divider()
                .padding(.horizontal, 14)
                .opacity(0.45)

            if latestItems.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "waveform.circle")
                        .font(.system(size: 26, weight: .light))
                        .foregroundColor(ADTheme.accent.opacity(0.45))
                    Text("长按底部红色麦克风说话，或点输入框打字")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.secondary)
                    Text("最新 2 条记录会完整展示在这里，轻点即可复制")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary.opacity(0.75))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
                .padding(.horizontal, 16)
            } else {
                // Non-scrolling fixed stack of the latest 2 items so the top row
                // is never clipped half-line by a ScrollView boundary.
                VStack(spacing: 0) {
                    ForEach(Array(latestItems.enumerated()), id: \.element.id) { index, item in
                        Button {
                            store.copyToClipboard(item.displayText, label: "已复制")
                        } label: {
                            HStack(alignment: .center, spacing: 10) {
                                Image(systemName: item.symbolName)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundColor(item.ok ? (index == 0 ? ADTheme.accent : .secondary) : .orange)
                                    .frame(width: 26, height: 26)
                                    .background(
                                        (item.ok ? (index == 0 ? ADTheme.accent : Color.secondary) : Color.orange)
                                            .opacity(0.12)
                                    )
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.displayText)
                                        .font(.system(size: index == 0 ? 14.5 : 13.5, weight: index == 0 ? .medium : .regular))
                                        .foregroundColor(index == 0 ? .primary : .primary.opacity(0.84))
                                        .lineLimit(2)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .multilineTextAlignment(.leading)

                                    HStack(spacing: 7) {
                                        Text(Self.timeFormatter.string(from: item.timestamp))
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundColor(.secondary)
                                        if item.kind == .image {
                                            Text(item.pasted ? "已贴到输入区" : "已存剪贴板")
                                                .font(.system(size: 10, weight: .medium))
                                                .foregroundColor(.secondary)
                                        } else if item.summary == "iOS 语音草稿" {
                                            Text("iOS 草稿")
                                                .font(.system(size: 10, weight: .medium))
                                                .foregroundColor(ADTheme.accent.opacity(0.9))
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
                                    .foregroundColor(.secondary.opacity(0.5))
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if index < latestItems.count - 1 {
                            Divider()
                                .padding(.leading, 50)
                                .padding(.trailing, 14)
                                .opacity(0.45)
                        }
                    }
                }
                .padding(.vertical, 3)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .adGlassCard(cornerRadius: ADTheme.Radius.card)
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
                                        .foregroundColor(item.ok ? ADTheme.accent : .orange)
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
                                            store.appendTextToDraft(item.text)
                                            store.showToast("已填入草稿框", style: .success)
                                            presentationMode.wrappedValue.dismiss()
                                        } label: {
                                            Label("填入草稿", systemImage: "square.and.pencil")
                                                .font(.caption)
                                        }
                                        .buttonStyle(.borderless)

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
                                .foregroundColor(ADTheme.accent)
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
        .accentColor(ADTheme.accent)
    }
}
