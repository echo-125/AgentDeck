import AVFoundation
import Foundation

final class AudioCaptureEngine {
    static let targetSampleRate: Double = 16000.0
    static let targetChannels: AVAudioChannelCount = 1
    /// 800 samples at 16 kHz mono = 1600 bytes = 50 ms per chunk.
    static let chunkSampleCount: Int = 800

    var onPCMChunk: ((Data) -> Void)?
    var onRMSUpdate: ((Float) -> Void)?
    var onMaxDurationReached: (() -> Void)?
    var onInterrupted: ((String) -> Void)?

    private let stateLock = NSLock()
    private let timerQueue = DispatchQueue(label: "com.agentdeck.modern.audio.timer", qos: .utility)
    private var engine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var pcmBuffer = Data()
    private var smoothedRMS: Float = 0.0
    private var softwareGain: Float = 1.0
    private var isCapturing = false
    private var lastRMSDispatchTime: CFAbsoluteTime = 0
    private var maxDurationTimer: DispatchSourceTimer?
    private var observerTokens: [NSObjectProtocol] = []

    init() {
        registerNotifications()
    }

    deinit {
        stop()
        for token in observerTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    func requestPermission(completion: @escaping (Bool) -> Void) {
        let session = AVAudioSession.sharedInstance()
        switch session.recordPermission {
        case .granted:
            completion(true)
        case .denied:
            completion(false)
        case .undetermined:
            session.requestRecordPermission { granted in
                DispatchQueue.main.async {
                    completion(granted)
                }
            }
        @unknown default:
            completion(false)
        }
    }

    func start(mode: AudioCaptureMode, gain: Double) -> Result<Void, Error> {
        stop()

        let clampedGain = Float(max(0.25, min(4.0, gain)))
        let session = AVAudioSession.sharedInstance()
        let avMode: AVAudioSession.Mode
        switch mode {
        case .standard:
            avMode = .default
        case .voiceChat:
            avMode = .voiceChat
        case .measurement:
            avMode = .measurement
        }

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
                mode: avMode,
                options: options
            )
            try session.setPreferredSampleRate(Self.targetSampleRate)
            try session.setPreferredIOBufferDuration(0.02)
            try session.setActive(true)
        } catch {
            DebugLogger.shared.log("AVAudioSession 配置失败: \(error.localizedDescription)", category: .err)
            return .failure(error)
        }

        let newEngine = AVAudioEngine()
        let inputNode = newEngine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            try? session.setActive(false, options: [.notifyOthersOnDeactivation])
            let err = NSError(
                domain: "AgentDeck.Audio",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "麦克风输入格式无效（请检查权限或音频设备）"]
            )
            DebugLogger.shared.log("音频输入格式无效 rate=\(inputFormat.sampleRate) ch=\(inputFormat.channelCount)", category: .err)
            return .failure(err)
        }

        guard let outFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Self.targetSampleRate,
            channels: Self.targetChannels,
            interleaved: true
        ) else {
            try? session.setActive(false, options: [.notifyOthersOnDeactivation])
            let err = NSError(
                domain: "AgentDeck.Audio",
                code: -3,
                userInfo: [NSLocalizedDescriptionKey: "无法创建 16kHz PCM 目标格式"]
            )
            return .failure(err)
        }

        guard let newConverter = AVAudioConverter(from: inputFormat, to: outFormat) else {
            try? session.setActive(false, options: [.notifyOthersOnDeactivation])
            let err = NSError(
                domain: "AgentDeck.Audio",
                code: -4,
                userInfo: [NSLocalizedDescriptionKey: "无法创建音频重采样转换器"]
            )
            return .failure(err)
        }

        stateLock.lock()
        softwareGain = clampedGain
        smoothedRMS = 0.0
        pcmBuffer.removeAll(keepingCapacity: true)
        pcmBuffer.reserveCapacity(Self.chunkSampleCount * 4)
        targetFormat = outFormat
        converter = newConverter
        engine = newEngine
        isCapturing = true
        lastRMSDispatchTime = 0
        stateLock.unlock()

        let tapBufferSize = AVAudioFrameCount(max(512, Int(inputFormat.sampleRate * 0.04)))
        inputNode.installTap(onBus: 0, bufferSize: tapBufferSize, format: inputFormat) { [weak self] buffer, _ in
            autoreleasepool {
                self?.processInputBuffer(buffer)
            }
        }

        newEngine.prepare()
        do {
            try newEngine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            newEngine.stop()
            newEngine.reset()
            try? session.setActive(false, options: [.notifyOthersOnDeactivation])
            stateLock.lock()
            engine = nil
            converter = nil
            targetFormat = nil
            isCapturing = false
            stateLock.unlock()
            DebugLogger.shared.log("AVAudioEngine 启动失败: \(error.localizedDescription)", category: .err)
            return .failure(error)
        }

        scheduleMaxDurationTimer()
        DebugLogger.shared.log(
            "录音启动 in=\(Int(inputFormat.sampleRate))Hz/\(inputFormat.channelCount)ch -> 16000Hz/1ch mode=\(mode.rawValue) gain=\(String(format: "%.2f", clampedGain))",
            category: .audio
        )
        return .success(())
    }

    func stop(flushRemaining: Bool = true) {
        maxDurationTimer?.cancel()
        maxDurationTimer = nil

        stateLock.lock()
        let wasCapturing = isCapturing
        isCapturing = false
        let activeEngine = engine
        engine = nil
        converter = nil
        targetFormat = nil
        let tailData: Data? = (wasCapturing && flushRemaining && !pcmBuffer.isEmpty) ? pcmBuffer : nil
        pcmBuffer.removeAll(keepingCapacity: false)
        smoothedRMS = 0.0
        stateLock.unlock()

        if let activeEngine = activeEngine {
            activeEngine.inputNode.removeTap(onBus: 0)
            activeEngine.stop()
            activeEngine.reset()
        }

        if let tailData = tailData {
            onPCMChunk?(tailData)
        }

        let rmsCb = onRMSUpdate
        DispatchQueue.main.async {
            rmsCb?(0.0)
        }

        if wasCapturing {
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
            DebugLogger.shared.log("录音已停止 flush=\(flushRemaining)", category: .audio)
        }
    }

    private func processInputBuffer(_ buffer: AVAudioPCMBuffer) {
        stateLock.lock()
        guard isCapturing, let activeConverter = converter, let outFormat = targetFormat else {
            stateLock.unlock()
            return
        }
        let gain = softwareGain
        stateLock.unlock()

        let ratio = outFormat.sampleRate / buffer.format.sampleRate
        let estimatedFrames = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 32)
        guard estimatedFrames > 0,
              let converted = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: estimatedFrames) else {
            return
        }

        var providedInput = false
        var convError: NSError?
        let status = activeConverter.convert(to: converted, error: &convError) { _, outStatus in
            if providedInput {
                outStatus.pointee = .noDataNow
                return nil
            }
            providedInput = true
            outStatus.pointee = .haveData
            return buffer
        }

        guard status != .error, convError == nil, converted.frameLength > 0,
              let channelData = converted.int16ChannelData else {
            return
        }

        let frameCount = Int(converted.frameLength)
        let samplesPtr = channelData[0]
        var gainedSamples = [Int16](repeating: 0, count: frameCount)
        var sumSquares: Float = 0.0

        for i in 0..<frameCount {
            let scaled = Float(samplesPtr[i]) * gain
            let clamped = max(-32768.0, min(32767.0, scaled))
            let s = Int16(clamped)
            gainedSamples[i] = s.littleEndian
            let norm = clamped / 32768.0
            sumSquares += norm * norm
        }

        let instantRMS = sqrt(sumSquares / Float(max(1, frameCount)))
        // Nonlinear perceptual mapping aligned with AppleSpeechEngine.
        let displayRMS = min(1.0, sqrt(max(0.0, instantRMS) * 14.0))
        let chunkBytes = Self.chunkSampleCount * MemoryLayout<Int16>.size

        var chunksToSend: [Data] = []
        var rmsToEmit: Float?

        stateLock.lock()
        guard isCapturing else {
            stateLock.unlock()
            return
        }
        smoothedRMS = smoothedRMS * 0.45 + displayRMS * 0.55
        gainedSamples.withUnsafeBytes { rawBytes in
            guard let base = rawBytes.baseAddress else { return }
            pcmBuffer.append(base.assumingMemoryBound(to: UInt8.self), count: rawBytes.count)
        }
        while pcmBuffer.count >= chunkBytes {
            chunksToSend.append(Data(pcmBuffer.prefix(chunkBytes)))
            pcmBuffer.removeFirst(chunkBytes)
        }
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastRMSDispatchTime >= 0.036 {
            lastRMSDispatchTime = now
            rmsToEmit = smoothedRMS
        }
        stateLock.unlock()

        for chunk in chunksToSend {
            onPCMChunk?(chunk)
        }
        if let rmsValue = rmsToEmit {
            let cb = onRMSUpdate
            DispatchQueue.main.async {
                cb?(rmsValue)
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
            let active = self.isCapturing
            self.stateLock.unlock()
            guard active else { return }
            DebugLogger.shared.log("达到 60 秒单句录音上限，自动结束发送", category: .audio)
            DispatchQueue.main.async { [weak self] in
                self?.onMaxDurationReached?()
            }
        }
        timer.resume()
        maxDurationTimer = timer
    }

    private func registerNotifications() {
        let nc = NotificationCenter.default
        let intToken = nc.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self = self,
                  let info = note.userInfo,
                  let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: rawType) else {
                return
            }
            if type == .began {
                self.stateLock.lock()
                let active = self.isCapturing
                self.stateLock.unlock()
                if active {
                    self.stop(flushRemaining: false)
                    self.onInterrupted?("录音被系统音频中断")
                }
            }
        }
        observerTokens.append(intToken)

        let routeToken = nc.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self = self,
                  let info = note.userInfo,
                  let rawReason = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason) else {
                return
            }
            if reason == .oldDeviceUnavailable {
                self.stateLock.lock()
                let active = self.isCapturing
                self.stateLock.unlock()
                if active {
                    DebugLogger.shared.log("音频设备已断开", category: .audio)
                    self.stop(flushRemaining: false)
                    self.onInterrupted?("麦克风设备已断开")
                }
            }
        }
        observerTokens.append(routeToken)
    }
}
