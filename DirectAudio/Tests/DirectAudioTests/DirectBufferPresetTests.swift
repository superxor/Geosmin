import XCTest

@testable import DirectAudio

/// The buffer-size presets drive the IOProc callback slice; the numbers are
/// the app's stability/latency contract, so they are pinned here (including
/// the DoP-carrier boundary that forces the larger base target).
final class DirectBufferPresetTests: XCTestCase {
    func testAutomaticTargets() {
        XCTAssertEqual(DirectBufferPreset.automatic.targetFrames(rate: 44_100), 512)
        XCTAssertEqual(DirectBufferPreset.automatic.targetFrames(rate: 176_400), 512)
        // The boundary is inclusive: 352.8 kHz (DSD128 over DoP) is already
        // in the large-slice regime.
        XCTAssertEqual(DirectBufferPreset.automatic.targetFrames(rate: 352_800), 2048)
        XCTAssertEqual(DirectBufferPreset.automatic.targetFrames(rate: 705_600), 2048)
    }

    func testLowLatencyHalvesTheBase() {
        XCTAssertEqual(DirectBufferPreset.lowLatency.targetFrames(rate: 44_100), 256)
        XCTAssertEqual(DirectBufferPreset.lowLatency.targetFrames(rate: 705_600), 1024)
    }

    func testStableDoublesTheBase() {
        XCTAssertEqual(DirectBufferPreset.stable.targetFrames(rate: 44_100), 1024)
        XCTAssertEqual(DirectBufferPreset.stable.targetFrames(rate: 705_600), 4096)
    }

    /// The app stores the rawValue in UserDefaults; an unknown or missing
    /// value must fall back to .automatic, so the round trip matters.
    func testRawValueRoundTrip() {
        for preset in DirectBufferPreset.allCases {
            XCTAssertEqual(DirectBufferPreset(rawValue: preset.rawValue), preset)
        }
        XCTAssertNil(DirectBufferPreset(rawValue: "nonsense"))
    }
}
