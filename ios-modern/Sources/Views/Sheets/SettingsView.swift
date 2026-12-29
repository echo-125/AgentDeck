import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.presentationMode) private var presentationMode

    @State private var editingHost: HostProfile?
    @State private var isCreatingHost: Bool = false
    @State private var isQuickScanning: Bool = false
    @State private var quickScanResults: [DiscoveryResult] = []

    var body: some View {
        NavigationView {
            Form {
                hostsSection
                speechEngineSection
                audioSection
                interactionSection
                debugSection
                aboutSection
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        presentationMode.wrappedValue.dismiss()
                    }
                }
            }
            .sheet(item: $editingHost) { host in
                HostEditorView(profile: host, isNew: isCreatingHost) { saved, connectNow in
                    store.upsertHost(saved, connectImmediately: connectNow)
                }
            }
        }
        .navigationViewStyle(.stack)
        .accentColor(ADTheme.accent)
    }

    private var hostsSection: some View {
        Section(header: Text("电脑端主机")) {
            ForEach(store.hosts) { host in
                HStack(spacing: 10) {
                    Button {
                        store.selectHost(host)
                    } label: {
                        HStack {
                            Image(systemName: store.activeHostId == host.id ? "checkmark.circle.fill" : "circle")
                                .foregroundColor(store.activeHostId == host.id ? ADTheme.accent : .secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(host.displayName)
                                    .font(.body)
                                    .foregroundColor(.primary)
                                Text("\(host.trimmedHost):\(host.gatewayPort)")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            if !host.trimmedToken.isEmpty {
                                Image(systemName: "lock.fill")
                                    .font(.caption2)
                                    .foregroundColor(.orange)
                            }
                        }
                    }
                    .buttonStyle(.plain)

                    Button {
                        isCreatingHost = false
                        editingHost = host
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .onDelete { offsets in
                for idx in offsets {
                    store.deleteHost(id: store.hosts[idx].id)
                }
            }

            Button {
                isCreatingHost = true
                editingHost = HostProfile(name: "", host: "")
            } label: {
                HStack {
                    Image(systemName: "plus.circle")
                    Text("添加电脑")
                }
            }

            Button {
                runQuickScan()
            } label: {
                HStack {
                    if isQuickScanning {
                        ProgressView()
                            .padding(.trailing, 4)
                    } else {
                        Image(systemName: "dot.radiowaves.left.and.right")
                    }
                    Text(isQuickScanning ? "扫描中…" : "局域网快速扫描")
                }
            }
            .disabled(isQuickScanning)

            ForEach(quickScanResults) { found in
                Button {
                    let profile = HostProfile(
                        name: found.server,
                        host: found.ip,
                        discoveryPort: found.port,
                        gatewayPort: found.gatewayPort ?? AgentDeckConstants.defaultGatewayPort
                    )
                    store.upsertHost(profile, connectImmediately: true)
                    quickScanResults.removeAll { $0.id == found.id }
                    store.showToast("已添加并连接 \(found.ip)", style: .success)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(found.server)
                                .font(.subheadline)
                                .foregroundColor(.primary)
                            Text("\(found.ip):\(found.gatewayPort ?? 7802)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Text("添加并连接")
                            .font(.caption)
                            .foregroundColor(ADTheme.accent)
                    }
                }
            }
        }
    }

    private var speechEngineSection: some View {
        Section(
            header: Text("语音识别与草稿"),
            footer: Text("开启「先入输入框」后，PC 引擎会自动携带 inject:false 回传文本不抢先上屏；iOS 引擎会边说边在输入框实时出字。")
        ) {
            Picker("识别引擎", selection: Binding(
                get: { store.settings.speechEngine },
                set: { engine in
                    var updated = store.settings
                    updated.speechEngine = engine
                    store.updateSettings(updated)
                }
            )) {
                ForEach(SpeechEngineKind.allCases) { engine in
                    Text(engine.label).tag(engine)
                }
            }

            Text(store.settings.speechEngine.detail)
                .font(.caption)
                .foregroundColor(.secondary)

            Toggle("识别结果先入输入框（可手动修改）", isOn: Binding(
                get: { store.settings.draftReviewMode },
                set: { value in
                    var updated = store.settings
                    updated.draftReviewMode = value
                    store.updateSettings(updated)
                }
            ))

            Toggle("iOS 离线优先（不支持时自动回退）", isOn: Binding(
                get: { store.settings.iosPreferOnDevice },
                set: { value in
                    var updated = store.settings
                    updated.iosPreferOnDevice = value
                    store.updateSettings(updated)
                }
            ))

            VStack(alignment: .leading, spacing: 6) {
                Text("补充开发术语（逗号或换行分隔）")
                    .font(.caption)
                    .foregroundColor(.secondary)
                TextField(
                    "例如：SpringCloud, DockerCompose, Qwen",
                    text: Binding(
                        get: { store.settings.customContextualTerms },
                        set: { value in
                            var updated = store.settings
                            updated.customContextualTerms = value
                            store.updateSettings(updated)
                        }
                    )
                )
                .autocapitalization(.none)
                .disableAutocorrection(true)
            }

            Toggle("输入胶囊点击发送时附带回车", isOn: Binding(
                get: { store.settings.sendWithEnterInCapsule },
                set: { value in
                    var updated = store.settings
                    updated.sendWithEnterInCapsule = value
                    store.updateSettings(updated)
                }
            ))
        }
    }

    private var audioSection: some View {
        Section(
            header: Text("PC 音频采集"),
            footer: Text("PC 引擎会实时转为 16 kHz / 16-bit / 单声道 PCM 流式发送，单句上限 60 秒。")
        ) {
            Picker("采集模式", selection: Binding(
                get: { store.settings.audioMode },
                set: { mode in
                    var updated = store.settings
                    updated.audioMode = mode
                    store.updateSettings(updated)
                }
            )) {
                ForEach(AudioCaptureMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }

            Text(store.settings.audioMode.detail)
                .font(.caption)
                .foregroundColor(.secondary)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("软件增益")
                    Spacer()
                    Text(String(format: "%.1fx", store.settings.softwareGain))
                        .font(.system(.subheadline, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                Slider(
                    value: Binding(
                        get: { store.settings.softwareGain },
                        set: { value in
                            var updated = store.settings
                            updated.softwareGain = value
                            store.updateSettings(updated)
                        }
                    ),
                    in: 0.5...3.0,
                    step: 0.1
                )
                .tint(ADTheme.accent)
            }
        }
    }

    private var interactionSection: some View {
        Section(header: Text("交互与反馈")) {
            Toggle("Taptic Engine 触觉反馈", isOn: Binding(
                get: { store.settings.hapticsEnabled },
                set: { value in
                    var updated = store.settings
                    updated.hapticsEnabled = value
                    store.updateSettings(updated)
                }
            ))

            if store.settings.hapticsEnabled {
                Picker("触感风格", selection: Binding(
                    get: { store.settings.hapticStyle },
                    set: { style in
                        var updated = store.settings
                        updated.hapticStyle = style
                        store.updateSettings(updated)
                        ADHapticManager.shared.preview()
                    }
                )) {
                    ForEach(ADHapticStyle.allCases) { style in
                        Text(style.label).tag(style)
                    }
                }
                .pickerStyle(.segmented)

                Text(store.settings.hapticStyle.detail)
                    .font(.caption)
                    .foregroundColor(.secondary)

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("震动强度")
                        Spacer()
                        Text("\(Int((store.settings.hapticIntensity * 100).rounded()))%")
                            .font(.system(.subheadline, design: .monospaced))
                            .foregroundColor(.secondary)
                    }
                    Slider(
                        value: Binding(
                            get: { store.settings.hapticIntensity },
                            set: { value in
                                var updated = store.settings
                                updated.hapticIntensity = value
                                store.updateSettings(updated)
                            }
                        ),
                        in: 0.20...1.00,
                        step: 0.05,
                        onEditingChanged: { editing in
                            if !editing {
                                ADHapticManager.shared.preview()
                            }
                        }
                    )
                    .tint(ADTheme.accent)
                }

                Button {
                    ADHapticManager.shared.preview()
                } label: {
                    HStack {
                        Image(systemName: "waveform.path")
                            .foregroundColor(ADTheme.accent)
                        Text("点击试震（\(store.settings.hapticStyle.label) · \(Int((store.settings.hapticIntensity * 100).rounded()))%）")
                            .foregroundColor(.primary)
                    }
                }
            }

            Toggle("成对括号/引号输入后光标自动居中", isOn: Binding(
                get: { store.settings.pairedAutoCenterCursor },
                set: { value in
                    var updated = store.settings
                    updated.pairedAutoCenterCursor = value
                    store.updateSettings(updated)
                }
            ))

            Button("重置智能序号为 1.") {
                store.resetSmartSequence()
            }

            Button("恢复默认短语板") {
                store.resetPhrasesToDefault()
            }
        }
    }

    private var debugSection: some View {
        Section(
            header: Text("开发者与调试"),
            footer: Text("无 Mac/Xcode 排错模式：开启后主界面顶部会出现橙色 DBG 快捷入口。")
        ) {
            Toggle("启用开发者调试模式", isOn: Binding(
                get: { store.settings.debugModeEnabled },
                set: { value in
                    var updated = store.settings
                    updated.debugModeEnabled = value
                    store.updateSettings(updated)
                }
            ))

            if store.settings.debugModeEnabled {
                Toggle("主界面显示实时遥测浮标", isOn: Binding(
                    get: { store.settings.showTelemetryStrip },
                    set: { value in
                        var updated = store.settings
                        updated.showTelemetryStrip = value
                        store.updateSettings(updated)
                    }
                ))

                NavigationLink {
                    DebugConsoleView()
                } label: {
                    HStack {
                        Image(systemName: "terminal")
                            .foregroundColor(.orange)
                        Text("实时日志控制台")
                        Spacer()
                        Text("\(store.logger.entries.count)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                NavigationLink {
                    ProtocolProbeView()
                } label: {
                    HStack {
                        Image(systemName: "waveform.path.ecg")
                            .foregroundColor(ADTheme.accent)
                        Text("手动协议探针")
                    }
                }

                if let crash = store.lastCrashReport {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.red)
                            Text("检测到上次异常退出记录")
                                .font(.subheadline)
                                .fontWeight(.semibold)
                                .foregroundColor(.red)
                        }
                        Text(crash)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(.secondary)
                            .lineLimit(6)
                        HStack(spacing: 12) {
                            Button("复制崩溃日志") {
                                store.copyToClipboard(crash, label: "已复制崩溃日志")
                            }
                            .font(.caption)
                            Button("发到电脑") {
                                if let host = store.activeHost {
                                    store.client.postTextHTTP(host: host, text: String(crash.prefix(5000))) { _ in
                                        store.showToast("已发送崩溃日志", style: .success)
                                    }
                                }
                            }
                            .font(.caption)
                            Spacer()
                            Button("清除", role: .destructive) {
                                store.clearCrashReport()
                            }
                            .font(.caption)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }

    private var aboutSection: some View {
        Section(header: Text("关于")) {
            HStack {
                Text("版本")
                Spacer()
                Text(AgentDeckConstants.formattedVersion)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            HStack {
                Text("协议")
                Spacer()
                Text("WS v2.1 (inject?) + HTTP REST")
                    .foregroundColor(.secondary)
            }
            HStack {
                Text("iOS 离线语音支持")
                Spacer()
                Text(store.appleSpeech.supportsOnDevice ? "设备支持" : "需在线回退")
                    .foregroundColor(store.appleSpeech.supportsOnDevice ? .green : .orange)
            }
            HStack {
                Text("Device ID")
                Spacer()
                Text(store.client.deviceId)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            HStack {
                Text("当前 RTT")
                Spacer()
                Text(store.rttMs.map { "\($0) ms" } ?? "-")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.secondary)
            }
        }
    }

    private func runQuickScan() {
        isQuickScanning = true
        let extras = store.hosts.map { $0.trimmedHost }
        DiscoveryService.scan(extraTargets: extras, timeout: 1.5) { results in
            isQuickScanning = false
            quickScanResults = results
            if results.isEmpty {
                store.showToast("未扫描到局域网 PC", style: .warning)
            } else {
                store.showToast("发现 \(results.count) 台主机", style: .success)
            }
        }
    }
}
