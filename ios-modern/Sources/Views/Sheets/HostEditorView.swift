import SwiftUI

struct HostEditorView: View {
    @State var profile: HostProfile
    var isNew: Bool
    var onSave: (HostProfile, Bool) -> Void

    @Environment(\.presentationMode) private var presentationMode
    @State private var discoveryPortText: String
    @State private var gatewayPortText: String
    @State private var isScanning: Bool = false
    @State private var discoveredHosts: [DiscoveryResult] = []
    @State private var connectNow: Bool = true
    @State private var scanMessage: String?

    init(
        profile: HostProfile,
        isNew: Bool,
        onSave: @escaping (HostProfile, Bool) -> Void
    ) {
        _profile = State(initialValue: profile)
        self.isNew = isNew
        self.onSave = onSave
        _discoveryPortText = State(initialValue: String(profile.discoveryPort))
        _gatewayPortText = State(initialValue: String(profile.gatewayPort))
    }

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("主机信息")) {
                    TextField("名称（例如：书房台式机）", text: $profile.name)
                    TextField("IP 或主机名（例如：192.168.1.100）", text: $profile.host)
                        .keyboardType(.numbersAndPunctuation)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)

                    HStack {
                        Text("发现端口 (UDP/TCP)")
                        Spacer()
                        TextField("7801", text: $discoveryPortText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 90)
                    }

                    HStack {
                        Text("网关端口 (HTTP/WS)")
                        Spacer()
                        TextField("7802", text: $gatewayPortText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 90)
                    }

                    SecureField("Auth Token（留空表示免鉴权）", text: $profile.authToken)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                }

                Section {
                    Toggle("保存后立即连接", isOn: $connectNow)
                }

                Section(header: Text("局域网自动发现")) {
                    Button {
                        runScan()
                    } label: {
                        HStack {
                            if isScanning {
                                ProgressView()
                                    .padding(.trailing, 4)
                            } else {
                                Image(systemName: "dot.radiowaves.left.and.right")
                            }
                            Text(isScanning ? "正在扫描局域网…" : "扫描局域网 PC (UDP 7801)")
                        }
                    }
                    .disabled(isScanning)

                    if let scanMessage = scanMessage {
                        Text(scanMessage)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    ForEach(discoveredHosts) { item in
                        Button {
                            profile.host = item.ip
                            if profile.name.trimmingCharacters(in: .whitespaces).isEmpty || profile.name == "我的电脑" {
                                profile.name = item.server
                            }
                            discoveryPortText = String(item.port)
                            if let gw = item.gatewayPort {
                                gatewayPortText = String(gw)
                            }
                            ADHapticManager.shared.selectionTick()
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.server)
                                        .font(.subheadline)
                                        .fontWeight(.medium)
                                        .foregroundColor(.primary)
                                    Text("\(item.ip)  ·  WS:\(item.gatewayPort ?? 7802)  ·  v\(item.proto).\(item.protoMinor)")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                if item.authRequired {
                                    Image(systemName: "lock.fill")
                                        .font(.caption)
                                        .foregroundColor(.orange)
                                }
                                Text("填入")
                                    .font(.caption)
                                    .foregroundColor(.accentColor)
                            }
                        }
                    }
                }
            }
            .navigationTitle(isNew ? "添加电脑" : "编辑电脑")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        presentationMode.wrappedValue.dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        var copy = profile
                        copy.discoveryPort = Int(discoveryPortText) ?? AgentDeckConstants.defaultDiscoveryPort
                        copy.gatewayPort = Int(gatewayPortText) ?? AgentDeckConstants.defaultGatewayPort
                        onSave(copy, connectNow)
                        presentationMode.wrappedValue.dismiss()
                    }
                    .disabled(profile.trimmedHost.isEmpty)
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func runScan() {
        isScanning = true
        scanMessage = nil
        let port = Int(discoveryPortText) ?? AgentDeckConstants.defaultDiscoveryPort
        let extras = profile.trimmedHost.isEmpty ? [] : [profile.trimmedHost]
        DiscoveryService.scan(port: port, extraTargets: extras, timeout: 1.6) { results in
            isScanning = false
            discoveredHosts = results
            if results.isEmpty {
                scanMessage = "未发现响应的 PC，请确认在同一 Wi-Fi 且允许本地网络权限。"
            } else {
                scanMessage = "发现 \(results.count) 台主机，点击即可填入。"
            }
        }
    }
}
