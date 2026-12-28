import Combine
import Foundation
import UIKit

enum ActivePickerPurpose: Identifiable {
    case sendImage
    case ocr

    var id: String {
        switch self {
        case .sendImage: return "sendImage"
        case .ocr: return "ocr"
        }
    }
}

enum PickerSourceType: Identifiable {
    case camera(ActivePickerPurpose)
    case photoLibrary(ActivePickerPurpose)

    var id: String {
        switch self {
        case .camera(let p): return "cam-\(p.id)"
        case .photoLibrary(let p): return "lib-\(p.id)"
        }
    }

    var purpose: ActivePickerPurpose {
        switch self {
        case .camera(let p), .photoLibrary(let p): return p
        }
    }
}

enum RecordingPhase: Equatable {
    case idle
    case holding
    case cancelArmed
    case locked
    case processing
}

@MainActor
final class AppStore: ObservableObject {
    // Persisted keys
    private static let hostsKey = "agentdeck.modern.hosts.v1"
    private static let activeHostIdKey = "agentdeck.modern.active_host_id.v1"
    private static let historyKey = "agentdeck.modern.history.v1"
    private static let phrasesKey = "agentdeck.modern.phrases.v1"
    private static let settingsKey = "agentdeck.modern.settings.v1"

    // Subsystems
    let client = AgentDeckClient()
    let audioEngine = AudioCaptureEngine()
    let logger = DebugLogger.shared

    // Published state
    @Published var hosts: [HostProfile] = []
    @Published var activeHostId: UUID?
    @Published var connectionStatus: ConnectionStatus = .disconnected
    @Published var serverState: ServerState = ServerState()
    @Published var rttMs: Int?
    @Published var history: [HistoryItem] = []
    @Published var phrases: [PhraseItem] = []
    @Published var settings: AppSettings = AppSettings()

    // Recording & live telemetry
    @Published var recordingPhase: RecordingPhase = .idle
    @Published var currentRMS: Float = 0.0
    @Published var waveformSamples: [Float] = Array(repeating: 0.04, count: 28)
    @Published var recordingElapsed: TimeInterval = 0.0
    @Published var memoryMB: Double = 0.0
    @Published var sentChunksCount: Int = 0

    // Crash report
    @Published var lastCrashReport: String?

    // UI transient state
    @Published var toast: ToastMessage?
    @Published var isBusyUploading: Bool = false
    @Published var isRecognizingOCR: Bool = false
    @Published var activePickerSource: PickerSourceType?
    @Published var showMediaSourceDialog: ActivePickerPurpose?
    @Published var ocrPreviewText: String = ""
    @Published var showOCRPreview: Bool = false
    @Published var showSettingsSheet: Bool = false
    @Published var showHistorySheet: Bool = false
    @Published var showDebugConsoleSheet: Bool = false
    @Published var showProtocolProbeSheet: Bool = false
    @Published var showHostSwitcherSheet: Bool = false

    private var recordStartedAt: Date?
    private var recordingTimer: Timer?
    private var telemetryTimer: Timer?
    private var toastDismissTask: DispatchWorkItem?
    private var lastSubmittedKind: HistoryItemKind = .voice
    private var lastSubmittedText: String = ""

    var activeHost: HostProfile? {
        if let id = activeHostId, let match = hosts.first(where: { $0.id == id }) {
            return match
        }
        return hosts.first
    }

    init() {
        loadPersistedState()
        lastCrashReport = CrashRecorder.loadLastCrashReport()
        HapticsManager.shared.isEnabled = settings.hapticsEnabled
        wireCallbacks()
        startTelemetryTimerIfNeeded()

        if let host = activeHost, !host.trimmedHost.isEmpty {
            logger.log("初始化连接至 \(host.displayName) (\(host.trimmedHost):\(host.gatewayPort))", category: .net)
            client.connect(to: host)
        }
    }

    // MARK: - Callback wiring

    private func wireCallbacks() {
        client.onStatusChange = { [weak self] status in
            guard let self = self else { return }
            self.connectionStatus = status
            if case .authFailed(let err) = status {
                self.showToast("鉴权失败：\(err)", style: .error)
                HapticsManager.shared.error()
            }
        }

        client.onServerState = { [weak self] st in
            self?.serverState = st
        }

        client.onRTTUpdate = { [weak self] ms in
            self?.rttMs = ms
        }

        client.onProtocolError = { [weak self] err, op in
            guard let self = self else { return }
            let prefix = op.map { "[\($0)] " } ?? ""
            self.showToast("\(prefix)\(err)", style: .warning)
        }

        client.onResult = { [weak self] event in
            guard let self = self else { return }
            if self.recordingPhase == .processing {
                self.recordingPhase = .idle
            }

            if event.isImage {
                let item = HistoryItem(
                    kind: .image,
                    text: event.text.isEmpty ? event.summary : event.text,
                    summary: event.summary,
                    ms: event.ms,
                    ok: event.ok,
                    injected: event.injected,
                    pasted: event.injected,
                    clipboard: true,
                    err: event.err
                )
                self.appendHistory(item)
                self.showToast(
                    event.ok ? (event.summary.isEmpty ? "图片已发送" : event.summary) : event.err,
                    style: event.ok ? .success : .error
                )
                return
            }

            let kind = self.lastSubmittedKind
            let displayText = event.text.isEmpty ? (kind == .text ? self.lastSubmittedText : "") : event.text
            let item = HistoryItem(
                kind: kind,
                text: displayText,
                summary: event.summary,
                ms: event.ms,
                ok: event.ok,
                injected: event.injected,
                err: event.err
            )
            if !displayText.isEmpty || !event.summary.isEmpty || !event.err.isEmpty {
                self.appendHistory(item)
            }

            if event.ok {
                HapticsManager.shared.success()
                let msg: String
                if !event.summary.isEmpty {
                    msg = event.summary
                } else if !displayText.isEmpty {
                    msg = String(displayText.prefix(28))
                } else {
                    msg = "已完成"
                }
                self.showToast(msg, style: .success)
            } else {
                let errText = event.err.isEmpty ? (event.summary.isEmpty ? "未注入" : event.summary) : event.err
                self.showToast(errText, style: .warning)
            }
        }

        let capturedClient = client
        audioEngine.onPCMChunk = { [weak self] chunk in
            capturedClient.sendAudioChunk(chunk)
            let count = capturedClient.sentAudioChunks
            DispatchQueue.main.async {
                self?.sentChunksCount = count
            }
        }

        audioEngine.onRMSUpdate = { [weak self] rms in
            guard let self = self else { return }
            self.currentRMS = rms
            if self.recordingPhase == .holding || self.recordingPhase == .locked || self.recordingPhase == .cancelArmed {
                var samples = self.waveformSamples
                samples.removeFirst()
                samples.append(max(0.04, rms))
                self.waveformSamples = samples
            }
        }

        audioEngine.onMaxDurationReached = { [weak self] in
            guard let self = self else { return }
            if self.isRecordingActive {
                self.showToast("已达 60 秒上限，自动发送", style: .info)
                self.stopRecordingAndSend()
            }
        }

        audioEngine.onInterrupted = { [weak self] reason in
            guard let self = self else { return }
            if self.isRecordingActive {
                self.client.sendAudioCancel()
                self.resetRecordingUI()
                self.showToast(reason, style: .warning)
                HapticsManager.shared.error()
            }
        }
    }

    var isRecordingActive: Bool {
        recordingPhase == .holding || recordingPhase == .cancelArmed || recordingPhase == .locked
    }

    // MARK: - App lifecycle

    func handleScenePhaseChanged(to isActive: Bool) {
        if isActive {
            client.resumeFromBackground()
            startTelemetryTimerIfNeeded()
        } else {
            if isRecordingActive {
                cancelRecording()
            }
            telemetryTimer?.invalidate()
            telemetryTimer = nil
            client.disconnectForBackground()
        }
    }

    // MARK: - Hosts & Connection

    func selectHost(_ host: HostProfile) {
        activeHostId = host.id
        persistHosts()
        client.connect(to: host)
        showToast("正在连接 \(host.displayName)", style: .info)
    }

    func upsertHost(_ host: HostProfile, connectImmediately: Bool = false) {
        if let idx = hosts.firstIndex(where: { $0.id == host.id }) {
            hosts[idx] = host
        } else {
            hosts.append(host)
        }
        if activeHostId == nil || connectImmediately || activeHostId == host.id {
            activeHostId = host.id
        }
        persistHosts()
        if connectImmediately || activeHostId == host.id {
            client.connect(to: host)
        }
    }

    func deleteHost(id: UUID) {
        hosts.removeAll { $0.id == id }
        if activeHostId == id {
            activeHostId = hosts.first?.id
            if let next = activeHost {
                client.connect(to: next)
            } else {
                client.disconnect()
            }
        }
        persistHosts()
    }

    func manualReconnect() {
        guard let host = activeHost else {
            showSettingsSheet = true
            return
        }
        HapticsManager.shared.keyTap()
        client.connect(to: host)
        showToast("正在重连 \(host.displayName)…", style: .info)
    }

    // MARK: - Remote control & actions

    func toggleAutoInject() {
        guard ensureConnected() else { return }
        HapticsManager.shared.select()
        let next = !serverState.autoInject
        client.sendControl(op: "set_auto_inject", value: next)
    }

    func toggleAutoEnter() {
        guard ensureConnected() else { return }
        HapticsManager.shared.select()
        let next = !serverState.autoEnter
        client.sendControl(op: "set_auto_enter", value: next)
    }

    func sendKey(_ key: String, repeatCount: Int = 1, haptic: Bool = true) {
        guard ensureConnected() else { return }
        if haptic { HapticsManager.shared.keyTap() }
        client.sendKeyAction(key: key, repeatCount: repeatCount)
    }

    func sendText(_ text: String, enter: Bool = false) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard ensureConnected() else { return }
        HapticsManager.shared.keyTap()
        lastSubmittedKind = .text
        lastSubmittedText = text
        client.sendTextAction(text: text, enter: enter)
    }

    func sendPhrase(_ phrase: PhraseItem) {
        switch phrase.kind {
        case .text:
            sendText(phrase.content, enter: phrase.sendEnter)
        case .key:
            sendKey(phrase.content, repeatCount: 1)
        }
    }

    func upsertPhrase(_ phrase: PhraseItem) {
        if let idx = phrases.firstIndex(where: { $0.id == phrase.id }) {
            phrases[idx] = phrase
        } else {
            phrases.append(phrase)
        }
        persistPhrases()
    }

    func deletePhrase(id: UUID) {
        phrases.removeAll { $0.id == id }
        persistPhrases()
    }

    func resetPhrasesToDefault() {
        phrases = PhraseItem.defaults
        persistPhrases()
        showToast("已恢复默认短语", style: .info)
    }

    // MARK: - Clipboard & Image & OCR

    func sendClipboardToPC() {
        let pasteboard = UIPasteboard.general
        if pasteboard.hasImages, let image = pasteboard.image {
            logger.log("从剪贴板读取图片并准备上传", category: .ui)
            uploadUIImage(image, filename: "clipboard.jpg")
            return
        }
        if let text = pasteboard.string, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            logger.log("从剪贴板读取文本 (\(text.count) chars)", category: .ui)
            sendText(text, enter: false)
            return
        }
        showToast("手机剪贴板为空", style: .warning)
        HapticsManager.shared.error()
    }

    func uploadUIImage(_ image: UIImage, filename: String = "photo.jpg") {
        guard let host = activeHost else {
            showToast("请先配置电脑端主机", style: .warning)
            return
        }
        isBusyUploading = true
        showToast("正在处理并发送图片…", style: .info)

        let start = CFAbsoluteTimeGetCurrent()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let prepared = try ImageProcessor.prepareJPEGForUpload(image: image)
                let kb = Double(prepared.data.count) / 1024.0
                DebugLogger.shared.log(
                    String(format: "图片已预处理 %dx%d %.1fKB", prepared.width, prepared.height, kb),
                    category: .ui
                )
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.client.uploadImage(host: host, jpegData: prepared.data, filename: filename) { result in
                        self.isBusyUploading = false
                        let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - start) * 1000.0).rounded())
                        switch result {
                        case .success(let resp):
                            let item = HistoryItem(
                                kind: .image,
                                text: "图片 \(prepared.width)×\(prepared.height)",
                                summary: resp.userMessage,
                                ms: elapsedMs,
                                ok: resp.ok,
                                injected: resp.pasted,
                                pasted: resp.pasted,
                                clipboard: resp.clipboard,
                                err: resp.err
                            )
                            self.appendHistory(item)
                            if resp.ok {
                                HapticsManager.shared.success()
                                self.showToast(resp.userMessage, style: .success)
                            } else {
                                HapticsManager.shared.error()
                                self.showToast(resp.userMessage, style: .error)
                            }
                        case .failure(let error):
                            HapticsManager.shared.error()
                            self.showToast("图片发送失败：\(error.localizedDescription)", style: .error)
                        }
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.isBusyUploading = false
                    HapticsManager.shared.error()
                    self.showToast(error.localizedDescription, style: .error)
                }
            }
        }
    }

    func handlePickedImage(_ image: UIImage, for purpose: ActivePickerPurpose) {
        switch purpose {
        case .sendImage:
            uploadUIImage(image, filename: "photo.jpg")
        case .ocr:
            runOCR(on: image)
        }
    }

    func runOCR(on image: UIImage) {
        isRecognizingOCR = true
        showToast("正在离线识别文字…", style: .info)
        TextRecognizer.recognize(image: image) { [weak self] result in
            guard let self = self else { return }
            self.isRecognizingOCR = false
            switch result {
            case .success(let text):
                if text.isEmpty {
                    self.showToast("未识别到文字", style: .warning)
                    HapticsManager.shared.error()
                } else {
                    HapticsManager.shared.success()
                    self.ocrPreviewText = text
                    self.showOCRPreview = true
                    self.logger.log("Vision OCR 识别成功 (\(text.count) chars)", category: .ui)
                }
            case .failure(let err):
                HapticsManager.shared.error()
                self.showToast("OCR 失败：\(err.localizedDescription)", style: .error)
                self.logger.log("Vision OCR 失败: \(err.localizedDescription)", category: .err)
            }
        }
    }

    // MARK: - Recording state machine

    func beginHoldingRecording() {
        guard !isRecordingActive else { return }
        guard ensureConnected() else { return }

        audioEngine.requestPermission { [weak self] granted in
            guard let self = self else { return }
            guard granted else {
                self.showToast("请在系统设置中开启麦克风权限", style: .error)
                HapticsManager.shared.error()
                return
            }
            // Start audio session & engine
            self.client.resetSentChunkCounter()
            self.sentChunksCount = 0
            self.client.sendAudioStart(rate: 16000, channels: 1)

            switch self.audioEngine.start(mode: self.settings.audioMode, gain: self.settings.softwareGain) {
            case .success:
                HapticsManager.shared.recordStart()
                self.recordingPhase = .holding
                self.recordStartedAt = Date()
                self.recordingElapsed = 0.0
                self.waveformSamples = Array(repeating: 0.06, count: 28)
                self.startRecordingTimer()
            case .failure(let error):
                self.client.sendAudioCancel()
                self.showToast("录音启动失败：\(error.localizedDescription)", style: .error)
                HapticsManager.shared.error()
            }
        }
    }

    func updateCancelArmed(_ armed: Bool) {
        guard recordingPhase == .holding || recordingPhase == .cancelArmed else { return }
        if armed && recordingPhase != .cancelArmed {
            recordingPhase = .cancelArmed
            HapticsManager.shared.cancelThreshold()
        } else if !armed && recordingPhase != .holding {
            recordingPhase = .holding
        }
    }

    func lockRecording() {
        guard recordingPhase == .holding || recordingPhase == .cancelArmed else { return }
        recordingPhase = .locked
        HapticsManager.shared.recordLock()
        logger.log("录音已锁定（免手按长录）", category: .audio)
    }

    func stopRecordingAndSend() {
        guard isRecordingActive else { return }
        lastSubmittedKind = .voice
        lastSubmittedText = ""
        audioEngine.stop(flushRemaining: true)
        client.sendAudioStop()
        recordingTimer?.invalidate()
        recordingTimer = nil
        recordStartedAt = nil
        recordingElapsed = 0.0
        currentRMS = 0.0
        waveformSamples = Array(repeating: 0.04, count: 28)
        recordingPhase = .processing
        HapticsManager.shared.keyTap()
    }

    func cancelRecording() {
        guard isRecordingActive else { return }
        audioEngine.stop(flushRemaining: false)
        client.sendAudioCancel()
        resetRecordingUI()
        showToast("已取消本次录音", style: .info)
        HapticsManager.shared.cancelThreshold()
    }

    func startLockedRecordingFromShortcut() {
        guard ensureConnected() else { return }
        audioEngine.requestPermission { [weak self] granted in
            guard let self = self else { return }
            guard granted else {
                self.showToast("请先开启麦克风权限", style: .error)
                return
            }
            if self.isRecordingActive { return }
            self.client.resetSentChunkCounter()
            self.sentChunksCount = 0
            self.client.sendAudioStart(rate: 16000, channels: 1)
            switch self.audioEngine.start(mode: self.settings.audioMode, gain: self.settings.softwareGain) {
            case .success:
                self.recordingPhase = .locked
                self.recordStartedAt = Date()
                self.recordingElapsed = 0.0
                self.waveformSamples = Array(repeating: 0.06, count: 28)
                self.startRecordingTimer()
                HapticsManager.shared.recordLock()
            case .failure(let error):
                self.client.sendAudioCancel()
                self.showToast("录音启动失败：\(error.localizedDescription)", style: .error)
            }
        }
    }

    private func resetRecordingUI() {
        recordingTimer?.invalidate()
        recordingTimer = nil
        recordStartedAt = nil
        recordingElapsed = 0.0
        currentRMS = 0.0
        waveformSamples = Array(repeating: 0.04, count: 28)
        recordingPhase = .idle
    }

    private func startRecordingTimer() {
        recordingTimer?.invalidate()
        recordingTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self = self, let start = self.recordStartedAt else { return }
                self.recordingElapsed = Date().timeIntervalSince(start)
            }
        }
    }

    // MARK: - URL Scheme handler

    func handleURL(_ url: URL) {
        guard url.scheme?.lowercased() == "agentdeck-ios" else { return }
        let action = (url.host ?? "").lowercased()
        logger.log("收到 URL Scheme: \(url.absoluteString)", category: .ui)

        switch action {
        case "send-clipboard":
            sendClipboardToPC()
        case "ocr":
            showMediaSourceDialog = .ocr
        case "record":
            startLockedRecordingFromShortcut()
        case "text":
            let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let items = comps?.queryItems ?? []
            let content = items.first(where: { $0.name == "content" })?.value ?? ""
            let enterVal = items.first(where: { $0.name == "enter" })?.value ?? "0"
            let shouldEnter = (enterVal == "1" || enterVal.lowercased() == "true")
            if !content.isEmpty {
                sendText(content, enter: shouldEnter)
            } else {
                showToast("URL 缺少 content 参数", style: .warning)
            }
        default:
            showToast("未知快捷动作：\(action)", style: .warning)
        }
    }

    // MARK: - Settings & Debug

    func updateSettings(_ updated: AppSettings) {
        settings = updated
        HapticsManager.shared.isEnabled = updated.hapticsEnabled
        if !updated.debugModeEnabled {
            settings.showTelemetryStrip = false
        }
        persistSettings()
        startTelemetryTimerIfNeeded()
    }

    func sendLogsToPC(category: LogCategory = .all, search: String = "") {
        guard let host = activeHost else {
            showToast("请先配置电脑端主机", style: .warning)
            return
        }
        let fullText = logger.formattedText(for: category, search: search)
        guard !fullText.isEmpty else {
            showToast("当前没有可发送的日志", style: .warning)
            return
        }
        // Respect server 8 KiB TEXT_ACTION JSON body limit cleanly.
        let payloadText = truncateUTF8Tail(fullText, maxBytes: 6400)
        client.postTextHTTP(host: host, text: payloadText, enter: false) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let resp):
                if resp.statusCode == 200 {
                    self.showToast("日志已发送到电脑输入区", style: .success)
                    HapticsManager.shared.success()
                } else {
                    self.showToast("发送日志失败 (\(resp.statusCode))", style: .error)
                }
            case .failure(let error):
                self.showToast("发送日志失败：\(error.localizedDescription)", style: .error)
            }
        }
    }

    func clearCrashReport() {
        CrashRecorder.clearLastCrashReport()
        lastCrashReport = nil
        showToast("已清除崩溃记录", style: .info)
    }

    private func startTelemetryTimerIfNeeded() {
        telemetryTimer?.invalidate()
        telemetryTimer = nil
        guard settings.debugModeEnabled && settings.showTelemetryStrip else { return }
        memoryMB = MemoryMetrics.currentFootprintMB()
        telemetryTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            let mb = MemoryMetrics.currentFootprintMB()
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.memoryMB = mb
                self.sentChunksCount = self.client.sentAudioChunks
            }
        }
    }

    // MARK: - Helpers

    func showToast(_ text: String, style: ToastMessage.Style = .info, duration: TimeInterval = 2.2) {
        toastDismissTask?.cancel()
        toast = ToastMessage(text: text, style: style)
        let work = DispatchWorkItem { [weak self] in
            self?.toast = nil
        }
        toastDismissTask = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    func copyToClipboard(_ text: String, label: String = "已复制到剪贴板") {
        UIPasteboard.general.string = text
        HapticsManager.shared.keyTap()
        showToast(label, style: .success, duration: 1.4)
    }

    func clearHistory() {
        history.removeAll()
        persistHistory()
        showToast("已清空记录", style: .info)
    }

    private func appendHistory(_ item: HistoryItem) {
        history.insert(item, at: 0)
        if history.count > AgentDeckConstants.maxHistoryItems {
            history.removeLast(history.count - AgentDeckConstants.maxHistoryItems)
        }
        persistHistory()
    }

    private func ensureConnected() -> Bool {
        if connectionStatus.isConnected { return true }
        showToast("尚未连接到电脑端", style: .warning)
        HapticsManager.shared.error()
        return false
    }

    private func truncateUTF8Tail(_ text: String, maxBytes: Int) -> String {
        let data = Data(text.utf8)
        if data.count <= maxBytes { return text }
        let suffix = data.suffix(maxBytes)
        var startIndex = suffix.startIndex
        while startIndex < suffix.endIndex {
            if let decoded = String(data: suffix[startIndex...], encoding: .utf8) {
                return "...(已截取最新 \(suffix.count) 字节)\n" + decoded
            }
            startIndex = suffix.index(after: startIndex)
        }
        return text
    }

    // MARK: - Persistence

    private func loadPersistedState() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: Self.hostsKey),
           let decoded = try? JSONDecoder().decode([HostProfile].self, from: data),
           !decoded.isEmpty {
            hosts = decoded
        } else {
            hosts = [HostProfile(name: "默认电脑", host: "192.168.1.100", discoveryPort: 7801, gatewayPort: 7802)]
        }

        if let idString = defaults.string(forKey: Self.activeHostIdKey),
           let id = UUID(uuidString: idString) {
            activeHostId = id
        } else {
            activeHostId = hosts.first?.id
        }

        if let data = defaults.data(forKey: Self.historyKey),
           let decoded = try? JSONDecoder().decode([HistoryItem].self, from: data) {
            history = decoded
        }

        if let data = defaults.data(forKey: Self.phrasesKey),
           let decoded = try? JSONDecoder().decode([PhraseItem].self, from: data),
           !decoded.isEmpty {
            phrases = decoded
        } else {
            phrases = PhraseItem.defaults
        }

        if let data = defaults.data(forKey: Self.settingsKey),
           let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) {
            settings = decoded
        }
    }

    private func persistHosts() {
        let defaults = UserDefaults.standard
        if let data = try? JSONEncoder().encode(hosts) {
            defaults.set(data, forKey: Self.hostsKey)
        }
        defaults.set(activeHostId?.uuidString, forKey: Self.activeHostIdKey)
    }

    private func persistHistory() {
        if let data = try? JSONEncoder().encode(history) {
            UserDefaults.standard.set(data, forKey: Self.historyKey)
        }
    }

    private func persistPhrases() {
        if let data = try? JSONEncoder().encode(phrases) {
            UserDefaults.standard.set(data, forKey: Self.phrasesKey)
        }
    }

    private func persistSettings() {
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: Self.settingsKey)
        }
    }
}
