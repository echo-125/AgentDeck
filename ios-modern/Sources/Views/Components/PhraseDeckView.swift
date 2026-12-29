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
        let keyPhrases = store.phrases.filter { $0.kind == .key }
        let textPhrases = store.phrases.filter { $0.kind == .text }

        return ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 11) {
                HStack {
                    Text("点击直发 · 长按编辑")
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                    Spacer()
                    Button {
                        ADHapticManager.shared.keyTap()
                        isCreating = true
                        editingPhrase = PhraseItem(title: "", kind: .text, content: "", sendEnter: true, symbolName: "paperplane")
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "plus.circle.fill")
                            Text("新增")
                        }
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(ADTheme.accent)
                    }
                    .buttonStyle(.adPressable)
                }
                .padding(.horizontal, 2)

                if !keyPhrases.isEmpty {
                    ADHorizontalShelf(spacing: 7, verticalPadding: 2) {
                        ForEach(keyPhrases) { phrase in
                            keyShelfChip(phrase)
                        }
                    }
                }

                LazyVGrid(columns: columns, spacing: 9) {
                    ForEach(textPhrases) { phrase in
                        phraseCard(phrase)
                    }
                }
            }
            .padding(.top, 2)
            .padding(.bottom, 22)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .sheet(item: $editingPhrase) { phrase in
            PhraseEditorSheet(phrase: phrase, isNew: isCreating) { saved in
                store.upsertPhrase(saved)
            } onDelete: { id in
                store.deletePhrase(id: id)
            }
        }
    }

    private func keyShelfChip(_ phrase: PhraseItem) -> some View {
        Button {
            store.sendPhrase(phrase)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: phrase.symbolName)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(.orange)
                Text(phrase.title)
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundColor(.primary)
            }
            .padding(.horizontal, 13)
            .frame(height: 36)
            .adChipSurface(tint: .orange)
        }
        .buttonStyle(.adPressable(scale: 0.93))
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

    private func phraseCard(_ phrase: PhraseItem) -> some View {
        Button {
            store.sendPhrase(phrase)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Image(systemName: phrase.symbolName)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(ADTheme.accent)
                    Spacer()
                    if phrase.sendEnter {
                        Text("↵")
                            .font(.system(size: 11.5, weight: .bold))
                            .foregroundColor(.secondary)
                    }
                }

                Text(phrase.title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(.primary)
                    .lineLimit(1)

                if phrase.content != phrase.title {
                    Text(phrase.content)
                        .font(.system(size: 10.5))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(11)
            .frame(maxWidth: .infinity, minHeight: 72, alignment: .topLeading)
            .adKeySurface(cornerRadius: ADTheme.Radius.standard)
        }
        .buttonStyle(.adPressable(scale: 0.96))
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
        .accentColor(ADTheme.accent)
    }
}
