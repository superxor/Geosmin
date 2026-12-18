//
// RingFillSparkline
//
// Mini area chart of the direct-output ring buffer's fill over the last ~30
// seconds. The fill is sampled from the render callback's atomic counter at
// 10 Hz on the main thread - the audio path is untouched. You can literally
// see the decoder staying ahead, the dip a seek makes, and any stall before
// it turns into an underrun. Direct mode only; hidden in shared mode.
//

import Combine
import SwiftUI

struct RingFillSparkline: View {
    @ObservedObject var playbackManager: PlaybackManager

    /// 30 s at 10 Hz. Oldest sample drops off the front.
    private static let maxSamples = 300

    @State private var samples: [Double] = []
    @State private var currentFill: Double = 0

    /// 10 Hz sample interval; see SpectrumAnalyzerView for why this is a
    /// `.task` loop instead of a `Timer.publish(...).autoconnect()` property
    /// (struct re-initialization recreated the timer on every re-render).
    private static let sampleIntervalNanoseconds: UInt64 = 100_000_000

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text("RING FILL")
                    .font(.system(size: 9, weight: .medium))
                    .tracking(0.5)
                    .foregroundColor(Color.secondary.opacity(0.7))
                Spacer()
                Text(String(format: "%.0f%%", currentFill * 100))
                    .font(.system(size: 9, weight: .medium).monospacedDigit())
                    .foregroundColor(.secondary)
            }
            Canvas { context, size in
                draw(context: context, size: size)
            }
            .frame(height: 34)
        }
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: Self.sampleIntervalNanoseconds) }
                catch { return }
                await MainActor.run { sample() }
            }
        }
        .onAppear(perform: sample)
    }

    // MARK: - Sampling

    private func sample() {
        guard let buffered = playbackManager.audioPlayer.bufferedBytes,
              let capacity = playbackManager.audioPlayer.ringCapacity,
              capacity > 0 else {
            if !samples.isEmpty { samples = [] }
            return
        }
        let fill = min(max(Double(buffered) / Double(capacity), 0), 1)
        currentFill = fill
        samples.append(fill)
        if samples.count > Self.maxSamples {
            samples.removeFirst(samples.count - Self.maxSamples)
        }
    }

    // MARK: - Drawing

    private func draw(context: GraphicsContext, size: CGSize) {
        // Baseline at capacity (top) and zero (bottom).
        var baseline = Path()
        baseline.move(to: CGPoint(x: 0, y: 0.5))
        baseline.addLine(to: CGPoint(x: size.width, y: 0.5))
        context.stroke(baseline, with: .color(.white.opacity(0.08)), lineWidth: 1)

        guard samples.count > 1 else { return }
        let step = size.width / CGFloat(Self.maxSamples - 1)
        let offset = CGFloat(Self.maxSamples - samples.count) * step

        var area = Path()
        area.move(to: CGPoint(x: offset, y: size.height))
        for (index, fill) in samples.enumerated() {
            let x = offset + CGFloat(index) * step
            let y = size.height - CGFloat(fill) * (size.height - 1)
            area.addLine(to: CGPoint(x: x, y: y))
        }
        area.addLine(to: CGPoint(x: offset + CGFloat(samples.count - 1) * step, y: size.height))
        area.closeSubpath()

        let gradient = Gradient(colors: [
            Color(red: 0.20, green: 0.85, blue: 0.95).opacity(0.45),
            Color(red: 0.35, green: 0.55, blue: 1.0).opacity(0.15)
        ])
        context.fill(area, with: .linearGradient(
            gradient,
            startPoint: CGPoint(x: 0, y: size.height),
            endPoint: CGPoint(x: 0, y: 0)
        ))

        // Trace line on top for readability at low fills.
        var trace = Path()
        for (index, fill) in samples.enumerated() {
            let x = offset + CGFloat(index) * step
            let y = size.height - CGFloat(fill) * (size.height - 1)
            if index == 0 { trace.move(to: CGPoint(x: x, y: y)) }
            else { trace.addLine(to: CGPoint(x: x, y: y)) }
        }
        context.stroke(trace, with: .color(Color(red: 0.35, green: 0.75, blue: 1.0)), lineWidth: 1)
    }
}

#Preview {
    RingFillSparkline(playbackManager: AppCoordinator().playbackManager)
        .frame(width: 292)
        .padding()
        .preferredColorScheme(.dark)
}
