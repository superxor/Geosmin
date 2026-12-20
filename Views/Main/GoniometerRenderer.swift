//
// GoniometerRenderer
//
// Stereo phase scope for the spectrum analyzer: a Lissajous trail (left vs
// right over a ~32 ms window) on a gridded square, plus an EBU-style phase
// correlation meter underneath. Fed by the read-only phase tap in the
// DirectAudio package (PhaseMeter.swift); direct mode only.
//

import DirectAudio
import SwiftUI

enum GoniometerRenderer {
    /// Bottom strip reserved for the correlation meter and its labels.
    private static let meterStripHeight: CGFloat = 40

    static func draw(context: GraphicsContext, size: CGSize, phase: PhaseSnapshot?) {
        guard let phase else { return }

        if !phase.isStereo {
            drawMonoNotice(context: context, size: size)
            return
        }

        let meterTop = size.height - Self.meterStripHeight
        let scopeSide = min(meterTop - 16, size.width * 0.6)
        guard scopeSide > 40 else { return }
        let centerX = size.width / 2
        let centerY = 8 + scopeSide / 2
        let half = scopeSide / 2
        let scale = CGFloat(max(phase.fullScale, 0.001))

        drawGrid(context: context, centerX: centerX, centerY: centerY, half: half)
        drawScaleLabel(context: context, phase: phase, centerX: centerX, centerY: centerY, half: half, scale: scale)
        drawTrail(context: context, phase: phase, centerX: centerX, centerY: centerY, half: half, scale: scale)
        drawCorrelationMeter(context: context, size: size, phase: phase, meterTop: meterTop)
    }

    // MARK: - Grid

    private static func drawGrid(context: GraphicsContext, centerX: CGFloat, centerY: CGFloat, half: CGFloat) {
        let rect = CGRect(x: centerX - half, y: centerY - half, width: half * 2, height: half * 2)

        // Inscribed circle and diagonals, the classic scope reference marks.
        context.stroke(
            Path(ellipseIn: rect),
            with: .color(.white.opacity(0.10)),
            lineWidth: 1
        )
        var diagonals = Path()
        diagonals.move(to: CGPoint(x: rect.minX, y: rect.minY))
        diagonals.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        diagonals.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        diagonals.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        context.stroke(diagonals, with: .color(.white.opacity(0.06)), lineWidth: 1)

        // Center crosshair.
        var cross = Path()
        cross.move(to: CGPoint(x: centerX - half, y: centerY))
        cross.addLine(to: CGPoint(x: centerX + half, y: centerY))
        cross.move(to: CGPoint(x: centerX, y: centerY - half))
        cross.addLine(to: CGPoint(x: centerX, y: centerY + half))
        context.stroke(cross, with: .color(.white.opacity(0.12)), lineWidth: 1)

        // Border.
        context.stroke(
            Path(rect),
            with: .color(.white.opacity(0.20)),
            lineWidth: 1
        )

        // Axis labels: x = left channel, y = right channel.
        let axisFont = Font.system(size: 9, weight: .medium)
        context.draw(
            Text("L").font(axisFont).foregroundColor(.white.opacity(0.35)),
            at: CGPoint(x: rect.maxX + 8, y: centerY)
        )
        context.draw(
            Text("R").font(axisFont).foregroundColor(.white.opacity(0.35)),
            at: CGPoint(x: centerX, y: rect.minY - 7)
        )
    }

    // MARK: - Trail

    /// The trail fades from dim (oldest) to bright (newest) in a few alpha
    /// buckets, so a frame costs a handful of strokes instead of one per
    /// point. Points are clipped to the scope square: the autoscale peak
    /// attacks instantly but releases slowly, so a transient can briefly
    /// push the trail past the edge.
    private static func drawTrail(
        context: GraphicsContext,
        phase: PhaseSnapshot,
        centerX: CGFloat,
        centerY: CGFloat,
        half: CGFloat,
        scale: CGFloat
    ) {
        let count = phase.pointCount
        guard count > 1 else { return }

        let rect = CGRect(x: centerX - half, y: centerY - half, width: half * 2, height: half * 2)
        // Clipping is mutating, so draw the trail on a mutable copy of the
        // context; the clip keeps transients that overshoot the autoscale
        // peak from spilling outside the scope square.
        var ctx = context
        ctx.clip(to: Path(rect))

        func point(at index: Int) -> CGPoint {
            let x = centerX + CGFloat(phase.left[index]) / scale * half
            let y = centerY - CGFloat(phase.right[index]) / scale * half
            return CGPoint(x: x, y: y)
        }

        let buckets = 4
        let perBucket = max(2, count / buckets)
        for bucket in 0..<buckets {
            let start = bucket * perBucket
            guard start < count - 1 else { break }
            let end = min(start + perBucket, count - 1)
            guard end > start else { continue }
            var path = Path()
            // Overlap each bucket by one point so the trail is unbroken.
            path.move(to: point(at: max(start - 1, 0)))
            for index in (start + 1)...end {
                path.addLine(to: point(at: index))
            }
            let progress = CGFloat(bucket + 1) / CGFloat(buckets)
            let alpha = 0.10 + 0.70 * progress * progress
            ctx.stroke(path, with: .color(.white.opacity(alpha)), lineWidth: 1.0 + 0.6 * progress)
        }

        // Bright head on the newest sample.
        let head = point(at: count - 1)
        ctx.fill(
            Path(ellipseIn: CGRect(x: head.x - 1.8, y: head.y - 1.8, width: 3.6, height: 3.6)),
            with: .color(.white.opacity(0.9))
        )
    }

    // MARK: - Scale + window caption

    private static func drawScaleLabel(
        context: GraphicsContext,
        phase: PhaseSnapshot,
        centerX: CGFloat,
        centerY: CGFloat,
        half: CGFloat,
        scale: CGFloat
    ) {
        let font = Font.system(size: 9, weight: .medium).monospacedDigit()
        // Verbatim: a pure numeric annotation (±1.50); no translatable words,
        // and Xcode cannot derive a catalog symbol from "±%@".
        let scaleText = Text(verbatim: "±\(String(format: "%.2f", Double(scale)))")
            .font(font)
            .foregroundColor(.white.opacity(0.35))
        context.draw(scaleText, at: CGPoint(x: centerX + half, y: centerY - half - 7), anchor: .trailing)

        let ms = Int((phase.windowSeconds * 1000).rounded())
        let windowText = Text("\(ms) ms window")
            .font(font)
            .foregroundColor(.white.opacity(0.3))
        context.draw(windowText, at: CGPoint(x: centerX - half, y: centerY - half - 7), anchor: .leading)
    }

    // MARK: - Correlation meter

    /// Phase correlation scale: -1 (out of phase) through 0 (wide /
    /// uncorrelated) to +1 (mono). The needle is colored by zone the way
    /// hardware correlation meters are: green when correlated, red when the
    /// channels fight, amber in between.
    private static func drawCorrelationMeter(
        context: GraphicsContext,
        size: CGSize,
        phase: PhaseSnapshot,
        meterTop: CGFloat
    ) {
        let barWidth = min(size.width - 80, 360)
        let barHeight: CGFloat = 6
        let centerX = size.width / 2
        let barY = meterTop + 14
        let barRect = CGRect(
            x: centerX - barWidth / 2,
            y: barY,
            width: barWidth,
            height: barHeight
        )

        context.fill(
            Path(roundedRect: barRect, cornerRadius: barHeight / 2),
            with: .color(.white.opacity(0.08))
        )

        // Tick marks at -0.5, 0 and +0.5.
        var ticks = Path()
        for fraction in [-0.5, 0.0, 0.5] {
            let x = barRect.midX + CGFloat(fraction) * barRect.width / 2
            ticks.move(to: CGPoint(x: x, y: barRect.minY - 3))
            ticks.addLine(to: CGPoint(x: x, y: barRect.maxY + 3))
        }
        context.stroke(ticks, with: .color(.white.opacity(0.18)), lineWidth: 1)

        // Needle.
        let correlation = CGFloat(min(max(phase.correlation, -1), 1))
        let needleX = barRect.midX + correlation * barRect.width / 2
        let needleColor: Color
        if phase.correlation >= 0.6 {
            needleColor = Color(red: 0.30, green: 0.90, blue: 0.45)
        } else if phase.correlation <= -0.6 {
            needleColor = Color(red: 0.95, green: 0.32, blue: 0.26)
        } else {
            needleColor = Color(red: 0.95, green: 0.80, blue: 0.25)
        }
        let needleRect = CGRect(x: needleX - 1.25, y: barRect.minY - 5, width: 2.5, height: barHeight + 10)
        context.fill(Path(roundedRect: needleRect, cornerRadius: 1.25), with: .color(needleColor))

        // Labels.
        let font = Font.system(size: 9, weight: .medium).monospacedDigit()
        context.draw(Text("-1").font(font).foregroundColor(.white.opacity(0.35)), at: CGPoint(x: barRect.minX, y: barRect.maxY + 10), anchor: .top)
        context.draw(Text("0").font(font).foregroundColor(.white.opacity(0.35)), at: CGPoint(x: barRect.midX, y: barRect.maxY + 10), anchor: .top)
        context.draw(Text("+1").font(font).foregroundColor(.white.opacity(0.35)), at: CGPoint(x: barRect.maxX, y: barRect.maxY + 10), anchor: .top)

        let titleFont = Font.system(size: 9, weight: .semibold)
        context.draw(
            Text("PHASE CORRELATION").font(titleFont).tracking(0.5).foregroundColor(.white.opacity(0.4)),
            at: CGPoint(x: barRect.minX, y: barRect.minY - 10),
            anchor: .bottomLeading
        )
        context.draw(
            Text(String(format: "%+.2f", Double(phase.correlation)))
                .font(font)
                .foregroundColor(.white.opacity(0.7)),
            at: CGPoint(x: barRect.maxX, y: barRect.minY - 10),
            anchor: .bottomTrailing
        )
    }

    // MARK: - Mono notice

    private static func drawMonoNotice(context: GraphicsContext, size: CGSize) {
        let title = Text("Mono stream")
            .font(.system(size: 13, weight: .medium))
            .foregroundColor(.white.opacity(0.6))
        let subtitle = Text("The goniometer needs a stereo signal to compare.")
            .font(.system(size: 11))
            .foregroundColor(.white.opacity(0.35))
        context.draw(title, at: CGPoint(x: size.width / 2, y: size.height / 2 - 10))
        context.draw(subtitle, at: CGPoint(x: size.width / 2, y: size.height / 2 + 10))
    }
}
