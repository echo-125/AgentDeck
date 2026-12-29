import SwiftUI

struct EditingDeskView: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        VStack(spacing: 9) {
            // 1. Directional & punctuation keypad + Backspace / Enter column
            HStack(spacing: 8) {
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        punctKey(symbol: "，", caption: "逗号", key: "comma", offsetX: 5, offsetY: -3)
                        arrowKey(symbol: "arrow.up", key: "up")
                        punctKey(symbol: "。", caption: "句号", key: "period", offsetX: 5, offsetY: -4)
                    }
                    HStack(spacing: 8) {
                        arrowKey(symbol: "arrow.left", key: "left")
                        arrowKey(symbol: "arrow.down", key: "down")
                        arrowKey(symbol: "arrow.right", key: "right")
                    }
                }
                .frame(maxWidth: .infinity)

                VStack(spacing: 8) {
                    RepeatKeyButton(repeatsWhileHeld: true, action: {
                        store.sendKey("backspace", repeatCount: 1)
                    }) { pressed in
                        HStack(spacing: 5) {
                            Image(systemName: "delete.left")
                                .font(.system(size: 15, weight: .semibold))
                            Text("退格")
                                .font(.system(size: 14, weight: .semibold))
                        }
                        .foregroundColor(.primary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 54)
                        .adGlassButton(cornerRadius: ADTheme.Radius.key, shadow: !pressed)
                        .scaleEffect(pressed ? 0.95 : 1.0)
                        .opacity(pressed ? 0.8 : 1.0)
                    }

                    RepeatKeyButton(repeatsWhileHeld: false, action: {
                        store.sendKey("enter", repeatCount: 1)
                    }) { pressed in
                        HStack(spacing: 5) {
                            Image(systemName: "return")
                                .font(.system(size: 15, weight: .semibold))
                            Text("回车")
                                .font(.system(size: 14, weight: .semibold))
                        }
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 54)
                        .background(
                            RoundedRectangle(cornerRadius: ADTheme.Radius.key, style: .continuous)
                                .fill(ADTheme.accentGradient)
                        )
                        .shadow(color: ADTheme.accent.opacity(pressed ? 0.16 : 0.30), radius: 7, y: 2)
                        .scaleEffect(pressed ? 0.95 : 1.0)
                    }
                }
                .frame(width: 92)
            }

            // 2. Compact horizontal glass symbol shelf (smart-routes to draft or PC)
            ADHorizontalShelf(spacing: 6, verticalPadding: 1) {
                ForEach(ADSymbolCatalog.quickShelf(nextSeq: store.nextSequenceNumber)) { item in
                    symbolShelfChip(item)
                }
            }

            // 3. Quick actions row (4 balanced glass capsules)
            HStack(spacing: 8) {
                actionCapsule(
                    title: "拍照/相册",
                    symbol: "photo.on.rectangle.angled",
                    tint: .blue
                ) {
                    ADHapticManager.shared.keyTap()
                    store.showMediaSourceDialog = .sendImage
                }

                actionCapsule(
                    title: "扫字 OCR",
                    symbol: "text.viewfinder",
                    tint: .purple
                ) {
                    ADHapticManager.shared.keyTap()
                    store.showMediaSourceDialog = .ocr
                }

                actionCapsule(
                    title: "发剪贴板",
                    symbol: "doc.on.clipboard",
                    tint: .teal
                ) {
                    ADHapticManager.shared.keyTap()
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

    private func symbolShelfChip(_ item: ADSymbolItem) -> some View {
        Button {
            store.insertSymbol(item)
        } label: {
            HStack(spacing: 3) {
                Text(item.display)
                    .font(.system(size: 13.5, weight: .semibold, design: item.isSmartSequence ? .monospaced : .default))
                    .foregroundColor(item.isSmartSequence ? ADTheme.accent : .primary)
                if item.isSmartSequence {
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundColor(ADTheme.accent.opacity(0.75))
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 32)
            .adGlassCapsule(.button, tint: item.isSmartSequence ? ADTheme.accent : nil, shadow: false)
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
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundColor(.primary)
                    .offset(x: offsetX, y: offsetY)
                    .frame(height: 22)
                Text(caption)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 54)
            .adGlassButton(cornerRadius: ADTheme.Radius.key, shadow: !pressed)
            .scaleEffect(pressed ? 0.94 : 1.0)
            .opacity(pressed ? 0.8 : 1.0)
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
                .adGlassButton(cornerRadius: ADTheme.Radius.key, shadow: !pressed)
                .scaleEffect(pressed ? 0.94 : 1.0)
                .opacity(pressed ? 0.8 : 1.0)
        }
    }

    private func actionCapsule(
        title: String,
        symbol: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(tint)
                    .frame(height: 19)
                Text(title)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.84)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 54)
            .adGlassButton(cornerRadius: ADTheme.Radius.key)
        }
        .buttonStyle(.adPressable)
    }
}
