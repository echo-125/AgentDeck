import SwiftUI

@MainActor
private final class SpeechProbeHolder: ObservableObject {
    let engine = AppleSpeechEngine()
}

struct ProtocolProbeView: View {
    @EnvironmentObject private var store: AppStore

    @State private var customText: String = "AgentDeck iOS 探针测试"
    @State private var customKey: String = "space"
    @State private var customKeyRepeat: Int = 1
    @State private var responseLog: String = "等待触发探针…"
    @State private var isRunning: Bool = false
    @State private var isTestingAppleSpeech: Bool = false

    @StateObject private var speechProbe = SpeechProbeHolder()

    private var probeSpeechEngine: AppleSpeechEngine {
        speechProbe.engine
    }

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

            Section(header: Text("媒体与语音全链路探针")) {
                Button("6. 发送 1×1 测试图片 (POST /api/v1/image)") {
                    runOnePixelImageProbe()
                }
                .disabled(isRunning)

                Button("7. 发送 1 秒 440Hz 合成音频 (WS 自动上屏)") {
                    runToneAudioProbe(inject: nil)
                }
                .disabled(isRunning || !store.connectionStatus.isConnected)

                Button("8. 测试 PC 草稿模式 (inject: false)") {
                    runToneAudioProbe(inject: false)
                }
                .disabled(isRunning || !store.connectionStatus.isConnected)

                Button(isTestingAppleSpeech ? "停止并定稿 iOS 语音测试" : "9. 测试 iOS 语音识别 (SFSpeechRecognizer)") {
                    toggleAppleSpeechProbe()
                }
                .foregroundColor(isTestingAppleSpeech ? .red : ADTheme.accent)
            }

            Section(header: HStack {
                Text("原始响应输出")
                Spacer()
                if isRunning || isTestingAppleSpeech {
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
        .onDisappear {
            if isTestingAppleSpeech {
                probeSpeechEngine.cancel()
                isTestingAppleSpeech = false
            }
        }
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

    private func runToneAudioProbe(inject: Bool?) {
        guard store.connectionStatus.isConnected else {
            responseLog = "错误：WebSocket 未连接，无法执行音频流探针。"
            return
        }
        isRunning = true
        let chunks = TestToneGenerator.make440HzChunks()
        let modeDesc = inject == false ? "inject=false（草稿模式，不应上屏）" : "默认自动上屏"
        responseLog = "发送 audio_start(\(modeDesc)) -> \(chunks.count) 个 PCM 分片 (440Hz, 1s) -> audio_stop…\n请同时在日志控制台观察 RX result 的 injected 字段。"
        store.client.resetSentChunkCounter()
        store.client.sendAudioStart(rate: 16000, channels: 1, inject: inject)

        let client = store.client
        DispatchQueue.global(qos: .userInitiated).async {
            for chunk in chunks {
                client.sendAudioChunk(chunk)
                Thread.sleep(forTimeInterval: 0.04)
            }
            client.sendAudioStop()
            DispatchQueue.main.async {
                isRunning = false
                responseLog += "\n\n已发完 \(chunks.count) 分片并发送 audio_stop（\(modeDesc)），等待 PC 返回 result。"
            }
        }
    }

    private func toggleAppleSpeechProbe() {
        if isTestingAppleSpeech {
            probeSpeechEngine.stop()
            responseLog += "\n\n已停止采集，等待定稿…"
            return
        }

        probeSpeechEngine.requestPermissions { micOK, speechOK in
            guard micOK else {
                responseLog = "错误：麦克风权限未授予。"
                return
            }
            guard speechOK else {
                responseLog = "错误：语音识别权限（SFSpeechRecognizer）未授予。"
                return
            }

            let preferOnDevice = store.settings.iosPreferOnDevice
            let terms = store.settings.resolvedContextualTerms
            let supportsLocal = probeSpeechEngine.supportsOnDevice
            responseLog = "正在启动 iOS 语音识别…\nlocale=zh-CN  preferOnDevice=\(preferOnDevice)  supportsOnDevice=\(supportsLocal)\nterms=\(terms.count)\n\n请对着麦克风说话，再次点击按钮停止并定稿。"

            probeSpeechEngine.onPartialText = { partial in
                responseLog = "【实时识别中】\n\(partial)"
            }
            probeSpeechEngine.onFinalText = { finalText in
                isTestingAppleSpeech = false
                responseLog = "【定稿成功】\n\(finalText.isEmpty ? "（空）" : finalText)"
            }
            probeSpeechEngine.onError = { err in
                isTestingAppleSpeech = false
                responseLog = "【识别失败】\n\(err)"
            }

            switch probeSpeechEngine.start(preferOnDevice: preferOnDevice, contextualTerms: terms) {
            case .success:
                isTestingAppleSpeech = true
            case .failure(let error):
                isTestingAppleSpeech = false
                responseLog = "启动失败：\(error.localizedDescription)"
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
