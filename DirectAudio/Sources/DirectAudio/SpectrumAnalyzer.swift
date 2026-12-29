import Foundation

/// One published spectrum frame: magnitudes folded into log-spaced bands,
/// plus per-band peak hold. Magnitudes are normalised 0...1 on a dB scale
/// (-80 dB -> 0, 0 dBFS -> 1).
public struct SpectrumSnapshot: Sendable {
    public let magnitudes: [Float]
    public let peaks: [Float]
    public let bandCount: Int
    public let sampleRate: Double
    public let minFrequency: Double
    public let maxFrequency: Double
    /// True when the frame was decoded from a DoP/DSD stream; `sampleRate`
    /// is then the decoded PCM rate, not a native PCM stream rate.
    public let decodedFromDSD: Bool
    /// Underlying DSD rate when `decodedFromDSD`, else 0.
    public let dsdRate: Double
    /// Monotonic publish counter; increments once per analysed frame. The UI
    /// uses it to tell a fresh frame from a re-read of the same slot.
    public let generation: Int64
}

/// One published loudness frame: true-peak, short-window RMS and crest factor,
/// all in linear amplitude (1.0 = full scale) plus dB values derived in the UI.
/// Written by the render callback, read by the main thread via a slot array.
public struct LevelSnapshot: Sendable {
    /// Highest absolute sample seen across all channels since the last reset.
    public let truePeak: Float
    /// RMS of the most recent ~100 ms mono window, linear amplitude.
    public let rms: Float
    /// Peak / RMS of the current window; silence reports 0.
    public let crestFactor: Float
    public let sampleRate: Double
}

/// Read-only spectrum tap for the direct output path.
///
/// The render callback feeds it the exact samples the DAC is about to play;
/// it converts them to mono floats, runs a 2048-point FFT behind a Hann
/// window, folds the result into 128 log-spaced bands and publishes the frame
/// through a round-robin slot array. Everything on the audio-thread side is
/// preallocated: no locks, no heap allocation, no syscalls in `feed`. The UI
/// polls `snapshot()` from the main thread and copies the latest published
/// slot; a slot is only rewritten eight generations later, so the copy can
/// never race a write in practice. The snapshot carries the publish
/// generation so the UI can append history columns without duplicates.
///
/// DoP transport is decoded like the DAC decodes it: the 1-bit stream is
/// stripped of markers, low-passed and decimated to a PCM-rate buffer, so the
/// displayed spectrum matches what the DAC's own meter shows instead of the
/// raw noise-shaped bit stream.
public final class SpectrumAnalyzer: @unchecked Sendable {
    // MARK: - Tunables

    private static let bandCount = 128
    private static let fftSize = 2048
    private static let slotCount = 8
    private static let minFrequency = 20.0
    /// Analysed at most every ~12 ms regardless of callback size, so 768 kHz
    /// streams don't burn CPU on a 0.6 ms callback.
    private static let minAnalysisIntervalNs: UInt64 = 12_000_000
    /// Upper bound on render-callback frames the DoP tap buffers are sized
    /// for: 4x the largest buffer size `setBufferFrames` requests (2048 at
    /// DoP rates). `configure` preallocates to this bound so the callback
    /// never allocates; the lazy growth checks in `feedDoP` stay as a safety
    /// net for exotic device configurations.
    private static let maxTapFrames = 8192

    // MARK: - Audio-thread state (touched only by the render callback)

    private let fftN = SpectrumAnalyzer.fftSize
    private let bands = SpectrumAnalyzer.bandCount

    private var inputRing = [Float](repeating: 0, count: SpectrumAnalyzer.fftSize)
    private var writeIndex = 0
    private var framesSinceAnalysis = 0
    private var lastAnalysisNs: UInt64 = 0

    private var sampleRate: Double = 44_100
    private var channels = 2
    private var bytesPerFrame = 8
    private var sampleWidth = 4
    private var significantBits = 32
    private var alignedHigh = false
    /// True while the render callback carries DoP frames instead of PCM.
    private var isDoP = false

    // MARK: - DSD decode state (DoP mode only)

    /// Underlying DSD rate; the decoded PCM runs at `decoder.outputRate`.
    private var dsdRate: Double = 2_822_400
    /// The same DSD -> PCM filter the shared-mode SACD path uses (see
    /// `SACDPCMDecoder`): 256-tap windowed-sinc low-pass + decimation. Feeding
    /// the tapped DoP bytes through it is what makes the display match the
    /// DAC's decoded output instead of the raw 1-bit noise-shaped stream.
    private var dsdDecoder: DSDStreamDecoder?
    /// Reconstructed per-channel DSD bytes and the Float PCM the decoder
    /// writes into, plus a small pending buffer holding DSD bytes that don't
    /// yet fill a whole decimation frame. All preallocated so the render
    /// callback never allocates.
    private var dsdLeftBytes: [UInt8] = []
    private var dsdRightBytes: [UInt8] = []
    private var decodedL: [Float] = []
    private var decodedR: [Float] = []
    private var pendingL: [UInt8] = []
    private var pendingR: [UInt8] = []
    private var pendingCount = 0

    // Preallocated FFT scratch and tables.
    private let window = SpectrumAnalyzer.makeHannWindow(SpectrumAnalyzer.fftSize)
    private let twiddleRe: [Float]
    private let twiddleIm: [Float]
    private let bitReversed: [Int]
    private var re = [Float](repeating: 0, count: SpectrumAnalyzer.fftSize)
    private var im = [Float](repeating: 0, count: SpectrumAnalyzer.fftSize)

    /// Inclusive upper bin per band, recomputed on `configure`.
    private var bandHiBin = [Int](repeating: 0, count: SpectrumAnalyzer.bandCount)

    private var displayed = [Float](repeating: 0, count: SpectrumAnalyzer.bandCount)
    private var peaks = [Float](repeating: 0, count: SpectrumAnalyzer.bandCount)

    /// Stereo phase meter fed from the same decoded PCM as the spectrum tap
    /// (Lissajous trail + correlation). Owns its own preallocated state.
    private let phaseMeter = PhaseMeter()

    // MARK: - Published state (written by the callback, read by the UI)

    private var slotMagnitudes = [Float](
        repeating: 0,
        count: SpectrumAnalyzer.slotCount * SpectrumAnalyzer.bandCount
    )
    private var slotPeaks = [Float](
        repeating: 0,
        count: SpectrumAnalyzer.slotCount * SpectrumAnalyzer.bandCount
    )
    private var publishedGeneration: Int64 = 0

    // MARK: - DoP marker integrity (written by the callback, read by the UI)

    /// DoP words the tap has seen, and how many carried the wrong marker.
    /// The DAC decodes DSD from the payload and checks markers itself; a
    /// violation here means the bytes we handed the device were corrupted,
    /// so "100% markers verified" is proof the bit-perfect path really is.
    /// Atomic single-word stores; no locks on the audio thread.
    private var dopWordsCheckedRaw: Int64 = 0
    private var dopWordsViolatedRaw: Int64 = 0
    /// Phase counter for the 0x05/0xFA alternation, mirroring the device's
    /// expectation. The first frame after `configure` is phase 0.
    private var dopMarkerPhase = 0

    // MARK: - Live level metering (written by the callback, read by the UI)

    /// True-peak: highest absolute sample seen since the last reset. A plain
    /// Float written by the audio thread and read by the main thread; the
    /// worst-case torn read is one stale sample, harmless for a peak hold.
    private var truePeakRaw: Float = 0
    /// Running sum of squares over the current RMS window, plus the frame count
    /// so far. The window closes every `rmsWindowFrames` mono frames.
    private var rmsSumSquares: Float = 0
    private var rmsFrameCount = 0
    /// Peak absolute sample within the current RMS window, for crest factor.
    private var rmsWindowPeak: Float = 0
    /// Mono frames per RMS window (~100 ms at the decoded PCM rate). Recomputed
    /// on `configure`; the window length is what makes crest factor meaningful.
    private var rmsWindowFrames = 4_410
    /// Published level state, written by the callback at the end of each RMS
    /// window and read by the UI on the main thread.
    private var publishedTruePeak: Float = 0
    private var publishedRMS: Float = 0
    private var publishedCrest: Float = 0

    public init() {
        let n = SpectrumAnalyzer.fftSize
        var reTable = [Float](repeating: 0, count: n / 2)
        var imTable = [Float](repeating: 0, count: n / 2)
        for k in 0..<n / 2 {
            let angle = -2 * Float.pi * Float(k) / Float(n)
            reTable[k] = cos(angle)
            imTable[k] = sin(angle)
        }
        twiddleRe = reTable
        twiddleIm = imTable
        var bits = [Int](repeating: 0, count: n)
        let logN = Int(log2(Float(n)))
        for i in 0..<n {
            var reversed = 0
            for b in 0..<logN {
                reversed = (reversed << 1) | ((i >> b) & 1)
            }
            bits[i] = reversed
        }
        bitReversed = bits
    }

    // MARK: - Configuration

    /// Reconfigures for a new stream. Called before the render callback runs,
    /// so it may touch the audio-thread state freely.
    ///
    /// In `dop` mode the device format carries DoP markers around the raw DSD
    /// bits; `dsdRate` is the underlying DSD frequency. The tapped DoP bytes
    /// are decoded to PCM with `DSDStreamDecoder` (the same filter the
    /// shared-mode SACD path uses) and the bands are computed against the
    /// decoded PCM rate. In PCM mode the carrier carries plain little-endian
    /// samples.
    public func configure(
        sampleRate: Double,
        channels: Int,
        bytesPerFrame: Int,
        bitsPerChannel: Int,
        alignedHigh: Bool,
        dop: Bool = false,
        dsdRate: Double? = nil
    ) {
        self.channels = max(channels, 1)
        self.bytesPerFrame = max(bytesPerFrame, self.channels)
        self.sampleWidth = max(self.bytesPerFrame / self.channels, 1)
        self.alignedHigh = alignedHigh
        if dop {
            self.isDoP = true
            // renderDoP always packs with containerShift(significantBits: 24),
            // so the DoP carrier's DSD bits sit 8 bits up regardless of what
            // the device reports for mBitsPerChannel. Pin the unshift to 8 so
            // the demod can't drift if a DAC advertises 32-bit.
            self.significantBits = 24
            // The carrier runs at 1/16 the DSD rate (16 DSD bits per channel
            // per DoP frame). Decode DSD -> PCM with the shared-mode filter.
            let rate = max(dsdRate ?? sampleRate * 16, 1)
            self.dsdRate = rate
            let decoder = DSDStreamDecoder(dsdRate: rate)
            self.dsdDecoder = decoder
            self.sampleRate = decoder.outputRate
            self.pendingCount = 0
            // Preallocate every DoP tap buffer to the maxTapFrames bound
            // before the callback can run: the demod scratch, the pending
            // decimation buffer (a leftover frame plus one callback's worth
            // of DSD bytes), and the decoded PCM output. Without this, the
            // first - and any oversize - callback allocated inside the
            // render thread.
            let tapBytes = SpectrumAnalyzer.maxTapFrames * 2
            let dec = decoder.bytesPerOutputFrame
            dsdLeftBytes = [UInt8](repeating: DSDStreamDecoder.silenceByte, count: tapBytes)
            dsdRightBytes = [UInt8](repeating: DSDStreamDecoder.silenceByte, count: tapBytes)
            pendingL = [UInt8](repeating: DSDStreamDecoder.silenceByte, count: dec + tapBytes)
            pendingR = [UInt8](repeating: DSDStreamDecoder.silenceByte, count: dec + tapBytes)
            let decodedFrames = tapBytes / dec + 2
            decodedL = [Float](repeating: 0, count: decodedFrames)
            decodedR = [Float](repeating: 0, count: decodedFrames)
        } else {
            self.isDoP = false
            self.dsdDecoder = nil
            self.significantBits = min(max(bitsPerChannel, 8), 32)
            self.sampleRate = max(sampleRate, 1)
        }
        phaseMeter.configure(sampleRate: self.sampleRate, channels: channels)
        writeIndex = 0
        framesSinceAnalysis = 0
        lastAnalysisNs = 0
        dopMarkerPhase = 0
        truePeakRaw = 0
        rmsSumSquares = 0
        rmsFrameCount = 0
        rmsWindowPeak = 0
        publishedTruePeak = 0
        publishedRMS = 0
        publishedCrest = 0
        // ~100 ms RMS window at the (possibly decoded) PCM rate. In DoP mode
        // `sampleRate` is the carrier rate, while `self.sampleRate` is the
        // decoder's output rate used by `meter`.
        rmsWindowFrames = max(Int((self.sampleRate * 0.1).rounded()), 1)
        for i in 0..<inputRing.count { inputRing[i] = 0 }
        for i in 0..<bands { displayed[i] = 0; peaks[i] = 0 }
        computeBandBins()
        withUnsafeMutablePointer(to: &publishedGeneration) { Atomic.store(0, to: $0) }
    }

    private func computeBandBins() {
        let n = fftN
        let binHz = sampleRate / Double(n)
        guard binHz > 0 else { return }
        let minF = SpectrumAnalyzer.minFrequency
        let maxF = sampleRate / 2
        let ratio = pow(maxF / minF, 1 / Double(bands))
        // Contiguous, monotonically advancing bin ranges: each band covers
        // [previous hi + 1, this band's upper edge], clamped to the usable
        // bins. At very high rates the top bands collapse onto the last bin
        // instead of going empty.
        var cursor = 0
        let lastBin = n / 2 - 1
        for band in 0..<bands {
            let hi = minF * pow(ratio, Double(band + 1))
            var hiBin = min(lastBin, max(cursor, Int((hi / binHz).rounded(.up))))
            if hiBin > lastBin { hiBin = lastBin }
            bandHiBin[band] = hiBin
            cursor = hiBin + 1
            if cursor > lastBin {
                // Remaining bands share the final bin.
                for rest in (band + 1)..<bands {
                    bandHiBin[rest] = lastBin
                }
                break
            }
        }
    }

    // MARK: - Audio-thread ingestion

    /// Feeds the samples the DAC is about to play. `data` is little-endian
    /// PCM in the device format given to `configure`, or interleaved DoP
    /// words when configured for DoP (marker byte plus 16 DSD bits per
    /// channel). Allocation- and lock-free.
    public func feed(_ data: UnsafeMutableRawPointer, byteCount: Int) {
        let frames = byteCount / bytesPerFrame
        guard frames > 0 else { return }
        if isDoP {
            feedDoP(data, frames: frames)
        } else {
            guard significantBits >= 16 else { return }
            feedPCM(data, frames: frames)
        }
        maybeAnalyze()
    }

    private func maybeAnalyze() {
        let threshold = fftN / 2
        guard framesSinceAnalysis >= threshold else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let last = lastAnalysisNs
        if last != 0, now &- last < SpectrumAnalyzer.minAnalysisIntervalNs { return }
        lastAnalysisNs = now
        framesSinceAnalysis = 0
        analyze()
    }

    private func feedPCM(_ data: UnsafeMutableRawPointer, frames: Int) {
        let base = data.bindMemory(to: UInt8.self, capacity: frames * bytesPerFrame)
        let stereo = channels >= 2
        for frame in 0..<frames {
            var sum: Float = 0
            var left: Float = 0
            var right: Float = 0
            let frameBase = frame * bytesPerFrame
            for channel in 0..<channels {
                let value = sample(at: base, offset: frameBase + channel * sampleWidth)
                sum += value
                if channel == 0 {
                    left = value
                } else if channel == 1 {
                    right = value
                }
            }
            push(sum / Float(channels))
            if stereo {
                phaseMeter.pushStereo(left: left, right: right)
            }
        }
    }

    /// DoP frames: `renderDoP` writes interleaved 32-bit words, one per
    /// channel (L then R), built as `((marker << 16) | byte0 << 8 | byte1)
    /// << shift`. The 0x05/0xFA marker occupies the top byte; the low 16 bits
    /// of each word are that channel's two raw DSD bytes.
    ///
    /// A raw 1-bit stream is just a noise-shaped wall, so this reconstructs
    /// the per-channel DSD byte stream and runs it through `DSDStreamDecoder`
    /// — the same 256-tap low-pass + decimation the shared-mode SACD path
    /// uses — feeding the decoded PCM to the FFT. The display therefore
    /// matches the DAC's decoded output. Allocation-free after warm-up.
    private func feedDoP(_ data: UnsafeMutableRawPointer, frames: Int) {
        guard let decoder = dsdDecoder else { return }
        // Two container layouts reach the tap: the 32-bit one (8 bytes per
        // stereo frame, one UInt32 per channel, left-justified by
        // containerShift) and the true 24-bit packed one (6 bytes per frame,
        // low byte first, no shift). Extraction stays allocation-free.
        let byteCount = frames * 2
        if dsdLeftBytes.count < byteCount {
            dsdLeftBytes = [UInt8](repeating: DSDStreamDecoder.silenceByte, count: byteCount)
            dsdRightBytes = [UInt8](repeating: DSDStreamDecoder.silenceByte, count: byteCount)
        }
        var checked: Int64 = 0
        var violated: Int64 = 0
        if bytesPerFrame == 8 {
            let base = data.bindMemory(to: UInt32.self, capacity: frames * 2)
            // Mirror containerShift(significantBits: 24) in Output.renderDoP: a
            // 32-bit-per-channel container left-justifies the DoP word, so the
            // payload sits above the low bits and must be shifted back down.
            // This is NOT gated on alignedHigh - packed 32-bit DACs shift too,
            // and reading the payload from the wrong bits decodes to noise.
            let unshift = sampleWidth >= 4 && significantBits < 32 ? UInt32(32 - significantBits) : 0
            let markerShift = 16 + unshift
            for frame in 0..<frames {
                let leftWord = base[frame * 2]
                let rightWord = base[frame * 2 + 1]
                let expectedMarker: UInt32 = (dopMarkerPhase & 1) == 0 ? 0x05 : 0xFA
                dopMarkerPhase = (dopMarkerPhase &+ 1) & 0x7FFF_FFFF
                if (leftWord >> markerShift) != expectedMarker { violated += 1 }
                if (rightWord >> markerShift) != expectedMarker { violated += 1 }
                checked += 2
                let leftPayload = leftWord >> unshift
                let rightPayload = rightWord >> unshift
                dsdLeftBytes[frame * 2] = UInt8((leftPayload >> 8) & 0xFF)
                dsdLeftBytes[frame * 2 + 1] = UInt8(leftPayload & 0xFF)
                dsdRightBytes[frame * 2] = UInt8((rightPayload >> 8) & 0xFF)
                dsdRightBytes[frame * 2 + 1] = UInt8(rightPayload & 0xFF)
            }
        } else if bytesPerFrame == 6 {
            // 24-bit container: words are (marker << 16 | b0 << 8 | b1)
            // stored little-endian, low byte first. Payload stays unshifted.
            let base = data.bindMemory(to: UInt8.self, capacity: frames * 6)
            for frame in 0..<frames {
                let o = frame * 6
                // Include the marker byte (o+2 / o+5) so the check below sees
                // the full 24-bit word. Payload extraction reads only the low
                // 16 bits, which are unaffected by this change.
                let lw = UInt32(base[o + 2]) << 16 | UInt32(base[o + 1]) << 8 | UInt32(base[o])
                let rw = UInt32(base[o + 5]) << 16 | UInt32(base[o + 4]) << 8 | UInt32(base[o + 3])
                let expectedMarker: UInt32 = (dopMarkerPhase & 1) == 0 ? 0x05 : 0xFA
                dopMarkerPhase = (dopMarkerPhase &+ 1) & 0x7FFF_FFFF
                if (lw >> 16) != expectedMarker { violated += 1 }
                if (rw >> 16) != expectedMarker { violated += 1 }
                checked += 2
                dsdLeftBytes[frame * 2] = UInt8((lw >> 8) & 0xFF)
                dsdLeftBytes[frame * 2 + 1] = UInt8(lw & 0xFF)
                dsdRightBytes[frame * 2] = UInt8((rw >> 8) & 0xFF)
                dsdRightBytes[frame * 2 + 1] = UInt8(rw & 0xFF)
            }
        } else {
            return
        }
        withUnsafeMutablePointer(to: &dopWordsCheckedRaw) { p in
            Atomic.store(Atomic.load(p) + checked, to: p)
        }
        if violated > 0 {
            withUnsafeMutablePointer(to: &dopWordsViolatedRaw) { p in
                Atomic.store(Atomic.load(p) + violated, to: p)
            }
        }

        // Append to the pending buffer, keeping it aligned to whole
        // decimation frames so the FIR decimation never drifts.
        let needed = pendingCount + byteCount
        if pendingL.count < needed {
            var grownL = [UInt8](repeating: DSDStreamDecoder.silenceByte, count: max(needed, pendingL.count * 2))
            var grownR = [UInt8](repeating: DSDStreamDecoder.silenceByte, count: max(needed, pendingR.count * 2))
            for i in 0..<pendingCount {
                grownL[i] = pendingL[i]
                grownR[i] = pendingR[i]
            }
            pendingL = grownL
            pendingR = grownR
        }
        for i in 0..<byteCount {
            pendingL[pendingCount + i] = dsdLeftBytes[i]
            pendingR[pendingCount + i] = dsdRightBytes[i]
        }
        pendingCount += byteCount

        let dec = decoder.bytesPerOutputFrame
        let usable = pendingCount - (pendingCount % dec)
        guard usable > 0 else { return }
        let outFrames = usable / dec
        if decodedL.count < outFrames {
            decodedL = [Float](repeating: 0, count: outFrames)
            decodedR = [Float](repeating: 0, count: outFrames)
        }

        pendingL.withUnsafeMutableBufferPointer { pL in
            pendingR.withUnsafeMutableBufferPointer { pR in
                decodedL.withUnsafeMutableBufferPointer { dL in
                    decodedR.withUnsafeMutableBufferPointer { dR in
                        let produced = decoder.process(
                            left: pL.baseAddress!,
                            right: pR.baseAddress!,
                            byteCount: usable,
                            outLeft: dL.baseAddress!,
                            outRight: dR.baseAddress!,
                            maxFrames: outFrames
                        )
                        for i in 0..<produced {
                            push((dL[i] + dR[i]) * Float(0.5))
                            phaseMeter.pushStereo(left: dL[i], right: dR[i])
                        }
                        // Slide the unprocessed remainder to the front.
                        let leftover = pendingCount - usable
                        for i in 0..<leftover {
                            pL[i] = pL[usable + i]
                            pR[i] = pR[usable + i]
                        }
                        pendingCount = leftover
                    }
                }
            }
        }
    }

    @inline(__always)
    private func push(_ value: Float) {
        inputRing[writeIndex % fftN] = value
        writeIndex += 1
        framesSinceAnalysis += 1
        meter(value)
    }

    /// Live level metering: true-peak hold plus a rolling ~100 ms RMS window
    /// with crest factor. Called once per mono frame from `push`, so it sees
    /// the same decoded PCM whether the source is PCM or DoP. All state is
    /// preallocated scalar Floats - no allocation, no locks on the audio thread.
    @inline(__always)
    private func meter(_ value: Float) {
        let magnitude = value < 0 ? -value : value

        // True-peak hold across the whole session.
        if magnitude > truePeakRaw { truePeakRaw = magnitude }

        // Accumulate the current RMS window.
        rmsSumSquares += value * value
        if magnitude > rmsWindowPeak { rmsWindowPeak = magnitude }
        rmsFrameCount += 1

        // Close the window: publish RMS and crest, then reset the accumulator.
        if rmsFrameCount >= rmsWindowFrames {
            let meanSquare = rmsSumSquares / Float(rmsFrameCount)
            let rms = meanSquare.squareRoot()
            publishedRMS = rms
            // Crest factor is peak-to-RMS; silence (rms ~ 0) reports 0 rather
            // than infinity so the UI can show a dash.
            publishedCrest = rms > 1e-6 ? rmsWindowPeak / rms : 0
            publishedTruePeak = truePeakRaw
            rmsSumSquares = 0
            rmsFrameCount = 0
            rmsWindowPeak = 0
        }
    }

    @inline(__always)
    private func sample(at base: UnsafePointer<UInt8>, offset: Int) -> Float {
        var raw: UInt32 = 0
        for byte in 0..<min(sampleWidth, 4) {
            raw |= UInt32(base[offset + byte]) << (8 * byte)
        }
        switch (significantBits, sampleWidth, alignedHigh) {
        case (32, 4, _):
            return Float(Int32(bitPattern: raw)) / Float(Int32.max)
        case (24, 4, true):
            // 24 bits high-aligned in a 32-bit slot: arithmetic-shift the sign
            // down from bit 31 to recover a signed [-2^23, 2^23) value.
            return Float(Int32(bitPattern: raw) >> 8) / Float(1 << 23)
        case (24, 4, false):
            // 24 bits low-aligned in a 32-bit slot: move bit 23 to the sign
            // position, reinterpret, then shift back down.
            let value = Int32(bitPattern: (raw & 0x00FF_FFFF) << 8) >> 8
            return Float(value) / Float(1 << 23)
        case (24, 3, _):
            // Packed 24-bit: low 24 bits, sign-extend through the 32-bit shift.
            let value = Int32(bitPattern: raw << 8) >> 8
            return Float(value) / Float(1 << 23)
        default:
            // Unknown container: treat the low 16 bits as signed PCM so the
            // display still moves instead of showing a flat line.
            let value = Int32(bitPattern: (raw & 0xFFFF) << 16) >> 16
            return Float(value) / Float(1 << 15)
        }
    }

    private func analyze() {
        let n = fftN
        // Gather the newest n frames into the windowed FFT input.
        var start = writeIndex - n
        if start < 0 { start = 0 }
        for i in 0..<n {
            let value = inputRing[(start + i) % n]
            re[i] = value * window[i]
            im[i] = 0
        }
        runFFT()

        // Magnitudes -> bands -> normalised display values. Every band decays
        // each frame, then bands covering a bin are raised to the frame max.
        let scale = 4.0 / Float(n) // Hann coherent gain 0.5, single-sided.
        for band in 0..<bands {
            displayed[band] *= 0.82
        }
        var cursorBand = 0
        for bin in 1..<(n / 2) {
            let mag = sqrt(re[bin] * re[bin] + im[bin] * im[bin]) * scale
            let db = 20 * log10(max(mag, 1e-6))
            let normalised = min(max((db + 80) / 80, 0), 1)
            while cursorBand < bands, bandHiBin[cursorBand] < bin {
                cursorBand += 1
            }
            guard cursorBand < bands else { break }
            displayed[cursorBand] = max(displayed[cursorBand], normalised)
        }
        for band in 0..<bands {
            peaks[band] = max(peaks[band] * 0.985, displayed[band])
        }
        publish()
    }

    private func publish() {
        var generation: Int64 = 0
        withUnsafeMutablePointer(to: &publishedGeneration) { generation = Atomic.load($0) }
        let next = generation &+ 1
        let slot = Int(next % Int64(SpectrumAnalyzer.slotCount))
        let base = slot * bands
        for band in 0..<bands {
            slotMagnitudes[base + band] = displayed[band]
            slotPeaks[base + band] = peaks[band]
        }
        withUnsafeMutablePointer(to: &publishedGeneration) { Atomic.store(next, to: $0) }
    }

    // MARK: - Reader side

    /// Copies the newest published frame, or nil if nothing has been analysed
    /// yet (stopped, or paused before any audio).
    public func snapshot() -> SpectrumSnapshot? {
        var generation: Int64 = 0
        withUnsafeMutablePointer(to: &publishedGeneration) { generation = Atomic.load($0) }
        guard generation > 0 else { return nil }
        let slot = Int(generation % Int64(SpectrumAnalyzer.slotCount))
        let base = slot * bands
        var magnitudes = [Float](repeating: 0, count: bands)
        var peakValues = [Float](repeating: 0, count: bands)
        for band in 0..<bands {
            magnitudes[band] = slotMagnitudes[base + band]
            peakValues[band] = slotPeaks[base + band]
        }
        return SpectrumSnapshot(
            magnitudes: magnitudes,
            peaks: peakValues,
            bandCount: bands,
            sampleRate: sampleRate,
            minFrequency: SpectrumAnalyzer.minFrequency,
            maxFrequency: sampleRate / 2,
            decodedFromDSD: isDoP,
            dsdRate: isDoP ? dsdRate : 0,
            generation: generation
        )
    }

    /// DoP words checked and marker violations counted since the last reset.
    /// `(nil, nil)` in PCM mode or before any DoP audio flowed.
    public func dopMarkerIntegrity() -> (checked: Int64, violated: Int64)? {
        guard isDoP else { return nil }
        var checked: Int64 = 0
        var violated: Int64 = 0
        withUnsafeMutablePointer(to: &dopWordsCheckedRaw) { checked = Atomic.load($0) }
        withUnsafeMutablePointer(to: &dopWordsViolatedRaw) { violated = Atomic.load($0) }
        guard checked > 0 else { return nil }
        return (checked, violated)
    }

    /// Latest stereo phase frame (Lissajous trail + correlation meter). Nil
    /// before the stream is configured. Direct mode only.
    public func phaseSnapshot() -> PhaseSnapshot? {
        phaseMeter.snapshot()
    }

    /// Latest live level frame: true-peak, ~100 ms RMS and crest factor. Nil
    /// before any audio has flowed (stopped, or paused at the top).
    public func levelSnapshot() -> LevelSnapshot? {
        guard writeIndex > 0 else { return nil }
        return LevelSnapshot(
            truePeak: truePeakRaw,
            rms: publishedRMS,
            crestFactor: publishedCrest,
            sampleRate: sampleRate
        )
    }

    /// Clears the marker-integrity counters. Called from `reset` and from the
    /// output's per-track `resetIntegrityCounters`, so the readout always
    /// covers the current track.
    func resetMarkerCounters() {
        withUnsafeMutablePointer(to: &dopWordsCheckedRaw) { Atomic.store(0, to: $0) }
        withUnsafeMutablePointer(to: &dopWordsViolatedRaw) { Atomic.store(0, to: $0) }
    }

    /// Clears all state. Called when playback stops so a closed analyzer
    /// window doesn't keep showing a frozen spectrum.
    public func reset() {
        writeIndex = 0
        framesSinceAnalysis = 0
        lastAnalysisNs = 0
        pendingCount = 0
        dopMarkerPhase = 0
        resetMarkerCounters()
        resetLevelMeter()
        phaseMeter.reset()
        dsdDecoder?.reset()
        for i in 0..<inputRing.count { inputRing[i] = 0 }
        for i in 0..<bands { displayed[i] = 0; peaks[i] = 0 }
        withUnsafeMutablePointer(to: &publishedGeneration) { Atomic.store(0, to: $0) }
    }

    /// Clears the live level meter. Called from `reset` and from the output's
    /// per-track `resetIntegrityCounters`, so peak/RMS/crest always cover the
    /// current track.
    func resetLevelMeter() {
        truePeakRaw = 0
        rmsSumSquares = 0
        rmsFrameCount = 0
        rmsWindowPeak = 0
        publishedTruePeak = 0
        publishedRMS = 0
        publishedCrest = 0
    }

    // MARK: - FFT

    private static func makeHannWindow(_ n: Int) -> [Float] {
        var values = [Float](repeating: 0, count: n)
        let divisor = Float(n - 1)
        for i in 0..<n {
            values[i] = 0.5 * (1 - cos(2 * Float.pi * Float(i) / divisor))
        }
        return values
    }

    /// In-place iterative radix-2 Cooley-Tukey. `re`/`im` must be length n
    /// (power of two) and hold the windowed input.
    private func runFFT() {
        let n = fftN
        for i in 0..<n {
            let j = bitReversed[i]
            if i < j {
                re.swapAt(i, j)
                im.swapAt(i, j)
            }
        }
        var size = 2
        while size <= n {
            let half = size / 2
            let step = n / size
            var start = 0
            while start < n {
                var k = 0
                var i = start
                while i < start + half {
                    let aRe = re[i]
                    let aIm = im[i]
                    let bRe = re[i + half] * twiddleRe[k] - im[i + half] * twiddleIm[k]
                    let bIm = re[i + half] * twiddleIm[k] + im[i + half] * twiddleRe[k]
                    re[i] = aRe + bRe
                    im[i] = aIm + bIm
                    re[i + half] = aRe - bRe
                    im[i + half] = aIm - bIm
                    i += 1
                    k += step
                }
                start += size
            }
            size <<= 1
        }
    }
}
