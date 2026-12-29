import SwiftUI

/// Kumone `PlayerBar`-inspired floating combined Voice + Text capsule.
/// - Left: signature `#EC4949` voice trigger (hold to talk, slide up cancel, slide right lock).
/// - Middle: cursor-aware auto-growing editable draft input (max 4 lines then scrolls).
///   When empty, tapping focuses keyboard while long-pressing anywhere triggers voice.
/// - Right: when non-empty, clear `×` + `#EC4949` Send capsule (tap sends, long-press sends with Enter).
///   When locked or actively holding, expands a fluid gradient waveform panel above the capsule.
struct HoldToTalkBar: View {
    @EnvironmentObject private var store: AppStore

    @State private var didLockDuringGesture = false
    @State private var hasTriggeredStart = false

    private let cancelThresholdY: CGFloat = -60
    private let lockThresholdX: CGFloat = 72

    private var hasDraft: Bool {
        !store.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 9) {
            if store.recordingPhase == .holding || store.recordingPhase == .cancelArmed {
                expandedWaveformBanner(isLocked: false)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if store.recordingPhase == .locked {
                expandedWaveformBanner(isLocked: true)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if store.recordingPhase == .processing {
                processingBanner
                    .transition(.opacity)
            }

            if store.recordingPhase == .locked {
                lockedActionRow
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else {
                combinedFloatingCapsule
            }
        }
        .animation(ADSpring.pill, value: store.recordingPhase)
        .onChange(of: store.recordingPhase) { phase in
            if phase == .idle {
                didLockDuringGesture = false
                hasTriggeredStart = false
            }
        }
    }

    // MARK: - Expanded waveform panel (NowPlayingView-inspired)

    private func expandedWaveformBanner(isLocked: Bool) -> some View {
        let isCancel = (store.recordingPhase == .cancelArmed)
        let engineLabel = store.activeRecordingEngine.shortBadge

        return VStack(spacing: 8) {
            HStack(spacing: 10) {
                Circle()
                    .fill(Color.white)
                    .frame(width: 8, height: 8)

                Text(isCancel ? "松手取消本次语音" : (isLocked ? "已锁定长录 · \(engineLabel)" : "正在聆听 · \(engineLabel)"))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(.white)

                Spacer()

                Text(formatDuration(store.recordingElapsed))
                    .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.92))
            }

            waveformCanvas(tint: .white)
                .frame(height: 28)

            if !isLocked {
                HStack(spacing: 16) {
                    HStack(spacing: 4) {
                        Image(systemName: isCancel ? "trash.fill" : "arrow.up")
                            .font(.system(size: 10, weight: .bold))
                        Text(isCancel ? "松手即丢弃" : "上滑取消")
                            .font(.system(size: 11, weight: .medium))
                    }
                    HStack(spacing: 4) {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 10, weight: .bold))
                        Text("右滑锁定")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .opacity(isCancel ? 0.35 : 1.0)
                }
                .foregroundColor(.white.opacity(0.88))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(isCancel ? ADTheme.cancelGradient : ADTheme.recordingGradient)
        )
        .shadow(
            color: (isCancel ? Color.red : ADTheme.accent).opacity(0.36),
            radius: 16,
            y: 5
        )
    }

    private var processingBanner: some View {
        HStack(spacing: 8) {
            ProgressView()
                .tint(ADTheme.accent)
            Text(store.activeRecordingEngine == .apple ? "iOS 语音正在定稿…" : "PC 正在识别…")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundColor(.primary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .adGlassCapsule(.floatingCapsule, tint: ADTheme.accent, shadow: true)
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
                .shadow(color: ADTheme.accent.opacity(0.34), radius: 12, y: 4)
            }
            .buttonStyle(.adPressable)
        }
    }

    // MARK: - Combined Floating Voice + Text Capsule

    private var combinedFloatingCapsule: some View {
        let isHolding = (store.recordingPhase == .holding || store.recordingPhase == .cancelArmed)
        let isCancel = (store.recordingPhase == .cancelArmed)
        let cornerRadius: CGFloat = store.draftHeight > 44 ? 22 : 28

        return HStack(alignment: .bottom, spacing: 8) {
            // Left: Voice trigger pill/circle
            micTriggerButton(isHolding: isHolding, isCancel: isCancel)

            // Middle: Editable cursor-aware text area (with expanded empty hold area)
            ZStack(alignment: .leading) {
                ADGrowingTextView(
                    text: $store.draftText,
                    selectedRange: $store.draftSelection,
                    isFocused: $store.isDraftFocused,
                    measuredHeight: $store.draftHeight,
                    placeholder: placeholderText,
                    maxLines: 4,
                    isEditable: !isHolding
                )
                .frame(height: max(36, store.draftHeight))

                if store.draftText.isEmpty && !store.isDraftFocused {
                    Color.clear
                        .frame(height: 36)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            store.isDraftFocused = true
                        }
                        .simultaneousGesture(voiceDragGesture())
                }
            }
            .frame(maxWidth: .infinity)

            // Right: Clear + Send (when non-empty) OR Keyboard dismiss / Engine mode chip
            if hasDraft {
                HStack(spacing: 5) {
                    Button {
                        store.clearDraft()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 18))
                            .foregroundColor(.secondary.opacity(0.7))
                            .frame(width: 28, height: 36)
                    }
                    .buttonStyle(.adPressable)

                    sendCapsuleButton
                }
            } else if store.isDraftFocused {
                Button {
                    store.dismissDraftKeyboard()
                } label: {
                    Image(systemName: "keyboard.chevron.compact.down")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundColor(.secondary)
                        .frame(width: 34, height: 36)
                }
                .buttonStyle(.adPressable)
            } else {
                // Subtle quick indicator for Draft Review vs Direct Send
                Button {
                    store.toggleDraftReviewMode()
                } label: {
                    Text(store.settings.draftReviewMode ? "草稿" : "直发")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(store.settings.draftReviewMode ? ADTheme.accent : .green)
                        .padding(.horizontal, 8)
                        .frame(height: 28)
                        .background(
                            (store.settings.draftReviewMode ? ADTheme.accent : Color.green)
                                .opacity(0.13)
                        )
                        .clipShape(Capsule())
                }
                .buttonStyle(.adPressable)
                .padding(.bottom, 4)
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

    private func micTriggerButton(isHolding: Bool, isCancel: Bool) -> some View {
        ZStack {
            Circle()
                .fill(isCancel ? ADTheme.cancelGradient : ADTheme.accentGradient)
                .frame(width: 40, height: 40)
                .shadow(
                    color: (isCancel ? Color.red : ADTheme.accent).opacity(isHolding ? 0.50 : 0.30),
                    radius: isHolding ? 10 : 5,
                    y: 2
                )

            Image(systemName: isCancel ? "trash.fill" : (isHolding ? "waveform" : "mic.fill"))
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(.white)
        }
        .scaleEffect(isHolding ? 1.12 : 1.0)
        .animation(ADSpring.snappy, value: isHolding)
        .frame(width: 42, height: 40)
        .contentShape(Circle())
        .gesture(voiceDragGesture())
    }

    private var sendCapsuleButton: some View {
        Button {
            store.sendDraft(enter: store.settings.sendWithEnterInCapsule)
        } label: {
            HStack(spacing: 3) {
                Text(store.settings.sendWithEnterInCapsule ? "发↵" : "发送")
                    .font(.system(size: 13, weight: .bold))
            }
            .foregroundColor(.white)
            .padding(.horizontal, 13)
            .frame(height: 36)
            .background(Capsule(style: .continuous).fill(ADTheme.accentGradient))
            .shadow(color: ADTheme.accent.opacity(0.32), radius: 6, y: 2)
        }
        .buttonStyle(.adPressable)
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.55)
                .onEnded { _ in
                    // Long press sends WITH Enter immediately
                    store.sendDraft(enter: true)
                }
        )
    }

    private var placeholderText: String {
        let engine = store.settings.speechEngine.shortBadge
        return "长按说话 (\(engine))，或点此编辑…"
    }

    // MARK: - Shared Voice Gesture

    private func voiceDragGesture() -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if !hasTriggeredStart && !didLockDuringGesture && store.recordingPhase == .idle {
                    // Require slight hold intent on empty middle text only? Keep instant on mic.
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

    // MARK: - Helpers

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
                let amp = CGFloat(max(0.10, min(1.0, samples[i])))
                let barH = max(3, amp * size.height)
                let x = CGFloat(i) * (barWidth + spacing)
                let rect = CGRect(x: x, y: midY - barH / 2, width: barWidth, height: barH)
                let path = Path(roundedRect: rect, cornerRadius: barWidth / 2)
                context.fill(path, with: .color(tint.opacity(0.55 + 0.45 * Double(amp))))
            }
        }
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
    }
}
