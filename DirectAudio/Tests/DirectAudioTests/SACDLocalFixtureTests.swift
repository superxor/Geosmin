import XCTest

@testable import DirectAudio

/// Golden tests against real multi-track containers. The fixtures live in the
/// repo's gitignored `samples/` directory (a 2.9 GB SACD ISO and a few DSF
/// files), so these tests skip themselves wherever the files are absent - CI
/// and fresh clones stay green, while a machine with the samples exercises the
/// full CSACD stack: ISO9660/SACD parsing, TOC, DST decompression, and the
/// 256-tap decimation filter end to end.
///
/// Point `GEOSMIN_SACD_ISO` / `GEOSMIN_DSF` at any file to run them against
/// different media.
final class SACDLocalFixtureTests: XCTestCase {
    /// The repo root, derived from this file's location:
    /// .../Geosmin-MacOS/DirectAudio/Tests/DirectAudioTests/<this file>.
    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // DirectAudioTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // DirectAudio
            .deletingLastPathComponent() // Geosmin-MacOS
    }

    private var sacdISOURL: URL? {
        if let override = ProcessInfo.processInfo.environment["GEOSMIN_SACD_ISO"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        let candidate = repoRoot
            .appendingPathComponent("samples/Bach - The Great Transcriptions etc. - London Symphony Orchestra, Leopold Stokowski (2016) [SACD]/Bach Transcriptions.iso")
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    private var dsfURL: URL? {
        if let override = ProcessInfo.processInfo.environment["GEOSMIN_DSF"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        let samples = repoRoot.appendingPathComponent("samples")
        let entries = (try? FileManager.default.contentsOfDirectory(at: samples, includingPropertiesForKeys: nil)) ?? []
        return entries.first { $0.pathExtension.lowercased() == "dsf" }
    }

    // MARK: - SACD ISO

    func testSACDISOProbeAndTOC() throws {
        guard let iso = sacdISOURL else {
            throw XCTSkip("No SACD ISO fixture (drop one into samples/ or set GEOSMIN_SACD_ISO)")
        }
        XCTAssertTrue(SACDISOProbe.isSACDISO(iso))

        guard let disc = SACDISOProbe.probe(iso) else {
            XCTFail("SACDISOProbe.probe returned nil for \(iso.lastPathComponent)")
            return
        }
        XCTAssertFalse(disc.tracks.isEmpty, "disc TOC has no tracks")
        XCTAssertEqual(disc.channels, 2, "expected the stereo area")
        XCTAssertEqual(disc.sampleRate, 2_822_400, "expected DSD64")
        // Track indices must be contiguous from 1 for the decoder's sake.
        let numbers = disc.tracks.map(\.trackNumber)
        XCTAssertEqual(numbers, Array(1...numbers.count))
        // Durations must be plausible and ordered like the TOC.
        for track in disc.tracks {
            XCTAssertGreaterThan(track.duration, 0, "track \(track.trackNumber) has no duration")
        }
    }

    func testSACDTrackDecodesNonSilentPCM() throws {
        guard let iso = sacdISOURL else {
            throw XCTSkip("No SACD ISO fixture (drop one into samples/ or set GEOSMIN_SACD_ISO)")
        }
        guard let disc = SACDISOProbe.probe(iso), let first = disc.tracks.first else {
            XCTFail("Could not probe the fixture disc")
            return
        }

        let decoder = try SACDPCMDecoder(url: iso, trackNumber: first.trackNumber)
        // The decoder's own duration must agree with the TOC within a second.
        XCTAssertGreaterThan(decoder.duration, 0)
        XCTAssertLessThan(abs(decoder.duration - first.duration), 1.0,
                          "decoder duration \(decoder.duration) disagrees with TOC \(first.duration)")

        // Decode up to 30 seconds and require real audio energy somewhere in
        // that window: a broken DST path or wrong area would come out as
        // silence or as uncorrelated noise. The check is window-based because
        // fixtures can legitimately open quietly - the Bach fixture's track 1
        // starts near -65 dBFS and builds over the first ~8 seconds - so
        // "the first two seconds must be loud" would false-fail on real music.
        // The L/R correlation separates the two failure modes the DST decoder
        // has actually exhibited: real stereo music correlates ~0.7+, while
        // the 2.0.1 arithmetic-decoder regression decoded to flat uncorrelated
        // noise (~0.01).
        let scanSeconds = 30
        let framesPerBatch = 88_200
        var totalFrames = 0
        var maxWindowRMS: Double = 0
        var sumLR = 0.0, sumLL = 0.0, sumRR = 0.0
        var left = [Float](repeating: 0, count: framesPerBatch)
        var right = [Float](repeating: 0, count: framesPerBatch)
        while totalFrames < framesPerBatch * scanSeconds {
            let got = left.withUnsafeMutableBufferPointer { lBuf in
                right.withUnsafeMutableBufferPointer { rBuf in
                    decoder.readPCM(left: lBuf.baseAddress!, right: rBuf.baseAddress!, maxFrames: framesPerBatch)
                }
            }
            if got == 0 { break }
            var windowSumSquares = 0.0
            for i in 0..<got {
                let lv = Double(left[i])
                let rv = Double(right[i])
                sumLR += lv * rv
                sumLL += lv * lv
                sumRR += rv * rv
                windowSumSquares += lv * lv + rv * rv
            }
            maxWindowRMS = max(maxWindowRMS, (windowSumSquares / Double(got * 2)).squareRoot())
            totalFrames += got
        }
        XCTAssertGreaterThan(totalFrames, framesPerBatch, "track decoded almost nothing")
        XCTAssertGreaterThan(maxWindowRMS, 0.001,
                             "decoded track is silent within the first \(scanSeconds) s")
        let correlationDenominator = (sumLL * sumRR).squareRoot()
        let correlation = correlationDenominator > 0 ? sumLR / correlationDenominator : 0
        XCTAssertGreaterThan(correlation, 0.3,
                             "decoded track looks like uncorrelated noise (L/R correlation \(correlation)) - the DST arithmetic decoder may be desynced")
    }

    func testSACDSeekIsStable() throws {
        guard let iso = sacdISOURL else {
            throw XCTSkip("No SACD ISO fixture (drop one into samples/ or set GEOSMIN_SACD_ISO)")
        }
        guard let disc = SACDISOProbe.probe(iso), let first = disc.tracks.first,
              first.duration > 30 else {
            throw XCTSkip("Fixture track too short to seek meaningfully")
        }
        let decoder = try SACDPCMDecoder(url: iso, trackNumber: first.trackNumber)
        let target = first.duration / 2
        XCTAssertTrue(decoder.seek(to: target), "seek to \(target)s failed")
        // Position must land near the target (the C layer snaps to decodable
        // boundaries; a second of slack covers filter priming).
        XCTAssertLessThan(abs(decoder.position - target), 1.0)

        var out = [Float](repeating: 0, count: 44_100)
        let got = out.withUnsafeMutableBufferPointer { buf in
            decoder.readPCM(left: buf.baseAddress!, right: buf.baseAddress!, maxFrames: 44_100)
        }
        XCTAssertGreaterThan(got, 0)
        let peak = out.prefix(got).map(abs).max() ?? 0
        XCTAssertGreaterThan(peak, 0.001, "audio after seek is silent")
    }

    // MARK: - DSF

    func testDSFOpensAndReads() throws {
        guard let dsf = dsfURL else {
            throw XCTSkip("No DSF fixture (drop one into samples/ or set GEOSMIN_DSF)")
        }
        let source = try DirectDecode.openSource(dsf)
        XCTAssertNotNil(source.signal.dsdRate, "DSF source should report a DSD rate")
        XCTAssertEqual(source.signal.transport, "dop")
        XCTAssertGreaterThan(source.duration, 0)

        var buffer = [UInt8](repeating: 0, count: 4096)
        let got = buffer.withUnsafeMutableBufferPointer { buf in
            source.readDSD(left: buf.baseAddress!, right: buf.baseAddress!, count: buf.count)
        }
        XCTAssertGreaterThan(got, 0, "DSF readDSD returned nothing")
    }
}