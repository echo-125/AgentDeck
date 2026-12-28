import SwiftUI

struct PhraseDeckView: View {
    @EnvironmentObject private var store: AppStore
    @State private var editingPhrase: PhraseItem?
    @State private var isCreating = false

    private let columns = [
        GridItem(.flexible(), spacing: 9),
        GridItem(.flexible(), spacing: 9),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("点击直发 · 长按编辑")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                Spacer()
                Button {
                    HapticsManager.shared.keyTap()
                    isCreating = true
                    editingPhrase = PhraseItem(title: "", kind: .text, content: "", sendEnter: true, symbolName: "paperplane")
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "plus.circle.fill")
                        Text("新增")
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.accentColor)
                }
                .buttonStyle(.plain)
            }

            ScrollView(showsIndicators: false) {
                LazyVGrid(columns: columns, spacing: 9) {
                    ForEach(store.phrases) { phrase in
                        phraseCard(phrase)
                    }
                }
                .padding(.vertical, 1)
            }
            .frame(height: 168)
        }
        .sheet(item: $editingPhrase) { phrase in
            PhraseEditorSheet(phrase: phrase, isNew: isCreating) { saved in
                store.upsertPhrase(saved)
            } onDelete: { id in
                store.deletePhrase(id: id)
            }
        }
    }

    private func phraseCard(_ phrase: PhraseItem) -> some View {
        Button {
            store.sendPhrase(phrase)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Image(systemName: phrase.symbolName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(phrase.kind == .key ? .orange : .accentColor)
                    Spacer()
                    if phrase.kind == .text && phrase.sendEnter {
                        Text("↵")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(.secondary)
                    } else if phrase.kind == .key {
                        Text("KEY")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundColor(.orange)
                    }
                }

                Text(phrase.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.primary)
                    .lineLimit(1)

                if phrase.kind == .text && phrase.content != phrase.title {
                    Text(phrase.content)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(11)
            .frame(maxWidth: .infinity, minHeight: 68, alignment: .topLeading)
            .background(Color(UIColor.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .stroke(Color.primary.opacity(0.06), lineWidth: 0.5)
            )
            .shadow(color: Color.black.opacity(0.035), radius: 3, y: 1)
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                isCreating = false
                editingPhrase = phrase
            } label: {
                Label("编辑", systemImage: "pencil")
            }

            Button(role: .destructive) {
                store.deletePhrase(id: phrase.id)
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }
}

struct PhraseEditorSheet: View {
    @State var phrase: PhraseItem
    let isNew: Bool
    var onSave: (PhraseItem) -> Void
    var onDelete: (UUID) -> Void

    @Environment(\.presentationMode) private var presentationMode

    private let supportedKeys = [
        "tab", "esc", "space", "enter", "backspace",
        "delete", "undo", "comma", "period",
        "up", "down", "left", "right",
    ]

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("卡片设置")) {
                    TextField("标题（例如：继续）", text: $phrase.title)
                    Picker("类型", selection: $phrase.kind) {
                        ForEach(PhraseKind.allCases, id: \.self) { kind in
                            Text(kind.label).tag(kind)
                        }
                    }
                    .onChange(of: phrase.kind) { newKind in
                        if newKind == .key && !supportedKeys.contains(phrase.content.lowercased()) {
                            phrase.content = "tab"
                            phrase.symbolName = "command"
                        } else if newKind == .text {
                            phrase.symbolName = "paperplane"
                        }
                    }
                }

                if phrase.kind == .text {
                    Section(header: Text("发送内容")) {
                        TextEditor(text: $phrase.content)
                            .frame(minHeight: 90)
                        Toggle("发送后附带回车", isOn: $phrase.sendEnter)
                    }
                } else {
                    Section(header: Text("按键动作")) {
                        Picker("选择按键", selection: $phrase.content) {
                            ForEach(supportedKeys, id: \.self) { key in
                                Text(key).tag(key)
                            }
                        }
                    }
                }

                if !isNew {
                    Section {
                        Button(role: .destructive) {
                            onDelete(phrase.id)
                            presentationMode.wrappedValue.dismiss()
                        } label: {
                            HStack {
                                Spacer()
                                Text("删除此短语")
                                Spacer()
                            }
                        }
                    }
                }
            }
            .navigationTitle(isNew ? "新增短语" : "编辑短语")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        presentationMode.wrappedValue.dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        var copy = phrase
                        let trimmedTitle = copy.title.trimmingCharacters(in: .whitespacesAndNewlines)
                        let trimmedContent = copy.content.trimmingCharacters(in: .whitespacesAndNewlines)
                        if trimmedTitle.isEmpty {
                            copy.title = trimmedContent
                        }
                        onSave(copy)
                        presentationMode.wrappedValue.dismiss()
                    }
                    .disabled(phrase.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}
