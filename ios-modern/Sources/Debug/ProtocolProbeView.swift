import SwiftUI

struct ProtocolProbeView: View {
    @EnvironmentObject private var store: AppStore

    @State private var customText: String = "AgentDeck iOS 探针测试"
    @State private var customKey: String = "space"
    @State private var customKeyRepeat: Int = 1
    @State private var responseLog: String = "等待触发探针…"
    @State private var isRunning: Bool = false

    private let knownKeys = [
        "space", "enter", "backspace", "tab", "esc",
        "comma", "period", "undo", "delete",
        "up", "down", "left", "right",
    ]

    var body: some View {
        Form {
            Section(header: Text("发现与健康检查")) {
                Button("1. UDP 局域网扫描测试 (7801)") {
                    runUDPProbe()
                }
                .disabled(isRunning)

                Button("2. HTTP GET /api/v1/health（免鉴权）") {
                    runHTTPGet(path: "/api/v1/health", includeAuth: false)
                }
                .disabled(isRunning)

                Button("3. HTTP GET /api/v1/status（需鉴权）") {
                    runHTTPGet(path: "/api/v1/status", includeAuth: true)
                }
                .disabled(isRunning)
            }

            Section(header: Text("动作注入探针")) {
                TextField("自定义测试文本", text: $customText)
                Button("4. 发送自定义文本 (HTTP /api/v1/text)") {
                    runTextProbe()
                }
                .disabled(isRunning || customText.trimmingCharacters(in: .whitespaces).isEmpty)

                Picker("KEY_ACTION 按键", selection: $customKey) {
                    ForEach(knownKeys, id: \.self) { key in
                        Text(key).tag(key)
                    }
                }
                Stepper("重复次数: \(customKeyRepeat)", value: $customKeyRepeat, in: 1...10)
                Button("5. 发送 KEY_ACTION (HTTP /api/v1/key)") {
                    runKeyProbe()
                }
                .disabled(isRunning)
            }

            Section(header: Text("媒体与音频全链路探针")) {
                Button("6. 发送 1×1 测试图片 (POST /api/v1/image)") {
                    runOnePixelImageProbe()
                }
                .disabled(isRunning)

                Button("7. 发送 1 秒 440Hz 合成音频 (WS 全链路)") {
                    runToneAudioProbe()
                }
                .disabled(isRunning || !store.connectionStatus.isConnected)
            }

            Section(header: HStack {
                Text("原始响应输出")
                Spacer()
                if isRunning {
                    ProgressView()
                }
                Button("复制") {
                    store.copyToClipboard(responseLog, label: "已复制探针响应")
                }
                .font(.caption)
            }) {
                Text(responseLog)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.primary)
                    .padding(.vertical, 4)
            }
        }
        .navigationTitle("手动协议探针")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func runUDPProbe() {
        isRunning = true
        responseLog = "正在向 7801 发送 AGENTDECK_DISCOVER_V1…"
        let extras = store.hosts.map { $0.trimmedHost }
        DiscoveryService.scan(extraTargets: extras, timeout: 1.6) { results in
            isRunning = false
            if results.isEmpty {
                responseLog = "UDP 扫描完成：未收到任何主机回复。"
                return
            }
            var lines: [String] = ["UDP 扫描发现 \(results.count) 台主机："]
            for r in results {
                lines.append("""
                • \(r.server) v\(r.serverVersion)
                  IP: \(r.ip)  TCP: \(r.port)  GW: \(r.gatewayPort ?? -1)
                  proto: \(r.proto).\(r.protoMinor)  auth_required: \(r.authRequired)
                  caps: \(r.capabilities.joined(separator: ", "))
                """)
            }
            responseLog = lines.joined(separator: "\n")
        }
    }

    private func runHTTPGet(path: String, includeAuth: Bool) {
        guard let host = store.activeHost else {
            responseLog = "错误：未配置活动主机。"
            return
        }
        isRunning = true
        responseLog = "请求 GET \(path)…"
        store.client.performRawHTTP(
            host: host,
            method: "GET",
            path: path,
            includeAuth: includeAuth
        ) { result in
            isRunning = false
            switch result {
            case .success(let res):
                responseLog = "HTTP \(res.statusCode) (\(res.elapsedMs) ms)\n\n\(prettyJSON(res.body))"
            case .failure(let err):
                responseLog = "请求失败：\(err.localizedDescription)"
            }
        }
    }

    private func runTextProbe() {
        guard let host = store.activeHost else {
            responseLog = "错误：未配置活动主机。"
            return
        }
        isRunning = true
        responseLog = "请求 POST /api/v1/text…"
        store.client.postTextHTTP(host: host, text: customText, enter: false) { result in
            isRunning = false
            switch result {
            case .success(let res):
                responseLog = "HTTP \(res.statusCode) (\(res.elapsedMs) ms)\n\n\(prettyJSON(res.body))"
            case .failure(let err):
                responseLog = "请求失败：\(err.localizedDescription)"
            }
        }
    }

    private func runKeyProbe() {
        guard let host = store.activeHost else {
            responseLog = "错误：未配置活动主机。"
            return
        }
        isRunning = true
        responseLog = "请求 POST /api/v1/key (\(customKey) x\(customKeyRepeat))…"
        store.client.postKeyHTTP(host: host, key: customKey, repeatCount: customKeyRepeat) { result in
            isRunning = false
            switch result {
            case .success(let res):
                responseLog = "HTTP \(res.statusCode) (\(res.elapsedMs) ms)\n\n\(prettyJSON(res.body))"
            case .failure(let err):
                responseLog = "请求失败：\(err.localizedDescription)"
            }
        }
    }

    private func runOnePixelImageProbe() {
        guard let host = store.activeHost else {
            responseLog = "错误：未配置活动主机。"
            return
        }
        guard let jpeg = ImageProcessor.makeOnePixelTestJPEG() else {
            responseLog = "错误：无法生成 1×1 JPEG。"
            return
        }
        isRunning = true
        responseLog = "上传 1×1 测试图片 (\(jpeg.count) B) 到 /api/v1/image…"
        store.client.performRawHTTP(
            host: host,
            method: "POST",
            path: "/api/v1/image",
            contentType: "image/jpeg",
            body: jpeg,
            includeAuth: true
        ) { result in
            isRunning = false
            switch result {
            case .success(let res):
                responseLog = "HTTP \(res.statusCode) (\(res.elapsedMs) ms)\n\n\(prettyJSON(res.body))"
            case .failure(let err):
                responseLog = "请求失败：\(err.localizedDescription)"
            }
        }
    }

    private func runToneAudioProbe() {
        guard store.connectionStatus.isConnected else {
            responseLog = "错误：WebSocket 未连接，无法执行音频流探针。"
            return
        }
        isRunning = true
        let chunks = TestToneGenerator.make440HzChunks()
        responseLog = "发送 audio_start -> \(chunks.count) 个 PCM 分片 (440Hz, 1s) -> audio_stop…\n请同时在日志控制台观察服务端 RX result。"
        store.client.resetSentChunkCounter()
        store.client.sendAudioStart(rate: 16000, channels: 1)

        let client = store.client
        DispatchQueue.global(qos: .userInitiated).async {
            for chunk in chunks {
                client.sendAudioChunk(chunk)
                Thread.sleep(forTimeInterval: 0.04)
            }
            client.sendAudioStop()
            DispatchQueue.main.async {
                isRunning = false
                responseLog += "\n\n已发完 \(chunks.count) 分片并发送 audio_stop，等待 PC 端返回 result。"
            }
        }
    }

    private func prettyJSON(_ raw: String) -> String {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let formatted = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
              let str = String(data: formatted, encoding: .utf8) else {
            return raw
        }
        return str
    }
}
