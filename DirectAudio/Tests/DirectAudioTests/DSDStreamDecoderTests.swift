import XCTest

@testable import DirectAudio

/// The DSD -> PCM decimation filter behind the spectrum tap and the shared-mode
/// SACD path. Synthetic stimuli only - no fixtures needed - pinning the
/// decimation arithmetic, filter polarity, and the streaming/alignment
/// behavior the render callback depends on.
final class DSDStreamDecoderTests: XCTestCase {
    // MARK: - Decimation arithmetic

    func testDSD64DecimatesTo88200() {
        let decoder = DSDStreamDecoder(dsdRate: 2_822_400)
        XCTAssertEqual(decoder.outputRate, 88_200)
        // 2.8224 MHz / (4 bytes * 8 bits) = 88.2 kHz.
        XCTAssertEqual(decoder.bytesPerOutputFrame, 4)
    }

    func testDSD128DecimatesTo88200() {
        let decoder = DSDStreamDecoder(dsdRate: 5_644_800)
        XCTAssertEqual(decoder.outputRate, 88_200)
        XCTAssertEqual(decoder.bytesPerOutputFrame, 8)
    }

    func testDSD64To44100Target() {
        let decoder = DSDStreamDecoder(dsdRate: 2_822_400, targetOutputRate: 44_100)
        XCTAssertEqual(decoder.outputRate, 44_100)
        XCTAssertEqual(decoder.bytesPerOutputFrame, 8)
    }

    /// Decimation must stay a power of two for clean bit alignment even when
    /// the requested ratio is not one.
    func testDecimationStaysPowerOfTwo() {
        // 2.8224 MHz / (44.1 kHz * 8) = 8 exactly; nudge the target so the
        // raw ratio lands between powers of two.
        let decoder = DSDStreamDecoder(dsdRate: 2_822_400, targetOutputRate: 50_000)
        let bytes = decoder.bytesPerOutputFrame
        XCTAssertTrue(bytes > 0 && (bytes & (bytes - 1)) == 0, "decimation \(bytes) is not a power of two")
        // The realized output rate must be the DSD rate divided by it.
        XCTAssertEqual(decoder.outputRate, 2_822_400 / (Double(bytes) * 8))
    }

    // MARK: - Filter behavior

    /// Feeding helpers: allocate input/output buffers, run the decoder,
    /// return the produced frames as Float arrays.
    private func process(
        _ decoder: DSDStreamDecoder,
        left: [UInt8],
        right: [UInt8],
        maxFrames: Int
    ) -> (left: [Float], right: [Float], frames: Int) {
        var outL = [Float](repeating: 0, count: max(maxFrames, 1))
        var outR = [Float](repeating: 0, count: max(maxFrames, 1))
        var mutLeft = left
        var mutRight = right
        let frames = mutLeft.withUnsafeMutableBufferPointer { lBuf in
            mutRight.withUnsafeMutableBufferPointer { rBuf in
                outL.withUnsafeMutableBufferPointer { lOut in
                    outR.withUnsafeMutableBufferPointer { rOut in
                        decoder.process(
                            left: lBuf.baseAddress!,
                            right: rBuf.baseAddress!,
                            byteCount: lBuf.count,
                            outLeft: lOut.baseAddress!,
                            outRight: rOut.baseAddress!,
                            maxFrames: maxFrames
                        )
                    }
                }
            }
        }
        return (Array(outL.prefix(frames)), Array(outR.prefix(frames)), frames)
    }

    func testSilenceDecodesToNearZero() {
        let decoder = DSDStreamDecoder(dsdRate: 2_822_400)
        // The silence byte has four one-bits and four zero-bits, so a constant
        // stream has zero mean per byte and the low-pass output sits at ~0.
        let silence = [UInt8](repeating: DSDStreamDecoder.silenceByte, count: 4 * 1024)
        let result = process(decoder, left: silence, right: silence, maxFrames: 1024)
        XCTAssertEqual(result.frames, 1024)
        for sample in result.left {
            XCTAssertLessThan(abs(sample), 0.05, "silence leaked \(sample)")
        }
    }

    func testPolarityIsExact() {
        let zeros = [UInt8](repeating: 0x00, count: 4 * 256)
        let ones = [UInt8](repeating: 0xFF, count: 4 * 256)
        // Separate decoders: the FIR carry of one pass must not leak into
        // the other, or the transient responses would not be comparable.
        let low = process(DSDStreamDecoder(dsdRate: 2_822_400), left: zeros, right: zeros, maxFrames: 256)
        let high = process(DSDStreamDecoder(dsdRate: 2_822_400), left: ones, right: ones, maxFrames: 256)
        XCTAssertEqual(low.frames, 256)
        XCTAssertEqual(low.frames, high.frames)

        // After the 32-byte carry window has flushed (8 frames at 4 bytes per
        // frame), both streams are pure constants. The LUT is linear per bit
        // and 0x00/0xFF are exact bit inverses, so the outputs must be exact
        // negations (IEEE negation is exact).
        for i in 8..<low.frames {
            XCTAssertEqual(low.left[i], -high.left[i])
        }
        // Steady state: constant +1 bits read +1, constant -1 bits read -1.
        XCTAssertEqual(low.left[255], -1.0, accuracy: 0.01)
        XCTAssertEqual(high.left[255], 1.0, accuracy: 0.01)
    }

    func testSlowSquareWavePassesTheFilter() {
        // A square wave far below the 26 kHz cutoff must survive decimation
        // with real amplitude - sanity check that the filter passes signal
        // instead of flattening everything toward the silence floor.
        // 32-byte runs at the 352.8 kHz byte rate give a ~5.5 kHz square
        // (64 bytes per full cycle: 352800 / 64 = 5512.5 Hz).
        let decoder = DSDStreamDecoder(dsdRate: 2_822_400)
        var pattern = [UInt8]()
        pattern.reserveCapacity(32 * 128)
        for block in 0..<128 {
            pattern.append(contentsOf: [UInt8](repeating: block % 2 == 0 ? 0xFF : 0x00, count: 32))
        }
        let result = process(decoder, left: pattern, right: pattern, maxFrames: 1024)
        let peak = result.left.map { abs($0) }.max() ?? 0
        XCTAssertGreaterThan(peak, 0.1, "5.5 kHz square wave was flattened to \(peak)")
    }

    // MARK: - Streaming and alignment

    /// Unaligned input must carry across calls: the remainder is held so the
    /// FIR window and decimation stay continuous, and the concatenated output
    /// must equal a single aligned pass over the same bytes.
    func testUnalignedInputCarriesAcrossCalls() {
        let decoder = DSDStreamDecoder(dsdRate: 2_822_400)
        let bytes = (0..<(4 * 10)).map { UInt8($0 * 7 & 0xFF) }

        // Drip-feed 3 bytes at a time (not a multiple of the 4-byte
        // decimation), then compare against one aligned pass.
        var dripped = [Float]()
        var offset = 0
        while offset < bytes.count {
            let take = min(3, bytes.count - offset)
            let chunk = process(decoder, left: Array(bytes[offset..<offset + take]), right: Array(bytes[offset..<offset + take]), maxFrames: 4)
            dripped.append(contentsOf: chunk.left)
            offset += take
        }

        let referenceDecoder = DSDStreamDecoder(dsdRate: 2_822_400)
        let reference = process(referenceDecoder, left: bytes, right: bytes, maxFrames: 16)

        XCTAssertEqual(dripped.count, reference.frames)
        for (a, b) in zip(dripped, reference.left) {
            XCTAssertEqual(a, b, accuracy: 1e-6)
        }
    }

    /// maxFrames clamps production; the excess bytes stay pending and are
    /// produced by later calls, again matching a single aligned pass.
    func testMaxFramesClampKeepsRemainder() {
        let decoder = DSDStreamDecoder(dsdRate: 2_822_400)
        let bytes = (0..<(4 * 12)).map { UInt8($0 * 13 & 0xFF) }

        var clamped = [Float]()
        // First call: ask for 2 frames out of 12 bytes' worth (3 available).
        let first = process(decoder, left: Array(bytes[0..<16]), right: Array(bytes[0..<16]), maxFrames: 2)
        XCTAssertEqual(first.frames, 2)
        clamped.append(contentsOf: first.left)
        // Second call delivers the rest.
        let second = process(decoder, left: Array(bytes[16..<48]), right: Array(bytes[16..<48]), maxFrames: 16)
        clamped.append(contentsOf: second.left)

        let referenceDecoder = DSDStreamDecoder(dsdRate: 2_822_400)
        let reference = process(referenceDecoder, left: bytes, right: bytes, maxFrames: 16)

        XCTAssertEqual(clamped.count, reference.frames)
        for (a, b) in zip(clamped, reference.left) {
            XCTAssertEqual(a, b, accuracy: 1e-6)
        }
    }

    func testZeroByteCountProducesNothing() {
        let decoder = DSDStreamDecoder(dsdRate: 2_822_400)
        var input = [UInt8](repeating: DSDStreamDecoder.silenceByte, count: 16)
        var outL = [Float](repeating: 0, count: 4)
        var outR = [Float](repeating: 0, count: 4)
        let frames = input.withUnsafeMutableBufferPointer { inBuf in
            outL.withUnsafeMutableBufferPointer { lOut in
                outR.withUnsafeMutableBufferPointer { rOut in
                    decoder.process(
                        left: inBuf.baseAddress!,
                        right: inBuf.baseAddress!,
                        byteCount: 0,
                        outLeft: lOut.baseAddress!,
                        outRight: rOut.baseAddress!,
                        maxFrames: 4
                    )
                }
            }
        }
        XCTAssertEqual(frames, 0)
    }

    func testResetClearsPendingAndHistory() {
        let decoder = DSDStreamDecoder(dsdRate: 2_822_400)
        let loud = [UInt8](repeating: 0xFF, count: 64)
        _ = process(decoder, left: loud, right: loud, maxFrames: 16)
        decoder.reset()
        // After reset the filter history is silence again: feeding silence
        // must come back out near zero immediately.
        let silence = [UInt8](repeating: DSDStreamDecoder.silenceByte, count: 64)
        let result = process(decoder, left: silence, right: silence, maxFrames: 16)
        for sample in result.left {
            XCTAssertLessThan(abs(sample), 0.05)
        }
    }
}