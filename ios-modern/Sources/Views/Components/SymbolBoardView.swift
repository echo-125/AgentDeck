import SwiftUI

/// Dedicated `符号板` tab featuring sequence numbers (with smart incrementing `1. → 2. → 3.`),
/// paired brackets/quotes (optional auto-center cursor), Chinese punctuation, and coding symbols.
struct SymbolBoardView: View {
    @EnvironmentObject private var store: AppStore

    private let compactColumns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 6)
    private let codingColumns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 7)

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Routing indicator + paired auto-center switch
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    Image(systemName: routeToDraft ? "square.and.pencil" : "desktopcomputer")
                        .font(.system(size: 10, weight: .semibold))
                    Text(routeToDraft ? "写入草稿框" : "直发电脑光标")
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundColor(routeToDraft ? ADTheme.accent : .secondary)

                Spacer()

                Button {
                    var updated = store.settings
                    updated.pairedAutoCenterCursor.toggle()
                    store.updateSettings(updated)
                    ADHapticManager.shared.selectionTick()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: store.settings.pairedAutoCenterCursor ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 11))
                        Text("括号光标居中")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundColor(store.settings.pairedAutoCenterCursor ? ADTheme.accent : .secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(
                        store.settings.pairedAutoCenterCursor
                            ? ADTheme.accent.opacity(0.12)
                            : Color.primary.opacity(0.06)
                    )
                    .clipShape(Capsule())
                }
                .buttonStyle(.adPressable)
            }
            .padding(.horizontal, 2)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 10) {
                    sectionHeader("序号符", trailing: "长按 \(store.nextSequenceNumber). 重置")
                    LazyVGrid(columns: compactColumns, spacing: 6) {
                        ForEach(ADSymbolCatalog.sequenceItems(nextSeq: store.nextSequenceNumber)) { item in
                            symbolCell(item, highlighted: item.isSmartSequence)
                        }
                    }

                    sectionHeader("成对括号与引号")
                    LazyVGrid(columns: compactColumns, spacing: 6) {
                        ForEach(ADSymbolCatalog.pairedItems) { item in
                            symbolCell(item, highlighted: false)
                        }
                    }

                    sectionHeader("中文标点")
                    LazyVGrid(columns: compactColumns, spacing: 6) {
                        ForEach(ADSymbolCatalog.chinesePunctuationItems) { item in
                            symbolCell(item, highlighted: false)
                        }
                    }

                    sectionHeader("编程与效率")
                    LazyVGrid(columns: codingColumns, spacing: 6) {
                        ForEach(ADSymbolCatalog.codingSymbolItems) { item in
                            symbolCell(item, highlighted: false, compact: true)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(height: 184)
        }
    }

    private var routeToDraft: Bool {
        store.isDraftFocused || !store.draftText.isEmpty
    }

    private func sectionHeader(_ title: String, trailing: String? = nil) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.secondary)
            Spacer()
            if let trailing = trailing {
                Text(trailing)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary.opacity(0.8))
            }
        }
        .padding(.horizontal, 2)
    }

    private func symbolCell(_ item: ADSymbolItem, highlighted: Bool, compact: Bool = false) -> some View {
        Button {
            store.insertSymbol(item)
        } label: {
            Text(item.display)
                .font(.system(size: compact ? 13 : 14, weight: highlighted ? .bold : .medium, design: highlighted || compact ? .monospaced : .default))
                .foregroundColor(highlighted ? ADTheme.accent : .primary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity)
                .frame(height: 36)
                .adGlassButton(
                    cornerRadius: 10,
                    tint: highlighted ? ADTheme.accent : nil,
                    shadow: false
                )
        }
        .buttonStyle(.adPressable(scale: 0.92))
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.65)
                .onEnded { _ in
                    if item.isSmartSequence {
                        store.resetSmartSequence()
                    }
                }
        )
    }
}
