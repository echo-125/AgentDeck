import Combine
import Foundation

/// High-frequency audio metering & telemetry store isolated from `AppStore`
/// so 25–30 Hz RMS/waveform/timer updates NEVER trigger rebuilds of `MainView`,
/// `EditingDeskView`, `SymbolBoardView`, or `PhraseDeckView`.
@MainActor
final class AudioMeterStore: ObservableObject {
    static let barCount: Int = 28

    @Published var currentRMS: Float = 0.0
    @Published var waveformSamples: [Float] = Array(repeating: 0.06, count: AudioMeterStore.barCount)
    @Published var recordingElapsed: TimeInterval = 0.0
    @Published var memoryMB: Double = 0.0
    @Published var sentChunksCount: Int = 0
    @Published var phaseTick: Double = 0.0

    private var recordingTimer: Timer?
    private var telemetryTimer: Timer?
    private var recordStartedAt: Date?

    deinit {
        recordingTimer?.invalidate()
        telemetryTimer?.invalidate()
    }

    func beginRecording() {
        recordStartedAt = Date()
        recordingElapsed = 0.0
        currentRMS = 0.0
        phaseTick = 0.0
        waveformSamples = Array(repeating: 0.08, count: Self.barCount)

        recordingTimer?.invalidate()
        recordingTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self = self, let start = self.recordStartedAt else { return }
                let elapsed = Date().timeIntervalSince(start)
                self.recordingElapsed = elapsed
                self.phaseTick = elapsed
            }
        }
    }

    func pushRMS(_ rms: Float) {
        let clamped = max(0.0, min(1.0, rms))
        currentRMS = clamped

        var next = waveformSamples
        if next.count >= Self.barCount {
            next.removeFirst(next.count - Self.barCount + 1)
        }
        // Keep a tiny breathing floor so quiet pauses never flatten into a dead dashed line.
        let floor: Float = 0.07 + 0.03 * abs(sin(Float(phaseTick * 3.2)))
        next.append(max(floor, clamped))
        waveformSamples = next
    }

    func endRecording() {
        recordingTimer?.invalidate()
        recordingTimer = nil
        recordStartedAt = nil
        recordingElapsed = 0.0
        currentRMS = 0.0
        waveformSamples = Array(repeating: 0.06, count: Self.barCount)
    }

    func startTelemetry(enabled: Bool, chunkProvider: @escaping () -> Int) {
        telemetryTimer?.invalidate()
        telemetryTimer = nil
        guard enabled else { return }
        memoryMB = MemoryMetrics.currentFootprintMB()
        sentChunksCount = chunkProvider()
        telemetryTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            let mb = MemoryMetrics.currentFootprintMB()
            let chunks = chunkProvider()
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.memoryMB = mb
                self.sentChunksCount = chunks
            }
        }
    }

    func stopTelemetry() {
        telemetryTimer?.invalidate()
        telemetryTimer = nil
    }
}
