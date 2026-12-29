import SwiftUI

/// Isolated waveform view subscribing ONLY to `AudioMeterStore` so 25–30 Hz
/// level updates never rebuild the surrounding capsule or main screen.
struct ADWaveformView: View {
    @EnvironmentObject private var meter: AudioMeterStore
    var tint: Color = .white

    var body: some View {
        let samples = meter.waveformSamples
        Canvas { context, size in
            let count = samples.count
            guard count > 0 else { return }
            let spacing: CGFloat = 3
            let totalSpacing = spacing * CGFloat(max(0, count - 1))
            let barWidth = max(2.2, (size.width - totalSpacing) / CGFloat(count))
            let midY = size.height / 2

            for i in 0..<count {
                let amp = CGFloat(max(0.08, min(1.0, samples[i])))
                let barH = max(4.0, amp * size.height)
                let x = CGFloat(i) * (barWidth + spacing)
                let rect = CGRect(x: x, y: midY - barH / 2, width: barWidth, height: barH)
                let path = Path(roundedRect: rect, cornerRadius: barWidth / 2)
                context.fill(path, with: .color(tint.opacity(0.58 + 0.42 * Double(amp))))
            }
        }
    }
}

/// Isolated elapsed timer label subscribing ONLY to `AudioMeterStore`.
struct ADRecordingTimerText: View {
    @EnvironmentObject private var meter: AudioMeterStore

    var body: some View {
        let total = max(0, Int(meter.recordingElapsed))
        Text(String(format: "%d:%02d", total / 60, total % 60))
            .font(.system(size: 13, weight: .bold, design: .monospaced))
            .foregroundColor(.white.opacity(0.95))
    }
}

/// Floating combined Voice + Text capsule (Kumone `PlayerBar`-inspired).
/// - Zero layout shift: recording status / waveform card floats in an `.overlay`
///   above the capsule without moving anything in the `VStack`.
/// - Global coordinate gesture tracking (`coordinateSpace: .global`) with strict
///   deadzone (28pt), axis lock (1.2x), cancel threshold (-95pt, exit -65pt),
///   and right-slide lock (+80pt, |dy| < 45pt).
struct HoldToTalkBar: View {
    @EnvironmentObject private var store: AppStore

    @State private var didLockDuringGesture = false
    @State private var hasTriggeredStart = false
    @State private var startedInMergedMode = false

    // Gesture anti-mistouch thresholds (points, .global space)
    private let deadzoneRadius: CGFloat = 28
    private let axisLockRatio: CGFloat = 1.2
    private let cancelHintStartY: CGFloat = -40
    private let cancelArmY: CGFloat = -95
    private let cancelExitY: CGFloat = -65
    private let lockThresholdX: CGFloat = 80
    private let lockMaxAbsY: CGFloat = 45

    private var hasDraft: Bool {
        !store.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var useMergedVoiceBar: Bool {
        let isHolding = (store.recordingPhase == .holding || store.recordingPhase == .cancelArmed)
        if isHolding && startedInMergedMode {
            return true
        }
        return !hasDraft && !store.isDraftFocused
    }

    var body: some View {
        Group {
            if store.recordingPhase == .locked {
                lockedActionRow
            } else {
                combinedFloatingCapsule
            }
        }
        // Floating status card anchored cleanly ABOVE the capsule — zero layout shift!
        .overlay(alignment: .top) {
            floatingOverlayContent
                .alignmentGuide(.top) { d in d[.bottom] + 12 }
                .allowsHitTesting(false)
        }
        .onChange(of: store.recordingPhase) { phase in
            if phase == .idle {
                didLockDuringGesture = false
                hasTriggeredStart = false
                startedInMergedMode = false
            }
        }
    }

    @ViewBuilder
    private var floatingOverlayContent: some View {
        if store.recordingPhase == .holding || store.recordingPhase == .cancelArmed {
            expandedWaveformCard(isLocked: false)
        } else if store.recordingPhase == .locked {
            expandedWaveformCard(isLocked: true)
        } else if store.recordingPhase == .processing {
            processingPill
        } else {
            EmptyView()
        }
    }

    // MARK: - Floating Waveform Status Card

    private func expandedWaveformCard(isLocked: Bool) -> some View {
        let isCancel = (store.recordingPhase == .cancelArmed)
        let engineLabel = store.activeRecordingEngine.shortBadge
        let progress = store.cancelProgress

        return VStack(spacing: 9) {
            HStack(spacing: 9) {
                if isCancel {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(.white)
                    Text("松手取消本次语音")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.white)
                } else {
                    Circle()
                        .fill(Color.white)
                        .frame(width: 8, height: 8)
                    Text(isLocked ? "已锁定长录 · \(engineLabel)" : "正在聆听 · \(engineLabel)")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(.white)
                }

                Spacer()

                ADRecordingTimerText()
            }

            ADWaveformView(tint: .white)
                .frame(height: 28)

            if !isCancel && store.activeRecordingEngine == .apple && !store.draftText.isEmpty {
                Text(store.draftText)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.white.opacity(0.95))
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if !isLocked {
                if isCancel {
                    Text("放开手指将丢弃当前录音")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(.white.opacity(0.9))
                } else if progress > 0.05 {
                    VStack(spacing: 4) {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule()
                                    .fill(Color.white.opacity(0.25))
                                Capsule()
                                    .fill(Color.white)
                                    .frame(width: geo.size.width * CGFloat(progress))
                            }
                        }
                        .frame(height: 4)
                        Text("继续上滑取消")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(.white.opacity(0.92))
                    }
                } else {
                    HStack(spacing: 18) {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 10, weight: .bold))
                            Text("上滑取消")
                                .font(.system(size: 11, weight: .medium))
                        }
                        HStack(spacing: 4) {
                            Image(systemName: "lock.fill")
                                .font(.system(size: 10, weight: .bold))
                            Text("右滑锁定")
                                .font(.system(size: 11, weight: .medium))
                        }
                    }
                    .foregroundColor(.white.opacity(0.86))
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(isCancel ? ADTheme.cancelGradient : ADTheme.recordingGradient)
        )
        .shadow(
            color: (isCancel ? Color.red : ADTheme.accent).opacity(0.36),
            radius: 14,
            y: 4
        )
    }

    private var processingPill: some View {
        HStack(spacing: 8) {
            ProgressView()
                .tint(ADTheme.accent)
            Text(store.activeRecordingEngine == .apple ? "iOS 语音正在定稿…" : "PC 正在识别…")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundColor(.primary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .adKeySurface(cornerRadius: 20, tint: ADTheme.accent)
    }

    private var lockedActionRow: some View {
        HStack(spacing: 10) {
            Button {
                store.cancelRecording()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .bold))
                    Text("取消")
                        .font(.system(size: 15, weight: .semibold))
                }
                .foregroundColor(.red)
                .frame(maxWidth: .infinity)
                .frame(height: 54)
                .adGlassCapsule(.floatingCapsule, tint: .red, shadow: true)
            }
            .buttonStyle(.adPressable)

            Button {
                store.stopRecordingAndSend()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: store.settings.draftReviewMode ? "checkmark" : "paperplane.fill")
                        .font(.system(size: 14, weight: .bold))
                    Text(store.settings.draftReviewMode ? "完成填入" : "完成发送")
                        .font(.system(size: 15, weight: .semibold))
                }
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 54)
                .background(Capsule(style: .continuous).fill(ADTheme.accentGradient))
                .shadow(color: ADTheme.accent.opacity(0.32), radius: 10, y: 3)
            }
            .buttonStyle(.adPressable)
        }
    }

    // MARK: - Combined Floating Capsule (Real Glass #4)

    private var combinedFloatingCapsule: some View {
        let isHolding = (store.recordingPhase == .holding || store.recordingPhase == .cancelArmed)
        let isCancel = (store.recordingPhase == .cancelArmed)
        let cornerRadius: CGFloat = (!useMergedVoiceBar && store.draftHeight > 44) ? 22 : 28

        return HStack(alignment: .bottom, spacing: 8) {
            if useMergedVoiceBar {
                // Wide merged hot zone: left red circle + middle capsule area are ONE easy-to-hit voice trigger.
                HStack(spacing: 10) {
                    micCircleVisual(isHolding: isHolding, isCancel: isCancel)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(isHolding ? (isCancel ? "松手取消" : "正在说话…") : "按住说话")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(isCancel ? .red : .primary)
                        Text("\(store.settings.speechEngine.shortBadge) 引擎 · \(store.settings.draftReviewMode ? "草稿审改" : "极速直发")")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundColor(.secondary)
                    }

                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, minHeight: 42)
                .contentShape(Rectangle())
                .gesture(voiceDragGesture())

                // Dedicated compact right-side controls: Draft/Direct badge + Keyboard icon button
                Button {
                    store.toggleDraftReviewMode()
                } label: {
                    Text(store.settings.draftReviewMode ? "草稿" : "直发")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(store.settings.draftReviewMode ? ADTheme.accent : .green)
                        .padding(.horizontal, 8)
                        .frame(height: 30)
                        .adChipSurface(tint: store.settings.draftReviewMode ? ADTheme.accent : .green)
                }
                .buttonStyle(.adPressable)
                .padding(.bottom, 5)

                Button {
                    ADHapticManager.shared.keyTap()
                    store.isDraftFocused = true
                } label: {
                    Image(systemName: "keyboard")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.primary.opacity(0.82))
                        .frame(width: 38, height: 38)
                        .adChipSurface()
                }
                .buttonStyle(.adPressable)
                .padding(.bottom, 1)
            } else {
                // Draft / Typing mode: left red circle appends voice, middle is editable UITextView.
                micCircleVisual(isHolding: isHolding, isCancel: isCancel)
                    .frame(width: 42, height: 40)
                    .contentShape(Circle())
                    .gesture(voiceDragGesture())

                ADGrowingTextView(
                    text: $store.draftText,
                    selectedRange: $store.draftSelection,
                    isFocused: $store.isDraftFocused,
                    measuredHeight: $store.draftHeight,
                    placeholder: "编辑或补充内容…",
                    maxLines: 4,
                    isEditable: !isHolding
                )
                .frame(height: max(36, store.draftHeight))
                .frame(maxWidth: .infinity)

                if hasDraft {
                    HStack(spacing: 5) {
                        Button {
                            store.clearDraft()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 18))
                                .foregroundColor(.secondary.opacity(0.75))
                                .frame(width: 28, height: 36)
                        }
                        .buttonStyle(.adPressable)

                        sendCapsuleButton
                    }
                } else {
                    Button {
                        store.dismissDraftKeyboard()
                    } label: {
                        Image(systemName: "keyboard.chevron.compact.down")
                            .font(.system(size: 17, weight: .medium))
                            .foregroundColor(.secondary)
                            .frame(width: 36, height: 36)
                    }
                    .buttonStyle(.adPressable)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .adGlass(
            .floatingCapsule,
            in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous),
            tint: isHolding ? (isCancel ? .red : ADTheme.accent) : nil,
            shadow: true
        )
    }

    private func micCircleVisual(isHolding: Bool, isCancel: Bool) -> some View {
        ZStack {
            Circle()
                .fill(isCancel ? ADTheme.cancelGradient : ADTheme.accentGradient)
                .frame(width: 40, height: 40)
            Image(systemName: isCancel ? "xmark" : (isHolding ? "waveform" : "mic.fill"))
                .font(.system(size: 17, weight: .bold))
                .foregroundColor(.white)
        }
        .scaleEffect(isHolding ? 1.10 : 1.0)
        .animation(ADSpring.snappy, value: isHolding)
    }

    private var sendCapsuleButton: some View {
        Button {
            store.sendDraft(enter: store.settings.sendWithEnterInCapsule)
        } label: {
            Text(store.settings.sendWithEnterInCapsule ? "发↵" : "发送")
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(.white)
                .padding(.horizontal, 13)
                .frame(height: 36)
                .background(Capsule(style: .continuous).fill(ADTheme.accentGradient))
        }
        .buttonStyle(.adPressable)
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.55)
                .onEnded { _ in
                    store.sendDraft(enter: true)
                }
        )
    }

    // MARK: - Global-coordinate Gesture with Deadzone, Axis Lock & Hysteresis

    private func voiceDragGesture() -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { value in
                if !hasTriggeredStart && !didLockDuringGesture && store.recordingPhase == .idle {
                    hasTriggeredStart = true
                    startedInMergedMode = (!hasDraft && !store.isDraftFocused)
                    store.beginHoldingRecording()
                }
                guard store.recordingPhase == .holding || store.recordingPhase == .cancelArmed else {
                    return
                }

                let dx = value.location.x - value.startLocation.x
                let dy = value.location.y - value.startLocation.y
                let dist = hypot(dx, dy)

                // Safe deadzone: finger tremor stays cleanly in normal recording state.
                if dist < deadzoneRadius {
                    if store.recordingPhase == .cancelArmed {
                        store.updateCancelArmed(false)
                    }
                    store.updateCancelProgress(0.0)
                    return
                }

                // Vertical upward cancel axis (locked by dominant-axis ratio 1.2x).
                if abs(dy) > abs(dx) * axisLockRatio && dy < 0 {
                    if dy <= cancelArmY {
                        store.updateCancelArmed(true)
                        store.updateCancelProgress(1.0)
                    } else if store.recordingPhase == .cancelArmed && dy > cancelExitY {
                        store.updateCancelArmed(false)
                        let p = (-dy - (-cancelHintStartY)) / (-cancelArmY - (-cancelHintStartY))
                        store.updateCancelProgress(p)
                    } else if store.recordingPhase == .holding {
                        if dy <= cancelHintStartY {
                            let p = (-dy - (-cancelHintStartY)) / (-cancelArmY - (-cancelHintStartY))
                            store.updateCancelProgress(p)
                        } else {
                            store.updateCancelProgress(0.0)
                        }
                    }
                    return
                }

                // Horizontal right-slide lock axis.
                if dx > 0 && dx > abs(dy) * axisLockRatio && dx >= lockThresholdX && abs(dy) < lockMaxAbsY {
                    didLockDuringGesture = true
                    store.lockRecording()
                    return
                }

                // Any drift back into neutral space exits cancel smoothly via hysteresis.
                if store.recordingPhase == .cancelArmed && dy > cancelExitY {
                    store.updateCancelArmed(false)
                }
                if dy > cancelHintStartY {
                    store.updateCancelProgress(0.0)
                }
            }
            .onEnded { _ in
                defer {
                    hasTriggeredStart = false
                    startedInMergedMode = false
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
    }
}
