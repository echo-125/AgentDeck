import SwiftUI

/// Dedicated scrollable `符号板` tab featuring sequence numbers (smart incrementing `1. → 2. → 3.`
/// with one-tap `↺ 重置` button and native `.contextMenu`), paired brackets/quotes, Chinese punctuation,
/// and coding symbols. Zero live backdrop blur and zero competing `LongPressGesture` recognizers.
struct SymbolBoardView: View {
    @EnvironmentObject private var store: AppStore

    private let compactColumns = Array(repeating: GridItem(.flexible(), spacing: 7), count: 6)
    private let codingColumns = Array(repeating: GridItem(.flexible(), spacing: 7), count: 7)

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 12) {
                // Routing indicator + paired auto-center switch
                HStack(spacing: 8) {
                    HStack(spacing: 4) {
                        Image(systemName: routeToDraft ? "square.and.pencil" : "desktopcomputer")
                            .font(.system(size: 11, weight: .semibold))
                        Text(routeToDraft ? "写入草稿框" : "直发电脑光标")
                            .font(.system(size: 11.5, weight: .medium))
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
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .adChipSurface(tint: store.settings.pairedAutoCenterCursor ? ADTheme.accent : nil)
                    }
                    .buttonStyle(.adPressable)
                }
                .padding(.horizontal, 2)

                // Sequence section header with clickable one-tap Reset button
                HStack(spacing: 8) {
                    Text("序号符")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(.secondary)

                    Spacer()

                    let canReset = store.nextSequenceNumber > 1
                    Button {
                        store.resetSmartSequence()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.counterclockwise")
                                .font(.system(size: 10, weight: .bold))
                            Text(canReset ? "重置 (当前 \(store.nextSequenceNumber).)" : "已重置 1.")
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        .foregroundColor(canReset ? ADTheme.accent : .secondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3.5)
                        .adChipSurface(tint: canReset ? ADTheme.accent : nil)
                    }
                    .buttonStyle(.adPressable)
                    .disabled(!canReset)
                    .opacity(canReset ? 1.0 : 0.55)
                }
                .padding(.horizontal, 2)

                LazyVGrid(columns: compactColumns, spacing: 7) {
                    ForEach(ADSymbolCatalog.sequenceItems(nextSeq: store.nextSequenceNumber)) { item in
                        symbolCell(item, highlighted: item.isSmartSequence)
                    }
                }

                sectionHeader("成对括号与引号")
                LazyVGrid(columns: compactColumns, spacing: 7) {
                    ForEach(ADSymbolCatalog.pairedItems) { item in
                        symbolCell(item, highlighted: false)
                    }
                }

                sectionHeader("中文标点")
                LazyVGrid(columns: compactColumns, spacing: 7) {
                    ForEach(ADSymbolCatalog.chinesePunctuationItems) { item in
                        symbolCell(item, highlighted: false)
                    }
                }

                sectionHeader("编程与效率")
                LazyVGrid(columns: codingColumns, spacing: 7) {
                    ForEach(ADSymbolCatalog.codingSymbolItems) { item in
                        symbolCell(item, highlighted: false, compact: true)
                    }
                }
            }
            .padding(.top, 2)
            .padding(.bottom, 22)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var routeToDraft: Bool {
        store.isDraftFocused || !store.draftText.isEmpty
    }

    private func sectionHeader(_ title: String) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(.secondary)
            Spacer()
        }
        .padding(.horizontal, 2)
    }

    @ViewBuilder
    private func symbolCell(_ item: ADSymbolItem, highlighted: Bool, compact: Bool = false) -> some View {
        let cell = Button {
            store.insertSymbol(item)
        } label: {
            Text(item.display)
                .font(.system(size: compact ? 13.5 : 15, weight: highlighted ? .bold : .medium, design: highlighted || compact ? .monospaced : .default))
                .foregroundColor(highlighted ? ADTheme.accent : .primary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity)
                .frame(height: 40)
                .adKeySurface(
                    cornerRadius: 11,
                    tint: highlighted ? ADTheme.accent : nil
                )
        }
        .buttonStyle(.adPressable(scale: 0.92))

        if item.isSmartSequence {
            cell.contextMenu {
                Button {
                    store.resetSmartSequence()
                } label: {
                    Label("重置序号为 1.", systemImage: "arrow.counterclockwise")
                }
            }
        } else {
            cell
        }
    }
}
