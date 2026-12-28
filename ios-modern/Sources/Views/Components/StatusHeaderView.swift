import SwiftUI

struct StatusHeaderView: View {
    @EnvironmentObject private var store: AppStore
    @State private var pulseScale: CGFloat = 1.0

    var body: some View {
        HStack(spacing: 8) {
            // Host & connection status button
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

                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 4) {
                            Text(store.activeHost?.displayName ?? "未配置主机")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(.primary)
                                .lineLimit(1)
                            if store.hosts.count > 1 {
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundColor(.secondary)
                            }
                        }

                        Text(subtitleText)
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            // Compact server toggles
            HStack(spacing: 6) {
                toggleCapsule(
                    title: "回车",
                    active: store.serverState.autoEnter,
                    activeColor: .blue
                ) {
                    store.toggleAutoEnter()
                }

                toggleCapsule(
                    title: "上屏",
                    active: store.serverState.autoInject,
                    activeColor: .green
                ) {
                    store.toggleAutoInject()
                }

                if store.settings.debugModeEnabled {
                    Button {
                        HapticsManager.shared.keyTap()
                        store.showDebugConsoleSheet = true
                    } label: {
                        Text("DBG")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundColor(.white)
                            .padding(.horizontal, 6)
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
                    Image(systemName: "gearshape")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundColor(.primary)
                        .frame(width: 30, height: 30)
                        .background(.ultraThinMaterial)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.primary.opacity(0.06), lineWidth: 1)
        )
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
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(active ? activeColor : .secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(active ? activeColor.opacity(0.14) : Color(UIColor.tertiarySystemFill))
                .clipShape(Capsule())
                .overlay(
                    Capsule()
                        .stroke(active ? activeColor.opacity(0.35) : Color.clear, lineWidth: 1)
                )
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

    private var subtitleText: String {
        if !store.connectionStatus.isConnected {
            if let ip = store.activeHost?.trimmedHost, !ip.isEmpty {
                return "\(store.connectionStatus.label) · \(ip)"
            }
            return store.connectionStatus.label
        }
        let model = store.serverState.shortModelName
        if store.serverState.phase != "空闲" && !store.serverState.phase.isEmpty {
            return "\(store.serverState.phase) · \(model)"
        }
        if let rtt = store.rttMs {
            return "\(model) · \(rtt)ms"
        }
        return model
    }
}
