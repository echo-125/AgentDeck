import Foundation

enum TestToneGenerator {
    /// Generates 1 second of 440 Hz sine wave at 16 kHz / 16-bit LE / mono PCM,
    /// split into 50 ms chunks (1600 bytes each).
    static func make440HzChunks(
        durationSeconds: Double = 1.0,
        frequencyHz: Double = 440.0,
        sampleRate: Double = 16000.0,
        amplitude: Double = 0.25,
        chunkSamples: Int = 800
    ) -> [Data] {
        let totalSamples = Int((durationSeconds * sampleRate).rounded())
        var chunks: [Data] = []
        var current: [Int16] = []
        current.reserveCapacity(chunkSamples)

        for i in 0..<totalSamples {
            let phase = 2.0 * Double.pi * frequencyHz * (Double(i) / sampleRate)
            let sample = Int16((sin(phase) * amplitude * 32767.0).rounded())
            current.append(sample.littleEndian)
            if current.count == chunkSamples {
                current.withUnsafeBytes { raw in
                    chunks.append(Data(raw))
                }
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            current.withUnsafeBytes { raw in
                chunks.append(Data(raw))
            }
        }
        return chunks
    }
}
