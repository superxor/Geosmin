import CSACD
import Foundation

/// Real-time DSD64 (2.8224 MHz) → 88.2 kHz Float32 PCM decoder for SACD ISO tracks.
///
/// Uses a 256-tap Blackman-Harris windowed-sinc low-pass FIR filter (32:1 decimation,
/// 4 DSD bytes per output PCM frame) precomputed into a 32 KB byte lookup table so
/// normal (non-Direct) playback streams directly from `.iso` files with instant seek
/// and zero temporary disk files.
public final class SACDPCMDecoder {
    public static let dsdSampleRate: Double = 2_822_400
    public static let outputSampleRate: Double = 88_200

    private static let decimationBytes = 4 // 32 DSD bits = 4 bytes per 88.2 kHz PCM frame
    private static let filterBytes = 32    // 256 taps = 32 DSD bytes
    private static let filterTaps = filterBytes * 8
    private static let dsdSilenceByte: UInt8 = 0x69 // 01101001: zero DC offset

    /// Flat lookup table `[byteIndex * 256 + byteValue]` (32 * 256 floats = 32 KB).
    private static let firTable: [Float] = {
        let cutoffHz = 26_000.0
        let normalizedCutoff = cutoffHz / dsdSampleRate
        let center = Double(filterTaps - 1) / 2.0
        let denom = Double(filterTaps - 1)

        var taps = [Double](repeating: 0, count: filterTaps)
        var sum = 0.0
        for k in 0..<filterTaps {
            let x = Double(k) - center
            let sinc = x == 0
                ? 2.0 * normalizedCutoff
                : sin(2.0 * .pi * normalizedCutoff * x) / (.pi * x)
            // 4-term Blackman-Harris window (sidelobe peak -92 dB)
            let phase = 2.0 * .pi * Double(k) / denom
            let window = 0.35875
                - 0.48829 * cos(phase)
                + 0.14128 * cos(2.0 * phase)
                - 0.01168 * cos(3.0 * phase)
            let h = sinc * window
            taps[k] = h
            sum += h
        }
        if sum != 0 {
            for k in 0..<filterTaps {
                taps[k] /= sum
            }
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
    }()

    public let duration: Double
    public var position: Double { csacd_get_position(reader) }
    /// Number of underlying SACD read failures since this decoder was opened.
    /// A zero return from `readPCM` is clean EOF unless this count is nonzero.
    public private(set) var readErrorCount: Int64 = 0

    private let reader: OpaquePointer
    private var carryLeft = [UInt8](repeating: SACDPCMDecoder.dsdSilenceByte, count: SACDPCMDecoder.filterBytes)
    private var carryRight = [UInt8](repeating: SACDPCMDecoder.dsdSilenceByte, count: SACDPCMDecoder.filterBytes)
    private var stageLeft: [UInt8] = []
    private var stageRight: [UInt8] = []

    public init(url: URL, trackNumber: Int) throws {
        var err = [CChar](repeating: 0, count: 256)
        guard let handle = url.path.withCString({ csacd_open_track($0, Int32(trackNumber), &err, err.count) }) else {
            let msg = String(cString: err)
            throw DirectFailure(message: msg.isEmpty ? "Couldn't open SACD ISO track \(trackNumber)" : msg)
        }
        reader = handle
        duration = csacd_get_duration(handle)
    }

    deinit {
        csacd_close(reader)
    }

    public func seek(to seconds: Double) -> Bool {
        let ok = csacd_seek(reader, seconds) == 0
        if ok {
            resetFilterState()
        }
        return ok
    }

    private func resetFilterState() {
        for i in 0..<Self.filterBytes {
            carryLeft[i] = Self.dsdSilenceByte
            carryRight[i] = Self.dsdSilenceByte
        }
    }

    /// Decodes up to `maxFrames` stereo Float32 PCM frames at 88.2 kHz.
    /// Returns the number of frames produced, or 0 at track EOF.
    public func readPCM(
        left outLeft: UnsafeMutablePointer<Float>,
        right outRight: UnsafeMutablePointer<Float>,
        maxFrames: Int
    ) -> Int {
        guard maxFrames > 0 else { return 0 }
        let requestedBytes = maxFrames * Self.decimationBytes
        let neededStage = Self.filterBytes + requestedBytes
        if stageLeft.count < neededStage {
            stageLeft = [UInt8](repeating: Self.dsdSilenceByte, count: neededStage)
            stageRight = [UInt8](repeating: Self.dsdSilenceByte, count: neededStage)
        }

        // Copy sliding-window history into the front of the staging buffers.
        for i in 0..<Self.filterBytes {
            stageLeft[i] = carryLeft[i]
            stageRight[i] = carryRight[i]
        }

        let gotBytes: Int = stageLeft.withUnsafeMutableBufferPointer { lBuf in
            stageRight.withUnsafeMutableBufferPointer { rBuf in
                Int(csacd_read_dsd(
                    reader,
                    lBuf.baseAddress!.advanced(by: Self.filterBytes),
                    rBuf.baseAddress!.advanced(by: Self.filterBytes),
                    Int32(requestedBytes)
                ))
            }
        }
        if gotBytes < 0 {
            readErrorCount += 1
            return 0
        }
        guard gotBytes > 0 else { return 0 }

        let frames = (gotBytes + Self.decimationBytes - 1) / Self.decimationBytes
        let paddedBytes = frames * Self.decimationBytes
        if paddedBytes > gotBytes {
            for i in gotBytes..<paddedBytes {
                stageLeft[Self.filterBytes + i] = Self.dsdSilenceByte
                stageRight[Self.filterBytes + i] = Self.dsdSilenceByte
            }
        }

        Self.firTable.withUnsafeBufferPointer { lutBuf in
            stageLeft.withUnsafeBufferPointer { lBuf in
                stageRight.withUnsafeBufferPointer { rBuf in
                    let lut = lutBuf.baseAddress!
                    let srcL = lBuf.baseAddress!
                    let srcR = rBuf.baseAddress!

                    for frame in 0..<frames {
                        let base = frame * Self.decimationBytes
                        var accL: Float = 0
                        var accR: Float = 0
                        for b in 0..<Self.filterBytes {
                            let row = lut.advanced(by: b * 256)
                            accL += row[Int(srcL[base + b])]
                            accR += row[Int(srcR[base + b])]
                        }
                        outLeft[frame] = accL
                        outRight[frame] = accR
                    }
                }
            }
        }

        // Preserve the last `filterBytes` bytes for the next call.
        for i in 0..<Self.filterBytes {
            carryLeft[i] = stageLeft[paddedBytes + i]
            carryRight[i] = stageRight[paddedBytes + i]
        }

        return frames
    }
}
