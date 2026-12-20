import XCTest

@testable import DirectAudio

/// The format descriptions the player bar and signal-path badge show. These
/// strings are the user's only window into what the DAC is actually playing,
/// so the formatting rules (rate suffixes, DSD multiples, bit-perfect claim)
/// are pinned here.
final class DirectSignalTests: XCTestCase {
    func testPCMSummaryAndMarker() {
        let signal = DirectSignal(
            sampleRate: 44_100, channels: 2, sourceChannels: 2, bitDepth: 16,
            bitPerfect: true, transport: "pcm", dsdRate: nil
        )
        XCTAssertEqual(signal.summary, "44.1 kHz / 16-bit, bit-perfect")
        XCTAssertEqual(signal.marker, "Direct")
    }

    func testPCMNotBitPerfectSummary() {
        let signal = DirectSignal(
            sampleRate: 48_000, channels: 2, sourceChannels: 2, bitDepth: 24,
            bitPerfect: false, transport: "pcm", dsdRate: nil
        )
        XCTAssertEqual(signal.summary, "48 kHz / 24-bit, not bit-perfect")
    }

    func testDoPSummaryAndMarker() {
        // DSD64 rides DoP at 16x the PCM rate: 2.8224 MHz / 16 = 176.4 kHz.
        let signal = DirectSignal(
            sampleRate: 176_400, channels: 2, sourceChannels: 2, bitDepth: 24,
            bitPerfect: true, transport: "dop", dsdRate: 2_822_400
        )
        XCTAssertEqual(signal.summary, "DSD64 via DoP at 176.4 kHz, bit-perfect")
        XCTAssertEqual(signal.marker, "DoP 176.4 kHz")
    }

    func testDoPHigherRates() {
        let dsd128 = DirectSignal(
            sampleRate: 352_800, channels: 2, sourceChannels: 2, bitDepth: 24,
            bitPerfect: true, transport: "dop", dsdRate: 5_644_800
        )
        XCTAssertEqual(dsd128.summary, "DSD128 via DoP at 352.8 kHz, bit-perfect")

        let dsd256 = DirectSignal(
            sampleRate: 705_600, channels: 2, sourceChannels: 2, bitDepth: 24,
            bitPerfect: true, transport: "dop", dsdRate: 11_289_600
        )
        XCTAssertEqual(dsd256.summary, "DSD256 via DoP at 705.6 kHz, bit-perfect")
        XCTAssertEqual(dsd256.marker, "DoP 705.6 kHz")
    }

    /// Rates that land on a whole kHz must not show a trailing ".0".
    func testRateFormatting() {
        let whole = DirectSignal(
            sampleRate: 768_000, channels: 2, sourceChannels: 2, bitDepth: 32,
            bitPerfect: true, transport: "pcm", dsdRate: nil
        )
        XCTAssertEqual(whole.summary, "768 kHz / 32-bit, bit-perfect")

        let fractional = DirectSignal(
            sampleRate: 88_200, channels: 2, sourceChannels: 2, bitDepth: 24,
            bitPerfect: true, transport: "pcm", dsdRate: nil
        )
        XCTAssertEqual(fractional.summary, "88.2 kHz / 24-bit, bit-perfect")
    }

    func testMatches() {
        let base = DirectSignal(
            sampleRate: 44_100, channels: 2, sourceChannels: 2, bitDepth: 16,
            bitPerfect: true, transport: "pcm", dsdRate: nil
        )
        XCTAssertTrue(base.matches(base))
        XCTAssertFalse(base.matches(nil))

        let differentRate = DirectSignal(
            sampleRate: 48_000, channels: 2, sourceChannels: 2, bitDepth: 16,
            bitPerfect: true, transport: "pcm", dsdRate: nil
        )
        XCTAssertFalse(base.matches(differentRate))

        // bitPerfect is not part of the stream-format identity: the same
        // format negotiated differently still counts as "the same signal"
        // for splice decisions.
        let notPerfect = DirectSignal(
            sampleRate: 44_100, channels: 2, sourceChannels: 2, bitDepth: 16,
            bitPerfect: false, transport: "pcm", dsdRate: nil
        )
        XCTAssertTrue(base.matches(notPerfect))

        let differentDepth = DirectSignal(
            sampleRate: 44_100, channels: 2, sourceChannels: 2, bitDepth: 24,
            bitPerfect: true, transport: "pcm", dsdRate: nil
        )
        XCTAssertFalse(base.matches(differentDepth))

        // sourceChannels is not part of the identity either: a 5.1 file
        // truncated to front L/R presents the same stereo signal the DAC
        // receives, so splicing it with a stereo track must not restart.
        let truncated = DirectSignal(
            sampleRate: 44_100, channels: 2, sourceChannels: 6, bitDepth: 16,
            bitPerfect: true, transport: "pcm", dsdRate: nil
        )
        XCTAssertTrue(base.matches(truncated))
        XCTAssertTrue(truncated.matches(base))
    }

    /// Multichannel files reach the DAC as front left/right only; the player
    /// must be able to tell the listener which channels the file carried.
    func testMultichannelSourceReportsTruncation() {
        let fiveOne = DirectSignal(
            sampleRate: 48_000, channels: 2, sourceChannels: 6, bitDepth: 24,
            bitPerfect: true, transport: "pcm", dsdRate: nil
        )
        XCTAssertEqual(fiveOne.channels, 2)
        XCTAssertEqual(fiveOne.sourceChannels, 6)

        let stereo = DirectSignal(
            sampleRate: 44_100, channels: 2, sourceChannels: 2, bitDepth: 16,
            bitPerfect: true, transport: "pcm", dsdRate: nil
        )
        XCTAssertEqual(stereo.sourceChannels, stereo.channels)
    }
}