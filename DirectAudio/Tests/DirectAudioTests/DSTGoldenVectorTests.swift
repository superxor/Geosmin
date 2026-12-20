import CSACD
import XCTest

/// Golden vectors for the low-level DST frame decoder (`csacd_dst_decode_frame`).
///
/// Why this exists: v2.0.1 shipped an "improvement" to the arithmetic decoder
/// (`ac_decode_bit`) and the history-shift loop that desynced DST decoding —
/// SACD playback came out as uncorrelated noise. v2.0.2 reverted it. The real
/// fixture tests (`SACDLocalFixtureTests`) self-skip wherever the multi-gigabyte
/// sample ISO is absent, so CI could never have caught that regression. These
/// vectors pin the decoder's exact output on a hand-built, minimal-but-valid
/// compressed DST frame, using nothing but bytes derived in-test — no media
/// required.
///
/// The frame is built to exercise the paths the 2.0.1 regression touched:
/// - a real arithmetic-coded payload (the decoder consumes input bits during
///   renormalization), so every `ac_decode_bit` call is pinned - the 2.0.1
///   `(A * p) >> 8` form diverges from the golden bytes as early as the first
///   output byte (verified by re-running this test against the broken form);
/// - two probability tables (fixed-128 and a 2-entry table), the
///   coefficient-derived dummy bit, segment/table switching mid-frame, and
///   MSB-first output packing;
/// - two filter orders (1 and 9) selected by segment boundaries.
///
/// Honest limitation: the per-channel history-shift loop (`groups` bytes vs
/// the 2.0.1 full-16 shift) is only weakly observable here. After a filter
/// switch the carry chains realign within one shift, so the two loop forms
/// differ at a single bit boundary and whether that flips a prediction is
/// payload-dependent. Real media does not distinguish the loop forms either
/// (the 2.0.2 revert verified both decode the same music), so that hunk stays
/// covered by real-media verification, not by this vector.
///
/// The golden bytes were recorded from the verified post-revert decoder. If
/// this test fails, the decoder's bit-exact behavior changed — treat that as
/// a release blocker unless the change is deliberate and re-verified against
/// real media.
final class DSTGoldenVectorTests: XCTestCase {
    // MARK: - Bit-level fixture construction

    /// MSB-first bit writer, matching the decoder's bitreader convention.
    private struct BitWriter {
        private var bytes = [UInt8]()
        private var current: UInt8 = 0
        private var filledBits = 0

        mutating func write(_ value: UInt64, bits: Int) {
            precondition(bits >= 0 && bits <= 64)
            for shift in stride(from: bits - 1, through: 0, by: -1) {
                writeBit((value >> UInt64(shift)) & 1)
            }
        }

        mutating func writeSigned(_ value: Int, bits: Int) {
            let mask: UInt64 = bits >= 64 ? ~0 : ((UInt64(1) << UInt64(bits)) - 1)
            write(UInt64(bitPattern: Int64(value)) & mask, bits: bits)
        }

        mutating func writeBit(_ bit: UInt64) {
            current = (current << 1) | UInt8(bit & 1)
            filledBits += 1
            if filledBits == 8 {
                bytes.append(current)
                current = 0
                filledBits = 0
            }
        }

        mutating func finish() -> [UInt8] {
            if filledBits > 0 {
                bytes.append(current << UInt8(8 - filledBits))
            }
            return bytes
        }
    }

    /// Deterministic platform-independent bit source (wraparound LCG).
    private func prngBits(count: Int, seed: UInt64) -> [UInt64] {
        var state = seed
        var bits = [UInt64]()
        bits.reserveCapacity(count)
        for _ in 0..<count {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            bits.append((state >> 63) & 1)
        }
        return bits
    }

    /// Builds a minimal valid compressed stereo DST frame (ISO/IEC 14496-3
    /// Subpart 10 layout, as implemented by `csacd_dst_decode_frame`):
    ///
    /// - one F segment pair covering the 37,632-bit frame: 8,192 bits then
    ///   the 29,440-bit remainder; P segments identical to F;
    /// - both segments mapped to filter tables 0 and 1 (orders 1 and 9), so
    ///   decoding crosses a filter switch mid-frame;
    /// - uncoded coefficients: filter 0 = [-8], filter 1 = [-16, 12, -8, 4,
    ///   -2, 1, -1, 0, 1];
    /// - probability tables: table 0 fixed at 128, table 1 = [100, 64];
    /// - arithmetic coder seeded with C = 0xAAA, followed by 16,384 PRNG bits;
    ///   the bitreader returns 0 past the end, which is part of the pinned
    ///   behavior.
    private func buildCompressedGoldenFrame() -> [UInt8] {
        var w = BitWriter()
        w.write(1, bits: 1)   // dst_coded: compressed frame
        w.write(1, bits: 1)   // pseg_same_as_fseg
        w.write(1, bits: 1)   // same_fseg_all_ch (parse one channel, copy)

        // F segment data. frame_len = 37,632 bits, min segment = 1,024.
        w.write(0, bits: 1)   // end_of_ch = 0: segment 0 is not the last
        w.write(0, bits: 1)   // has_res = 0: resolution stays 1
        w.write(896, bits: 13) // len_bits = 13; 896 * 8 + 1,024 = 8,192
        w.write(1, bits: 1)   // end_of_ch = 1: segment 1 takes the remainder (29,440)

        // Mapping data: one map for all channels, segment 0 -> table 0,
        // segment 1 -> a new table (index == nr_tables), so 2 filters.
        w.write(1, bits: 1)   // pmap_same_as_fmap
        w.write(1, bits: 1)   // same_map_all_ch
        w.write(1, bits: 1)   // segment 1: idx == nr_tables(1) -> table 1

        // Half-probability flags: both channels off (always use tables).
        w.write(0, bits: 1)
        w.write(0, bits: 1)

        // Filter 0: order 1, uncoded, coefficient -8.
        w.write(0, bits: 7)   // order = 0 + 1
        w.write(0, bits: 1)   // coded = 0
        w.writeSigned(-8, bits: 9)

        // Filter 1: order 9, uncoded, 9 coefficients.
        w.write(8, bits: 7)   // order = 8 + 1
        w.write(0, bits: 1)   // coded = 0
        for coefficient in [-16, 12, -8, 4, -2, 1, -1, 0, 1] {
            w.writeSigned(coefficient, bits: 9)
        }

        // Probability tables: table 0 length 1 (fixed 128), table 1 length 2
        // uncoded: stored value + 1, so 99 -> 100 and 63 -> 64.
        w.write(0, bits: 6)   // table 0: len = 0 + 1 = 1
        w.write(1, bits: 6)   // table 1: len = 1 + 1 = 2
        w.write(0, bits: 1)   // coded = 0
        w.write(99, bits: 7)
        w.write(63, bits: 7)

        // Arithmetic coder init: skip the leading bit, load C (12 bits).
        w.write(0, bits: 1)
        w.write(0xAAA, bits: 12)

        // Arithmetic payload.
        for bit in prngBits(count: 16_384, seed: 0xC0FF_EE12_3456_789A) {
            w.writeBit(bit)
        }
        return w.finish()
    }

    private static let frameBytes = 4_704 // CSACD_DSD_FRAME_BYTES: DSD64 stereo frame per channel

    private func decodeFrame(_ data: [UInt8], channels: Int32 = 2) -> (rc: Int32, left: [UInt8], right: [UInt8]) {
        var left = [UInt8](repeating: 0, count: Self.frameBytes)
        var right = [UInt8](repeating: 0, count: Self.frameBytes)
        let rc = data.withUnsafeBufferPointer { buf in
            csacd_dst_decode_frame(buf.baseAddress, buf.count, channels, &left, &right)
        }
        return (rc, left, right)
    }

    private func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Golden vectors


    private func bytesFromHex(_ text: String) -> [UInt8] {
        let compact = text.filter { !$0.isWhitespace }
        guard compact.count.isMultiple(of: 2) else { return [] }
        var bytes = [UInt8]()
        bytes.reserveCapacity(compact.count / 2)
        var index = compact.startIndex
        while index < compact.endIndex {
            let next = compact.index(index, offsetBy: 2)
            bytes.append(UInt8(compact[index..<next], radix: 16) ?? 0xCC)
            index = next
        }
        return bytes
    }

    func testCompressedFrameDecodesToGoldenBytes() throws {
        let data = buildCompressedGoldenFrame()
        let (rc, left, right) = decodeFrame(data)
        XCTAssertEqual(rc, 0, "decoder rejected the hand-built compressed frame")

        // The literals are wrapped for readability; compare on compact hex.
        let expectedLeft = GoldenDSTVectors.leftHex.filter { !$0.isWhitespace }
        let expectedRight = GoldenDSTVectors.rightHex.filter { !$0.isWhitespace }
        XCTAssertEqual(expectedLeft.count, Self.frameBytes * 2)
        XCTAssertEqual(expectedRight.count, Self.frameBytes * 2)
        assertMatchesGolden(hex(left), expectedLeft, channel: "left")
        assertMatchesGolden(hex(right), expectedRight, channel: "right")
    }

    /// Compares against a golden vector without dumping 9,408 hex characters
    /// into CI logs: reports the first differing byte offset and both values.
    private func assertMatchesGolden(_ actual: String, _ expected: String, channel: String) {
        let a = Array(actual)
        let e = Array(expected)
        guard a.count == e.count else {
            return XCTFail("\(channel)-channel output length drifted: \(a.count / 2) bytes vs \(e.count / 2) expected")
        }
        for i in 0..<a.count where a[i] != e[i] {
            let byteOffset = i / 2
            XCTFail("""
                \(channel)-channel DSD output drifted from the golden vector: first difference at byte \(byteOffset) \
                (actual 0x\(a[i])\(a[i + 1]) vs golden 0x\(e[i])\(e[i + 1])). \
                The DST decoder's bit-exact behavior changed; see the test doc comment.
                """)
            return
        }
    }

    /// Decoding is a pure function of the input: two runs must agree exactly.
    /// Guards against uninitialized-memory reads creeping into the frame state.
    func testDecodeIsDeterministic() {
        let data = buildCompressedGoldenFrame()
        let first = decodeFrame(data)
        let second = decodeFrame(data)
        XCTAssertEqual(first.rc, second.rc)
        XCTAssertEqual(first.left, second.left)
        XCTAssertEqual(first.right, second.right)
    }

    /// The golden vector must not be degenerate: real DSD content, not an
    /// all-zero or single-byte-pattern frame.
    func testGoldenVectorIsNonDegenerate() {
        let left = bytesFromHex(GoldenDSTVectors.leftHex)
        let right = bytesFromHex(GoldenDSTVectors.rightHex)
        XCTAssertNotEqual(Set(left).count, 1, "golden left channel is a single repeated byte")
        XCTAssertNotEqual(Set(right).count, 1, "golden right channel is a single repeated byte")
        XCTAssertNotEqual(left, right, "golden channels are identical")
    }

    // MARK: - Uncompressed frames

    /// A DST stream may carry uncompressed DSD frames: first bit 0, 7 stuffing
    /// bits, then byte-interleaved channel data. Pins the de-interleave.
    func testUncompressedFrameDeinterleaves() {
        var w = BitWriter()
        w.write(0, bits: 1) // dst_coded = 0
        w.write(0, bits: 7) // stuffing bits (ignored by the decoder)
        var payload = [UInt8]()
        payload.reserveCapacity(Self.frameBytes * 2)
        for i in 0..<Self.frameBytes {
            payload.append(UInt8(i & 0xFF))              // left byte i
            payload.append(UInt8((i &* 7 &+ 3) & 0xFF))  // right byte i
        }
        var data = w.finish()
        data.append(contentsOf: payload)

        let (rc, left, right) = decodeFrame(data)
        XCTAssertEqual(rc, 0)
        XCTAssertEqual(left, (0..<payload.count).filter { $0.isMultiple(of: 2) }.map { payload[$0] })
        XCTAssertEqual(right, (0..<payload.count).filter { !$0.isMultiple(of: 2) }.map { payload[$0] })
    }

    /// Mono uncompressed frames copy left to right.
    func testUncompressedMonoFrameCopiesLeftToRight() {
        var w = BitWriter()
        w.write(0, bits: 1)
        w.write(0, bits: 7)
        var payload = [UInt8]()
        payload.reserveCapacity(Self.frameBytes)
        for i in 0..<Self.frameBytes {
            payload.append(UInt8((i &* 31 &+ 17) & 0xFF))
        }
        var data = w.finish()
        data.append(contentsOf: payload)

        let (rc, left, right) = decodeFrame(data, channels: 1)
        XCTAssertEqual(rc, 0)
        XCTAssertEqual(left, payload)
        XCTAssertEqual(right, payload)
    }

    // MARK: - Error paths

    func testInvalidArgumentsAreRejected() {
        var left = [UInt8](repeating: 0, count: Self.frameBytes)
        var right = [UInt8](repeating: 0, count: Self.frameBytes)
        let data = buildCompressedGoldenFrame()

        let nullRC = data.withUnsafeBufferPointer { buf in
            csacd_dst_decode_frame(nil, buf.count, 2, &left, &right)
        }
        XCTAssertEqual(nullRC, -1, "null data must be rejected")

        let truncatedRC = data.withUnsafeBufferPointer { buf in
            csacd_dst_decode_frame(buf.baseAddress, 1, 2, &left, &right)
        }
        XCTAssertEqual(truncatedRC, -1, "truncated frame must be rejected")

        let zeroChannelRC = data.withUnsafeBufferPointer { buf in
            csacd_dst_decode_frame(buf.baseAddress, buf.count, 0, &left, &right)
        }
        XCTAssertEqual(zeroChannelRC, -1, "zero channels must be rejected")

        let tooManyChannelRC = data.withUnsafeBufferPointer { buf in
            csacd_dst_decode_frame(buf.baseAddress, buf.count, 7, &left, &right)
        }
        XCTAssertEqual(tooManyChannelRC, -1, "more than DST_MAX_CH channels must be rejected")
    }

    /// A segment length that does not fit the remaining frame bits is a
    /// malformed header, not something to decode around.
    func testOversizedSegmentIsRejected() {
        var w = BitWriter()
        w.write(1, bits: 1)  // dst_coded
        w.write(1, bits: 1)  // pseg_same_as_fseg
        w.write(1, bits: 1)  // same_fseg_all_ch
        w.write(0, bits: 1)  // end_of_ch = 0
        w.write(0, bits: 1)  // has_res = 0
        w.write(8_191, bits: 13) // 8,191 * 8 + 1,024 = 66,552 >= 37,632 remaining
        var data = w.finish()

        let (rc, _, _) = decodeFrame(data)
        XCTAssertEqual(rc, -2, "segment overrun must be rejected with the segment-data error")
    }
}

/// Golden DST frame output recorded from the verified post-revert decoder
/// (v2.0.2+). Kept outside the test class so the wrapped hex literals do not
/// bloat the type body. See `DSTGoldenVectorTests` for what these bytes pin.
private enum GoldenDSTVectors {
    static let leftHex = """
    2804070fb487073ec4aa77532024aa0bd3e982d6fcd2cd1cd8ec42b9c4e6a4cb
    a96cdad36568254a710558eb60dcd009465c8de8be38adbb5998f66d5f76d84a
    8d8a38e79274f68825e931c67b9b88d83c8b2bb6108579d194742e79115580df
    7b93ace8a54881134e760404fb070772cb8d49cecf2958194c38ff2948a283bf
    ce44f3bbc1753bf2ea1e7f5a48bec85f183130a17972b4ac331801d2e325c495
    e0caaf5efb6df1989002c05e30534b4a221ab2306ecf92a3ac08b866c174d967
    14fc538b30da492eb5d90fb3f908fe5e531500609553770fef217553999604f4
    cecb0e9d3f5815ae80f88ea37736fd9c6570ef233d16f8087f39b8eef46bc61a
    a2d108fbeaf2906c05c18ef128baece21b60effb75a9de31823147204c031fa8
    4d2c1ecd87902ff052368e385104b91382fbc188ae1b64e5403f3b2a55005d7b
    0619ead6294888e7512c63512e1ba0d19a3b31333613d33845d3affd39dc398b
    33ebf03f74fc06894560f31b615772d3ab1476fd362ec1bd6611d599756d4dc0
    bd52c0b21b3084ee4afe36bcc2b3f1aa297f046956c990a425405b57c47515e4
    16c3faa5f417c8080c2a029a657beb279e6f9bed63a79feb13e2cabb74352a5e
    f6b82a9df8dfb9ad4b1b407889dfd4b39eb2603526b81e802cdbbad99e3ab9ed
    6d87dc2af42b4dd399c1dcf0b57c9cd39f08fb1b6b36425f75d3d18d46afa736
    c45c073d5b0dbb8efe2dd9b49c3393759c6053a36ab09fa72499470f726970bd
    0f5188f9ef9c2be35780e19bff450efab11b1db7caaf959bb9cf540e0427ceda
    502f62137f21d56c216c78efa624630426575ea314933a4c59142b83dc33b256
    076fda24fd6a832cfd02e4b9ff91debb6efbdfa80518fad21d69b86938f9eab1
    906669faaca8bd9e646905961f75fc50690fde7cf4581181655aa416dfb3609b
    aaf8802a8d07aedf0c60bd6a37ce30620980007c23b76e960858b5b3b49dc6eb
    35220fa9cde2fecdea2cdaa684322af4f8558d9d334ceb65a96330e727ce3ce0
    19b7d1e45e02304407ee77185c831cd0e51c7b5f67934e16d2cdd6a37e210007
    d2bf5d8509e62632a1451e6790b18fd5e015b78a213cf8b7ea7c5350af33dafb
    a336b0b6156432387d6b1e3699941844c5881b12c0199cc9c5616a4767082c28
    0ba1f1450083d763c51f1609f3b476fd50a27996ee639372c041949d7546eebc
    46c0d4cc67094e2734a0496cd237205fe5dc3704f1a7b8fe96b7c667eeeba58f
    c9faefae7acb8cc6dd6b3f4ac584d6dbfaa9e5a74070e102df1401eafeca6ea7
    e181d59ef04d3e8de0fef86565d0c37cff48c839b150880b063568404182c7e1
    19b1f396e58528ed6be0d7f956459336d46e31373e7c3c73ecff49e9ef6d860b
    0f16fd03ccddd3c184773963f2010e03a6c433314e534ee26b54b0229690c6a0
    e25ee2eeeeb8a8902b11941555555046e8872a95dd55dddd7151205623282aaa
    aaa08dd10e552bbaabbbbae2a240ac4650555555411ba21caa5775577775c544
    81588ca0aaaaaa8237443954aeeaaeeeeb8a8902b11941555555046e8872a95d
    d55dddd7151205623282aaaaaa08dd10e552bbaabbbbae2a240ac46505555554
    11ba21caa5775577775c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b
    11941555555046e8872a95dd55dddd7151205623282aaaaaa08dd10e552bbaab
    bbbae2a240ac4650555555411ba21caa5775577775c54481588ca0aaaaaa8237
    443954aeeaaeeeeb8a8902b11941555555046e8872a95dd55dddd71512056232
    82aaaaaa08dd10e552bbaabbbbae2a240ac4650555555411ba21caa577557777
    5c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b11941555555046e887
    2a95dd55dddd7151205623282aaaaaa08dd10e552bbaabbbbae2a240ac465055
    5555411ba21caa5775577775c54481588ca0aaaaaa8237443954aeeaaeeeeb8a
    8902b11941555555046e8872a95dd55dddd7151205623282aaaaaa08dd10e552
    bbaabbbbae2a240ac4650555555411ba21caa5775577775c54481588ca0aaaaa
    a8237443954aeeaaeeeeb8a8902b11941555555046e8872a95dd55dddd715120
    5623282aaaaaa08dd10e552bbaabbbbae2a240ac4650555555411ba21caa5775
    577775c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b1194155555504
    6e8872a95dd55dddd7151205623282aaaaaa08dd10e552bbaabbbbae2a240ac4
    650555555411ba21caa5775577775c54481588ca0aaaaaa8237443954aeeaaee
    eeb8a8902b11941555555046e8872a95dd55dddd7151205623282aaaaaa08dd1
    0e552bbaabbbbae2a240ac4650555555411ba21caa5775577775c54481588ca0
    aaaaaa8237443954aeeaaeeeeb8a8902b11941555555046e8872a95dd55dddd7
    151205623282aaaaaa08dd10e552bbaabbbbae2a240ac4650555555411ba21ca
    a5775577775c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b11941555
    555046e8872a95dd55dddd7151205623282aaaaaa08dd10e552bbaabbbbae2a2
    40ac4650555555411ba21caa5775577775c54481588ca0aaaaaa8237443954ae
    eaaeeeeb8a8902b11941555555046e8872a95dd55dddd7151205623282aaaaaa
    08dd10e552bbaabbbbae2a240ac4650555555411ba21caa5775577775c544815
    88ca0aaaaaa8237443954aeeaaeeeeb8a8902b11941555555046e8872a95dd55
    dddd7151205623282aaaaaa08dd10e552bbaabbbbae2a240ac4650555555411b
    a21caa5775577775c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b119
    41555555046e8872a95dd55dddd7151205623282aaaaaa08dd10e552bbaabbbb
    ae2a240ac4650555555411ba21caa5775577775c54481588ca0aaaaaa8237443
    954aeeaaeeeeb8a8902b11941555555046e8872a95dd55dddd7151205623282a
    aaaaa08dd10e552bbaabbbbae2a240ac4650555555411ba21caa5775577775c5
    4481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b11941555555046e8872a9
    5dd55dddd7151205623282aaaaaa08dd10e552bbaabbbbae2a240ac465055555
    5411ba21caa5775577775c54481588ca0aaaaaa8237443954aeeaaeeeeb8a890
    2b11941555555046e8872a95dd55dddd7151205623282aaaaaa08dd10e552bba
    abbbbae2a240ac4650555555411ba21caa5775577775c54481588ca0aaaaaa82
    37443954aeeaaeeeeb8a8902b11941555555046e8872a95dd55dddd715120562
    3282aaaaaa08dd10e552bbaabbbbae2a240ac4650555555411ba21caa5775577
    775c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b11941555555046e8
    872a95dd55dddd7151205623282aaaaaa08dd10e552bbaabbbbae2a240ac4650
    555555411ba21caa5775577775c54481588ca0aaaaaa8237443954aeeaaeeeeb
    8a8902b11941555555046e8872a95dd55dddd7151205623282aaaaaa08dd10e5
    52bbaabbbbae2a240ac4650555555411ba21caa5775577775c54481588ca0aaa
    aaa8237443954aeeaaeeeeb8a8902b11941555555046e8872a95dd55dddd7151
    205623282aaaaaa08dd10e552bbaabbbbae2a240ac4650555555411ba21caa57
    75577775c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b11941555555
    046e8872a95dd55dddd7151205623282aaaaaa08dd10e552bbaabbbbae2a240a
    c4650555555411ba21caa5775577775c54481588ca0aaaaaa8237443954aeeaa
    eeeeb8a8902b11941555555046e8872a95dd55dddd7151205623282aaaaaa08d
    d10e552bbaabbbbae2a240ac4650555555411ba21caa5775577775c54481588c
    a0aaaaaa8237443954aeeaaeeeeb8a8902b11941555555046e8872a95dd55ddd
    d7151205623282aaaaaa08dd10e552bbaabbbbae2a240ac4650555555411ba21
    caa5775577775c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b119415
    55555046e8872a95dd55dddd7151205623282aaaaaa08dd10e552bbaabbbbae2
    a240ac4650555555411ba21caa5775577775c54481588ca0aaaaaa8237443954
    aeeaaeeeeb8a8902b11941555555046e8872a95dd55dddd7151205623282aaaa
    aa08dd10e552bbaabbbbae2a240ac4650555555411ba21caa5775577775c5448
    1588ca0aaaaaa8237443954aeeaaeeeeb8a8902b11941555555046e8872a95dd
    55dddd7151205623282aaaaaa08dd10e552bbaabbbbae2a240ac465055555541
    1ba21caa5775577775c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b1
    1941555555046e8872a95dd55dddd7151205623282aaaaaa08dd10e552bbaabb
    bbae2a240ac4650555555411ba21caa5775577775c54481588ca0aaaaaa82374
    43954aeeaaeeeeb8a8902b11941555555046e8872a95dd55dddd715120562328
    2aaaaaa08dd10e552bbaabbbbae2a240ac4650555555411ba21caa5775577775
    c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b11941555555046e8872
    a95dd55dddd7151205623282aaaaaa08dd10e552bbaabbbbae2a240ac4650555
    555411ba21caa5775577775c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8
    902b11941555555046e8872a95dd55dddd7151205623282aaaaaa08dd10e552b
    baabbbbae2a240ac4650555555411ba21caa5775577775c54481588ca0aaaaaa
    8237443954aeeaaeeeeb8a8902b11941555555046e8872a95dd55dddd7151205
    623282aaaaaa08dd10e552bbaabbbbae2a240ac4650555555411ba21caa57755
    77775c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b11941555555046
    e8872a95dd55dddd7151205623282aaaaaa08dd10e552bbaabbbbae2a240ac46
    50555555411ba21caa5775577775c54481588ca0aaaaaa8237443954aeeaaeee
    eb8a8902b11941555555046e8872a95dd55dddd7151205623282aaaaaa08dd10
    e552bbaabbbbae2a240ac4650555555411ba21caa5775577775c54481588ca0a
    aaaaa8237443954aeeaaeeeeb8a8902b11941555555046e8872a95dd55dddd71
    51205623282aaaaaa08dd10e552bbaabbbbae2a240ac4650555555411ba21caa
    5775577775c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b119415555
    55046e8872a95dd55dddd7151205623282aaaaaa08dd10e552bbaabbbbae2a24
    0ac4650555555411ba21caa5775577775c54481588ca0aaaaaa8237443954aee
    aaeeeeb8a8902b11941555555046e8872a95dd55dddd7151205623282aaaaaa0
    8dd10e552bbaabbbbae2a240ac4650555555411ba21caa5775577775c5448158
    8ca0aaaaaa8237443954aeeaaeeeeb8a8902b11941555555046e8872a95dd55d
    ddd7151205623282aaaaaa08dd10e552bbaabbbbae2a240ac4650555555411ba
    21caa5775577775c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b1194
    1555555046e8872a95dd55dddd7151205623282aaaaaa08dd10e552bbaabbbba
    e2a240ac4650555555411ba21caa5775577775c54481588ca0aaaaaa82374439
    54aeeaaeeeeb8a8902b11941555555046e8872a95dd55dddd7151205623282aa
    aaaa08dd10e552bbaabbbbae2a240ac4650555555411ba21caa5775577775c54
    481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b11941555555046e8872a95
    dd55dddd7151205623282aaaaaa08dd10e552bbaabbbbae2a240ac4650555555
    411ba21caa5775577775c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8902
    b11941555555046e8872a95dd55dddd7151205623282aaaaaa08dd10e552bbaa
    bbbbae2a240ac4650555555411ba21caa5775577775c54481588ca0aaaaaa823
    7443954aeeaaeeeeb8a8902b11941555555046e8872a95dd55dddd7151205623
    282aaaaaa08dd10e552bbaabbbbae2a240ac4650555555411ba21caa57755777
    75c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b11941555555046e88
    72a95dd55dddd7151205623282aaaaaa08dd10e552bbaabbbbae2a240ac46505
    55555411ba21caa5775577775c54481588ca0aaaaaa8237443954aeeaaeeeeb8
    a8902b11941555555046e8872a95dd55dddd7151205623282aaaaaa08dd10e55
    2bbaabbbbae2a240ac4650555555411ba21caa5775577775c54481588ca0aaaa
    aa8237443954aeeaaeeeeb8a8902b11941555555046e8872a95dd55dddd71512
    05623282aaaaaa08dd10e552bbaabbbbae2a240ac4650555555411ba21caa577
    5577775c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b119415555550
    46e8872a95dd55dddd7151205623282aaaaaa08dd10e552bbaabbbbae2a240ac
    4650555555411ba21caa5775577775c54481588ca0aaaaaa8237443954aeeaae
    eeeb8a8902b11941555555046e8872a95dd55dddd7151205623282aaaaaa08dd
    10e552bbaabbbbae2a240ac4650555555411ba21caa5775577775c54481588ca
    0aaaaaa8237443954aeeaaeeeeb8a8902b11941555555046e8872a95dd55dddd
    7151205623282aaaaaa08dd10e552bbaabbbbae2a240ac4650555555411ba21c
    """

    static let rightHex = """
    f65b8c345fe262915d0f4190e885e727249f7df2b40889c3b2c95730c09aefb1
    585cd2375a322d4e2a82bb43f477ad71af47c9c2db3913237012892454c5f01d
    d47c6b202aa6ab7e90ef04be59308a54b64a68c3b863fc44d1ab1c455e5d3fad
    e19099ff1aa3085f84cba4a086c30041d1536d115694f743571b5c43d5007535
    d32a37c6f26af4c85511c33163ebd1e2fdc5ae76423f9a4632c1188bc5289ea6
    af48f7a39816a98dd79fb4b7002be7e47a0ce5e3d2c62e908415bf693f487c6b
    19230c2553045c96f66093876a8b607826c411ccf457fd3230b3b8b6af377852
    44f182f464675d61f295b6c97c44ac87806e8e68ac5d25748a65d104312fceab
    27dba661a61c0705b102ef8983eee8f96099f1d962cf15daee1a97e494b3e996
    16c13184359f5a49d816b699a87242ac93909766d94a33a46477348a0fd267f3
    04d29ca1a3a721f550b851ab5fd1b2fd58130c31c7343b4b1df25baf72faa8ff
    2eb29a44650a6ab8ccc0f1e401f972b480adab412757e9a42c752805e8fbabcc
    6913dae20a76e3e02fbac333c1fb524d2edb3cc57109c87098159c03ad7e0146
    d1c5872a20a05789ce4c0b4b6de9af679c375892ec1990acd1970cc36505fa5a
    241a534d2ae61e1179798cd857f6817512b235394a971dc7a9d77730beb6c051
    322dda515509d02e5a234ab2431f82ba4c655991e4bd478178232a7d5075e3c7
    eeb12d3c800454ea5a655e5c45bb35fa44b62fdac1441f5f9602e5a5601956df
    28f5763edd0b9d9c1f64ba297e5ed74f21d1a342b52b6f530540aea4941a3512
    63aafdd9f1b6ddbfaa1461a6f9022067f27a8a47e67d7b0539ee64a47d8b1e0a
    3cd9efeacc4dfcf0ed92c5626d8f03bfeda5e264a162d1ffcc8415645c73b672
    1586497470cf337c9dcb8bd4cec74f895a707a6167c18057204e56be8f1cb493
    9729df9dcc194b9377cbd4712876b9840976ec47940ffb6669cdef5163d52685
    02985f580d9b6bd7b9c96589bfc0fc00b79a99ff947e979b97b1b5bf5dffc9ba
    8ab5adcbad7793fd058ac8df3a89aa606daf6bfff1917f457cee9de1fbafa947
    6f6d4d87a3a1a9d3f1743e245ff4fe28a311faf3fb7e1ee56a1a3796665ff886
    930f7a00f9ad810efd98f64abc20a4f3367296fc450f83299c18c660c272f854
    faae5e2adcb5fcce80def2e18bf4042065473893d77fc18d97e0bf1865a6d50d
    efdcd83dc2c46baba2d699ab3f337bf5984043fed4c5ffb27bfe1586956b4d6d
    d44aed69a62694e5b1b6563b80e7e0d00195366ca84b7fd1b6e420aae16803a7
    8517d33d5965347c5e6f2c1d43869f40067113a37a4e9dae00bcfb2d4fcc4bd9
    b1d8e2010b8dd2fdc31ff0922cc91653090e5b994ff4f4567b00b07ab8ee6484
    a0293fd62894954fd7e27705691034db7c477359ae4d28b8ca4dbae66d416562
    a2aebf5555046e8872a95dd55dddd7151205623282aaaaaa08dd10e552bbaabb
    bbae2a240ac4650555555411ba21caa5775577775c54481588ca0aaaaaa82374
    43954aeeaaeeeeb8a8902b11941555555046e8872a95dd55dddd715120562328
    2aaaaaa08dd10e552bbaabbbbae2a240ac4650555555411ba21caa5775577775
    c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b11941555555046e8872
    a95dd55dddd7151205623282aaaaaa08dd10e552bbaabbbbae2a240ac4650555
    555411ba21caa5775577775c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8
    902b11941555555046e8872a95dd55dddd7151205623282aaaaaa08dd10e552b
    baabbbbae2a240ac4650555555411ba21caa5775577775c54481588ca0aaaaaa
    8237443954aeeaaeeeeb8a8902b11941555555046e8872a95dd55dddd7151205
    623282aaaaaa08dd10e552bbaabbbbae2a240ac4650555555411ba21caa57755
    77775c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b11941555555046
    e8872a95dd55dddd7151205623282aaaaaa08dd10e552bbaabbbbae2a240ac46
    50555555411ba21caa5775577775c54481588ca0aaaaaa8237443954aeeaaeee
    eb8a8902b11941555555046e8872a95dd55dddd7151205623282aaaaaa08dd10
    e552bbaabbbbae2a240ac4650555555411ba21caa5775577775c54481588ca0a
    aaaaa8237443954aeeaaeeeeb8a8902b11941555555046e8872a95dd55dddd71
    51205623282aaaaaa08dd10e552bbaabbbbae2a240ac4650555555411ba21caa
    5775577775c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b119415555
    55046e8872a95dd55dddd7151205623282aaaaaa08dd10e552bbaabbbbae2a24
    0ac4650555555411ba21caa5775577775c54481588ca0aaaaaa8237443954aee
    aaeeeeb8a8902b11941555555046e8872a95dd55dddd7151205623282aaaaaa0
    8dd10e552bbaabbbbae2a240ac4650555555411ba21caa5775577775c5448158
    8ca0aaaaaa8237443954aeeaaeeeeb8a8902b11941555555046e8872a95dd55d
    ddd7151205623282aaaaaa08dd10e552bbaabbbbae2a240ac4650555555411ba
    21caa5775577775c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b1194
    1555555046e8872a95dd55dddd7151205623282aaaaaa08dd10e552bbaabbbba
    e2a240ac4650555555411ba21caa5775577775c54481588ca0aaaaaa82374439
    54aeeaaeeeeb8a8902b11941555555046e8872a95dd55dddd7151205623282aa
    aaaa08dd10e552bbaabbbbae2a240ac4650555555411ba21caa5775577775c54
    481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b11941555555046e8872a95
    dd55dddd7151205623282aaaaaa08dd10e552bbaabbbbae2a240ac4650555555
    411ba21caa5775577775c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8902
    b11941555555046e8872a95dd55dddd7151205623282aaaaaa08dd10e552bbaa
    bbbbae2a240ac4650555555411ba21caa5775577775c54481588ca0aaaaaa823
    7443954aeeaaeeeeb8a8902b11941555555046e8872a95dd55dddd7151205623
    282aaaaaa08dd10e552bbaabbbbae2a240ac4650555555411ba21caa57755777
    75c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b11941555555046e88
    72a95dd55dddd7151205623282aaaaaa08dd10e552bbaabbbbae2a240ac46505
    55555411ba21caa5775577775c54481588ca0aaaaaa8237443954aeeaaeeeeb8
    a8902b11941555555046e8872a95dd55dddd7151205623282aaaaaa08dd10e55
    2bbaabbbbae2a240ac4650555555411ba21caa5775577775c54481588ca0aaaa
    aa8237443954aeeaaeeeeb8a8902b11941555555046e8872a95dd55dddd71512
    05623282aaaaaa08dd10e552bbaabbbbae2a240ac4650555555411ba21caa577
    5577775c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b119415555550
    46e8872a95dd55dddd7151205623282aaaaaa08dd10e552bbaabbbbae2a240ac
    4650555555411ba21caa5775577775c54481588ca0aaaaaa8237443954aeeaae
    eeeb8a8902b11941555555046e8872a95dd55dddd7151205623282aaaaaa08dd
    10e552bbaabbbbae2a240ac4650555555411ba21caa5775577775c54481588ca
    0aaaaaa8237443954aeeaaeeeeb8a8902b11941555555046e8872a95dd55dddd
    7151205623282aaaaaa08dd10e552bbaabbbbae2a240ac4650555555411ba21c
    aa5775577775c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b1194155
    5555046e8872a95dd55dddd7151205623282aaaaaa08dd10e552bbaabbbbae2a
    240ac4650555555411ba21caa5775577775c54481588ca0aaaaaa8237443954a
    eeaaeeeeb8a8902b11941555555046e8872a95dd55dddd7151205623282aaaaa
    a08dd10e552bbaabbbbae2a240ac4650555555411ba21caa5775577775c54481
    588ca0aaaaaa8237443954aeeaaeeeeb8a8902b11941555555046e8872a95dd5
    5dddd7151205623282aaaaaa08dd10e552bbaabbbbae2a240ac4650555555411
    ba21caa5775577775c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b11
    941555555046e8872a95dd55dddd7151205623282aaaaaa08dd10e552bbaabbb
    bae2a240ac4650555555411ba21caa5775577775c54481588ca0aaaaaa823744
    3954aeeaaeeeeb8a8902b11941555555046e8872a95dd55dddd7151205623282
    aaaaaa08dd10e552bbaabbbbae2a240ac4650555555411ba21caa5775577775c
    54481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b11941555555046e8872a
    95dd55dddd7151205623282aaaaaa08dd10e552bbaabbbbae2a240ac46505555
    55411ba21caa5775577775c54481588ca0aaaaaa8237443954aeeaaeeeeb8a89
    02b11941555555046e8872a95dd55dddd7151205623282aaaaaa08dd10e552bb
    aabbbbae2a240ac4650555555411ba21caa5775577775c54481588ca0aaaaaa8
    237443954aeeaaeeeeb8a8902b11941555555046e8872a95dd55dddd71512056
    23282aaaaaa08dd10e552bbaabbbbae2a240ac4650555555411ba21caa577557
    7775c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b11941555555046e
    8872a95dd55dddd7151205623282aaaaaa08dd10e552bbaabbbbae2a240ac465
    0555555411ba21caa5775577775c54481588ca0aaaaaa8237443954aeeaaeeee
    b8a8902b11941555555046e8872a95dd55dddd7151205623282aaaaaa08dd10e
    552bbaabbbbae2a240ac4650555555411ba21caa5775577775c54481588ca0aa
    aaaa8237443954aeeaaeeeeb8a8902b11941555555046e8872a95dd55dddd715
    1205623282aaaaaa08dd10e552bbaabbbbae2a240ac4650555555411ba21caa5
    775577775c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b1194155555
    5046e8872a95dd55dddd7151205623282aaaaaa08dd10e552bbaabbbbae2a240
    ac4650555555411ba21caa5775577775c54481588ca0aaaaaa8237443954aeea
    aeeeeb8a8902b11941555555046e8872a95dd55dddd7151205623282aaaaaa08
    dd10e552bbaabbbbae2a240ac4650555555411ba21caa5775577775c54481588
    ca0aaaaaa8237443954aeeaaeeeeb8a8902b11941555555046e8872a95dd55dd
    dd7151205623282aaaaaa08dd10e552bbaabbbbae2a240ac4650555555411ba2
    1caa5775577775c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b11941
    555555046e8872a95dd55dddd7151205623282aaaaaa08dd10e552bbaabbbbae
    2a240ac4650555555411ba21caa5775577775c54481588ca0aaaaaa823744395
    4aeeaaeeeeb8a8902b11941555555046e8872a95dd55dddd7151205623282aaa
    aaa08dd10e552bbaabbbbae2a240ac4650555555411ba21caa5775577775c544
    81588ca0aaaaaa8237443954aeeaaeeeeb8a8902b11941555555046e8872a95d
    d55dddd7151205623282aaaaaa08dd10e552bbaabbbbae2a240ac46505555554
    11ba21caa5775577775c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b
    11941555555046e8872a95dd55dddd7151205623282aaaaaa08dd10e552bbaab
    bbbae2a240ac4650555555411ba21caa5775577775c54481588ca0aaaaaa8237
    443954aeeaaeeeeb8a8902b11941555555046e8872a95dd55dddd71512056232
    82aaaaaa08dd10e552bbaabbbbae2a240ac4650555555411ba21caa577557777
    5c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b11941555555046e887
    2a95dd55dddd7151205623282aaaaaa08dd10e552bbaabbbbae2a240ac465055
    5555411ba21caa5775577775c54481588ca0aaaaaa8237443954aeeaaeeeeb8a
    8902b11941555555046e8872a95dd55dddd7151205623282aaaaaa08dd10e552
    bbaabbbbae2a240ac4650555555411ba21caa5775577775c54481588ca0aaaaa
    a8237443954aeeaaeeeeb8a8902b11941555555046e8872a95dd55dddd715120
    5623282aaaaaa08dd10e552bbaabbbbae2a240ac4650555555411ba21caa5775
    577775c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b1194155555504
    6e8872a95dd55dddd7151205623282aaaaaa08dd10e552bbaabbbbae2a240ac4
    650555555411ba21caa5775577775c54481588ca0aaaaaa8237443954aeeaaee
    eeb8a8902b11941555555046e8872a95dd55dddd7151205623282aaaaaa08dd1
    0e552bbaabbbbae2a240ac4650555555411ba21caa5775577775c54481588ca0
    aaaaaa8237443954aeeaaeeeeb8a8902b11941555555046e8872a95dd55dddd7
    151205623282aaaaaa08dd10e552bbaabbbbae2a240ac4650555555411ba21ca
    a5775577775c54481588ca0aaaaaa8237443954aeeaaeeeeb8a8902b11941555
    555046e8872a95dd55dddd7151205623282aaaaaa08dd10e552bbaabbbbae2a2
    40ac4650555555411ba21caa5775577775c54481588ca0aaaaaa8237443954ae
    eaaeeeeb8a8902b11941555555046e8872a95dd55dddd7151205623282aaaaaa
    08dd10e552bbaabbbbae2a240ac4650555555411ba21caa5775577775c544815
    """
}
