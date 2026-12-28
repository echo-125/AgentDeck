import SwiftUI

struct EditingDeskView: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                // Left 3x2 punctuation + arrow cluster
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        punctKey(label: "，", key: "comma")
                        arrowKey(symbol: "arrow.up", key: "up")
                        punctKey(label: "。", key: "period")
                    }
                    HStack(spacing: 8) {
                        arrowKey(symbol: "arrow.left", key: "left")
                        arrowKey(symbol: "arrow.down", key: "down")
                        arrowKey(symbol: "arrow.right", key: "right")
                    }
                }
                .frame(maxWidth: .infinity)

                // Right tall Backspace & Enter
                VStack(spacing: 8) {
                    RepeatKeyButton(repeatsWhileHeld: true, action: {
                        store.sendKey("backspace", repeatCount: 1)
                    }) { pressed in
                        HStack(spacing: 5) {
                            Image(systemName: "delete.left")
                                .font(.system(size: 16, weight: .semibold))
                            Text("退格")
                                .font(.system(size: 14, weight: .semibold))
                        }
                        .foregroundColor(.primary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(
                            pressed
                                ? Color.primary.opacity(0.14)
                                : Color(UIColor.secondarySystemGroupedBackground)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .stroke(Color.primary.opacity(0.06), lineWidth: 1)
                        )
                        .scaleEffect(pressed ? 0.96 : 1.0)
                    }
                    .frame(height: 54)

                    RepeatKeyButton(repeatsWhileHeld: false, action: {
                        store.sendKey("enter", repeatCount: 1)
                    }) { pressed in
                        HStack(spacing: 5) {
                            Image(systemName: "return")
                                .font(.system(size: 16, weight: .semibold))
                            Text("回车")
                                .font(.system(size: 14, weight: .semibold))
                        }
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(pressed ? Color.accentColor.opacity(0.8) : Color.accentColor)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .scaleEffect(pressed ? 0.96 : 1.0)
                    }
                    .frame(height: 54)
                }
                .frame(width: 108)
            }

            // Bottom 4 quick action capsules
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
        }
    }

    private func punctKey(label: String, key: String) -> some View {
        RepeatKeyButton(repeatsWhileHeld: false, action: {
            store.sendKey(key, repeatCount: 1)
        }) { pressed in
            Text(label)
                .font(.system(size: 20, weight: .medium))
                .foregroundColor(.primary)
                .frame(maxWidth: .infinity)
                .frame(height: 54)
                .background(
                    pressed
                        ? Color.primary.opacity(0.14)
                        : Color(UIColor.secondarySystemGroupedBackground)
                )
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(Color.primary.opacity(0.06), lineWidth: 1)
                )
                .scaleEffect(pressed ? 0.95 : 1.0)
        }
    }

    private func arrowKey(symbol: String, key: String) -> some View {
        RepeatKeyButton(repeatsWhileHeld: true, action: {
            store.sendKey(key, repeatCount: 1)
        }) { pressed in
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(.primary)
                .frame(maxWidth: .infinity)
                .frame(height: 54)
                .background(
                    pressed
                        ? Color.primary.opacity(0.14)
                        : Color(UIColor.secondarySystemGroupedBackground)
                )
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(Color.primary.opacity(0.06), lineWidth: 1)
                )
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
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(tint)
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(Color.primary.opacity(0.06), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
}
