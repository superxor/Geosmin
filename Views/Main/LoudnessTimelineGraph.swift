//
// LoudnessTimelineGraph.swift
//
// Per-second momentary-loudness (LUFS-M) graph for the track detail view.
// Pure display of the offline EBU R128 measurement — nothing here touches the
// audio path. The vertical scale auto-fits the measured range with a minimum
// span so near-static tracks don't get amplified into visual noise, and an
// optional dashed reference line marks the integrated loudness.
//

import SwiftUI

struct LoudnessTimelineGraph: View {
    /// One LUFS-M value per second of track.
    let values: [Double]
    /// Integrated loudness (LUFS) to draw as a dashed reference, if known.
    var integratedLufs: Double?

    private static let minSpanLU: Double = 10

    var body: some View {
        Canvas { context, size in
            guard values.count > 1 else { return }

            let (yMin, yMax) = verticalScale()
            let span = max(yMax - yMin, 0.001)

            // Map a loudness value to a y coordinate inside the canvas.
            func yPos(_ lufs: Double) -> CGFloat {
                let clamped = min(max(lufs, yMin), yMax)
                return size.height * CGFloat((yMax - clamped) / span)
            }
            func xPos(_ index: Int) -> CGFloat {
                size.width * CGFloat(index) / CGFloat(values.count - 1)
            }

            // Area fill under the curve.
            var area = Path()
            area.move(to: CGPoint(x: xPos(0), y: size.height))
            for (i, v) in values.enumerated() {
                area.addLine(to: CGPoint(x: xPos(i), y: yPos(v)))
            }
            area.addLine(to: CGPoint(x: xPos(values.count - 1), y: size.height))
            area.closeSubpath()
            context.fill(
                area,
                with: .linearGradient(
                    Gradient(colors: [Color.accentColor.opacity(0.28), Color.accentColor.opacity(0.02)]),
                    startPoint: .zero,
                    endPoint: CGPoint(x: 0, y: size.height)
                )
            )

            // Loudness curve.
            var line = Path()
            line.move(to: CGPoint(x: xPos(0), y: yPos(values[0])))
            for (i, v) in values.enumerated() where i > 0 {
                line.addLine(to: CGPoint(x: xPos(i), y: yPos(v)))
            }
            context.stroke(line, with: .color(.accentColor), lineWidth: 1.5)

            // Integrated-loudness reference line.
            if let ref = integratedLufs, ref >= yMin, ref <= yMax {
                let y = yPos(ref)
                var dashed = Path()
                dashed.move(to: CGPoint(x: 0, y: y))
                dashed.addLine(to: CGPoint(x: size.width, y: y))
                context.stroke(
                    dashed,
                    with: .color(.secondary.opacity(0.7)),
                    style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                )
            }
        }
        .overlay(alignment: .topTrailing) {
            // Range labels so the scale is readable at a glance.
            let (yMin, yMax) = verticalScale()
            VStack {
                Text(String(format: "%.0f", yMax))
                Spacer()
                Text(String(format: "%.0f", yMin))
            }
            .font(.system(size: 9))
            .foregroundColor(.secondary)
            .padding(.horizontal, 2)
        }
        .accessibilityLabel(String(localized: "Loudness over time"))
        .accessibilityValue(String(localized: "Momentary loudness in LUFS per second"))
    }

    /// Auto-fitted vertical scale: data range widened to at least
    /// `minSpanLU` and padded by 8 % so the curve never touches the edges.
    private func verticalScale() -> (min: Double, max: Double) {
        var lo = values.min() ?? -70
        var hi = values.max() ?? 0
        if let ref = integratedLufs {
            lo = min(lo, ref)
            hi = max(hi, ref)
        }
        let mid = (lo + hi) / 2
        var span = max(hi - lo, Self.minSpanLU)
        span *= 1.16 // 8 % padding on each side
        return (mid - span / 2, mid + span / 2)
    }
}
