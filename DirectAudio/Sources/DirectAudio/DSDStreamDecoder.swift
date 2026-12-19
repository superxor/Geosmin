import Foundation

/// Streaming DSD -> PCM decoder for the spectrum tap.
///
/// Same DSP as `SACDPCMDecoder` (the shared-mode SACD path): a 256-tap
/// Blackman-Harris windowed-sinc low-pass FIR with power-of-two decimation,
/// evaluated through a per-byte lookup table. The only difference is the
/// source — `SACDPCMDecoder` pulls bytes from a file handle, while this takes
/// DSD bytes injected by the caller (the direct-mode render callback taps the
/// DoP carrier and hands over the raw DSD bytes it carries).
///
/// The filter is what makes a DSD spectrum readable: a raw 1-bit stream is a
/// noise-shaped wall, so it must be low-passed and decimated to PCM before an
/// FFT, exactly like the DAC's own reconstruction filter does.
///
/// All state is preallocated; `process` is allocation-free after the first
/// call that grows the staging buffers, so it is safe on the audio thread.
/// Only the render callback touches it.
public final class DSDStreamDecoder {
    /// FIR history window, in DSD bytes (256 taps = 32 bytes).
    private static let filterBytes = 32
    private static let filterTaps = filterBytes * 8
    static let silenceByte: UInt8 = 0x69 // 01101001: zero DC offset

    /// DSD sample rate this decoder was configured for.
    private let dsdRate: Double
    /// DSD bytes consumed per output PCM frame per channel.
    private let decimationBytes: Int
    /// DSD bytes per output PCM frame per channel, for caller input alignment.
    public var bytesPerOutputFrame: Int { decimationBytes }
    /// Output PCM rate (DSD rate / (decimationBytes * 8)).
    public let outputRate: Double

    /// Flat lookup table `[byteIndex * 256 + byteValue]`.
    private let firTable: [Float]

    private var carryLeft = [UInt8](repeating: DSDStreamDecoder.silenceByte, count: DSDStreamDecoder.filterBytes)
    private var carryRight = [UInt8](repeating: DSDStreamDecoder.silenceByte, count: DSDStreamDecoder.filterBytes)
    private var stageLeft: [UInt8] = []
    private var stageRight: [UInt8] = []
    /// Unprocessed input held back from the previous call: the
    /// `byteCount % decimationBytes` remainder, or bytes past `maxFrames`.
    /// Kept so an unaligned or short read is not silently dropped and the
    /// FIR window stays continuous on the next call.
    private var pendingLeft: [UInt8] = []
    private var pendingRight: [UInt8] = []
    private var pendingCount = 0

    public init(dsdRate: Double, targetOutputRate: Double = 88_200) {
        self.dsdRate = max(dsdRate, 1)
        // Decimate by a power of two so the output lands at targetOutputRate.
        var decBytes = max(1, Int((self.dsdRate / (targetOutputRate * 8)).rounded()))
        // Round to a power of two for clean bit alignment.
        var pow2 = 1
        while pow2 * 2 <= decBytes { pow2 *= 2 }
        decBytes = max(pow2, 1)
        self.decimationBytes = decBytes
        self.outputRate = self.dsdRate / (Double(decBytes) * 8)
        self.firTable = DSDStreamDecoder.buildFIRTable(dsdRate: self.dsdRate)
    }

    deinit {}

    /// Builds the 256-tap Blackman-Harris windowed-sinc low-pass table for a
    /// given DSD rate, identical in construction to `SACDPCMDecoder.firTable`
    /// but with the cutoff normalised against this stream's rate.
    private static func buildFIRTable(dsdRate: Double) -> [Float] {
        let cutoffHz = 26_000.0
        let normalizedCutoff = cutoffHz / dsdRate
        let center = Double(filterTaps - 1) / 2.0
        let denom = Double(filterTaps - 1)

        var taps = [Double](repeating: 0, count: filterTaps)
        var sum = 0.0
        for k in 0..<filterTaps {
            let x = Double(k) - center
            let sinc = x == 0 ? 2.0 * normalizedCutoff
                : sin(2.0 * .pi * normalizedCutoff * x) / (.pi * x)
            let phase = 2.0 * .pi * Double(k) / denom
            let window = 0.35875 - 0.48829 * cos(phase)
                + 0.14128 * cos(2.0 * phase) - 0.01168 * cos(3.0 * phase)
            taps[k] = sinc * window
            sum += taps[k]
        }
        if sum != 0 {
            for k in 0..<filterTaps { taps[k] /= sum }
        }

        var table = [Float](repeating: 0, count: filterBytes * 256)
        for byteIdx in 0..<filterBytes {
            let tapBase = byteIdx * 8
            let tableBase = byteIdx * 256
            for byteVal in 0..<256 {
                var acc = 0.0
                for bit in 0..<8 {
                    let isOne = ((byteVal >> (7 - bit)) & 1) != 0
                    acc += taps[tapBase + bit] * (isOne ? 1.0 : -1.0)
                }
                table[tableBase + byteVal] = Float(acc)
            }
        }
        return table
    }

    /// Resets the filter history to silence. Call on stop/seek.
    public func reset() {
        for i in 0..<DSDStreamDecoder.filterBytes {
            carryLeft[i] = DSDStreamDecoder.silenceByte
            carryRight[i] = DSDStreamDecoder.silenceByte
        }
        pendingCount = 0
    }

    /// Filters `byteCount` DSD bytes per channel into up to `maxFrames` stereo
    /// Float32 PCM frames at `outputRate`. Returns the frames produced.
    ///
    /// Mirrors `SACDPCMDecoder.readPCM`: a 32-byte sliding carry keeps the FIR
    /// window continuous across calls, and each output frame sums 256 taps via
    /// the lookup table. Allocation-free once the staging buffers are sized.
    public func process(
        left: UnsafeMutablePointer<UInt8>,
        right: UnsafeMutablePointer<UInt8>,
        byteCount: Int,
        outLeft: UnsafeMutablePointer<Float>,
        outRight: UnsafeMutablePointer<Float>,
        maxFrames: Int
    ) -> Int {
        guard maxFrames > 0, byteCount > 0 else { return 0 }
        let fb = DSDStreamDecoder.filterBytes

        // Merge any leftover from the previous call with the new bytes.
        let totalIn = pendingCount + byteCount
        if pendingLeft.count < totalIn {
            var grownL = [UInt8](repeating: DSDStreamDecoder.silenceByte, count: totalIn)
            var grownR = [UInt8](repeating: DSDStreamDecoder.silenceByte, count: totalIn)
            for i in 0..<pendingCount {
                grownL[i] = pendingLeft[i]
                grownR[i] = pendingRight[i]
            }
            pendingLeft = grownL
            pendingRight = grownR
        }
        for i in 0..<byteCount {
            pendingLeft[pendingCount + i] = left[i]
            pendingRight[pendingCount + i] = right[i]
        }

        // Each output frame consumes decimationBytes new bytes; the FIR
        // window (fb bytes) trails behind. Clamp to maxFrames so the caller
        // never has to pre-align, and keep the rest for the next call.
        let frames = min(totalIn / decimationBytes, maxFrames)
        guard frames > 0 else {
            pendingCount = totalIn
            return 0
        }
        let consumed = frames * decimationBytes
        let needed = fb + consumed
        if stageLeft.count < needed {
            stageLeft = [UInt8](repeating: DSDStreamDecoder.silenceByte, count: needed)
            stageRight = [UInt8](repeating: DSDStreamDecoder.silenceByte, count: needed)
        }

        // Slide the history into the front, then append the consumed bytes.
        for i in 0..<fb {
            stageLeft[i] = carryLeft[i]
            stageRight[i] = carryRight[i]
        }
        for i in 0..<consumed {
            stageLeft[fb + i] = pendingLeft[i]
            stageRight[fb + i] = pendingRight[i]
        }

        firTable.withUnsafeBufferPointer { lutBuf in
            stageLeft.withUnsafeBufferPointer { lBuf in
                stageRight.withUnsafeBufferPointer { rBuf in
                    let lut = lutBuf.baseAddress!
                    let srcL = lBuf.baseAddress!
                    let srcR = rBuf.baseAddress!
                    for frame in 0..<frames {
                        let base = frame * decimationBytes
                        var accL: Float = 0
                        var accR: Float = 0
                        for b in 0..<fb {
                            accL += lut[b * 256 + Int(srcL[base + b])]
                            accR += lut[b * 256 + Int(srcR[base + b])]
                        }
                        outLeft[frame] = accL
                        outRight[frame] = accR
                    }
                }
            }
        }

        // The last fb bytes of the consumed region become the next carry.
        let consumedEnd = fb + frames * decimationBytes
        for i in 0..<fb {
            let src = consumedEnd - fb + i
            carryLeft[i] = src >= 0 && src < stageLeft.count ? stageLeft[src] : DSDStreamDecoder.silenceByte
            carryRight[i] = src >= 0 && src < stageRight.count ? stageRight[src] : DSDStreamDecoder.silenceByte
        }
        // Slide any unprocessed input (remainder or maxFrames excess) to the
        // front so the next call continues exactly where this one stopped.
        let leftover = totalIn - consumed
        for i in 0..<leftover {
            pendingLeft[i] = pendingLeft[consumed + i]
            pendingRight[i] = pendingRight[consumed + i]
        }
        pendingCount = leftover
        return frames
    }
}
