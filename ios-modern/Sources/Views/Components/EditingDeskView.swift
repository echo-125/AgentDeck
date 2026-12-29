import SwiftUI

struct EditingDeskView: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 12) {
                // 1. Directional & punctuation keypad + Backspace / Enter column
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
                            .frame(height: 62)
                            .adKeySurface(cornerRadius: ADTheme.Radius.key, pressed: pressed)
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
                            .frame(height: 62)
                            .background(
                                RoundedRectangle(cornerRadius: ADTheme.Radius.key, style: .continuous)
                                    .fill(ADTheme.accentGradient)
                            )
                            .scaleEffect(pressed ? 0.96 : 1.0)
                            .opacity(pressed ? 0.86 : 1.0)
                        }
                    }
                    .frame(width: 96)
                }

                // 2. Compact horizontal symbol shelf (zero backdrop blur, smart-routes to draft or PC)
                ADHorizontalShelf(spacing: 7, verticalPadding: 2) {
                    ForEach(ADSymbolCatalog.quickShelf(nextSeq: store.nextSequenceNumber)) { item in
                        symbolShelfChip(item)
                    }
                }

                // 3. Quick actions row (4 balanced lightweight capsules)
                HStack(spacing: 9) {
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
            .padding(.top, 2)
            .padding(.bottom, 16)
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
            .padding(.horizontal, 13)
            .frame(height: 36)
            .adChipSurface(tint: item.isSmartSequence ? ADTheme.accent : nil)
        }
        .buttonStyle(.adPressable(scale: 0.93))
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
            VStack(spacing: 1) {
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
            .frame(height: 62)
            .adKeySurface(cornerRadius: ADTheme.Radius.key, pressed: pressed)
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
                .frame(height: 62)
                .adKeySurface(cornerRadius: ADTheme.Radius.key, pressed: pressed)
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
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(tint)
                    .frame(height: 22)
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.84)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 64)
            .adKeySurface(cornerRadius: ADTheme.Radius.key)
        }
        .buttonStyle(.adPressable)
    }
}
