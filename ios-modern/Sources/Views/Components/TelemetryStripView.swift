import SwiftUI

struct TelemetryStripView: View {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var meter: AudioMeterStore

    var body: some View {
        HStack(spacing: 8) {
            metric(String(format: "%.1fMB", meter.memoryMB))
            sep
            metric("WS:\(store.connectionStatus.shortCode)")
            sep
            metric("RTT:\(store.rttMs.map { "\($0)ms" } ?? "-")")
            sep
            metric(String(format: "RMS:%.2f", meter.currentRMS))
            sep
            metric("PKT:\(meter.sentChunksCount)")
        }
        .font(.system(size: 10, weight: .medium, design: .monospaced))
        .foregroundColor(.orange)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity)
        .background(Color.orange.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func metric(_ text: String) -> some View {
        Text(text)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
    }

    private var sep: some View {
        Text("|")
            .foregroundColor(.orange.opacity(0.45))
    }
}
