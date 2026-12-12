//
// DRAnalyzer.swift
//
// Official true-DR (dr14) measurement — the algorithm used by the Pleasurize
// Music / TT DR meter, dr.loudness-war.info, and foobar2000's DR analyzer.
//
// Per 3-second block and per channel: the block's peak (max |sample|) and
// its RMS, computed as sqrt(2 * Σx² / N) (a sine of amplitude 1 reads 0 dBFS).
// Blocks are sorted per channel; the loudest 20 % are dropped; the DR is the
// mean over channels of −20·log10(RMS_avg / second-highest peak). The
// +60-sample-per-second correction at 44.1 kHz reproduces the meter's exact
// block length (132,480 samples); other rates use plain 3·Fs blocks.
//
// dr14 parity details: the trailing partial block covers [cursor, N−1), so
// the track's very last sample is excluded from every block peak and from
// the whole-track peak (it only feeds the whole-track RMS). Top-two peak
// tracking makes that exclusion exact without a second pass.
//
// Ported from dr14_t.meter's compute_dr14() (independent reimplementation
// of the published algorithm).
//

import Foundation

struct DRResult {
    /// Rounded DR score; may be negative for heavily limited masters.
    let dr: Int
    /// Overall sample peak in dBFS (excluding the final sample, per dr14).
    let peakDBFS: Double
    /// Overall RMS in dBFS.
    let rmsDBFS: Double
    /// Per-block dynamic range in dB, one value per 3 s block in track order:
    /// 20·log10(peak / RMS) averaged over channels — the official DR formula
    /// applied per block instead of track-wide. Free to derive: the scan
    /// already stores every block's peak and RMS.
    let blockDR: [Double]
}

final class DRAnalyzer {
    private static let audioMin = 1.0 / pow(2.0, 24)
    private static let maxDynamic = 20.0 * log10(pow(2.0, 24))
    private static let cutBestBins = 0.2

    private let channels: Int
    private let blockSamples: Int

    // Whole-track accumulators.
    private var totalSamples = 0
    private var totalSumSq = [Double]()
    private var trackPeak1 = [Double]()
    private var trackPeak2 = [Double]()

    // Current-block accumulators.
    private var blockSumSq = [Double]()
    private var blockPeak1 = [Double]()
    private var blockPeak2 = [Double]()
    private var lastSample = [Double]()
    private var frameInBlock = 0

    // Closed blocks, stored block-major: blockRMS[block * channels + c].
    private var blockRMS = [Double]()
    private var blockPeaks = [Double]()

    init(channels: Int, sampleRate: Double) {
        self.channels = max(channels, 1)
        totalSumSq = [Double](repeating: 0, count: self.channels)
        trackPeak1 = [Double](repeating: 0, count: self.channels)
        trackPeak2 = [Double](repeating: 0, count: self.channels)
        blockSumSq = [Double](repeating: 0, count: self.channels)
        blockPeak1 = [Double](repeating: 0, count: self.channels)
        blockPeak2 = [Double](repeating: 0, count: self.channels)
        lastSample = [Double](repeating: 0, count: self.channels)
        let delta: Double = Int(sampleRate) == 44100 ? 60 : 0
        blockSamples = max(1, Int(3.0 * (sampleRate + delta)))
    }

    /// Feed interleaved samples normalized to [−1, 1) full scale.
    func process(interleaved: UnsafePointer<Double>, frames: Int) {
        var offset = 0
        while offset < frames {
            let room = blockSamples - frameInBlock
            let take = min(frames - offset, room)
            accumulate(interleaved, start: offset * channels, frames: take)
            offset += take
            if frameInBlock == blockSamples {
                closeFullBlock()
            }
        }
    }

    private func accumulate(_ samples: UnsafePointer<Double>, start: Int, frames: Int) {
        for i in 0..<frames {
            let base = start + i * channels
            for c in 0..<channels {
                let x = samples[base + c]
                let sq = x * x
                totalSumSq[c] += sq
                blockSumSq[c] += sq
                let magnitude = abs(x)
                if magnitude > trackPeak1[c] {
                    trackPeak2[c] = trackPeak1[c]
                    trackPeak1[c] = magnitude
                } else if magnitude > trackPeak2[c] {
                    trackPeak2[c] = magnitude
                }
                if magnitude > blockPeak1[c] {
                    blockPeak2[c] = blockPeak1[c]
                    blockPeak1[c] = magnitude
                } else if magnitude > blockPeak2[c] {
                    blockPeak2[c] = magnitude
                }
                lastSample[c] = x
            }
            totalSamples += 1
            frameInBlock += 1
        }
    }

    private func closeFullBlock() {
        for c in 0..<channels {
            blockRMS.append(sqrt(2.0 * blockSumSq[c] / Double(blockSamples)))
            blockPeaks.append(blockPeak1[c])
            blockSumSq[c] = 0
            blockPeak1[c] = 0
            blockPeak2[c] = 0
        }
        frameInBlock = 0
    }

    /// Final DR measurement, or nil when the track is shorter than one block.
    func result() -> DRResult? {
        if frameInBlock > 0 {
            closePartialBlock()
        }

        let segCnt = blockRMS.count / channels
        if segCnt < 1 || totalSamples == 0 { return nil }

        var drPerChannel = [Double](repeating: 0, count: channels)
        for c in 0..<channels {
            var rms = [Double]()
            var peaks = [Double]()
            rms.reserveCapacity(segCnt)
            peaks.reserveCapacity(segCnt)
            for block in 0..<segCnt {
                rms.append(blockRMS[block * channels + c])
                peaks.append(blockPeaks[block * channels + c])
            }
            rms.sort()
            peaks.sort()

            var nBlk = Int(floor(Double(segCnt) * Self.cutBestBins))
            if nBlk == 0 { nBlk = 1 }

            var rmsSum = 0.0
            for block in (segCnt - nBlk)..<segCnt {
                rmsSum += rms[block] * rms[block]
            }

            // Reference: the second-highest peak, not the highest.
            let peakRef = segCnt >= 2 ? peaks[segCnt - 2] : peaks[segCnt - 1]
            guard peakRef > 0 else { continue }

            let dr = -20.0 * log10(sqrt(rmsSum / Double(nBlk)) / peakRef)
            if rmsSum < Self.audioMin || abs(dr) > Self.maxDynamic {
                drPerChannel[c] = 0
            } else {
                drPerChannel[c] = dr
            }
        }

        let meanDR = drPerChannel.reduce(0, +) / Double(channels)

        // Whole-track peak excludes the final sample (dr14 parity): if the
        // last sample held the top peak, fall back to the second peak.
        var peak = 0.0
        for c in 0..<channels {
            let lastMagnitude = abs(lastSample[c])
            let effective = lastMagnitude >= trackPeak1[c] ? trackPeak2[c] : trackPeak1[c]
            peak = max(peak, effective)
        }
        let peakDBFS = peak > 0 ? 20.0 * log10(peak) : -Double.infinity

        var perChannelRMS = [Double]()
        for c in 0..<channels {
            perChannelRMS.append(sqrt(2.0 * totalSumSq[c] / Double(totalSamples)))
        }
        let meanRMS = perChannelRMS.reduce(0, +) / Double(channels)
        let rmsDBFS = meanRMS > 0 ? 20.0 * log10(meanRMS) : -Double.infinity

        // Per-block dynamic-range timeline. Each block's peak-to-RMS ratio in
        // dB — the same formula as the official DR, per block — averaged over
        // channels. The RMS is sine-calibrated (×2 in power), so the ratio can
        // never exceed √2·peak/RMS; a fully silent block reads 0.
        var blockDR = [Double]()
        blockDR.reserveCapacity(segCnt)
        for block in 0..<segCnt {
            var sum = 0.0
            for c in 0..<channels {
                let peak = blockPeaks[block * channels + c]
                let rms = max(blockRMS[block * channels + c], Self.audioMin)
                sum += peak > 0 ? 20.0 * log10(peak / rms) : 0.0
            }
            blockDR.append(sum / Double(channels))
        }

        return DRResult(
            dr: Int(meanDR.rounded()),
            peakDBFS: peakDBFS,
            rmsDBFS: rmsDBFS,
            blockDR: blockDR
        )
    }

    /// dr14's trailing block covers [cursor, N−1): the track's last sample is
    /// excluded from the block's peak and RMS denominator.
    private func closePartialBlock() {
        let n = frameInBlock - 1
        if n > 0 {
            for c in 0..<channels {
                let sumSq = blockSumSq[c] - lastSample[c] * lastSample[c]
                blockRMS.append(sqrt(2.0 * sumSq / Double(n)))
                let lastMagnitude = abs(lastSample[c])
                blockPeaks.append(lastMagnitude >= blockPeak1[c] ? blockPeak2[c] : blockPeak1[c])
            }
        }
        frameInBlock = 0
    }
}