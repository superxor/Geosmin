//
// SpectrumAnalyzerView
//
// Real-time spectrum analyzer fed by the read-only tap inside DirectOutput's
// render callback (see SpectrumAnalyzer.swift in the DirectAudio package).
// Direct mode only: shared mode runs through the Crescendo binary, which
// exposes no output buffer to tap. PCM and DoP are both supported - the DoP
// path demodulates the marker frames into the underlying DSD audio. Polls the
// engine at ~60 Hz; the tap itself is lock-free and allocation-free on the
// audio thread.
//

import AppKit
import Combine
import DirectAudio
import SwiftUI

struct SpectrumAnalyzerView: View {
    @EnvironmentObject var playbackManager: PlaybackManager

    @AppStorage("directOutputEnabled")
    private var directOutputEnabled = false

    /// Bars, the scrolling spectrogram waterfall, the projected 3D surface,
    /// or the stereo phase scope.
    private enum Mode: String, CaseIterable {
        case bars = "Bars"
        case waterfall = "Waterfall"
        case threeD = "3D"
        case goniometer = "Goniometer"
    }
    @AppStorage("spectrumViewMode") private var mode: Mode = .bars

    @State private var snapshot: SpectrumSnapshot?
    /// Frame log, oldest first; each entry is one published frame's band
    /// magnitudes plus the instant it arrived. The 2D waterfall blits it
    /// directly; the 3D view keeps its own frozen row snapshots instead.
    /// Capped at `maxHistoryColumns` (~10 s).
    @State private var columns: [(magnitudes: [Float], time: Date)] = []
    /// Generation of the last appended column, so a re-read of the same
    /// published slot never appends a duplicate.
    @State private var lastColumnGeneration: Int64 = -1
    /// 3D surface rows: frozen snapshots captured once per `rowInterval`,
    /// oldest first. Each row keeps the magnitudes it was captured with -
    /// never re-sampled - so the surface is a stack of static scanlines and
    /// history cannot morph or jiggle between frames.
    @State private var rows3D: [(magnitudes: [Float], time: Date)] = []
    @State private var lastRowCapture: Date = .distantPast
    /// Live level meter (true-peak / RMS / crest), direct mode only.
    @State private var levels: LevelSnapshot?
    /// Live stereo phase frame (Lissajous trail + correlation), direct mode
    /// only. Nil before the stream is configured.
    @State private var phase: PhaseSnapshot?
    /// 3D view orientation, in radians: yaw spins around the vertical axis,
    /// pitch tilts the scene toward the viewer. Drag to orbit, clamped so the
    /// surface never turns edge-on or upside-down.
    @State private var yaw: Double = -0.30
    @State private var pitch: Double = 0.48

    /// History window, in seconds.
    private static let historySeconds = 10
    /// Hard cap on stored frames. The tap publishes at most every ~12 ms, so
    /// 10 s is ~830 frames; 850 bounds the buffer regardless of poll rate.
    private static let maxHistoryColumns = 850
    /// 3D surface: a frozen row snapshot is captured every `rowInterval`
    /// seconds and never re-sampled, so history is a stack of static
    /// scanlines that slide back at a constant rate - no morphing, no jiggle.
    private static let rowInterval = 0.1
    /// Mesh frequency resolution: 1 = every tap band (sharpest surface);
    /// raise to trade detail for speed on slower machines.
    private static let meshBandStride = 1
    /// Rows fade into the background over this depth fraction.
    private static let rowFadeFraction = 0.85
    /// 2D waterfall heat map buckets.
    private static let colorBuckets = 128
    /// 3D surface colour: pure intensity - each quad's magnitude maps straight
    /// into the heat LUT, batched into brightness buckets per depth strip.
    private static let brightnessLevels = 8

    /// 60 Hz poll interval. Replaces the old `Timer.publish(...).autoconnect()`
    /// `let` property: SwiftUI re-initializes the view struct on every
    /// re-render, which recreated - and autoconnect() restarted - a timer
    /// each time. The `.task` loop below is bound to the view's lifetime.
    private static let pollIntervalNanoseconds: UInt64 = 16_666_667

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
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: Self.pollIntervalNanoseconds) }
                catch { return }
                await MainActor.run { poll() }
            }
        }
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
                Button(action: exportPNG) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundColor(.white.opacity(0.45))
                .help("Export this view as PNG")
                .accessibilityLabel(String(localized: "Export this view as PNG"))
            }
            Picker("", selection: $mode) {
                ForEach(Mode.allCases, id: \.self) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 330)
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
            case .threeD:
                draw3D(context: context, size: size)
            case .goniometer:
                GoniometerRenderer.draw(context: context, size: size, phase: phase)
            }
        }
        .overlay {
            if snapshot == nil {
                emptyState
            }
        }
        .gesture(
            DragGesture()
                .onChanged { value in
                    guard mode == .threeD else { return }
                    // Drag right/down orbits the scene; pitch clamps keep the
                    // surface readable (never edge-on, never flipped).
                    yaw = Self.clampYaw(yaw + Double(value.translation.width) * 0.005)
                    pitch = Self.clampPitch(pitch - Double(value.translation.height) * 0.005)
                }
        )
        .focusable()
        .accessibilityLabel(String(localized: "Spectrum Analyzer"))
        .accessibilityValue(spectrumAccessibilityValue)
        .onMoveCommand { direction in
            guard mode == .threeD else { return }
            // Arrow keys orbit the scene for trackpad-free control: left/right
            // yaw, up/down pitch, same clamps as the drag gesture.
            switch direction {
            case .left: yaw = Self.clampYaw(yaw - 0.06)
            case .right: yaw = Self.clampYaw(yaw + 0.06)
            case .up: pitch = Self.clampPitch(pitch + 0.04)
            case .down: pitch = Self.clampPitch(pitch - 0.04)
            @unknown default: break
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
    }

    /// VoiceOver description of what the canvas currently draws, per mode -
    /// the drawing itself has no accessibility equivalent (see
    /// LoudnessTimelineGraph for the sibling-graph pattern). The goniometer
    /// reports the mono case explicitly; the scope needs a stereo signal.
    private var spectrumAccessibilityValue: String {
        switch mode {
        case .bars:
            return String(localized: "Frequency spectrum in dB per band")
        case .waterfall:
            return String(localized: "Spectrogram over time")
        case .threeD:
            return String(localized: "Three-dimensional spectrum view")
        case .goniometer:
            guard let phase else { return String(localized: "No data") }
            return phase.isStereo
                ? String(localized: "Stereo phase correlation scope")
                : String(localized: "Mono stream")
        }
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

    /// Intensity ramp, silence (dark navy) to 0 dBFS (red): the classic
    /// waterfall rainbow - blue -> cyan -> green -> yellow -> red - so levels
    /// are instantly distinguishable by hue, the way SDR displays colour
    /// their spectrograms.
    private struct HeatAnchor {
        let t: CGFloat
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat
    }

    private static let heatLut: [Color] = {
        // Piecewise linear through the classic anchors.
        let anchors: [HeatAnchor] = [
            .init(t: 0.00, r: 0.02, g: 0.03, b: 0.12), // silence: near-black navy
            .init(t: 0.20, r: 0.05, g: 0.20, b: 0.75), // blue
            .init(t: 0.40, r: 0.05, g: 0.80, b: 0.85), // cyan
            .init(t: 0.60, r: 0.20, g: 0.85, b: 0.25), // green
            .init(t: 0.80, r: 0.95, g: 0.90, b: 0.10), // yellow
            .init(t: 1.00, r: 0.95, g: 0.15, b: 0.10)  // red: 0 dBFS
        ]
        return (0..<colorBuckets).map { i in
            let t = CGFloat(i) / CGFloat(colorBuckets - 1)
            // Find the segment containing t and interpolate.
            for segment in 0..<(anchors.count - 1) {
                let lo = anchors[segment]
                let hi = anchors[segment + 1]
                if t <= hi.t {
                    let k = (t - lo.t) / (hi.t - lo.t)
                    return Color(
                        red: lo.r + (hi.r - lo.r) * k,
                        green: lo.g + (hi.g - lo.g) * k,
                        blue: lo.b + (hi.b - lo.b) * k
                    )
                }
            }
            let last = anchors[anchors.count - 1]
            return Color(red: last.r, green: last.g, blue: last.b)
        }
    }()

    /// Scrolling spectrogram: time runs left -> right, frequency is log-spaced
    /// bottom -> top, brightness is the band magnitude. Cells are grouped into
    /// the 128 colour buckets so a frame costs ~128 fills, not one per cell.
    private func drawWaterfall(context: GraphicsContext, size: CGSize) {
        guard !columns.isEmpty, let snapshot else { return }
        let bands = max(snapshot.bandCount, 1)
        let plotH = plotHeight(size)
        // One column per published frame; the tap analyses at most every
        // ~12 ms, so 10 s of history is at most ~830 columns. Width is fixed
        // so columns never stretch as the buffer fills.
        let colWidth = max(size.width / CGFloat(Self.maxHistoryColumns), 0.75)
        let cellHeight = plotH / CGFloat(bands)

        // Bucket paths, reused across the frame.
        var buckets = [Path](repeating: Path(), count: Self.colorBuckets)
        // Left-pad so new columns enter at the right edge.
        let leftOffset = size.width - CGFloat(columns.count) * colWidth

        for (columnIndex, column) in columns.enumerated() {
            let x = leftOffset + CGFloat(columnIndex) * colWidth
            let magnitudes = column.magnitudes
            for band in 0..<bands {
                let magnitude = band < magnitudes.count ? Double(magnitudes[band]) : 0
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

    // MARK: - 3D surface

    /// Projected 3D spectrogram: each history column becomes a spectrum curve
    /// (log frequency along one horizontal axis, magnitude as height) and the
    /// curves recede along a depth axis, painted back-to-front like the classic
    /// SDR waterfall. True yaw/pitch rotation with weak perspective - no
    /// z-buffer, which is plenty for a surface this shallow.
    private static let threeDHeightScale: CGFloat = 0.50
    private static let threeDDepthUnits: Double = 3.2
    /// Camera distance in depth units; larger is flatter (less foreshortening).
    private static let threeDCameraDistance: Double = 8.0
    private static let threeDYawLimit: Double = 1.25
    private static let threeDPitchMin: Double = 0.10
    private static let threeDPitchMax: Double = 1.15

    private static func clampYaw(_ value: Double) -> Double {
        min(max(value, -threeDYawLimit), threeDYawLimit)
    }

    private static func clampPitch(_ value: Double) -> Double {
        min(max(value, threeDPitchMin), threeDPitchMax)
    }

    /// One world point -> screen point. World space: x = log frequency
    /// (-1...1), y = magnitude height (0...1), z = time (-1 near ... 1 far).
    /// Yaw spins the scene around the vertical axis (mixing frequency and
    /// depth), pitch tilts the floor toward the viewer, then a weak
    /// perspective divide foreshortens depth.
    private func project(
        x: CGFloat,
        y: CGFloat,
        z: CGFloat,
        size: CGSize,
        plotH: CGFloat
    ) -> CGPoint {
        let cy = cos(yaw)
        let sy = sin(yaw)
        let cp = cos(pitch)
        let sp = sin(pitch)

        // Yaw around the vertical (magnitude) axis: frequency and depth mix.
        let rx = x * cy + z * sy
        let rz = -x * sy + z * cy

        // Pitch tilts the floor toward the viewer; height keeps its up-ness.
        let tiltedY = y * cp + rz * sp
        let tiltedZ = rz * cp - y * sp

        // Weak perspective: everything scales by distance from the camera.
        let perspective = Self.threeDCameraDistance
            / (Self.threeDCameraDistance + tiltedZ * Self.threeDDepthUnits * 0.5 + Self.threeDDepthUnits * 0.5)

        let plotW = size.width
        let screenX = plotW * 0.5 + rx * plotW * 0.44 * perspective
        // Baseline sits at 76% of the plot so the tilted front edge (which
        // dips below the baseline) stays above the reserved label gutter.
        let screenY = plotH * 0.76
            - tiltedY * plotH * Self.threeDHeightScale * perspective
        return CGPoint(x: screenX, y: screenY)
    }

    private func draw3D(context: GraphicsContext, size: CGSize) {
        guard rows3D.count > 1, let snapshot else { return }
        let bands = max(snapshot.bandCount, 2)
        let plotH = plotHeight(size)
        let rowCount = rows3D.count

        let logSpan = log(snapshot.maxFrequency / snapshot.minFrequency)
        guard logSpan > 0 else { return }

        let now = Date()
        let historySeconds = Double(Self.historySeconds)

        // Rows are frozen snapshots captured by poll(), oldest first, each
        // with its own capture instant. Only the decimation to the mesh grid
        // happens here - the values themselves never change after capture,
        // so the surface is static history that cannot morph between frames.
        let meshBands = max(2, (bands - 1) / Self.meshBandStride + 1)
        let bandStep = Double(bands - 1) / Double(meshBands - 1)

        var rowMagnitudes = [[CGFloat]](
            repeating: [CGFloat](repeating: 0, count: meshBands),
            count: rowCount
        )
        var rowAges = [Double](repeating: 0, count: rowCount)
        for (rowIndex, row) in rows3D.enumerated() {
            rowAges[rowIndex] = now.timeIntervalSince(row.time)
            for meshBand in 0..<meshBands {
                let band = min(Int(Double(meshBand) * bandStep), bands - 1)
                rowMagnitudes[rowIndex][meshBand] =
                    band < row.magnitudes.count ? CGFloat(row.magnitudes[band]) : 0
            }
        }

        /// Projects one mesh point: fx is the normalised log frequency
        /// (0...1), age is seconds of history (0 = newest), magnitude the
        /// band value at that age.
        func surfacePoint(frequencyFraction: CGFloat, age: Double, magnitude: CGFloat) -> CGPoint {
            let z = min(max(age / historySeconds, 0), 1) * 2 - 1
            return project(
                x: frequencyFraction * 2 - 1,
                y: magnitude,
                z: z,
                size: size,
                plotH: plotH
            )
        }

        // Floor grid: frequency lines on the ground plane, spanning the full
        // depth of the scene, so the surface sits in a visible space.
        for frequency in Self.gridFrequencies where frequency <= snapshot.maxFrequency {
            let fx = CGFloat(log(frequency / snapshot.minFrequency) / logSpan)
            guard (0...1).contains(fx) else { continue }
            var line = Path()
            line.move(to: surfacePoint(frequencyFraction: fx, age: historySeconds, magnitude: 0))
            line.addLine(to: surfacePoint(frequencyFraction: fx, age: 0, magnitude: 0))
            context.stroke(line, with: .color(.white.opacity(0.08)), lineWidth: 1)
        }

        // Pre-project every row's points once; neighbouring strips share them,
        // so the surface costs one projection per mesh point per frame instead
        // of four per quad.
        var rowPoints = [[CGPoint]](
            repeating: [CGPoint](repeating: .zero, count: meshBands),
            count: rowCount
        )
        for pointRow in 0..<rowCount {
            let age = rowAges[pointRow]
            for meshBand in 0..<meshBands {
                let fx = CGFloat(meshBand) / CGFloat(meshBands - 1)
                rowPoints[pointRow][meshBand] = surfacePoint(
                    frequencyFraction: fx,
                    age: age,
                    magnitude: rowMagnitudes[pointRow][meshBand]
                )
            }
        }

        // Surface: each depth strip is painted back-to-front so nearer strips
        // mask the ones behind - the classic staggered waterfall. Colour is
        // pure intensity: the tap's magnitudes are already on a dB scale
        // (-80 dB -> 0, 0 dBFS -> 1), so they map straight into heatLut; the
        // depth fade rides on alpha so far history recedes into the
        // background. Within a strip the quads tile without overlapping, so
        // only strip order matters. Silence still draws (heatLut[0] is ~ the
        // background) and the surface stays one continuous sheet.
        var stripPaths = [Path](repeating: Path(), count: Self.brightnessLevels)

        // Rows are oldest-first, so the farthest strip (indices 0-1) paints
        // first and each nearer strip overwrites it - correct occlusion with
        // no z-buffer.
        var row = 1
        while row < rowCount {
            for stripIndex in stripPaths.indices {
                stripPaths[stripIndex] = Path()
            }
            let ageFar = rowAges[row - 1]
            let depthFraction = min(ageFar / historySeconds, 1)
            let depthFade = 1 - depthFraction * Self.rowFadeFraction

            var meshBand = 0
            while meshBand < meshBands - 1 {
                let magnitudeMax = max(
                    rowMagnitudes[row - 1][meshBand],
                    rowMagnitudes[row - 1][meshBand + 1],
                    rowMagnitudes[row][meshBand],
                    rowMagnitudes[row][meshBand + 1]
                )
                let level = min(
                    Int(Double(magnitudeMax) * Double(Self.brightnessLevels)),
                    Self.brightnessLevels - 1
                )
                var quad = Path()
                quad.move(to: rowPoints[row - 1][meshBand])
                quad.addLine(to: rowPoints[row - 1][meshBand + 1])
                quad.addLine(to: rowPoints[row][meshBand + 1])
                quad.addLine(to: rowPoints[row][meshBand])
                quad.closeSubpath()
                stripPaths[level].addPath(quad)
                meshBand += 1
            }

            for (level, path) in stripPaths.enumerated() {
                guard !path.isEmpty else { continue }
                let lutIndex = min(
                    (level + 1) * Self.heatLut.count / Self.brightnessLevels,
                    Self.heatLut.count - 1
                )
                let alpha = depthFade * (0.3 + 0.7 * Double(level + 1) / Double(Self.brightnessLevels))
                context.fill(path, with: .color(Self.heatLut[lutIndex].opacity(alpha)))
            }

            row += 1
        }

        // Crest line on the newest row: the live spectrum, brightest.
        let latest = columns.last?.magnitudes ?? []
        var crest = Path()
        for band in 0..<bands {
            let fx = CGFloat(band) / CGFloat(bands - 1)
            let magnitude = band < latest.count ? CGFloat(latest[band]) : 0
            let point = surfacePoint(frequencyFraction: fx, age: 0, magnitude: magnitude)
            if band == 0 {
                crest.move(to: point)
            } else {
                crest.addLine(to: point)
            }
        }
        context.stroke(crest, with: .color(.white.opacity(0.85)), lineWidth: 1.5)

        // Frequency labels pinned to the reserved bottom gutter: fixed y so
        // they stay visible at any rotation, x tracks the projected front
        // edge but is clamped inside the canvas so the lowest frequencies
        // (which swing wide with yaw) never fall off the edge.
        let labelY = plotH + Self.axisGutter - 4
        for frequency in Self.gridFrequencies where frequency <= snapshot.maxFrequency {
            let fx = CGFloat(log(frequency / snapshot.minFrequency) / logSpan)
            guard (0...1).contains(fx) else { continue }
            let front = surfacePoint(frequencyFraction: fx, age: 0, magnitude: 0)
            let labelX = min(max(front.x, 24), size.width - 24)
            let label = frequency >= 1_000 ? "\(Int(frequency / 1_000))k" : "\(Int(frequency))"
            drawAxisLabel(label, at: CGPoint(x: labelX, y: labelY), in: context)
        }
    }

    // MARK: - Level meter

    /// Live true-peak / RMS / crest readout, direct mode only. Sits under the
    /// spectrum canvas and shares the analyzer's poll. dB values are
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
        // Only copy the Lissajous trail while it is on screen.
        phase = mode == .goniometer ? playbackManager.audioPlayer.phase : nil
        guard mode == .waterfall || mode == .threeD else { return }
        let now = Date()
        guard let next else {
            // Stopped: drop the history so a restart starts clean.
            if !columns.isEmpty { columns = [] }
            lastColumnGeneration = -1
            if !rows3D.isEmpty { rows3D = [] }
            lastRowCapture = .distantPast
            return
        }
        // Append only when the tap published a genuinely new frame; a re-read
        // of the same slot would otherwise add a duplicate column at a
        // different instant, which is what made the surface jiggle.
        if next.generation != lastColumnGeneration {
            columns.append((next.magnitudes, now))
            lastColumnGeneration = next.generation
        }
        // Hard cap: keep at most ~10 s of history regardless of poll rate.
        if columns.count > Self.maxHistoryColumns {
            columns.removeFirst(columns.count - Self.maxHistoryColumns)
        }
        // 3D rows: freeze one snapshot per rowInterval. Rows are captured
        // once and never re-sampled, so history is a stack of static
        // scanlines that cannot morph between frames.
        if now.timeIntervalSince(lastRowCapture) >= Self.rowInterval {
            rows3D.append((next.magnitudes, now))
            lastRowCapture = now
        }
        // Drop rows older than the history window (rows are oldest-first).
        while let oldest = rows3D.first, now.timeIntervalSince(oldest.time) > Double(Self.historySeconds) {
            rows3D.removeFirst()
        }
    }
}

// MARK: - PNG export

extension SpectrumAnalyzerView {
    /// Renders the current plot to a PNG file. `ImageRenderer` draws the same
    /// Canvas state the screen shows — a pure display export that never
    /// touches the audio path. The button only appears while a stream is
    /// active, so there is always something to export.
    @MainActor
    func exportPNG() {
        let content = canvas
            .frame(width: 1600, height: 800)
            .background(Color(red: 0.05, green: 0.06, blue: 0.09))

        let renderer = ImageRenderer(content: content)
        renderer.scale = 2
        guard let cgImage = renderer.cgImage else {
            NotificationManager.shared.addMessage(
                .error,
                String(localized: "Failed to render the analyzer view")
            )
            return
        }
        guard let pngData = NSBitmapImageRep(cgImage: cgImage)
            .representation(using: .png, properties: [:]) else {
            NotificationManager.shared.addMessage(
                .error,
                String(localized: "Failed to encode the PNG image")
            )
            return
        }

        let panel = NSSavePanel()
        panel.title = String(localized: "Export Spectrum Image")
        panel.nameFieldStringValue = suggestedPNGFilename()
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true

        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try pngData.write(to: url)
                Logger.info("Exported spectrum image to \(url.path)")
                NotificationManager.shared.addMessage(
                    .info,
                    String(localized: "Exported spectrum image to \(url.lastPathComponent)")
                )
            } catch {
                Logger.error("Failed to write PNG: \(error)")
                NotificationManager.shared.addMessage(
                    .error,
                    String(localized: "Failed to export PNG: \(error.localizedDescription)")
                )
            }
        }
    }

    private func suggestedPNGFilename() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return "Geosmin-Spectrum-\(mode.rawValue.lowercased())-\(formatter.string(from: Date())).png"
    }
}

// MARK: - Formatting helpers

extension SpectrumAnalyzerView {
    /// Linear amplitude -> dBFS string, floored at -60 dB ("silence").
    static func dBFS(_ linear: Float) -> String {
        guard linear > 1e-5 else { return "-∞ dB" }
        let db = 20 * log10(Double(linear))
        return String(format: "%.1f dB", max(db, -60))
    }

    static func crestText(_ crest: Float) -> String {
        String(format: "%.1f dB", 20 * log10(Double(crest)))
    }

    static func rateLabel(_ snapshot: SpectrumSnapshot) -> String {
        guard snapshot.decodedFromDSD else {
            return rateText(snapshot.sampleRate)
        }
        // Decoded DSD: show the DSD source rate, not the decode rate.
        let speed = Int((snapshot.dsdRate / 44_100).rounded())
        return "DSD\(speed) · decoded \(rateText(snapshot.sampleRate))"
    }

    static func rateText(_ rate: Double) -> String {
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
