import SwiftUI

struct DebugConsoleView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.presentationMode) private var presentationMode

    var embedInNavigation: Bool = false

    @State private var selectedCategory: LogCategory = .all
    @State private var searchText: String = ""
    @State private var exportedURL: URL?

    var body: some View {
        if embedInNavigation {
            NavigationView {
                content
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭") {
                                presentationMode.wrappedValue.dismiss()
                            }
                        }
                        ToolbarItem(placement: .navigationBarTrailing) {
                            NavigationLink {
                                ProtocolProbeView()
                            } label: {
                                Text("探针")
                            }
                        }
                    }
            }
            .navigationViewStyle(.stack)
        } else {
            content
        }
    }

    private var content: some View {
        let filtered = store.logger.filteredEntries(category: selectedCategory, search: searchText)

        return VStack(spacing: 0) {
            if let crash = store.lastCrashReport {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.white)
                    Text("检测到上次崩溃日志")
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundColor(.white)
                    Spacer()
                    Button("复制") {
                        store.copyToClipboard(crash, label: "已复制崩溃日志")
                    }
                    .font(.caption)
                    .foregroundColor(.white)
                    Button("清除") {
                        store.clearCrashReport()
                    }
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.85))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.red)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(LogCategory.allCases) { cat in
                        Button {
                            selectedCategory = cat
                            ADHapticManager.shared.selectionTick()
                        } label: {
                            Text(cat.rawValue)
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(
                                    selectedCategory == cat ? Color.orange : Color(UIColor.tertiarySystemFill)
                                )
                                .foregroundColor(selectedCategory == cat ? .white : .primary)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.secondary)
                    .font(.caption)
                TextField("筛选关键词…", text: $searchText)
                    .font(.caption)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.secondary)
                            .font(.caption)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color(UIColor.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(.horizontal, 12)
            .padding(.bottom, 8)

            Divider()

            if filtered.isEmpty {
                Spacer()
                Text("暂无匹配日志")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(filtered.reversed()) { entry in
                            HStack(alignment: .top, spacing: 6) {
                                Text(entry.formattedTime)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundColor(.secondary)
                                Text(entry.category.rawValue)
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundColor(color(for: entry.category))
                                    .frame(width: 38, alignment: .leading)
                                Text(entry.message)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(.primary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 2)
                        }
                    }
                    .padding(.vertical, 8)
                }
            }

            Divider()

            HStack(spacing: 8) {
                Button {
                    let text = store.logger.formattedText(for: selectedCategory, search: searchText)
                    guard !text.isEmpty else {
                        store.showToast("无日志可复制", style: .warning)
                        return
                    }
                    store.copyToClipboard(text, label: "已复制 \(filtered.count) 条日志")
                } label: {
                    Text("复制全部")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.bordered)

                Button {
                    if let url = store.logger.exportLogFile(category: selectedCategory, search: searchText) {
                        exportedURL = url
                    }
                } label: {
                    Text("导出 .txt")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.bordered)

                Button {
                    store.sendLogsToPC(category: selectedCategory, search: searchText)
                } label: {
                    Text("发到电脑")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)

                Button(role: .destructive) {
                    store.logger.clear()
                    ADHapticManager.shared.keyTap()
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 13))
                        .padding(.vertical, 8)
                        .padding(.horizontal, 8)
                }
                .buttonStyle(.bordered)
            }
            .padding(10)
            .background(Color(UIColor.secondarySystemGroupedBackground))
        }
        .background(Color(UIColor.systemGroupedBackground))
        .navigationTitle("日志控制台 (\(filtered.count))")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: Binding(
            get: { exportedURL != nil },
            set: { if !$0 { exportedURL = nil } }
        )) {
            if let url = exportedURL {
                ActivityShareSheet(activityItems: [url])
            }
        }
    }

    private func color(for category: LogCategory) -> Color {
        switch category {
        case .net: return .blue
        case .audio: return .purple
        case .proto: return .green
        case .ui: return .secondary
        case .err: return .red
        case .all: return .primary
        }
    }
}
