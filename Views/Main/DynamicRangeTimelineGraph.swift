//
// DynamicRangeTimelineGraph.swift
//
// Per-block dynamic-range graph for the track detail view: one DR value
// (peak-to-RMS in dB, averaged over channels) per 3-second block, from the
// same offline DR14 pass that produces the track's score — a compression
// map showing where dynamics get squeezed. Pure display; nothing here
// touches the audio path. The vertical scale auto-fits the measured range
// with a minimum span so near-static tracks don't get amplified into
// visual noise, and an optional dashed reference line marks the track's
// overall DR score.
//

import SwiftUI

struct DynamicRangeTimelineGraph: View {
    /// One DR value (dB) per 3-second block, in track order.
    let values: [Double]
    /// The track's overall DR score in dB, drawn as a dashed reference if
    /// known.
    var overallDR: Double?

    private static let minSpanDB: Double = 8

    var body: some View {
        Canvas { context, size in
            guard values.count > 1 else { return }

            let (yMin, yMax) = verticalScale()
            let span = max(yMax - yMin, 0.001)

            // Map a DR value to a y coordinate inside the canvas.
            func yPos(_ db: Double) -> CGFloat {
                let clamped = min(max(db, yMin), yMax)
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

            // DR curve.
            var line = Path()
            line.move(to: CGPoint(x: xPos(0), y: yPos(values[0])))
            for (i, v) in values.enumerated() where i > 0 {
                line.addLine(to: CGPoint(x: xPos(i), y: yPos(v)))
            }
            context.stroke(line, with: .color(.accentColor), lineWidth: 1.5)

            // Overall-DR reference line.
            if let ref = overallDR, ref >= yMin, ref <= yMax {
                let y = yPos(Double(ref))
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
                Text(String(format: "%.0f dB", yMax))
                Spacer()
                Text(String(format: "%.0f", yMin))
            }
            .font(.system(size: 9))
            .foregroundColor(.secondary)
            .padding(.horizontal, 2)
        }
        .accessibilityLabel(String(localized: "Dynamic range over time"))
        .accessibilityValue(String(localized: "Per-block dynamic range in dB"))
    }

    /// Auto-fitted vertical scale: data range widened to at least
    /// `minSpanDB` and padded by 8 % so the curve never touches the edges.
    private func verticalScale() -> (min: Double, max: Double) {
        var lo = values.min() ?? 0
        var hi = values.max() ?? 12
        if let ref = overallDR {
            lo = min(lo, ref)
            hi = max(hi, ref)
        }
        let mid = (lo + hi) / 2
        var span = max(hi - lo, Self.minSpanDB)
        span *= 1.16 // 8 % padding on each side
        return (mid - span / 2, mid + span / 2)
    }
}
