//
// LoudnessAnalyzer.swift
//
// EBU R128 / ITU-R BS.1770-4 integrated loudness (LUFS) for the offline
// per-track analysis scan. Streaming API: feed interleaved PCM frames, call
// `integratedLoudnessLUFS()` when the track is done.
//
// The filter chain is the standard K-weighting cascade — a +4 dB high-shelf
// plus the RLB high-pass — computed per sample rate with the exact constants
// from the spec (and matching libebur128/FFmpeg's ebur128.c). Gating blocks
// are 400 ms with 75 % overlap; blocks below −70 LUFS are dropped
// (absolute gate), then blocks more than 10 LU below the absolute-gated
// loudness are dropped (relative gate). Stereo front channels carry weight
// 1.0 each, per BS.1770.
//

import Foundation

final class LoudnessAnalyzer {
    // MARK: - BS.1770 K-weighting (exact reference constants)

    private static let shelfF0 = 1681.974450955533
    private static let shelfGain = 3.999843853973347
    private static let shelfQ = 0.7071752369554196
    private static let highPassF0 = 38.13547087602444
    private static let highPassQ = 0.5003270373238773

    private static let absoluteGateLinear = pow(10.0, (-70.0 + 0.691) / 10.0)
    private static let relativeGateFactor = pow(10.0, -10.0 / 10.0)

    private let channels: Int
    private let sampleRate: Double
    private let samplesIn100ms: Int

    // 5th-order cascade coefficients (shelf * high-pass).
    private var b = [Double](repeating: 0, count: 5)
    private var a = [Double](repeating: 0, count: 5)
    // Two-stage filter state (FFmpeg ebur128 structure): per channel, `v`
    // holds the 5 delayed inputs of the recursive stage and `w` the 5 delayed
    // inputs of the FIR stage.
    private var v: [[Double]]
    private var w: [[Double]]

    // Filtered-sample ring buffer for the gating blocks.
    private var filtered: [Double]
    private var filteredCount = 0
    private let ringCapacity: Int

    // Block bookkeeping: first block 400 ms, then 100 ms steps (75 % overlap).
    private var neededFrames: Int
    private let blockFrames: Int
    private var blockCount = 0

    // Block energies (z values) after the absolute gate; the relative gate is
    // applied at the end over the whole track.
    private var gatedEnergies: [Double] = []

    private static let ringSeconds = 1.0

    init(channels: Int, sampleRate: Double) {
        self.channels = max(channels, 1)
        self.sampleRate = sampleRate
        self.samplesIn100ms = Int((sampleRate + 5) / 10)
        self.blockFrames = samplesIn100ms * 4
        self.ringCapacity = Int(sampleRate * Self.ringSeconds) * self.channels
        self.v = Array(repeating: [Double](repeating: 0, count: 5), count: self.channels)
        self.w = Array(repeating: [Double](repeating: 0, count: 5), count: self.channels)

        // Shelf section (biquad, from analog prototype with bilinear transform).
        let f0 = Self.shelfF0
        let g = Self.shelfGain
        let q = Self.shelfQ
        let kShelf = tan(Double.pi * f0 / sampleRate)
        let vh = pow(10.0, g / 20.0)
        let vb = pow(vh, 0.4996667741545416)

        var pb = [0.0, 0.0, 0.0]
        var pa = [1.0, 0.0, 0.0]
        let rb = [1.0, -2.0, 1.0]
        var ra = [1.0, 0.0, 0.0]

        let a0 = 1.0 + kShelf / q + kShelf * kShelf
        pb[0] = (vh + vb * kShelf / q + kShelf * kShelf) / a0
        pb[1] = 2.0 * (kShelf * kShelf - vh) / a0
        pb[2] = (vh - vb * kShelf / q + kShelf * kShelf) / a0
        pa[1] = 2.0 * (kShelf * kShelf - 1.0) / a0
        pa[2] = (1.0 - kShelf / q + kShelf * kShelf) / a0

        // RLB high-pass section.
        let f0Hp = Self.highPassF0
        let qHp = Self.highPassQ
        let kHp = tan(Double.pi * f0Hp / sampleRate)
        let a0Hp = 1.0 + kHp / qHp + kHp * kHp
        ra[1] = 2.0 * (kHp * kHp - 1.0) / a0Hp
        ra[2] = (1.0 - kHp / qHp + kHp * kHp) / a0Hp

        // Cascade: (pb * rb) / (pa * ra) expanded to 5th order.
        b[0] = pb[0] * rb[0]
        b[1] = pb[0] * rb[1] + pb[1] * rb[0]
        b[2] = pb[0] * rb[2] + pb[1] * rb[1] + pb[2] * rb[0]
        b[3] = pb[1] * rb[2] + pb[2] * rb[1]
        b[4] = pb[2] * rb[2]

        // FFmpeg convention: a[0] is always 1 and the recursive stage is
        // v[0] = x − a[1]*v[1] − … − a[4]*v[4].
        a[0] = pa[0] * ra[0]
        a[1] = pa[0] * ra[1] + pa[1] * ra[0]
        a[2] = pa[0] * ra[2] + pa[1] * ra[1] + pa[2] * ra[0]
        a[3] = pa[1] * ra[2] + pa[2] * ra[1]
        a[4] = pa[2] * ra[2]

        filtered = [Double](repeating: 0, count: ringCapacity)
        neededFrames = blockFrames
    }

    // MARK: - Streaming feed

    /// Feed interleaved samples already normalized to [−1, 1) full scale.
    func process(interleaved: UnsafePointer<Double>, frames: Int) {
        var frame = 0
        while frame < frames {
            let chunk = min(frames - frame, neededFrames)
            filterChunk(interleaved, start: frame * channels, frames: chunk)
            frame += chunk
            neededFrames -= chunk
            if neededFrames == 0 {
                closeBlock()
                neededFrames = samplesIn100ms
            }
        }
    }

    private func filterChunk(_ samples: UnsafePointer<Double>, start: Int, frames: Int) {
        // Compact before writing, then write only what fits: oversized inputs
        // are split so the ring never overflows regardless of chunk size.
        var offset = 0
        while offset < frames {
            if filteredCount >= ringCapacity {
                compactRing()
            }
            let take = min(frames - offset, (ringCapacity - filteredCount) / channels)
            writeFiltered(samples, start: start + offset * channels, frames: take)
            offset += take
        }
    }

    /// Filter `frames` interleaved samples and append them frame-major to the
    /// ring, so the ring tail is always the most recent frames across all
    /// channels.
    ///
    /// Two-stage K-weighting, exactly as FFmpeg's ebur128.c:
    ///   stage 1 (recursive): v0 = x − a[1]·v1 − a[2]·v2 − a[3]·v3 − a[4]·v4
    ///   stage 2 (FIR):       y  = b[0]·v0 + b[1]·v1 + b[2]·v2 + b[3]·v3 + b[4]·v4
    private func writeFiltered(_ samples: UnsafePointer<Double>, start: Int, frames: Int) {
        for i in 0..<frames {
            let base = start + i * channels
            for c in 0..<channels {
                let x = samples[base + c]
                var vs = v[c]
                let v0 = x - a[1] * vs[1] - a[2] * vs[2] - a[3] * vs[3] - a[4] * vs[4]
                vs[4] = vs[3]
                vs[3] = vs[2]
                vs[2] = vs[1]
                vs[1] = v0
                v[c] = vs
                let ws = w[c]
                let y = b[0] * v0 + b[1] * ws[0] + b[2] * ws[1] + b[3] * ws[2] + b[4] * ws[3]
                w[c][4] = w[c][3]
                w[c][3] = w[c][2]
                w[c][2] = w[c][1]
                w[c][1] = w[c][0]
                w[c][0] = v0
                filtered[filteredCount] = y
                filteredCount += 1
            }
        }
    }

    /// Drop everything older than the most recent gating block.
    private func compactRing() {
        let keep = min(filteredCount, blockFrames * channels)
        for i in 0..<keep {
            filtered[i] = filtered[filteredCount - keep + i]
        }
        filteredCount = keep
    }

    /// One gating block elapsed: store its mean energy if it passes the
    /// absolute gate.
    private func closeBlock() {
        let framesInRing = filteredCount / channels
        let start: Int
        if framesInRing >= blockFrames {
            start = (framesInRing - blockFrames) * channels
        } else {
            // Never reached for tracks longer than 400 ms; kept for safety.
            start = 0
        }
        var sum = 0.0
        for i in 0..<(blockFrames * channels) {
            let z = filtered[start + i]
            sum += z * z
        }
        let energy = sum / Double(blockFrames)
        if energy >= Self.absoluteGateLinear {
            gatedEnergies.append(energy)
        }
    }

    // MARK: - Result

    /// Integrated loudness in LUFS, or nil when no block passed the gates.
    /// The trailing partial block is discarded, per spec.
    func integratedLoudnessLUFS() -> Double? {
        guard !gatedEnergies.isEmpty else { return nil }
        // Relative gate: mean energy of absolute-gated blocks, scaled −10 LU.
        var mean = 0.0
        for z in gatedEnergies { mean += z }
        mean /= Double(gatedEnergies.count)
        let threshold = mean * Self.relativeGateFactor

        var sum = 0.0
        var count = 0
        for z in gatedEnergies where z >= threshold {
            sum += z
            count += 1
        }
        guard count > 0 else { return nil }
        return 10.0 * log10(sum / Double(count)) - 0.691
    }

    /// Gain (dB) to bring the track to a streaming-services target, or nil
    /// when nothing was measurable.
    func gainToTargetLUFS(_ target: Double = -14.0) -> Double? {
        integratedLoudnessLUFS().map { target - $0 }
    }
}