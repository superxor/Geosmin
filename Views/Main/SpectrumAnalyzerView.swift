//
// SpectrumAnalyzerView
//
// Real-time spectrum analyzer fed by the read-only tap inside DirectOutput's
// render callback (see SpectrumAnalyzer.swift in the DirectAudio package).
// Direct mode only: shared mode runs through the Crescendo binary, which
// exposes no output buffer to tap. PCM and DoP are both supported - the DoP
// path demodulates the marker frames into the underlying DSD audio. Polls the
// engine at ~30 Hz; the tap itself is lock-free and allocation-free on the
// audio thread.
//

import DirectAudio
import SwiftUI

struct SpectrumAnalyzerView: View {
    @EnvironmentObject var playbackManager: PlaybackManager

    @AppStorage("directOutputEnabled")
    private var directOutputEnabled = false

    @State private var snapshot: SpectrumSnapshot?

    private let timer = Timer.publish(every: 1.0 / 30.0, on: .main, in: .common).autoconnect()

    /// Frequency grid lines, Hz. Filtered against the live Nyquist.
    private static let gridFrequencies: [Double] = [
        50, 100, 200, 500, 1_000, 2_000, 5_000, 10_000, 20_000, 40_000, 80_000, 160_000
    ]

    var body: some View {
        VStack(spacing: 0) {
            header
            canvas
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 520, minHeight: 280)
        .background(Color(red: 0.05, green: 0.06, blue: 0.09))
        .onAppear(perform: poll)
        .onReceive(timer) { _ in poll() }
    }

    // MARK: - Header

    private var header: some View {
        HStack {
            Text("Spectrum Analyzer")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.white.opacity(0.85))
            Spacer()
            if let snapshot {
                Text(Self.rateLabel(snapshot))
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundColor(.white.opacity(0.45))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    // MARK: - Canvas

    private var canvas: some View {
        Canvas { context, size in
            guard let snapshot else { return }
            drawGrid(context: context, size: size, snapshot: snapshot)
            drawBars(context: context, size: size, snapshot: snapshot)
        }
        .overlay {
            if snapshot == nil {
                emptyState
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
    }

    private func drawGrid(context: GraphicsContext, size: CGSize, snapshot: SpectrumSnapshot) {
        let logSpan = log(snapshot.maxFrequency / snapshot.minFrequency)
        guard logSpan > 0 else { return }
        for frequency in Self.gridFrequencies where frequency <= snapshot.maxFrequency {
            let x = CGFloat(log(frequency / snapshot.minFrequency) / logSpan) * size.width
            var line = Path()
            line.move(to: CGPoint(x: x, y: 0))
            line.addLine(to: CGPoint(x: x, y: size.height))
            context.stroke(line, with: .color(.white.opacity(0.06)), lineWidth: 1)
            let label = frequency >= 1_000 ? "\(Int(frequency / 1_000))k" : "\(Int(frequency))"
            context.draw(
                Text(label)
                    .font(.system(size: 9).monospacedDigit())
                    .foregroundColor(.white.opacity(0.4)),
                at: CGPoint(x: x + 3, y: size.height - 4),
                anchor: .bottomLeading
            )
        }
    }

    private func drawBars(context: GraphicsContext, size: CGSize, snapshot: SpectrumSnapshot) {
        let bands = max(snapshot.bandCount, 1)
        let barWidth = size.width / CGFloat(bands)
        let gap = min(1.5, barWidth * 0.15)
        let gradient = Gradient(colors: [
            Color(red: 0.20, green: 0.85, blue: 0.95),
            Color(red: 0.35, green: 0.55, blue: 1.0)
        ])
        for band in 0..<bands {
            let magnitude = CGFloat(snapshot.magnitudes[band])
            let height = magnitude * size.height
            let x = CGFloat(band) * barWidth + gap / 2
            let width = max(barWidth - gap, 1)
            if height > 0.5 {
                let rect = CGRect(x: x, y: size.height - height, width: width, height: height)
                let path = Path(roundedRect: rect, cornerRadius: min(2, width / 3))
                context.fill(
                    path,
                    with: .linearGradient(
                        gradient,
                        startPoint: CGPoint(x: x, y: size.height),
                        endPoint: CGPoint(x: x, y: size.height - height)
                    )
                )
            }
            let peak = CGFloat(snapshot.peaks[band])
            if peak > 0.01 {
                let peakY = size.height - peak * size.height
                context.fill(
                    Path(CGRect(x: x, y: peakY, width: width, height: 1.5)),
                    with: .color(.white.opacity(0.75))
                )
            }
        }
    }

    // MARK: - Empty states

    @ViewBuilder private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: Icons.waveform)
                .font(.system(size: 28, weight: .light))
                .foregroundColor(.white.opacity(0.25))
            Text(emptyTitle)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(.white.opacity(0.6))
            if !directOutputEnabled {
                Text("The analyzer taps the bit-perfect direct output path.\nEnable Direct Output in Settings to use it.")
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.35))
                    .multilineTextAlignment(.center)
            }
        }
        .padding(20)
    }

    private var emptyTitle: String {
        if !directOutputEnabled {
            return "Direct output is off"
        }
        return "Waiting for playback"
    }

    // MARK: - Polling

    private func poll() {
        snapshot = playbackManager.audioPlayer.spectrum
    }

    private static func rateLabel(_ snapshot: SpectrumSnapshot) -> String {
        guard snapshot.decodedFromDSD else {
            return rateText(snapshot.sampleRate)
        }
        // Decoded DSD: show the DSD source rate, not the decode rate.
        let speed = Int((snapshot.dsdRate / 44_100).rounded())
        return "DSD\(speed) · decoded \(rateText(snapshot.sampleRate))"
    }

    private static func rateText(_ rate: Double) -> String {
        if rate >= 1_000_000 {
            return String(format: "%.3g MHz", rate / 1_000_000)
        }
        if rate >= 1_000 {
            let kHz = rate / 1_000
            return kHz == kHz.rounded() ? String(Int(kHz)) + " kHz" : String(format: "%.1f kHz", kHz)
        }
        return String(Int(rate)) + " Hz"
    }
}

#Preview {
    SpectrumAnalyzerView()
        .environmentObject(AppCoordinator().playbackManager)
        .preferredColorScheme(.dark)
}
