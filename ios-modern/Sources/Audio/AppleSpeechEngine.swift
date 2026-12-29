import AVFoundation
import Foundation
import Speech

/// On-device / Apple cloud streaming speech recognition engine built on `SFSpeechRecognizer`.
/// Compatible with iOS 15.0+ (guards `addsPunctuation` with `if #available(iOS 16.0, *)`).
final class AppleSpeechEngine {
    static let defaultLocaleIdentifier = "zh-CN"

    var onPartialText: ((String) -> Void)?
    var onFinalText: ((String) -> Void)?
    var onError: ((String) -> Void)?
    var onRMSUpdate: ((Float) -> Void)?
    var onMaxDurationReached: (() -> Void)?

    private let stateLock = NSLock()
    private let recognizerLock = NSLock()
    private let timerQueue = DispatchQueue(label: "com.agentdeck.modern.apple_speech.timer", qos: .utility)
    // Lazily created on demand so cold launch never blocks on Speech / assistantd IPC.
    private var cachedRecognizer: SFSpeechRecognizer?
    private var didAttemptRecognizerInit = false
    private var audioEngine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var maxDurationTimer: DispatchSourceTimer?
    private var finalFallbackWorkItem: DispatchWorkItem?
    private var observerTokens: [NSObjectProtocol] = []

    private var isRunning = false
    private var isStopping = false
    private var hasDeliveredTerminal = false
    private var latestTranscript = ""
    private var activeOnDeviceAttempt = false
    private var didFallbackToOnline = false
    private var activeTerms: [String] = []
    private var smoothedRMS: Float = 0.0
    private var lastRMSDispatchTime: CFAbsoluteTime = 0

    init() {
        registerNotifications()
    }

    deinit {
        cancel()
        for token in observerTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    private func getRecognizer() -> SFSpeechRecognizer? {
        recognizerLock.lock()
        defer { recognizerLock.unlock() }
        if didAttemptRecognizerInit {
            return cachedRecognizer
        }
        let created = SFSpeechRecognizer(locale: Locale(identifier: Self.defaultLocaleIdentifier))
        cachedRecognizer = created
        didAttemptRecognizerInit = true
        return created
    }

    var supportsOnDevice: Bool {
        getRecognizer()?.supportsOnDeviceRecognition ?? false
    }

    var isAvailable: Bool {
        getRecognizer()?.isAvailable ?? false
    }

    func requestPermissions(completion: @escaping (_ micGranted: Bool, _ speechGranted: Bool) -> Void) {
        let session = AVAudioSession.sharedInstance()
        let checkSpeech: (Bool) -> Void = { micOK in
            guard micOK else {
                DispatchQueue.main.async { completion(false, false) }
                return
            }
            let current = SFSpeechRecognizer.authorizationStatus()
            switch current {
            case .authorized:
                DispatchQueue.main.async { completion(true, true) }
            case .denied, .restricted:
                DispatchQueue.main.async { completion(true, false) }
            case .notDetermined:
                SFSpeechRecognizer.requestAuthorization { status in
                    DispatchQueue.main.async {
                        completion(true, status == .authorized)
                    }
                }
            @unknown default:
                DispatchQueue.main.async { completion(true, false) }
            }
        }

        switch session.recordPermission {
        case .granted:
            checkSpeech(true)
        case .denied:
            checkSpeech(false)
        case .undetermined:
            session.requestRecordPermission { granted in
                checkSpeech(granted)
            }
        @unknown default:
            checkSpeech(false)
        }
    }

    func start(preferOnDevice: Bool, contextualTerms: [String]) -> Result<Void, Error> {
        cancel()

        guard let recognizer = getRecognizer() else {
            return .failure(makeError("当前系统不支持中文语音识别器"))
        }
        guard recognizer.isAvailable else {
            return .failure(makeError("iOS 语音识别服务当前不可用"))
        }

        let tryOnDevice = preferOnDevice && recognizer.supportsOnDeviceRecognition
        stateLock.lock()
        activeTerms = contextualTerms
        didFallbackToOnline = false
        latestTranscript = ""
        hasDeliveredTerminal = false
        isStopping = false
        smoothedRMS = 0.0
        lastRMSDispatchTime = 0
        stateLock.unlock()

        return beginSession(useOnDevice: tryOnDevice, contextualTerms: contextualTerms)
    }

    private func beginSession(useOnDevice: Bool, contextualTerms: [String]) -> Result<Void, Error> {
        guard let recognizer = getRecognizer() else {
            return .failure(makeError("语音识别器未初始化"))
        }

        let session = AVAudioSession.sharedInstance()
        let options: AVAudioSession.CategoryOptions = {
            #if compiler(>=6.2)
            if #available(iOS 26.0, *) {
                return [.defaultToSpeaker, .allowBluetoothHFP]
            } else {
                return [.defaultToSpeaker, .allowBluetooth]
            }
            #else
            return [.defaultToSpeaker, .allowBluetooth]
            #endif
        }()
        do {
            try session.setCategory(
                .playAndRecord,
                mode: .measurement,
                options: options
            )
            try session.setPreferredIOBufferDuration(0.02)
            try session.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            DebugLogger.shared.log("iOS Speech 音频会话配置失败: \(error.localizedDescription)", category: .err)
            return .failure(error)
        }

        let newEngine = AVAudioEngine()
        let inputNode = newEngine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            try? session.setActive(false, options: [.notifyOthersOnDeactivation])
            return .failure(makeError("麦克风输入格式无效"))
        }

        let newRequest = SFSpeechAudioBufferRecognitionRequest()
        newRequest.shouldReportPartialResults = true
        if !contextualTerms.isEmpty {
            newRequest.contextualStrings = contextualTerms
        }
        if #available(iOS 16.0, *) {
            newRequest.addsPunctuation = true
        }
        if useOnDevice {
            newRequest.requiresOnDeviceRecognition = true
        }

        stateLock.lock()
        audioEngine = newEngine
        request = newRequest
        isRunning = true
        isStopping = false
        activeOnDeviceAttempt = useOnDevice
        stateLock.unlock()

        let bufferSize = AVAudioFrameCount(max(512, Int(inputFormat.sampleRate * 0.04)))
        inputNode.installTap(onBus: 0, bufferSize: bufferSize, format: inputFormat) { [weak self] buffer, _ in
            guard let self = self else { return }
            autoreleasepool {
                self.stateLock.lock()
                let activeRequest = (self.isRunning && !self.isStopping) ? self.request : nil
                self.stateLock.unlock()
                activeRequest?.append(buffer)
                self.emitRMS(from: buffer)
            }
        }

        newEngine.prepare()
        do {
            try newEngine.start()
        } catch {
            tearDownAudioAndTask()
            DebugLogger.shared.log("iOS Speech AVAudioEngine 启动失败: \(error.localizedDescription)", category: .err)
            return .failure(error)
        }

        scheduleMaxDurationTimer()
        DebugLogger.shared.log(
            "iOS 语音识别启动 locale=\(Self.defaultLocaleIdentifier) onDevice=\(useOnDevice) terms=\(contextualTerms.count)",
            category: .audio
        )

        let newTask = recognizer.recognitionTask(with: newRequest) { [weak self] result, error in
            guard let self = self else { return }
            self.handleRecognitionCallback(result: result, error: error)
        }
        stateLock.lock()
        task = newTask
        stateLock.unlock()
        return .success(())
    }

    func stop() {
        stateLock.lock()
        guard isRunning, !isStopping else {
            stateLock.unlock()
            return
        }
        isStopping = true
        let activeRequest = request
        let activeEngine = audioEngine
        let snapshot = latestTranscript
        stateLock.unlock()

        maxDurationTimer?.cancel()
        maxDurationTimer = nil

        if let activeEngine = activeEngine {
            activeEngine.inputNode.removeTap(onBus: 0)
            activeEngine.stop()
        }
        activeRequest?.endAudio()

        let rmsCb = onRMSUpdate
        DispatchQueue.main.async {
            rmsCb?(0.0)
        }

        // Guard against stalled endAudio callbacks by finalizing with latest partial after 1.6s.
        finalFallbackWorkItem?.cancel()
        let fallback = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.finishWithText(snapshot, forceFallback: true)
        }
        finalFallbackWorkItem = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: fallback)
        DebugLogger.shared.log("iOS 语音识别停止，等待定稿...", category: .audio)
    }

    func cancel() {
        finalFallbackWorkItem?.cancel()
        finalFallbackWorkItem = nil
        maxDurationTimer?.cancel()
        maxDurationTimer = nil

        stateLock.lock()
        let wasRunning = isRunning
        hasDeliveredTerminal = true
        isRunning = false
        isStopping = false
        latestTranscript = ""
        stateLock.unlock()

        tearDownAudioAndTask()

        if wasRunning {
            let rmsCb = onRMSUpdate
            DispatchQueue.main.async {
                rmsCb?(0.0)
            }
            DebugLogger.shared.log("iOS 语音识别已取消", category: .audio)
        }
    }

    private func handleRecognitionCallback(result: SFSpeechRecognitionResult?, error: Error?) {
        if let result = result {
            let text = result.bestTranscription.formattedString
            stateLock.lock()
            let cancelled = hasDeliveredTerminal
            if !cancelled {
                latestTranscript = text
            }
            stateLock.unlock()

            guard !cancelled else { return }

            if result.isFinal {
                finishWithText(text, forceFallback: false)
                return
            } else {
                let partialCb = onPartialText
                DispatchQueue.main.async {
                    partialCb?(text)
                }
            }
        }

        if let error = error {
            stateLock.lock()
            let alreadyDone = hasDeliveredTerminal
            let wasOnDevice = activeOnDeviceAttempt
            let alreadyFellBack = didFallbackToOnline
            let stopping = isStopping
            let partial = latestTranscript
            let terms = activeTerms
            stateLock.unlock()

            guard !alreadyDone else { return }

            // If user stopped and we already have partial text, treat it as final instead of an error.
            if stopping && !partial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                finishWithText(partial, forceFallback: false)
                return
            }

            // Graceful fallback from on-device to online recognition if nothing was transcribed yet.
            if wasOnDevice && !alreadyFellBack && !stopping && partial.isEmpty {
                DebugLogger.shared.log(
                    "iOS 离线识别不可用，自动回退在线识别: \(error.localizedDescription)",
                    category: .audio
                )
                tearDownAudioAndTask()
                stateLock.lock()
                didFallbackToOnline = true
                stateLock.unlock()
                let retry = beginSession(useOnDevice: false, contextualTerms: terms)
                if case .failure(let retryErr) = retry {
                    failWithMessage("iOS 识别回退失败：\(retryErr.localizedDescription)")
                }
                return
            }

            let nsErr = error as NSError
            // 1110 = no speech detected, 216 = request cancelled
            if nsErr.code == 1110 || nsErr.code == 216 {
                if !partial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    finishWithText(partial, forceFallback: false)
                } else {
                    failWithMessage("未检测到有效语音")
                }
            } else {
                DebugLogger.shared.log("iOS 语音识别错误 (\(nsErr.code)): \(error.localizedDescription)", category: .err)
                failWithMessage(error.localizedDescription)
            }
        }
    }

    private func finishWithText(_ text: String, forceFallback: Bool) {
        finalFallbackWorkItem?.cancel()
        finalFallbackWorkItem = nil
        maxDurationTimer?.cancel()
        maxDurationTimer = nil

        stateLock.lock()
        guard !hasDeliveredTerminal else {
            stateLock.unlock()
            return
        }
        hasDeliveredTerminal = true
        isRunning = false
        isStopping = false
        let finalText = text.isEmpty ? latestTranscript : text
        latestTranscript = ""
        stateLock.unlock()

        tearDownAudioAndTask()
        DebugLogger.shared.log(
            "iOS 语音识别定稿 fallback=\(forceFallback) chars=\(finalText.count)",
            category: .audio
        )
        let cb = onFinalText
        DispatchQueue.main.async {
            cb?(finalText)
        }
    }

    private func failWithMessage(_ message: String) {
        finalFallbackWorkItem?.cancel()
        finalFallbackWorkItem = nil
        maxDurationTimer?.cancel()
        maxDurationTimer = nil

        stateLock.lock()
        guard !hasDeliveredTerminal else {
            stateLock.unlock()
            return
        }
        hasDeliveredTerminal = true
        isRunning = false
        isStopping = false
        latestTranscript = ""
        stateLock.unlock()

        tearDownAudioAndTask()
        let cb = onError
        let rmsCb = onRMSUpdate
        DispatchQueue.main.async {
            rmsCb?(0.0)
            cb?(message)
        }
    }

    private func tearDownAudioAndTask() {
        stateLock.lock()
        let activeEngine = audioEngine
        let activeRequest = request
        let activeTask = task
        audioEngine = nil
        request = nil
        task = nil
        stateLock.unlock()

        if let activeEngine = activeEngine {
            activeEngine.inputNode.removeTap(onBus: 0)
            activeEngine.stop()
            activeEngine.reset()
        }
        activeRequest?.endAudio()
        activeTask?.cancel()
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    private func emitRMS(from buffer: AVAudioPCMBuffer) {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return }

        var sumSquares: Float = 0.0
        var sampled = 0
        if let floatData = buffer.floatChannelData {
            let samples = floatData[0]
            var i = 0
            while i < frameCount {
                let s = samples[i]
                sumSquares += s * s
                sampled += 1
                i += 2
            }
        } else if let int16Data = buffer.int16ChannelData {
            let samples = int16Data[0]
            var i = 0
            while i < frameCount {
                let s = Float(samples[i]) / 32768.0
                sumSquares += s * s
                sampled += 1
                i += 2
            }
        } else {
            return
        }

        let instantRMS = sqrt(sumSquares / Float(max(1, sampled)))
        // Nonlinear perceptual mapping so normal close/mid speech visibly animates bars.
        let displayRMS = min(1.0, sqrt(max(0.0, instantRMS) * 14.0))

        var rmsToEmit: Float?
        stateLock.lock()
        guard isRunning && !isStopping else {
            stateLock.unlock()
            return
        }
        smoothedRMS = smoothedRMS * 0.45 + displayRMS * 0.55
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastRMSDispatchTime >= 0.036 {
            lastRMSDispatchTime = now
            rmsToEmit = smoothedRMS
        }
        stateLock.unlock()

        if let rms = rmsToEmit {
            let cb = onRMSUpdate
            DispatchQueue.main.async {
                cb?(rms)
            }
        }
    }

    private func scheduleMaxDurationTimer() {
        maxDurationTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: timerQueue)
        timer.schedule(deadline: .now() + AgentDeckConstants.maxAudioDurationSeconds)
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            self.stateLock.lock()
            let active = self.isRunning && !self.isStopping
            self.stateLock.unlock()
            guard active else { return }
            DebugLogger.shared.log("iOS 语音识别达到 60 秒上限，自动定稿", category: .audio)
            DispatchQueue.main.async { [weak self] in
                self?.onMaxDurationReached?()
            }
        }
        timer.resume()
        maxDurationTimer = timer
    }

    private func registerNotifications() {
        let token = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self = self,
                  let info = note.userInfo,
                  let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: rawType),
                  type == .began else { return }
            self.stateLock.lock()
            let active = self.isRunning
            self.stateLock.unlock()
            if active {
                self.failWithMessage("语音识别被系统音频中断")
            }
        }
        observerTokens.append(token)
    }

    private func makeError(_ message: String) -> NSError {
        NSError(domain: "AgentDeck.AppleSpeech", code: -1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
