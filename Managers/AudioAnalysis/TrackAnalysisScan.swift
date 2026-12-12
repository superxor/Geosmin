//
// TrackAnalysisScan.swift
//
// One decode pass per track that yields both analysis metrics: official
// true-DR (dr14) and EBU R128 integrated loudness. Runs entirely on the
// read-only sample path — the same `SampleSource` decoders the direct-mode
// backend uses — so no audio hardware, no playback state, no sample
// modification. PCM sources are read as Int32 and normalized by their bit
// depth; DSD sources (DSF/DFF/WV-DSD/SACD ISO) are decoded through
// `DSDStreamDecoder` (the same 256-tap FIR the spectrum tap uses) and
// measured at the decoder's 88.2 kHz output, where the filter's natural
// full scale is ±1.
//

import DirectAudio
import Foundation

enum TrackAnalysisScan {
    struct Result {
        let dr: DRResult
        /// Integrated loudness in LUFS, or nil when nothing passed the gates.
        let loudnessLUFS: Double?
        /// EBU Tech 3342 Loudness Range in LU, or nil when unmeasurable.
        let lra: Double?
        /// Per-second momentary (LUFS-M) loudness timeline; empty when the
        /// track is under a second.
        let loudnessTimeline: [Double]
        /// Per-block (3 s) dynamic-range timeline in dB, from the same DR14
        /// pass that produces the score.
        let drTimeline: [Double]
    }

    enum ScanError: Error, CustomStringConvertible {
        case tooShort
        case decode(String)

        var description: String {
            switch self {
            case .tooShort:
                return String(localized: "Track is too short to measure")
            case .decode(let message):
                return message
            }
        }
    }

    private static let pcmChunkFrames = 8192
    private static let dsdChunkOutputFrames = 1024

    /// Analyze a whole track. Throws `CancellationError` when the enclosing
    /// task is cancelled; progress is reported as a 0…1 fraction of the
    /// track's duration (best effort — sources that can't report position
    /// simply never call back).
    static func analyze(url: URL, onProgress: ((Double) -> Void)? = nil) throws -> Result {
        let source = try DirectDecode.openSource(url)
        let signal = source.signal
        let duration = source.duration

        if signal.transport == "dop", let dsdRate = signal.dsdRate {
            return try analyzeDSD(
                source: source,
                dsdRate: dsdRate,
                duration: duration,
                onProgress: onProgress
            )
        }
        return try analyzePCM(source: source, duration: duration, onProgress: onProgress)
    }

    // MARK: - PCM

    private static func analyzePCM(
        source: SampleSource,
        duration: Double,
        onProgress: ((Double) -> Void)?
    ) throws -> Result {
        let signal = source.signal
        let divisor = pow(2.0, Double(max(signal.bitDepth, 1) - 1))
        let dr = DRAnalyzer(channels: 2, sampleRate: signal.sampleRate)
        let loudness = LoudnessAnalyzer(channels: 2, sampleRate: signal.sampleRate)

        var words = [Int32](repeating: 0, count: pcmChunkFrames * 2)
        var samples = [Double](repeating: 0, count: pcmChunkFrames * 2)

        while true {
            if Task.isCancelled { throw CancellationError() }
            let got = source.readPCM(&words, frames: pcmChunkFrames)
            guard got > 0 else { break }
            let count = got * 2
            for i in 0..<count {
                samples[i] = Double(words[i]) / divisor
            }
            feed(samples, frames: got, dr: dr, loudness: loudness)
            reportProgress(source, duration, onProgress)
        }

        guard let drResult = dr.result() else { throw ScanError.tooShort }
        return Result(
            dr: drResult,
            loudnessLUFS: loudness.integratedLoudnessLUFS(),
            lra: loudness.loudnessRangeLU(),
            loudnessTimeline: loudness.momentaryTimeline(),
            drTimeline: drResult.blockDR
        )
    }

    // MARK: - DSD

    private static func analyzeDSD(
        source: SampleSource,
        dsdRate: Int,
        duration: Double,
        onProgress: ((Double) -> Void)?
    ) throws -> Result {
        let decoder = DSDStreamDecoder(dsdRate: Double(dsdRate))
        let rate = decoder.outputRate
        let dr = DRAnalyzer(channels: 2, sampleRate: rate)
        let loudness = LoudnessAnalyzer(channels: 2, sampleRate: rate)

        // Chunk sizes are whole multiples of the decoder's decimation so no
        // DSD bytes are dropped between calls.
        let bytesPerChunk = decoder.bytesPerOutputFrame * dsdChunkOutputFrames
        var left = [UInt8](repeating: 0, count: bytesPerChunk)
        var right = [UInt8](repeating: 0, count: bytesPerChunk)
        var outLeft = [Float](repeating: 0, count: dsdChunkOutputFrames)
        var outRight = [Float](repeating: 0, count: dsdChunkOutputFrames)
        var samples = [Double](repeating: 0, count: dsdChunkOutputFrames * 2)

        while true {
            if Task.isCancelled { throw CancellationError() }
            let bytesRead = source.readDSD(left: &left, right: &right, count: bytesPerChunk)
            guard bytesRead > 0 else { break }
            let frames = decoder.process(
                left: &left,
                right: &right,
                byteCount: bytesRead,
                outLeft: &outLeft,
                outRight: &outRight,
                maxFrames: dsdChunkOutputFrames
            )
            guard frames > 0 else { continue }
            for i in 0..<frames {
                samples[i * 2] = Double(outLeft[i])
                samples[i * 2 + 1] = Double(outRight[i])
            }
            feed(samples, frames: frames, dr: dr, loudness: loudness)
            reportProgress(source, duration, onProgress)
        }

        guard let drResult = dr.result() else { throw ScanError.tooShort }
        return Result(
            dr: drResult,
            loudnessLUFS: loudness.integratedLoudnessLUFS(),
            lra: loudness.loudnessRangeLU(),
            loudnessTimeline: loudness.momentaryTimeline(),
            drTimeline: drResult.blockDR
        )
    }

    // MARK: - Shared

    private static func feed(
        _ samples: [Double],
        frames: Int,
        dr: DRAnalyzer,
        loudness: LoudnessAnalyzer
    ) {
        dr.process(interleaved: samples, frames: frames)
        loudness.process(interleaved: samples, frames: frames)
    }

    private static func reportProgress(
        _ source: SampleSource,
        _ duration: Double,
        _ onProgress: ((Double) -> Void)?
    ) {
        guard let onProgress, duration > 0 else { return }
        onProgress(min(max(source.position / duration, 0), 1))
    }
}