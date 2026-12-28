import SwiftUI

struct HoldToTalkBar: View {
    @EnvironmentObject private var store: AppStore

    @State private var didLockDuringGesture = false
    @State private var hasTriggeredStart = false
    @State private var dragTranslation: CGSize = .zero

    private let cancelThresholdY: CGFloat = -64
    private let lockThresholdX: CGFloat = 78

    var body: some View {
        VStack(spacing: 10) {
            if store.recordingPhase == .holding || store.recordingPhase == .cancelArmed {
                floatingGestureHint
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            if store.recordingPhase == .locked {
                lockedControlsBar
            } else {
                holdButtonBar
            }
        }
        .onChange(of: store.recordingPhase) { phase in
            if phase == .idle {
                didLockDuringGesture = false
                hasTriggeredStart = false
                dragTranslation = .zero
            }
        }
    }

    private var floatingGestureHint: some View {
        let isCancel = (store.recordingPhase == .cancelArmed)
        return HStack(spacing: 14) {
            HStack(spacing: 6) {
                Image(systemName: isCancel ? "trash.fill" : "arrow.up")
                    .font(.system(size: 13, weight: .bold))
                Text(isCancel ? "松手取消" : "上滑取消")
                    .font(.system(size: 13, weight: .semibold))
            }
            .foregroundColor(isCancel ? .white : .secondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(isCancel ? Color.red : Color(UIColor.secondarySystemGroupedBackground))
            .clipShape(Capsule())
            .shadow(color: isCancel ? Color.red.opacity(0.35) : Color.clear, radius: 8, y: 3)

            if !isCancel {
                HStack(spacing: 6) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 12, weight: .semibold))
                    Text("右滑锁定")
                        .font(.system(size: 13, weight: .medium))
                }
                .foregroundColor(.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(UIColor.secondarySystemGroupedBackground))
                .clipShape(Capsule())
            }
        }
    }

    private var holdButtonBar: some View {
        let isActive = (store.recordingPhase == .holding || store.recordingPhase == .cancelArmed)
        let isCancel = (store.recordingPhase == .cancelArmed)
        let isProcessing = (store.recordingPhase == .processing)

        return ZStack {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(backgroundColor(isActive: isActive, isCancel: isCancel, isProcessing: isProcessing))
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .stroke(Color.primary.opacity(isActive ? 0.0 : 0.08), lineWidth: 1)
                )

            if isActive {
                HStack(spacing: 12) {
                    Text(formatDuration(store.recordingElapsed))
                        .font(.system(size: 15, weight: .bold, design: .monospaced))
                        .foregroundColor(.white)
                        .frame(width: 48, alignment: .leading)

                    waveformCanvas(tint: .white)
                        .frame(height: 30)

                    Image(systemName: isCancel ? "xmark.circle.fill" : "waveform")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundColor(.white)
                }
                .padding(.horizontal, 18)
            } else if isProcessing {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("正在识别…")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.primary)
                }
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundColor(store.connectionStatus.isConnected ? .accentColor : .secondary)
                    Text(store.connectionStatus.isConnected ? "按住说话" : "连接电脑后可语音输入")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(store.connectionStatus.isConnected ? .primary : .secondary)
                }
            }
        }
        .frame(height: 70)
        .scaleEffect(isActive ? 1.015 : 1.0)
        .animation(.easeOut(duration: 0.14), value: store.recordingPhase)
        .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    dragTranslation = value.translation
                    if !hasTriggeredStart && !didLockDuringGesture && store.recordingPhase == .idle {
                        hasTriggeredStart = true
                        store.beginHoldingRecording()
                    }
                    guard store.recordingPhase == .holding || store.recordingPhase == .cancelArmed else {
                        return
                    }
                    if value.translation.height < cancelThresholdY {
                        store.updateCancelArmed(true)
                    } else if value.translation.width > lockThresholdX && value.translation.height > -36 {
                        didLockDuringGesture = true
                        store.lockRecording()
                    } else {
                        store.updateCancelArmed(false)
                    }
                }
                .onEnded { _ in
                    defer {
                        hasTriggeredStart = false
                        dragTranslation = .zero
                    }
                    if didLockDuringGesture {
                        didLockDuringGesture = false
                        return
                    }
                    if store.recordingPhase == .cancelArmed {
                        store.cancelRecording()
                    } else if store.recordingPhase == .holding {
                        store.stopRecordingAndSend()
                    }
                }
        )
    }

    private var lockedControlsBar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                Circle()
                    .fill(Color.red)
                    .frame(width: 9, height: 9)
                Text("已锁定长录")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.primary)
                waveformCanvas(tint: .accentColor)
                    .frame(height: 26)
                Text(formatDuration(store.recordingElapsed))
                    .font(.system(size: 14, weight: .bold, design: .monospaced))
                    .foregroundColor(.primary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

            HStack(spacing: 12) {
                Button {
                    store.cancelRecording()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "xmark")
                        Text("取消")
                    }
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.red)
                    .frame(maxWidth: .infinity)
                    .frame(height: 54)
                    .background(Color.red.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .buttonStyle(.plain)

                Button {
                    store.stopRecordingAndSend()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "paperplane.fill")
                        Text("完成发送")
                    }
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 54)
                    .background(Color.accentColor)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func waveformCanvas(tint: Color) -> some View {
        let samples = store.waveformSamples
        return Canvas { context, size in
            let count = samples.count
            guard count > 0 else { return }
            let spacing: CGFloat = 3
            let totalSpacing = spacing * CGFloat(max(0, count - 1))
            let barWidth = max(2, (size.width - totalSpacing) / CGFloat(count))
            let midY = size.height / 2

            for i in 0..<count {
                let amp = CGFloat(max(0.08, min(1.0, samples[i])))
                let barH = max(3, amp * size.height)
                let x = CGFloat(i) * (barWidth + spacing)
                let rect = CGRect(x: x, y: midY - barH / 2, width: barWidth, height: barH)
                let path = Path(roundedRect: rect, cornerRadius: barWidth / 2)
                context.fill(path, with: .color(tint.opacity(0.55 + 0.45 * Double(amp))))
            }
        }
    }

    private func backgroundColor(isActive: Bool, isCancel: Bool, isProcessing: Bool) -> Color {
        if isCancel { return .red }
        if isActive { return .accentColor }
        if isProcessing { return Color(UIColor.secondarySystemGroupedBackground) }
        return Color(UIColor.secondarySystemGroupedBackground)
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
    }
}
