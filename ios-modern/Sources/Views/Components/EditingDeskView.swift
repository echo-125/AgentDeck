import SwiftUI

struct EditingDeskView: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        VStack(spacing: 10) {
            // Top quick-action toolbar (strictly uniform height & elevated surface)
            HStack(spacing: 8) {
                actionCapsule(
                    title: "拍照/相册",
                    symbol: "photo.on.rectangle.angled",
                    tint: .blue
                ) {
                    HapticsManager.shared.keyTap()
                    store.showMediaSourceDialog = .sendImage
                }

                actionCapsule(
                    title: "扫字 OCR",
                    symbol: "text.viewfinder",
                    tint: .purple
                ) {
                    HapticsManager.shared.keyTap()
                    store.showMediaSourceDialog = .ocr
                }

                actionCapsule(
                    title: "发剪贴板",
                    symbol: "doc.on.clipboard",
                    tint: .teal
                ) {
                    HapticsManager.shared.keyTap()
                    store.sendClipboardToPC()
                }

                actionCapsule(
                    title: "撤销",
                    symbol: "arrow.uturn.backward",
                    tint: .orange
                ) {
                    store.sendKey("undo", repeatCount: 1)
                }
            }

            // Directional & punctuation keypad + tall Backspace / Enter column
            HStack(spacing: 9) {
                VStack(spacing: 9) {
                    HStack(spacing: 9) {
                        punctKey(symbol: "，", caption: "逗号", key: "comma", offsetX: 5, offsetY: -3)
                        arrowKey(symbol: "arrow.up", key: "up")
                        punctKey(symbol: "。", caption: "句号", key: "period", offsetX: 5, offsetY: -4)
                    }
                    HStack(spacing: 9) {
                        arrowKey(symbol: "arrow.left", key: "left")
                        arrowKey(symbol: "arrow.down", key: "down")
                        arrowKey(symbol: "arrow.right", key: "right")
                    }
                }
                .frame(maxWidth: .infinity)

                VStack(spacing: 9) {
                    RepeatKeyButton(repeatsWhileHeld: true, action: {
                        store.sendKey("backspace", repeatCount: 1)
                    }) { pressed in
                        HStack(spacing: 5) {
                            Image(systemName: "delete.left")
                                .font(.system(size: 16, weight: .semibold))
                            Text("退格")
                                .font(.system(size: 15, weight: .semibold))
                        }
                        .foregroundColor(.primary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 58)
                        .background(
                            pressed
                                ? Color.primary.opacity(0.14)
                                : Color(UIColor.secondarySystemGroupedBackground)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 15, style: .continuous)
                                .stroke(Color.primary.opacity(0.06), lineWidth: 0.5)
                        )
                        .shadow(color: Color.black.opacity(0.035), radius: 3, y: 1)
                        .scaleEffect(pressed ? 0.96 : 1.0)
                    }

                    RepeatKeyButton(repeatsWhileHeld: false, action: {
                        store.sendKey("enter", repeatCount: 1)
                    }) { pressed in
                        HStack(spacing: 5) {
                            Image(systemName: "return")
                                .font(.system(size: 16, weight: .semibold))
                            Text("回车")
                                .font(.system(size: 15, weight: .semibold))
                        }
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 58)
                        .background(pressed ? Color.accentColor.opacity(0.82) : Color.accentColor)
                        .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                        .shadow(color: Color.accentColor.opacity(0.24), radius: 5, y: 2)
                        .scaleEffect(pressed ? 0.96 : 1.0)
                    }
                }
                .frame(width: 98)
            }
        }
    }

    private func punctKey(
        symbol: String,
        caption: String,
        key: String,
        offsetX: CGFloat,
        offsetY: CGFloat
    ) -> some View {
        RepeatKeyButton(repeatsWhileHeld: false, action: {
            store.sendKey(key, repeatCount: 1)
        }) { pressed in
            VStack(spacing: 0) {
                Text(symbol)
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundColor(.primary)
                    .offset(x: offsetX, y: offsetY)
                    .frame(height: 24)
                Text(caption)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 58)
            .background(
                pressed
                    ? Color.primary.opacity(0.14)
                    : Color(UIColor.secondarySystemGroupedBackground)
            )
            .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .stroke(Color.primary.opacity(0.06), lineWidth: 0.5)
            )
            .shadow(color: Color.black.opacity(0.035), radius: 3, y: 1)
            .scaleEffect(pressed ? 0.95 : 1.0)
        }
    }

    private func arrowKey(symbol: String, key: String) -> some View {
        RepeatKeyButton(repeatsWhileHeld: true, action: {
            store.sendKey(key, repeatCount: 1)
        }) { pressed in
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(.primary)
                .frame(maxWidth: .infinity)
                .frame(height: 58)
                .background(
                    pressed
                        ? Color.primary.opacity(0.14)
                        : Color(UIColor.secondarySystemGroupedBackground)
                )
                .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .stroke(Color.primary.opacity(0.06), lineWidth: 0.5)
                )
                .shadow(color: Color.black.opacity(0.035), radius: 3, y: 1)
                .scaleEffect(pressed ? 0.95 : 1.0)
        }
    }

    private func actionCapsule(
        title: String,
        symbol: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(tint)
                    .frame(height: 20)
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 62)
            .background(Color(UIColor.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .stroke(Color.primary.opacity(0.06), lineWidth: 0.5)
            )
            .shadow(color: Color.black.opacity(0.035), radius: 3, y: 1)
        }
        .buttonStyle(.plain)
    }
}
