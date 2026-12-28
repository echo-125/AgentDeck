import SwiftUI

struct StatusHeaderView: View {
    @EnvironmentObject private var store: AppStore
    @State private var pulseScale: CGFloat = 1.0

    var body: some View {
        VStack(spacing: 9) {
            // Row 1: Connection dot + Host name + RTT + DBG + Settings
            HStack(spacing: 8) {
                Button {
                    HapticsManager.shared.keyTap()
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
                                    .scaleEffect(pulseScale)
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
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundColor(.green)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.green.opacity(0.12))
                                .clipShape(Capsule())
                        } else if !store.connectionStatus.isConnected {
                            Text(store.connectionStatus.label)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundColor(dotColor)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(dotColor.opacity(0.12))
                                .clipShape(Capsule())
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 4)

                if store.settings.debugModeEnabled {
                    Button {
                        HapticsManager.shared.keyTap()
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
                    .buttonStyle(.plain)
                }

                Button {
                    HapticsManager.shared.keyTap()
                    store.showSettingsSheet = true
                } label: {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(.secondary)
                        .frame(width: 30, height: 30)
                        .background(Color(UIColor.tertiarySystemFill))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
            }

            Divider()
                .opacity(0.6)

            // Row 2: Full model/phase status + Auto-Enter & Auto-Inject switches
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: store.serverState.phase == "空闲" || store.serverState.phase.isEmpty ? "cpu" : "waveform")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.secondary)
                    Text(modelOrPhaseText)
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }

                Spacer(minLength: 6)

                toggleCapsule(
                    title: "自动回车",
                    active: store.serverState.autoEnter,
                    activeColor: .blue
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
        .padding(.vertical, 11)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Color.primary.opacity(0.06), lineWidth: 0.5)
        )
        .shadow(color: Color.black.opacity(0.04), radius: 8, y: 2)
        .onAppear {
            withAnimation(.easeInOut(duration: 1.6).repeatForever(autoreverses: true)) {
                pulseScale = 1.45
            }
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
            .padding(.vertical, 5)
            .background(active ? activeColor.opacity(0.12) : Color(UIColor.tertiarySystemFill))
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!store.connectionStatus.isConnected)
        .opacity(store.connectionStatus.isConnected ? 1.0 : 0.5)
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
            return store.activeHost?.trimmedHost ?? "点击上方连接电脑"
        }
        let model = store.serverState.shortModelName
        if store.serverState.phase != "空闲" && !store.serverState.phase.isEmpty {
            return "\(store.serverState.phase) · \(model)"
        }
        return model
    }
}
