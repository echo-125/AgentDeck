import Foundation

struct HostProfile: Identifiable, Codable, Equatable {
    var id: UUID
    var name: String
    var host: String
    var discoveryPort: Int
    var gatewayPort: Int
    var authToken: String

    init(
        id: UUID = UUID(),
        name: String = "我的电脑",
        host: String = "192.168.1.100",
        discoveryPort: Int = 7801,
        gatewayPort: Int = 7802,
        authToken: String = ""
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.discoveryPort = discoveryPort
        self.gatewayPort = gatewayPort
        self.authToken = authToken
    }

    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? host : trimmed
    }

    var trimmedHost: String {
        host.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var trimmedToken: String {
        authToken.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct DiscoveryResult: Identifiable, Equatable {
    var id: String { "\(ip):\(gatewayPort ?? port)" }
    let ip: String
    let server: String
    let serverVersion: String
    let proto: Int
    let protoMinor: Int
    let port: Int
    let gatewayPort: Int?
    let authRequired: Bool
    let capabilities: [String]
}

enum ConnectionStatus: Equatable {
    case disconnected
    case connecting
    case connected
    case reconnecting(attempt: Int)
    case authFailed(String)

    var label: String {
        switch self {
        case .disconnected:
            return "未连接"
        case .connecting:
            return "连接中"
        case .connected:
            return "已连接"
        case .reconnecting(let attempt):
            return "重连中(\(attempt))"
        case .authFailed:
            return "鉴权失败"
        }
    }

    var shortCode: String {
        switch self {
        case .disconnected:
            return "OFF"
        case .connecting:
            return "WAIT"
        case .connected:
            return "OK"
        case .reconnecting(let attempt):
            return "R\(attempt)"
        case .authFailed:
            return "401"
        }
    }

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

struct ServerState: Equatable {
    var engineReady: Bool = false
    var model: String = ""
    var phase: String = "空闲"
    var autoInject: Bool = true
    var autoEnter: Bool = false
    var activeDevices: Int = 0

    var shortModelName: String {
        guard !model.isEmpty else { return "未知模型" }
        var name = model
        if name.hasSuffix(".bin") {
            name.removeLast(4)
        }
        if name.hasPrefix("ggml-") {
            name.removeFirst(5)
        }
        return name
    }

    static func fromJSON(_ dict: [String: Any]) -> ServerState {
        ServerState(
            engineReady: dict["engine_ready"] as? Bool ?? false,
            model: dict["model"] as? String ?? "",
            phase: dict["phase"] as? String ?? "空闲",
            autoInject: dict["auto_inject"] as? Bool ?? true,
            autoEnter: dict["auto_enter"] as? Bool ?? false,
            activeDevices: dict["active_devices"] as? Int ?? 0
        )
    }
}

enum HistoryItemKind: String, Codable {
    case voice
    case text
    case image
}

struct HistoryItem: Identifiable, Codable, Equatable {
    var id: UUID
    var timestamp: Date
    var kind: HistoryItemKind
    var text: String
    var summary: String
    var ms: Int
    var ok: Bool
    var injected: Bool
    var pasted: Bool
    var clipboard: Bool
    var err: String

    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        kind: HistoryItemKind,
        text: String,
        summary: String = "",
        ms: Int = 0,
        ok: Bool = true,
        injected: Bool = false,
        pasted: Bool = false,
        clipboard: Bool = false,
        err: String = ""
    ) {
        self.id = id
        self.timestamp = timestamp
        self.kind = kind
        self.text = text
        self.summary = summary
        self.ms = ms
        self.ok = ok
        self.injected = injected
        self.pasted = pasted
        self.clipboard = clipboard
        self.err = err
    }

    var displayText: String {
        if !text.isEmpty { return text }
        if !summary.isEmpty { return summary }
        if !err.isEmpty { return err }
        return "（空）"
    }

    var kindLabel: String {
        switch kind {
        case .voice: return "语音"
        case .text: return "文本"
        case .image: return "图片"
        }
    }

    var symbolName: String {
        switch kind {
        case .voice: return "waveform"
        case .text: return "text.cursor"
        case .image: return "photo"
        }
    }
}

enum PhraseKind: String, Codable, CaseIterable {
    case text
    case key

    var label: String {
        switch self {
        case .text: return "文本短语"
        case .key: return "按键指令"
        }
    }
}

struct PhraseItem: Identifiable, Codable, Equatable {
    var id: UUID
    var title: String
    var kind: PhraseKind
    var content: String
    var sendEnter: Bool
    var symbolName: String

    init(
        id: UUID = UUID(),
        title: String,
        kind: PhraseKind,
        content: String,
        sendEnter: Bool = false,
        symbolName: String = "paperplane"
    ) {
        self.id = id
        self.title = title
        self.kind = kind
        self.content = content
        self.sendEnter = sendEnter
        self.symbolName = symbolName
    }

    static let defaults: [PhraseItem] = [
        PhraseItem(
            title: "继续",
            kind: .text,
            content: "继续",
            sendEnter: true,
            symbolName: "arrow.right.circle"
        ),
        PhraseItem(
            title: "只输出关键代码",
            kind: .text,
            content: "只输出修改后的关键代码",
            sendEnter: true,
            symbolName: "chevron.left.forwardslash.chevron.right"
        ),
        PhraseItem(
            title: "排查这个报错",
            kind: .text,
            content: "帮我排查这个报错",
            sendEnter: true,
            symbolName: "ant"
        ),
        PhraseItem(
            title: "补充单元测试",
            kind: .text,
            content: "补充边界单元测试",
            sendEnter: true,
            symbolName: "checkmark.shield"
        ),
        PhraseItem(
            title: "Tab",
            kind: .key,
            content: "tab",
            sendEnter: false,
            symbolName: "arrow.right.to.line"
        ),
        PhraseItem(
            title: "Esc",
            kind: .key,
            content: "esc",
            sendEnter: false,
            symbolName: "escape"
        ),
        PhraseItem(
            title: "Space",
            kind: .key,
            content: "space",
            sendEnter: false,
            symbolName: "space"
        ),
    ]
}

enum AudioCaptureMode: String, Codable, CaseIterable, Identifiable {
    case standard
    case voiceChat
    case measurement

    var id: String { rawValue }

    var label: String {
        switch self {
        case .standard: return "标准模式"
        case .voiceChat: return "语音降噪"
        case .measurement: return "原始采集"
        }
    }

    var detail: String {
        switch self {
        case .standard: return "平衡音质与延迟（默认）"
        case .voiceChat: return "启用系统回声消除与人声增强"
        case .measurement: return "尽量关闭自动增益与滤波"
        }
    }
}

struct ToastMessage: Identifiable, Equatable {
    enum Style: Equatable {
        case info
        case success
        case warning
        case error
    }

    let id = UUID()
    let text: String
    let style: Style
}

struct ImageUploadResponse: Equatable {
    let ok: Bool
    let pasted: Bool
    let clipboard: Bool
    let width: Int
    let height: Int
    let targetApp: String
    let summary: String
    let err: String

    var userMessage: String {
        if !ok {
            return err.isEmpty ? "图片发送失败" : err
        }
        if pasted {
            if !targetApp.isEmpty {
                return "已粘贴到 \(targetApp)"
            }
            return summary.isEmpty ? "已粘贴到输入区" : summary
        }
        if clipboard {
            return summary.isEmpty ? "已存入电脑剪贴板" : summary
        }
        return summary.isEmpty ? "图片发送完成" : summary
    }
}

enum SpeechEngineKind: String, Codable, CaseIterable, Identifiable {
    case pc
    case apple

    var id: String { rawValue }

    var label: String {
        switch self {
        case .pc: return "PC 本地 ASR"
        case .apple: return "iOS 语音识别"
        }
    }

    var shortBadge: String {
        switch self {
        case .pc: return "PC"
        case .apple: return "iOS"
        }
    }

    var detail: String {
        switch self {
        case .pc: return "通过局域网送往电脑端 Whisper / Qwen3 识别"
        case .apple: return "调用苹果原生 SFSpeechRecognizer 实时流式出字"
        }
    }
}

struct AppSettings: Codable, Equatable {
    var audioMode: AudioCaptureMode = .standard
    var softwareGain: Double = 1.0
    var hapticsEnabled: Bool = true
    var hapticStyle: ADHapticStyle = .medium
    var hapticIntensity: Double = 0.75
    var speechEngine: SpeechEngineKind = .pc
    var draftReviewMode: Bool = true
    var iosPreferOnDevice: Bool = true
    var customContextualTerms: String = ""
    var pairedAutoCenterCursor: Bool = true
    var sendWithEnterInCapsule: Bool = false
    var debugModeEnabled: Bool = false
    var showTelemetryStrip: Bool = false

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        audioMode = try c.decodeIfPresent(AudioCaptureMode.self, forKey: .audioMode) ?? .standard
        softwareGain = try c.decodeIfPresent(Double.self, forKey: .softwareGain) ?? 1.0
        hapticsEnabled = try c.decodeIfPresent(Bool.self, forKey: .hapticsEnabled) ?? true
        hapticStyle = try c.decodeIfPresent(ADHapticStyle.self, forKey: .hapticStyle) ?? .medium
        hapticIntensity = try c.decodeIfPresent(Double.self, forKey: .hapticIntensity) ?? 0.75
        speechEngine = try c.decodeIfPresent(SpeechEngineKind.self, forKey: .speechEngine) ?? .pc
        draftReviewMode = try c.decodeIfPresent(Bool.self, forKey: .draftReviewMode) ?? true
        iosPreferOnDevice = try c.decodeIfPresent(Bool.self, forKey: .iosPreferOnDevice) ?? true
        customContextualTerms = try c.decodeIfPresent(String.self, forKey: .customContextualTerms) ?? ""
        pairedAutoCenterCursor = try c.decodeIfPresent(Bool.self, forKey: .pairedAutoCenterCursor) ?? true
        sendWithEnterInCapsule = try c.decodeIfPresent(Bool.self, forKey: .sendWithEnterInCapsule) ?? false
        debugModeEnabled = try c.decodeIfPresent(Bool.self, forKey: .debugModeEnabled) ?? false
        showTelemetryStrip = try c.decodeIfPresent(Bool.self, forKey: .showTelemetryStrip) ?? false
    }

    var resolvedContextualTerms: [String] {
        var terms = AgentDeckConstants.defaultContextualTerms
        let separators = CharacterSet(charactersIn: ",，\n;；")
        let extras = customContextualTerms
            .components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        for term in extras where !terms.contains(term) {
            terms.append(term)
        }
        return terms
    }
}

enum AgentDeckConstants {
    static let defaultDiscoveryPort = 7801
    static let defaultGatewayPort = 7802
    static let discoveryMagic = "AGENTDECK_DISCOVER_V1"
    static let maxAudioDurationSeconds: TimeInterval = 60.0
    static let maxImageBytes = 12 * 1024 * 1024
    static let maxImageLongEdge: CGFloat = 1920.0
    static let jpegCompressionQuality: CGFloat = 0.84
    static let maxHistoryItems = 50
    static let pingIntervalSeconds: TimeInterval = 10.0
    static var clientVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.4.0"
    }
    static var buildNumber: String {
        (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "1"
    }
    static var formattedVersion: String {
        "v\(clientVersion) (build \(buildNumber))"
    }
    static let defaultContextualTerms: [String] = [
        "AgentDeck",
        "SwiftUI",
        "UIKit",
        "Spring Boot",
        "FastAPI",
        "Rust",
        "Whisper",
        "Qwen3",
        "Claude Code",
        "GitHub",
        "GitHub Actions",
        "TypeScript",
        "Python",
        "Docker",
        "Kubernetes",
        "PostgreSQL",
        "Redis",
        "WebSocket",
        "REST API",
        "TrollStore",
        "Xcode",
    ]
    static let capabilities: [String] = [
        "audio_pcm",
        "key_action",
        "text_action",
        "state_sync",
        "control",
        "image_action",
    ]
}
