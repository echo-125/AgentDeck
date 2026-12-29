import SwiftUI

struct StatusHeaderView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var isPulsing = false

    var body: some View {
        VStack(spacing: 8) {
            // Row 1: Connection dot + Host name + RTT + DBG + Settings
            HStack(spacing: 8) {
                Button {
                    ADHapticManager.shared.keyTap()
                    if store.hosts.count > 1 {
                        store.showHostSwitcherSheet = true
                    } else {
                        store.manualReconnect()
                    }
                } label: {
                    HStack(spacing: 8) {
                        ZStack {
                            if store.connectionStatus.isConnected {
                                Circle()
                                    .fill(Color.green.opacity(0.28))
                                    .frame(width: 14, height: 14)
                                    .scaleEffect(isPulsing ? 1.45 : 1.0)
                                    .animation(
                                        isPulsing
                                            ? .easeInOut(duration: 1.6).repeatForever(autoreverses: true)
                                            : .linear(duration: 0.1),
                                        value: isPulsing
                                    )
                            }
                            Circle()
                                .fill(dotColor)
                                .frame(width: 8, height: 8)
                        }
                        .frame(width: 14, height: 14)

                        Text(store.activeHost?.displayName ?? "未配置主机")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.primary)
                            .lineLimit(1)

                        if store.hosts.count > 1 {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundColor(.secondary)
                        }

                        if store.connectionStatus.isConnected, let rtt = store.rttMs {
                            Text("\(rtt) ms")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundColor(.green)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.green.opacity(0.13))
                                .clipShape(Capsule())
                        } else if !store.connectionStatus.isConnected {
                            Text(store.connectionStatus.label)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundColor(dotColor)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(dotColor.opacity(0.13))
                                .clipShape(Capsule())
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 4)

                // Quick engine switch chip (PC <-> iOS)
                Button {
                    store.toggleSpeechEngine()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: store.settings.speechEngine == .apple ? "iphone" : "desktopcomputer")
                            .font(.system(size: 10, weight: .bold))
                        Text(store.settings.speechEngine.shortBadge)
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                    }
                    .foregroundColor(store.settings.speechEngine == .apple ? ADTheme.accent : .primary.opacity(0.78))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        store.settings.speechEngine == .apple
                            ? ADTheme.accent.opacity(0.14)
                            : Color.primary.opacity(0.07)
                    )
                    .clipShape(Capsule())
                }
                .buttonStyle(.adPressable)

                if store.settings.debugModeEnabled {
                    Button {
                        ADHapticManager.shared.keyTap()
                        store.showDebugConsoleSheet = true
                    } label: {
                        Text("DBG")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundColor(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color.orange)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.adPressable)
                }

                Button {
                    ADHapticManager.shared.keyTap()
                    store.showSettingsSheet = true
                } label: {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(.secondary)
                        .frame(width: 28, height: 28)
                        .background(Color.primary.opacity(0.07))
                        .clipShape(Circle())
                }
                .buttonStyle(.adPressable)
            }

            Divider()
                .opacity(0.45)

            // Row 2: Model / phase + Auto-Enter & Auto-Inject capsules
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: store.serverState.phase == "空闲" || store.serverState.phase.isEmpty ? "cpu" : "waveform")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(store.serverState.phase == "录音中" || store.serverState.phase == "推理中" ? ADTheme.accent : .secondary)
                    Text(modelOrPhaseText)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                }

                Spacer(minLength: 6)

                toggleCapsule(
                    title: "自动回车",
                    active: store.serverState.autoEnter,
                    activeColor: ADTheme.accent
                ) {
                    store.toggleAutoEnter()
                }

                toggleCapsule(
                    title: "自动上屏",
                    active: store.serverState.autoInject,
                    activeColor: .green
                ) {
                    store.toggleAutoInject()
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .adGlassCard(cornerRadius: ADTheme.Radius.card)
        .onAppear {
            updatePulseState()
        }
        .onChange(of: store.connectionStatus.isConnected) { _ in
            updatePulseState()
        }
        .onChange(of: scenePhase) { _ in
            updatePulseState()
        }
        .onDisappear {
            isPulsing = false
        }
    }

    private func updatePulseState() {
        let shouldPulse = store.connectionStatus.isConnected && scenePhase == .active
        if isPulsing != shouldPulse {
            isPulsing = shouldPulse
        }
    }

    private func toggleCapsule(
        title: String,
        active: Bool,
        activeColor: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Circle()
                    .fill(active ? activeColor : Color.secondary.opacity(0.45))
                    .frame(width: 6, height: 6)
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(active ? activeColor : .secondary)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4.5)
            .background(active ? activeColor.opacity(0.14) : Color.primary.opacity(0.06))
            .clipShape(Capsule())
        }
        .buttonStyle(.adPressable)
        .disabled(!store.connectionStatus.isConnected)
        .opacity(store.connectionStatus.isConnected ? 1.0 : 0.52)
    }

    private var dotColor: Color {
        switch store.connectionStatus {
        case .connected: return .green
        case .connecting, .reconnecting: return .orange
        case .authFailed: return .red
        case .disconnected: return .gray
        }
    }

    private var modelOrPhaseText: String {
        if !store.connectionStatus.isConnected {
            return store.settings.speechEngine == .apple
                ? "离线可用 · iOS 识别"
                : (store.activeHost?.trimmedHost ?? "点击上方连接电脑")
        }
        let model = store.serverState.shortModelName
        if store.serverState.phase != "空闲" && !store.serverState.phase.isEmpty {
            return "\(store.serverState.phase) · \(model)"
        }
        return model
    }
}
