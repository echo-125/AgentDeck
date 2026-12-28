import SwiftUI

struct OCRPreviewSheet: View {
    @Binding var text: String
    var onSend: (String, Bool) -> Void
    var onCopy: (String) -> Void

    @Environment(\.presentationMode) private var presentationMode
    @State private var sendWithEnter: Bool = false

    var body: some View {
        NavigationView {
            VStack(spacing: 14) {
                TextEditor(text: $text)
                    .font(.body)
                    .padding(8)
                    .background(Color(UIColor.secondarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                    )

                Toggle(isOn: $sendWithEnter) {
                    Text("注入后附带回车")
                        .font(.subheadline)
                }
                .padding(.horizontal, 4)

                HStack(spacing: 12) {
                    Button {
                        onCopy(text)
                    } label: {
                        HStack {
                            Image(systemName: "doc.on.doc")
                            Text("复制")
                        }
                        .font(.system(size: 15, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                    }
                    .buttonStyle(.bordered)

                    Button {
                        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !cleaned.isEmpty else { return }
                        onSend(text, sendWithEnter)
                        presentationMode.wrappedValue.dismiss()
                    } label: {
                        HStack {
                            Image(systemName: "paperplane.fill")
                            Text("注入电脑")
                        }
                        .font(.system(size: 15, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(16)
            .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("OCR 识字结果")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        presentationMode.wrappedValue.dismiss()
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}
