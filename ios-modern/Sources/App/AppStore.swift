import Combine
import Foundation
import UIKit

enum ADMainTab: Int, CaseIterable, Hashable {
    case editing = 0
    case symbols = 1
    case phrases = 2
}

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

enum ADAppPhase: Equatable {
    case active
    case inactive
    case background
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
    private static let nextSequenceKey = "agentdeck.modern.next_seq.v1"

    // Subsystems
    let client = AgentDeckClient()
    let audioEngine = AudioCaptureEngine()
    let appleSpeech = AppleSpeechEngine()
    let meter = AudioMeterStore()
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

    // Navigation & Draft Capsule state
    @Published var selectedTab: ADMainTab = .editing
    @Published var draftText: String = ""
    @Published var draftSelection: NSRange = NSRange(location: 0, length: 0)
    @Published var isDraftFocused: Bool = false
    @Published var draftHeight: CGFloat = 36
    @Published var nextSequenceNumber: Int = 1

    // Recording state (high-frequency RMS/waveform/timer lives in `meter`)
    @Published var recordingPhase: RecordingPhase = .idle
    @Published var activeRecordingEngine: SpeechEngineKind = .pc
    @Published var cancelProgress: Double = 0.0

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

    private var toastDismissTask: DispatchWorkItem?
    private var lastSubmittedKind: HistoryItemKind = .voice
    private var lastSubmittedText: String = ""
    private var lastSubmittedExpectsDraft: Bool = false
    private var appleSpeechBaseDraft: String = ""
    private var appleSpeechDraftMode: Bool = true
    private var appleSpeechStartedAt: Date?
    private var didBootstrap = false

    var activeHost: HostProfile? {
        if let id = activeHostId, let match = hosts.first(where: { $0.id == id }) {
            return match
        }
        return hosts.first
    }

    init() {
        loadPersistedState()
        ADHapticManager.shared.configure(
            enabled: settings.hapticsEnabled,
            style: settings.hapticStyle,
            intensity: settings.hapticIntensity
        )
        wireCallbacks()
        CrashRecorder.recordBootStage("appstore_init_done")
    }

    /// Runs non-visual startup work after the first SwiftUI frame has been committed
    /// so cold launch never stalls on a blank launch screen.
    func bootstrapAfterFirstFrame() {
        guard !didBootstrap else { return }
        didBootstrap = true
        if let prevBoot = CrashRecorder.loadLastBootTrace() {
            logger.log("上次启动轨迹: \(prevBoot)", category: .ui)
        }
        CrashRecorder.recordBootStage("bootstrap_start")
        lastCrashReport = CrashRecorder.loadLastCrashReport()
        startTelemetryTimerIfNeeded()

        if let host = activeHost, !host.trimmedHost.isEmpty {
            logger.log("初始化连接至 \(host.displayName) (\(host.trimmedHost):\(host.gatewayPort))", category: .net)
            client.connect(to: host)
        }
        CrashRecorder.recordBootStage("bootstrap_done")
    }

    // MARK: - Callback wiring

    private func wireCallbacks() {
        client.onStatusChange = { [weak self] status in
            guard let self = self else { return }
            self.connectionStatus = status
            if !status.isConnected && self.recordingPhase == .processing && self.activeRecordingEngine == .pc {
                self.recordingPhase = .idle
                self.lastSubmittedExpectsDraft = false
            }
            if case .authFailed(let err) = status {
                self.showToast("鉴权失败：\(err)", style: .error)
                ADHapticManager.shared.error()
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
            let expectedDraft = self.lastSubmittedExpectsDraft
            self.lastSubmittedExpectsDraft = false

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
                    event.ok
                        ? Self.compactToastSummary(event.summary, fallback: "图片已发送", injected: event.injected)
                        : (event.err.isEmpty ? "图片发送失败" : event.err),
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
                ADHapticManager.shared.success()
                if kind == .voice && expectedDraft && !event.injected && !displayText.isEmpty {
                    self.appendTextToDraft(displayText)
                    self.showToast("已回传草稿，可修改后发送", style: .success)
                    return
                }
                let fallbackText = !displayText.isEmpty ? String(displayText.prefix(24)) : "已完成"
                let shortMsg = Self.compactToastSummary(event.summary, fallback: fallbackText, injected: event.injected)
                self.showToast(shortMsg, style: .success)
            } else {
                let errText = event.err.isEmpty
                    ? Self.compactToastSummary(event.summary, fallback: "未上屏", injected: false)
                    : event.err
                self.showToast(errText, style: .warning)
            }
        }

        let capturedClient = client
        audioEngine.onPCMChunk = { chunk in
            capturedClient.sendAudioChunk(chunk)
        }

        let capturedMeter = meter
        audioEngine.onRMSUpdate = { rms in
            capturedMeter.pushRMS(rms)
        }

        audioEngine.onMaxDurationReached = { [weak self] in
            guard let self = self else { return }
            if self.isRecordingActive {
                self.showToast("已达 60 秒上限，自动结束", style: .info)
                self.stopRecordingAndSend()
            }
        }

        audioEngine.onInterrupted = { [weak self] reason in
            guard let self = self else { return }
            if self.isRecordingActive && self.activeRecordingEngine == .pc {
                self.client.sendAudioCancel()
                self.resetRecordingUI()
                self.showToast(reason, style: .warning)
                ADHapticManager.shared.error()
            }
        }

        // Apple Speech callbacks
        appleSpeech.onRMSUpdate = { rms in
            capturedMeter.pushRMS(rms)
        }

        appleSpeech.onPartialText = { [weak self] partial in
            guard let self = self else { return }
            guard self.activeRecordingEngine == .apple else { return }
            let combined = Self.combineDraft(base: self.appleSpeechBaseDraft, addition: partial)
            self.draftText = combined
            let end = (combined as NSString).length
            self.draftSelection = NSRange(location: end, length: 0)
        }

        appleSpeech.onFinalText = { [weak self] finalText in
            guard let self = self else { return }
            guard self.activeRecordingEngine == .apple else { return }
            let elapsedMs = self.appleSpeechStartedAt.map { Int((Date().timeIntervalSince($0) * 1000).rounded()) } ?? 0
            self.appleSpeechStartedAt = nil
            let cleaned = finalText.trimmingCharacters(in: .whitespacesAndNewlines)

            self.resetRecordingUI()

            guard !cleaned.isEmpty else {
                self.draftText = self.appleSpeechBaseDraft
                self.showToast("未检测到有效语音", style: .warning)
                return
            }

            if self.appleSpeechDraftMode {
                let combined = Self.combineDraft(base: self.appleSpeechBaseDraft, addition: cleaned)
                self.draftText = combined
                let end = (combined as NSString).length
                self.draftSelection = NSRange(location: end, length: 0)
                ADHapticManager.shared.success()
                self.appendHistory(HistoryItem(
                    kind: .voice,
                    text: cleaned,
                    summary: "iOS 语音草稿",
                    ms: elapsedMs,
                    ok: true,
                    injected: false
                ))
                self.showToast("已填入输入框，可修改后发送", style: .success)
            } else {
                self.draftText = self.appleSpeechBaseDraft
                let end = (self.draftText as NSString).length
                self.draftSelection = NSRange(location: end, length: 0)
                if self.connectionStatus.isConnected {
                    self.sendText(cleaned, enter: self.settings.sendWithEnterInCapsule)
                } else {
                    self.draftText = Self.combineDraft(base: self.appleSpeechBaseDraft, addition: cleaned)
                    self.showToast("未连接电脑，已保留在草稿框", style: .warning)
                }
            }
        }

        appleSpeech.onError = { [weak self] message in
            guard let self = self else { return }
            guard self.activeRecordingEngine == .apple else { return }
            self.appleSpeechStartedAt = nil
            self.resetRecordingUI()
            if !self.appleSpeechBaseDraft.isEmpty || self.draftText.isEmpty {
                self.draftText = self.appleSpeechBaseDraft
            }
            self.showToast("iOS 识别：\(message)", style: .warning)
            ADHapticManager.shared.error()
        }

        appleSpeech.onMaxDurationReached = { [weak self] in
            guard let self = self else { return }
            if self.isRecordingActive && self.activeRecordingEngine == .apple {
                self.showToast("已达 60 秒上限，自动定稿", style: .info)
                self.stopRecordingAndSend()
            }
        }
    }

    var isRecordingActive: Bool {
        recordingPhase == .holding || recordingPhase == .cancelArmed || recordingPhase == .locked
    }

    // MARK: - App lifecycle

    func handleScenePhaseChanged(to phase: ADAppPhase) {
        switch phase {
        case .active:
            CrashRecorder.recordBootStage("scene_active")
            guard didBootstrap else { return }
            client.resumeFromBackground()
            startTelemetryTimerIfNeeded()
        case .background:
            CrashRecorder.recordBootStage("scene_background")
            if isRecordingActive {
                cancelRecording()
            }
            meter.stopTelemetry()
            client.disconnectForBackground()
        case .inactive:
            // Avoid tearing down the WebSocket on transient .inactive states
            // (Control Center, Notification Center, permission dialogs, resume ramp).
            break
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
        ADHapticManager.shared.keyTap()
        client.connect(to: host)
        showToast("正在重连 \(host.displayName)…", style: .info)
    }

    // MARK: - Remote control & actions

    func toggleAutoInject() {
        guard ensureConnected() else { return }
        ADHapticManager.shared.selectionTick()
        let next = !serverState.autoInject
        client.sendControl(op: "set_auto_inject", value: next)
    }

    func toggleAutoEnter() {
        guard ensureConnected() else { return }
        ADHapticManager.shared.selectionTick()
        let next = !serverState.autoEnter
        client.sendControl(op: "set_auto_enter", value: next)
    }

    func toggleSpeechEngine() {
        var updated = settings
        updated.speechEngine = (settings.speechEngine == .pc) ? .apple : .pc
        updateSettings(updated)
        ADHapticManager.shared.selectionTick()
        showToast("已切换至 \(updated.speechEngine.label)", style: .info, duration: 1.5)
    }

    func toggleDraftReviewMode() {
        var updated = settings
        updated.draftReviewMode.toggle()
        updateSettings(updated)
        ADHapticManager.shared.selectionTick()
        showToast(updated.draftReviewMode ? "已开启：识别先入输入框" : "已开启：识别极速直发", style: .info, duration: 1.6)
    }

    func toggleCapsuleEnter() {
        var updated = settings
        updated.sendWithEnterInCapsule.toggle()
        updateSettings(updated)
        ADHapticManager.shared.selectionTick()
    }

    func sendKey(_ key: String, repeatCount: Int = 1, haptic: Bool = true) {
        guard ensureConnected() else { return }
        if haptic { ADHapticManager.shared.keyTap() }
        client.sendKeyAction(key: key, repeatCount: repeatCount)
    }

    func sendText(_ text: String, enter: Bool = false) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if text.utf8.count > 7500 {
            showToast("文本超过 8 KiB 单次发送上限", style: .warning)
            ADHapticManager.shared.error()
            return
        }
        guard ensureConnected() else { return }
        ADHapticManager.shared.keyTap()
        lastSubmittedKind = .text
        lastSubmittedText = text
        lastSubmittedExpectsDraft = false
        client.sendTextAction(text: text, enter: enter)
    }

    func sendDraft(enter: Bool? = nil) {
        let trimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if draftText.utf8.count > 7500 {
            showToast("草稿超过 8 KiB 单次发送上限", style: .warning)
            ADHapticManager.shared.error()
            return
        }
        guard ensureConnected() else { return }
        let shouldEnter = enter ?? settings.sendWithEnterInCapsule
        let payload = draftText
        ADHapticManager.shared.recordStart()
        lastSubmittedKind = .text
        lastSubmittedText = payload
        lastSubmittedExpectsDraft = false
        client.sendTextAction(text: payload, enter: shouldEnter)
        draftText = ""
        draftSelection = NSRange(location: 0, length: 0)
        draftHeight = 36
    }

    func clearDraft() {
        ADHapticManager.shared.keyTap()
        draftText = ""
        draftSelection = NSRange(location: 0, length: 0)
        draftHeight = 36
    }

    func dismissDraftKeyboard() {
        isDraftFocused = false
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    func appendTextToDraft(_ text: String) {
        let combined = Self.combineDraft(base: draftText, addition: text)
        draftText = combined
        let end = (combined as NSString).length
        draftSelection = NSRange(location: end, length: 0)
    }

    // MARK: - Smart symbol routing

    func insertSymbol(_ item: ADSymbolItem) {
        let actualText: String
        if item.isSmartSequence {
            actualText = "\(nextSequenceNumber). "
            nextSequenceNumber += 1
            UserDefaults.standard.set(nextSequenceNumber, forKey: Self.nextSequenceKey)
        } else {
            actualText = item.text
        }

        let shouldRouteToDraft = isDraftFocused || !draftText.isEmpty
        if shouldRouteToDraft {
            ADHapticManager.shared.keyTap()
            let ns = draftText as NSString
            let loc = min(max(0, draftSelection.location), ns.length)
            let len = min(max(0, draftSelection.length), ns.length - loc)
            let range = NSRange(location: loc, length: len)
            draftText = ns.replacingCharacters(in: range, with: actualText)
            let addedLen = (actualText as NSString).length
            if item.isPaired && settings.pairedAutoCenterCursor && actualText.count == 2 {
                draftSelection = NSRange(location: loc + 1, length: 0)
            } else {
                draftSelection = NSRange(location: loc + addedLen, length: 0)
            }
            return
        }

        // Otherwise send straight to PC cursor.
        guard ensureConnected() else { return }
        ADHapticManager.shared.keyTap()
        client.sendTextAction(text: actualText, enter: false)
        if item.isPaired && settings.pairedAutoCenterCursor && actualText.count == 2 {
            let capturedClient = client
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                capturedClient.sendKeyAction(key: "left", repeatCount: 1)
            }
        }
    }

    func resetSmartSequence() {
        nextSequenceNumber = 1
        UserDefaults.standard.set(1, forKey: Self.nextSequenceKey)
        ADHapticManager.shared.recordLock()
        showToast("智能序号已重置为 1.", style: .info, duration: 1.5)
    }

    // MARK: - Phrases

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
        ADHapticManager.shared.error()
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
                                ADHapticManager.shared.success()
                                self.showToast(resp.userMessage, style: .success)
                            } else {
                                ADHapticManager.shared.error()
                                self.showToast(resp.userMessage, style: .error)
                            }
                        case .failure(let error):
                            ADHapticManager.shared.error()
                            self.showToast("图片发送失败：\(error.localizedDescription)", style: .error)
                        }
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.isBusyUploading = false
                    ADHapticManager.shared.error()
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
                    ADHapticManager.shared.error()
                } else {
                    ADHapticManager.shared.success()
                    self.ocrPreviewText = text
                    self.showOCRPreview = true
                    self.logger.log("Vision OCR 识别成功 (\(text.count) chars)", category: .ui)
                }
            case .failure(let err):
                ADHapticManager.shared.error()
                self.showToast("OCR 失败：\(err.localizedDescription)", style: .error)
                self.logger.log("Vision OCR 失败: \(err.localizedDescription)", category: .err)
            }
        }
    }

    // MARK: - Dual-mode recording state machine

    func beginHoldingRecording() {
        startRecording(locked: false)
    }

    func startLockedRecordingFromShortcut() {
        startRecording(locked: true)
    }

    private func startRecording(locked: Bool) {
        guard !isRecordingActive else { return }
        let engine = settings.speechEngine

        if engine == .pc {
            guard ensureConnected() else { return }
            activeRecordingEngine = .pc
            audioEngine.requestPermission { [weak self] granted in
                guard let self = self else { return }
                guard granted else {
                    self.showToast("请在系统设置中开启麦克风权限", style: .error)
                    ADHapticManager.shared.error()
                    return
                }
                if self.isRecordingActive { return }
                self.client.resetSentChunkCounter()
                let injectOverride: Bool? = self.settings.draftReviewMode ? false : nil
                self.lastSubmittedExpectsDraft = self.settings.draftReviewMode
                self.client.sendAudioStart(rate: 16000, channels: 1, inject: injectOverride)

                switch self.audioEngine.start(mode: self.settings.audioMode, gain: self.settings.softwareGain) {
                case .success:
                    self.enterActiveRecordingUI(locked: locked)
                case .failure(let error):
                    self.lastSubmittedExpectsDraft = false
                    self.client.sendAudioCancel()
                    self.showToast("录音启动失败：\(error.localizedDescription)", style: .error)
                    ADHapticManager.shared.error()
                }
            }
        } else {
            if !settings.draftReviewMode && !connectionStatus.isConnected {
                showToast("直发模式需连接电脑（或开启草稿模式）", style: .warning)
                ADHapticManager.shared.error()
                return
            }
            activeRecordingEngine = .apple
            appleSpeech.requestPermissions { [weak self] micOK, speechOK in
                guard let self = self else { return }
                guard micOK else {
                    self.showToast("请在系统设置中开启麦克风权限", style: .error)
                    ADHapticManager.shared.error()
                    return
                }
                guard speechOK else {
                    self.showToast("请在系统设置中开启语音识别权限", style: .error)
                    ADHapticManager.shared.error()
                    return
                }
                if self.isRecordingActive { return }
                self.appleSpeechBaseDraft = self.draftText
                self.appleSpeechDraftMode = self.settings.draftReviewMode
                self.appleSpeechStartedAt = Date()
                let terms = self.settings.resolvedContextualTerms
                switch self.appleSpeech.start(preferOnDevice: self.settings.iosPreferOnDevice, contextualTerms: terms) {
                case .success:
                    self.enterActiveRecordingUI(locked: locked)
                case .failure(let error):
                    self.appleSpeechStartedAt = nil
                    self.showToast("iOS 语音启动失败：\(error.localizedDescription)", style: .error)
                    ADHapticManager.shared.error()
                }
            }
        }
    }

    private func enterActiveRecordingUI(locked: Bool) {
        cancelProgress = 0.0
        if locked {
            ADHapticManager.shared.recordLock()
            recordingPhase = .locked
        } else {
            ADHapticManager.shared.recordStart()
            recordingPhase = .holding
        }
        meter.beginRecording()
    }

    func updateCancelProgress(_ progress: Double) {
        let clamped = max(0.0, min(1.0, progress))
        if abs(clamped - cancelProgress) > 0.02 {
            cancelProgress = clamped
        }
    }

    func updateCancelArmed(_ armed: Bool) {
        guard recordingPhase == .holding || recordingPhase == .cancelArmed else { return }
        if armed && recordingPhase != .cancelArmed {
            recordingPhase = .cancelArmed
            cancelProgress = 1.0
            ADHapticManager.shared.cancelThreshold()
        } else if !armed && recordingPhase != .holding {
            recordingPhase = .holding
        }
    }

    func lockRecording() {
        guard recordingPhase == .holding || recordingPhase == .cancelArmed else { return }
        recordingPhase = .locked
        cancelProgress = 0.0
        ADHapticManager.shared.recordLock()
        logger.log("录音已锁定（免手按长录）", category: .audio)
    }

    func stopRecordingAndSend() {
        guard isRecordingActive else { return }
        lastSubmittedKind = .voice
        lastSubmittedText = ""
        cancelProgress = 0.0
        meter.endRecording()
        recordingPhase = .processing
        ADHapticManager.shared.keyTap()

        if activeRecordingEngine == .apple {
            appleSpeech.stop()
        } else {
            audioEngine.stop(flushRemaining: true)
            client.sendAudioStop()
        }
    }

    func cancelRecording() {
        guard isRecordingActive else { return }
        if activeRecordingEngine == .apple {
            appleSpeech.cancel()
            draftText = appleSpeechBaseDraft
            appleSpeechStartedAt = nil
        } else {
            audioEngine.stop(flushRemaining: false)
            lastSubmittedExpectsDraft = false
            client.sendAudioCancel()
        }
        resetRecordingUI()
        showToast("已取消本次录音", style: .info)
        ADHapticManager.shared.cancelThreshold()
    }

    private func resetRecordingUI() {
        cancelProgress = 0.0
        meter.endRecording()
        recordingPhase = .idle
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
        ADHapticManager.shared.configure(
            enabled: updated.hapticsEnabled,
            style: updated.hapticStyle,
            intensity: updated.hapticIntensity
        )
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
        let payloadText = truncateUTF8Tail(fullText, maxBytes: 6400)
        client.postTextHTTP(host: host, text: payloadText, enter: false) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let resp):
                if resp.statusCode == 200 {
                    self.showToast("日志已发送到电脑输入区", style: .success)
                    ADHapticManager.shared.success()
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
        let capturedClient = client
        meter.startTelemetry(
            enabled: settings.debugModeEnabled && settings.showTelemetryStrip,
            chunkProvider: { capturedClient.sentAudioChunks }
        )
    }

    // MARK: - Helpers

    func showToast(_ text: String, style: ToastMessage.Style = .info, duration: TimeInterval? = nil) {
        let effectiveDuration: TimeInterval = {
            if let explicit = duration { return explicit }
            switch style {
            case .success, .info:
                return 1.6
            case .warning, .error:
                return 2.8
            }
        }()
        toastDismissTask?.cancel()
        toast = ToastMessage(text: text, style: style)
        let work = DispatchWorkItem { [weak self] in
            self?.toast = nil
        }
        toastDismissTask = work
        DispatchQueue.main.asyncAfter(deadline: .now() + effectiveDuration, execute: work)
    }

    /// Condenses verbose PC diagnostic strings (e.g. clipboard restore details) into
    /// crisp pill-sized notifications; full raw text remains in history and debug logs.
    static func compactToastSummary(_ raw: String, fallback: String, injected: Bool) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return fallback }

        if s.hasPrefix("草稿回传") {
            return "已回传草稿，可修改后发送"
        }
        if s.hasPrefix("仅调试转写") {
            return "仅转写（未上屏）"
        }

        // Parse "已上屏 → App.exe (Ctrl+V), 剪贴板未还原（...）"
        if s.hasPrefix("已上屏") {
            let clipboardKept = s.contains("剪贴板未还原") || s.contains("未被覆盖") || s.contains("已保留")
            var appName = ""
            if let arrowRange = s.range(of: "→") {
                let tail = s[arrowRange.upperBound...].trimmingCharacters(in: .whitespaces)
                if let parenIdx = tail.firstIndex(where: { $0 == "(" || $0 == "（" || $0 == "," || $0 == "，" }) {
                    appName = tail[..<parenIdx].trimmingCharacters(in: .whitespaces)
                } else {
                    appName = String(tail.prefix(24))
                }
            }
            var parts: [String] = ["已上屏"]
            if !appName.isEmpty {
                parts.append(appName)
            }
            if clipboardKept {
                parts.append("剪贴板已保留")
            }
            return parts.joined(separator: " · ")
        }

        if s.contains("剪贴板") && !injected {
            return "已存入电脑剪贴板"
        }

        if s.count > 34 {
            return String(s.prefix(32)) + "…"
        }
        return s
    }

    func copyToClipboard(_ text: String, label: String = "已复制到剪贴板") {
        UIPasteboard.general.string = text
        ADHapticManager.shared.keyTap()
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
        ADHapticManager.shared.error()
        return false
    }

    private static func combineDraft(base: String, addition: String) -> String {
        guard !base.isEmpty else { return addition }
        guard !addition.isEmpty else { return base }
        if base.hasSuffix(" ") || base.hasSuffix("\n") {
            return base + addition
        }
        return base + addition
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

        let storedSeq = defaults.integer(forKey: Self.nextSequenceKey)
        nextSequenceNumber = storedSeq >= 1 ? storedSeq : 1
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
