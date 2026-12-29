import XCTest

@testable import DirectAudio

/// The read-only render-callback tap: FFT bands, level metering, DoP marker
/// integrity, and the sample-decoding math behind all of them. Everything
/// here is synthetic - the analyzer takes raw bytes, so the tests build exact
/// stimuli and pin the observable contract.
final class SpectrumAnalyzerTests: XCTestCase {
    // MARK: - Helpers

    /// Interleaved little-endian 32-bit stereo frames from per-frame values.
    private func make32BitStereoFrames(_ values: [(Float, Float)], frameCount: Int) -> [UInt8] {
        var bytes = [UInt8]()
        bytes.reserveCapacity(frameCount * 8)
        for i in 0..<frameCount {
            let (l, r) = values[i % values.count]
            for v in [l, r] {
                let raw = UInt32(bitPattern: Int32(max(-Float(Int32.max), min(Float(Int32.max), v)) * Float(Int32.max)))
                bytes.append(UInt8(raw & 0xFF))
                bytes.append(UInt8((raw >> 8) & 0xFF))
                bytes.append(UInt8((raw >> 16) & 0xFF))
                bytes.append(UInt8((raw >> 24) & 0xFF))
            }
        }
        return bytes
    }

    private func feedSine(
        to analyzer: SpectrumAnalyzer,
        frequency: Double,
        sampleRate: Double,
        frames: Int
    ) {
        var values = [(Float, Float)]()
        values.reserveCapacity(max(Int(sampleRate / frequency) + 2, frames))
        for i in 0..<max(Int(sampleRate / frequency) + 2, frames) {
            let v = Float(sin(2 * .pi * frequency * Double(i) / sampleRate))
            values.append((v, v))
        }
        var bytes = make32BitStereoFrames(values, frameCount: frames)
        bytes.withUnsafeMutableBytes { analyzer.feed($0.baseAddress!, byteCount: $0.count) }
    }

    /// Mirrors the analyzer's log-spaced band layout so tests can name the
    /// band a tone should land in, using only the snapshot's public fields.
    private func bandContainingBin(_ bin: Int, snapshot: SpectrumSnapshot, fftN: Int = 2048) -> Int {
        let binHz = snapshot.sampleRate / Double(fftN)
        let ratio = pow(snapshot.maxFrequency / snapshot.minFrequency, 1 / Double(snapshot.bandCount))
        let lastBin = fftN / 2 - 1
        var cursor = 0
        for band in 0..<snapshot.bandCount {
            let hi = snapshot.minFrequency * pow(ratio, Double(band + 1))
            var hiBin = min(lastBin, max(cursor, Int((hi / binHz).rounded(.up))))
            if hiBin > lastBin { hiBin = lastBin }
            if hiBin >= bin { return band }
            cursor = hiBin + 1
        }
        return snapshot.bandCount - 1
    }

    // MARK: - PCM spectrum

    func testSineToneLandsInItsBand() {
        let analyzer = SpectrumAnalyzer()
        analyzer.configure(sampleRate: 44_100, channels: 2, bytesPerFrame: 8, bitsPerChannel: 32, alignedHigh: true)
        // 4096 frames in one feed: the first analysis runs as soon as the
        // fftN/2 threshold is crossed (no wall-clock gate on the first pass).
        feedSine(to: analyzer, frequency: 1_000, sampleRate: 44_100, frames: 4096)

        let snapshot = analyzer.snapshot()
        XCTAssertNotNil(snapshot)
        XCTAssertEqual(snapshot?.bandCount, 128)

        guard let snapshot else { return }
        let magnitudes = snapshot.magnitudes
        let argmax = magnitudes.enumerated().max { $0.element < $1.element }?.offset ?? -1
        XCTAssertGreaterThan(argmax, 0)

        // 1 kHz sits in bin round(1000 / (44100/2048)) = 46; leakage across
        // the Hann window may shift the winner by a band or two.
        let binHz = snapshot.sampleRate / 2048
        let expectedBand = bandContainingBin(Int((1_000 / binHz).rounded()), snapshot: snapshot)
        XCTAssertLessThan(abs(argmax - expectedBand), 3, "1 kHz tone landed in band \(argmax), expected ~\(expectedBand)")

        // A full-scale tone normalizes close to the top of the display range.
        XCTAssertGreaterThan(magnitudes[argmax], 0.7)
    }

    func testTwoTonesLandInSeparateBands() {
        let analyzer = SpectrumAnalyzer()
        analyzer.configure(sampleRate: 44_100, channels: 2, bytesPerFrame: 8, bitsPerChannel: 32, alignedHigh: true)
        // 100 Hz on the left, 10 kHz on the right: the mid signal (L+R)/2
        // carries both, so two distinct bands must light up.
        var values = [(Float, Float)]()
        let period = 441
        for i in 0..<(period * 10) {
            let l = Float(sin(2 * .pi * 100 * Double(i) / 44_100))
            let r = Float(sin(2 * .pi * 10_000 * Double(i) / 44_100))
            values.append((l, r))
        }
        var bytes = make32BitStereoFrames(values, frameCount: values.count)
        bytes.withUnsafeMutableBytes { analyzer.feed($0.baseAddress!, byteCount: $0.count) }

        guard let snapshot = analyzer.snapshot() else { return XCTFail("no snapshot") }
        let binHz = snapshot.sampleRate / 2048
        let lowBand = bandContainingBin(Int((100 / binHz).rounded()), snapshot: snapshot)
        let highBand = bandContainingBin(Int((10_000 / binHz).rounded()), snapshot: snapshot)
        XCTAssertNotEqual(lowBand, highBand)

        // The two loudest bands must be the ones hosting the tones (allowing
        // a band of slack for leakage).
        let sorted = snapshot.magnitudes.enumerated().sorted { $0.element > $1.element }.prefix(4).map(\.offset)
        XCTAssertTrue(sorted.contains { abs($0 - lowBand) <= 1 }, "100 Hz band missing from \(sorted)")
        XCTAssertTrue(sorted.contains { abs($0 - highBand) <= 1 }, "10 kHz band missing from \(sorted)")
    }

    // MARK: - Level meter

    func testLevelMeterFullScaleSine() {
        let analyzer = SpectrumAnalyzer()
        analyzer.configure(sampleRate: 44_100, channels: 2, bytesPerFrame: 8, bitsPerChannel: 32, alignedHigh: true)
        // 200 ms: the ~100 ms RMS window closes twice.
        feedSine(to: analyzer, frequency: 1_000, sampleRate: 44_100, frames: 8_820)

        let levels = analyzer.levelSnapshot()
        XCTAssertNotNil(levels)
        guard let levels else { return }
        // A full-scale sine: peak ~1.0, RMS ~1/sqrt(2), crest ~sqrt(2).
        XCTAssertGreaterThan(levels.truePeak, 0.99)
        XCTAssertLessThan(levels.truePeak, 1.01)
        XCTAssertEqual(levels.rms, Float(1 / sqrt(2)), accuracy: 0.02)
        XCTAssertEqual(levels.crestFactor, Float(sqrt(2)), accuracy: 0.06)
    }

    func testLevelMeterSilence() {
        let analyzer = SpectrumAnalyzer()
        analyzer.configure(sampleRate: 44_100, channels: 2, bytesPerFrame: 8, bitsPerChannel: 32, alignedHigh: true)
        var silence = [UInt8](repeating: 0, count: 8_820 * 8)
        silence.withUnsafeMutableBytes { analyzer.feed($0.baseAddress!, byteCount: $0.count) }

        let levels = analyzer.levelSnapshot()
        XCTAssertNotNil(levels)
        XCTAssertEqual(levels?.truePeak ?? 1, 0, accuracy: 1e-6)
        // Silence reports crest 0 rather than infinity so the UI can dash it.
        XCTAssertEqual(levels?.crestFactor ?? 1, 0, accuracy: 1e-6)
    }

    // MARK: - Sample decoding math

    /// 24-in-32 high-aligned and low-aligned containers must decode to the
    /// same full-scale amplitude; the meter rides on this math.
    func test24BitAlignmentDecoding() {
        let fullScale = (1 << 23) - 1

        for alignedHigh in [true, false] {
            let analyzer = SpectrumAnalyzer()
            analyzer.configure(sampleRate: 44_100, channels: 1, bytesPerFrame: 4, bitsPerChannel: 24, alignedHigh: alignedHigh)
            var bytes = [UInt8]()
            for _ in 0..<5_000 {
                let raw: UInt32 = alignedHigh ? UInt32(fullScale) << 8 : UInt32(fullScale)
                bytes.append(UInt8(raw & 0xFF))
                bytes.append(UInt8((raw >> 8) & 0xFF))
                bytes.append(UInt8((raw >> 16) & 0xFF))
                bytes.append(UInt8((raw >> 24) & 0xFF))
            }
            bytes.withUnsafeMutableBytes { analyzer.feed($0.baseAddress!, byteCount: $0.count) }
            let levels = analyzer.levelSnapshot()
            XCTAssertGreaterThan(levels?.truePeak ?? 0, 0.999, "alignedHigh=\(alignedHigh) failed to decode full scale")
        }
    }

    func test24BitPackedDecoding() {
        let analyzer = SpectrumAnalyzer()
        analyzer.configure(sampleRate: 44_100, channels: 1, bytesPerFrame: 3, bitsPerChannel: 24, alignedHigh: false)
        let fullScale = (1 << 23) - 1
        var bytes = [UInt8]()
        for _ in 0..<5_000 {
            bytes.append(UInt8(fullScale & 0xFF))
            bytes.append(UInt8((fullScale >> 8) & 0xFF))
            bytes.append(UInt8((fullScale >> 16) & 0xFF))
        }
        bytes.withUnsafeMutableBytes { analyzer.feed($0.baseAddress!, byteCount: $0.count) }
        XCTAssertGreaterThan(analyzer.levelSnapshot()?.truePeak ?? 0, 0.999)
    }

    // MARK: - DoP marker integrity

    /// Builds valid DoP frames for the 32-bit container: each stereo frame is
    /// two little-endian UInt32 words (L then R), each word
    /// `((marker << 16) | b0 << 8 | b1) << 8` with the marker alternating
    /// 0x05/0xFA per frame.
    private func makeDoP32Frames(frameCount: Int, forceMarker: UInt32? = nil) -> [UInt8] {
        var bytes = [UInt8]()
        bytes.reserveCapacity(frameCount * 8)
        for frame in 0..<frameCount {
            let marker = forceMarker ?? (frame % 2 == 0 ? UInt32(0x05) : UInt32(0xFA))
            for _ in 0..<2 {
                let word = ((marker << 16) | UInt32(0x69) << 8 | UInt32(0x69)) << 8
                bytes.append(UInt8(word & 0xFF))
                bytes.append(UInt8((word >> 8) & 0xFF))
                bytes.append(UInt8((word >> 16) & 0xFF))
                bytes.append(UInt8((word >> 24) & 0xFF))
            }
        }
        return bytes
    }

    private func makeNonSilentDoP32Frames(frameCount: Int) -> [UInt8] {
        var bytes = [UInt8]()
        bytes.reserveCapacity(frameCount * 8)
        for frame in 0..<frameCount {
            let marker: UInt32 = frame % 2 == 0 ? 0x05 : 0xFA
            let word = ((marker << 16) | (UInt32(0xFF) << 8) | UInt32(0xFF)) << 8
            for _ in 0..<2 {
                bytes.append(UInt8(word & 0xFF))
                bytes.append(UInt8((word >> 8) & 0xFF))
                bytes.append(UInt8((word >> 16) & 0xFF))
                bytes.append(UInt8((word >> 24) & 0xFF))
            }
        }
        return bytes
    }

    func testDoPRMSWindowUsesDecodedRate() {
        let analyzer = SpectrumAnalyzer()
        analyzer.configure(
            sampleRate: 176_400, channels: 2, bytesPerFrame: 8,
            bitsPerChannel: 32, alignedHigh: true, dop: true, dsdRate: 2_822_400
        )
        let chunkFrames = 512
        var chunk = makeNonSilentDoP32Frames(frameCount: chunkFrames)
        var totalDoPFrames = 0
        var firstNonzeroRMS: Int?
        while totalDoPFrames < 100_000 {
            chunk.withUnsafeMutableBytes { analyzer.feed($0.baseAddress!, byteCount: $0.count) }
            totalDoPFrames += chunkFrames
            if let rms = analyzer.levelSnapshot()?.rms, rms > 0.001 {
                firstNonzeroRMS = totalDoPFrames
                break
            }
        }
        guard let firstNonzeroRMS else {
            return XCTFail("DoP RMS window did not publish nonzero output")
        }
        // The decoded rate is 88.2 kHz, so a 100 ms window is 8,820 decoded
        // frames (about 17,640 DoP frames), not the 176.4 kHz carrier rate.
        XCTAssertGreaterThanOrEqual(firstNonzeroRMS, 16_000)
        XCTAssertLessThan(firstNonzeroRMS, 20_000)
    }

    func testValidDoPMarkersPassIntegrity() {
        let analyzer = SpectrumAnalyzer()
        analyzer.configure(
            sampleRate: 176_400, channels: 2, bytesPerFrame: 8,
            bitsPerChannel: 32, alignedHigh: true, dop: true, dsdRate: 2_822_400
        )
        var bytes = makeDoP32Frames(frameCount: 32)
        bytes.withUnsafeMutableBytes { analyzer.feed($0.baseAddress!, byteCount: $0.count) }

        let integrity = analyzer.dopMarkerIntegrity()
        XCTAssertEqual(integrity?.checked, 64)
        XCTAssertEqual(integrity?.violated, 0)
    }

    func testBrokenDoPMarkersCountViolations() {
        let analyzer = SpectrumAnalyzer()
        analyzer.configure(
            sampleRate: 176_400, channels: 2, bytesPerFrame: 8,
            bitsPerChannel: 32, alignedHigh: true, dop: true, dsdRate: 2_822_400
        )
        // DoP markers alternate per frame - even frames carry 0x05 on both
        // channels, odd frames 0xFA (Output.renderDoP uses one marker per
        // frame for both channels). Freezing the marker on 0x05 therefore
        // leaves frame 0 and every even frame legal, and violates on both
        // channels for the 16 odd frames: 32 of the 64 checked words.
        var bytes = makeDoP32Frames(frameCount: 32, forceMarker: 0x05)
        bytes.withUnsafeMutableBytes { analyzer.feed($0.baseAddress!, byteCount: $0.count) }

        let integrity = analyzer.dopMarkerIntegrity()
        XCTAssertEqual(integrity?.checked, 64)
        XCTAssertEqual(integrity?.violated, 32)
    }

    func testDoPIntegrityNilInPCMMode() {
        let analyzer = SpectrumAnalyzer()
        analyzer.configure(sampleRate: 44_100, channels: 2, bytesPerFrame: 8, bitsPerChannel: 32, alignedHigh: true)
        XCTAssertNil(analyzer.dopMarkerIntegrity())
    }

    func test24BitPackedDoPIntegrity() {
        let analyzer = SpectrumAnalyzer()
        analyzer.configure(
            sampleRate: 176_400, channels: 2, bytesPerFrame: 6,
            bitsPerChannel: 24, alignedHigh: false, dop: true, dsdRate: 2_822_400
        )
        // Per channel: bytes [b1, b0, marker] little-endian.
        var bytes = [UInt8]()
        for frame in 0..<16 {
            let marker: UInt8 = frame % 2 == 0 ? 0x05 : 0xFA
            for _ in 0..<2 {
                bytes.append(0x69) // b1
                bytes.append(0x69) // b0
                bytes.append(marker)
            }
        }
        bytes.withUnsafeMutableBytes { analyzer.feed($0.baseAddress!, byteCount: $0.count) }

        let integrity = analyzer.dopMarkerIntegrity()
        XCTAssertEqual(integrity?.checked, 32)
        XCTAssertEqual(integrity?.violated, 0)
    }

    func testDoPSnapshotReportsDecodedSource() {
        let analyzer = SpectrumAnalyzer()
        analyzer.configure(
            sampleRate: 176_400, channels: 2, bytesPerFrame: 8,
            bitsPerChannel: 32, alignedHigh: true, dop: true, dsdRate: 2_822_400
        )
        // Enough frames to cross the analysis threshold at the decoded rate.
        var bytes = makeDoP32Frames(frameCount: 2_048)
        bytes.withUnsafeMutableBytes { analyzer.feed($0.baseAddress!, byteCount: $0.count) }

        let snapshot = analyzer.snapshot()
        XCTAssertEqual(snapshot?.decodedFromDSD, true)
        XCTAssertEqual(snapshot?.dsdRate, 2_822_400)
        // The tap decodes to the shared-mode PCM rate.
        XCTAssertEqual(snapshot?.sampleRate ?? 0, 88_200)
    }

    // MARK: - Reset

    func testResetClearsEverything() {
        let analyzer = SpectrumAnalyzer()
        analyzer.configure(
            sampleRate: 176_400, channels: 2, bytesPerFrame: 8,
            bitsPerChannel: 32, alignedHigh: true, dop: true, dsdRate: 2_822_400
        )
        // 2,048 DoP frames is the count the snapshot test relies on to cross
        // the analysis threshold at the decoded rate; fewer frames decode to
        // too little PCM for a snapshot to exist, which would make the
        // pre-reset XCTAssertNotNil below vacuous.
        var bytes = makeDoP32Frames(frameCount: 2_048)
        bytes.withUnsafeMutableBytes { analyzer.feed($0.baseAddress!, byteCount: $0.count) }
        XCTAssertNotNil(analyzer.snapshot())

        analyzer.reset()
        XCTAssertNil(analyzer.snapshot())
        XCTAssertNil(analyzer.dopMarkerIntegrity())
        XCTAssertNil(analyzer.levelSnapshot())
    }
}