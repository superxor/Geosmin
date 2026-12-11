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

    /// Bars vs. the scrolling spectrogram waterfall.
    private enum Mode: String, CaseIterable {
        case bars = "Bars"
        case waterfall = "Waterfall"
    }
    @AppStorage("spectrumViewMode") private var mode: Mode = .bars

    @State private var snapshot: SpectrumSnapshot?
    /// Waterfall columns, oldest first; each column is one frame's band
    /// magnitudes. Capped at `maxColumns` so the window spans ~8 s at 30 Hz.
    @State private var columns: [[Float]] = []
    /// Live level meter (true-peak / RMS / crest), direct mode only.
    @State private var levels: LevelSnapshot?

    private static let maxColumns = 240
    /// Colour buckets for the waterfall heat map; cells are grouped per bucket
    /// so a redraw is ~128 fills instead of one per cell.
    private static let colorBuckets = 128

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
            levelStrip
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
            Picker("View", selection: $mode) {
                ForEach(Mode.allCases, id: \.self) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 170)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    // MARK: - Canvas

    /// Bottom strip reserved for the frequency labels. Bars and waterfall
    /// cells are scaled to the plot area above it, so they can never cover
    /// the labels.
    private static let axisGutter: CGFloat = 18

    private func plotHeight(_ size: CGSize) -> CGFloat {
        max(size.height - Self.axisGutter, 1)
    }

    private var canvas: some View {
        Canvas { context, size in
            switch mode {
            case .bars:
                guard let snapshot else { return }
                drawGrid(context: context, size: size, snapshot: snapshot)
                drawBars(context: context, size: size, snapshot: snapshot)
            case .waterfall:
                drawWaterfall(context: context, size: size)
            }
        }
        .overlay {
            if snapshot == nil {
                emptyState
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
    }

    /// Axis label with a dark pill behind it, so it stays readable over the
    /// bars' gradient and the waterfall's bright columns. `origin` is the
    /// label's bottom-left corner.
    private func drawAxisLabel(_ label: String, at origin: CGPoint, in context: GraphicsContext) {
        let resolved = context.resolve(
            Text(label)
                .font(.system(size: 10, weight: .medium).monospacedDigit())
                .foregroundColor(.white.opacity(0.9))
        )
        let measured = resolved.measure(in: CGSize(width: 120, height: 24))
        let padX: CGFloat = 4
        let padY: CGFloat = 2
        let bg = CGRect(
            x: origin.x,
            y: origin.y - measured.height - padY,
            width: measured.width + padX * 2,
            height: measured.height + padY * 2
        )
        context.fill(Path(roundedRect: bg, cornerRadius: 3), with: .color(.black.opacity(0.6)))
        context.draw(resolved, at: CGPoint(x: origin.x + padX, y: origin.y - padY), anchor: .bottomLeading)
    }

    private func drawGrid(context: GraphicsContext, size: CGSize, snapshot: SpectrumSnapshot) {
        let logSpan = log(snapshot.maxFrequency / snapshot.minFrequency)
        guard logSpan > 0 else { return }
        let plotH = plotHeight(size)
        for frequency in Self.gridFrequencies where frequency <= snapshot.maxFrequency {
            let x = CGFloat(log(frequency / snapshot.minFrequency) / logSpan) * size.width
            var line = Path()
            line.move(to: CGPoint(x: x, y: 0))
            line.addLine(to: CGPoint(x: x, y: plotH))
            context.stroke(line, with: .color(.white.opacity(0.10)), lineWidth: 1)
            let label = frequency >= 1_000 ? "\(Int(frequency / 1_000))k" : "\(Int(frequency))"
            drawAxisLabel(label, at: CGPoint(x: x + 3, y: size.height - 2), in: context)
        }
    }

    private func drawBars(context: GraphicsContext, size: CGSize, snapshot: SpectrumSnapshot) {
        let bands = max(snapshot.bandCount, 1)
        let plotH = plotHeight(size)
        let barWidth = size.width / CGFloat(bands)
        let gap = min(1.5, barWidth * 0.15)
        let gradient = Gradient(colors: [
            Color(red: 0.20, green: 0.85, blue: 0.95),
            Color(red: 0.35, green: 0.55, blue: 1.0)
        ])
        for band in 0..<bands {
            let magnitude = CGFloat(snapshot.magnitudes[band])
            let height = magnitude * plotH
            let x = CGFloat(band) * barWidth + gap / 2
            let width = max(barWidth - gap, 1)
            if height > 0.5 {
                let rect = CGRect(x: x, y: plotH - height, width: width, height: height)
                let path = Path(roundedRect: rect, cornerRadius: min(2, width / 3))
                context.fill(
                    path,
                    with: .linearGradient(
                        gradient,
                        startPoint: CGPoint(x: x, y: plotH),
                        endPoint: CGPoint(x: x, y: plotH - height)
                    )
                )
            }
            let peak = CGFloat(snapshot.peaks[band])
            if peak > 0.01 {
                let peakY = plotH - peak * plotH
                context.fill(
                    Path(CGRect(x: x, y: peakY, width: width, height: 1.5)),
                    with: .color(.white.opacity(0.75))
                )
            }
        }
    }

    // MARK: - Waterfall

    /// Heat-map colours from silence (near-black blue) to 0 dBFS (white),
    /// matching the bars' cyan/blue palette.
    private static let heatLut: [Color] = (0..<colorBuckets).map { i in
        let t = CGFloat(i) / CGFloat(colorBuckets - 1)
        // Piecewise: deep navy -> blue -> cyan -> white.
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat
        switch t {
        case ..<0.33:
            let k = t / 0.33
            r = 0.03 + 0.02 * k; g = 0.04 + 0.16 * k; b = 0.10 + 0.45 * k
        case ..<0.66:
            let k = (t - 0.33) / 0.33
            r = 0.05 + 0.15 * k; g = 0.20 + 0.55 * k; b = 0.55 + 0.40 * k
        default:
            let k = (t - 0.66) / 0.34
            r = 0.20 + 0.75 * k; g = 0.75 + 0.23 * k; b = 0.95 + 0.05 * k
        }
        return Color(red: r, green: g, blue: b)
    }

    /// Scrolling spectrogram: time runs left -> right, frequency is log-spaced
    /// bottom -> top, brightness is the band magnitude. Cells are grouped into
    /// the 128 colour buckets so a frame costs ~128 fills, not one per cell.
    private func drawWaterfall(context: GraphicsContext, size: CGSize) {
        guard !columns.isEmpty, let snapshot else { return }
        let bands = max(snapshot.bandCount, 1)
        let plotH = plotHeight(size)
        let colWidth = size.width / CGFloat(Self.maxColumns)
        let cellHeight = plotH / CGFloat(bands)

        // Bucket paths, reused across the frame.
        var buckets = [Path](repeating: Path(), count: Self.colorBuckets)
        // Left-pad so new columns enter at the right edge.
        let leftOffset = size.width - CGFloat(columns.count) * colWidth

        for (columnIndex, column) in columns.enumerated() {
            let x = leftOffset + CGFloat(columnIndex) * colWidth
            for band in 0..<bands {
                let magnitude = band < column.count ? Double(column[band]) : 0
                if magnitude < 0.02 { continue } // silence stays background
                let bucket = min(Int(magnitude * Double(Self.colorBuckets - 1)), Self.colorBuckets - 1)
                // Band 0 (lowest) sits at the bottom of the plot area.
                let y = plotH - CGFloat(band + 1) * cellHeight
                buckets[bucket].addRect(CGRect(x: x, y: y, width: colWidth + 0.5, height: cellHeight + 0.5))
            }
        }
        for (bucket, path) in buckets.enumerated() {
            guard !path.isEmpty else { continue }
            context.fill(path, with: .color(Self.heatLut[bucket]))
        }

        // Frequency guide lines, same anchors as the bar view.
        let logSpan = log(snapshot.maxFrequency / snapshot.minFrequency)
        if logSpan > 0 {
            for frequency in Self.gridFrequencies where frequency <= snapshot.maxFrequency {
                let fraction = log(frequency / snapshot.minFrequency) / logSpan
                let y = plotH - CGFloat(fraction) * plotH
                var line = Path()
                line.move(to: CGPoint(x: 0, y: y))
                line.addLine(to: CGPoint(x: size.width, y: y))
                context.stroke(line, with: .color(.white.opacity(0.10)), lineWidth: 1)
                let label = frequency >= 1_000 ? "\(Int(frequency / 1_000))k" : "\(Int(frequency))"
                drawAxisLabel(label, at: CGPoint(x: 4, y: y - 3), in: context)
            }
        }
    }

    // MARK: - Level meter

    /// Live true-peak / RMS / crest readout, direct mode only. Sits under the
    /// spectrum canvas and shares the analyzer's 30 Hz poll. dB values are
    /// derived here from the tap's linear amplitudes (1.0 = full scale).
    @ViewBuilder private var levelStrip: some View {
        if directOutputEnabled {
            HStack(spacing: 18) {
                levelCell(label: "TRUE PEAK", value: levels.map { Self.dBFS($0.truePeak) })
                levelCell(label: "RMS", value: levels.map { Self.dBFS($0.rms) })
                levelCell(
                    label: "CREST",
                    value: levels.flatMap { $0.crestFactor > 1e-6 ? Optional(Self.crestText($0.crestFactor)) : nil }
                )
                Spacer()
                Text("live · this track")
                    .font(.system(size: 9))
                    .foregroundColor(.white.opacity(0.3))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color.white.opacity(0.03))
        }
    }

    private func levelCell(label: String, value: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 8, weight: .semibold))
                .tracking(0.5)
                .foregroundColor(.white.opacity(0.4))
            Text(value ?? "–")
                .font(.system(size: 15, weight: .medium).monospacedDigit())
                .foregroundColor(value == nil ? .white.opacity(0.3) : .white.opacity(0.9))
        }
    }

    /// Linear amplitude -> dBFS string, floored at -60 dB ("silence").
    private static func dBFS(_ linear: Float) -> String {
        guard linear > 1e-5 else { return "-∞ dB" }
        let db = 20 * log10(Double(linear))
        return String(format: "%.1f dB", max(db, -60))
    }

    private static func crestText(_ crest: Float) -> String {
        String(format: "%.1f dB", 20 * log10(Double(crest)))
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
        let next = playbackManager.audioPlayer.spectrum
        snapshot = next
        levels = playbackManager.audioPlayer.levels
        guard mode == .waterfall else { return }
        guard let next else {
            // Stopped: drop the history so a restart starts clean.
            if !columns.isEmpty { columns = [] }
            return
        }
        columns.append(next.magnitudes)
        if columns.count > Self.maxColumns {
            columns.removeFirst(columns.count - Self.maxColumns)
        }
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
