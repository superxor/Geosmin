import XCTest

@testable import DirectAudio

/// The EBU-style phase correlation meter and Lissajous trail. The correlation
/// value is what users read to judge stereo compatibility, so its behavior on
/// mono, inverted, and uncorrelated material is pinned here.
final class PhaseMeterTests: XCTestCase {
    private func makeConfiguredMeter(sampleRate: Double = 44_100, channels: Int = 2) -> PhaseMeter {
        let meter = PhaseMeter()
        meter.configure(sampleRate: sampleRate, channels: channels)
        return meter
    }

    private func push(_ meter: PhaseMeter, frames: Int, generator: (Int) -> (Float, Float)) {
        for i in 0..<frames {
            let (l, r) = generator(i)
            meter.pushStereo(left: l, right: r)
        }
    }

    func testSnapshotNilBeforeConfigure() {
        XCTAssertNil(PhaseMeter().snapshot())
    }

    func testMonoContentReadsPlusOne() {
        let meter = makeConfiguredMeter()
        let frames = 44_100 * 2
        push(meter, frames: frames) { i in
            let v = sin(Float(i) * 0.01)
            return (v, v)
        }
        let snapshot = meter.snapshot()
        XCTAssertEqual(snapshot?.correlation ?? 0, 1.0, accuracy: 0.01)
        XCTAssertEqual(snapshot?.isStereo, true)
    }

    func testInvertedContentReadsMinusOne() {
        let meter = makeConfiguredMeter()
        push(meter, frames: 88_200) { i in
            let v = sin(Float(i) * 0.01)
            return (v, -v)
        }
        let snapshot = meter.snapshot()
        XCTAssertEqual(snapshot?.correlation ?? 0, -1.0, accuracy: 0.01)
    }

    func testUncorrelatedContentReadsNearZero() {
        let meter = makeConfiguredMeter()
        // Deterministic independent sequences: a sine on the left, a
        // different-frequency square-ish pattern on the right. Over a ~2 s
        // EMA window their product averages to ~0.
        var state: UInt64 = 0x12345678
        push(meter, frames: 44_100 * 2) { i in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let l = sin(Float(i) * 0.013)
            let r = Float(Int32(bitPattern: UInt32(truncatingIfNeeded: state >> 33)) ) / Float(Int32.max) * 0.5
            return (l, r)
        }
        let snapshot = meter.snapshot()
        XCTAssertLessThan(abs(snapshot?.correlation ?? 1), 0.1)
    }

    func testSilenceReadsZero() {
        let meter = makeConfiguredMeter()
        push(meter, frames: 44_100) { _ in (0, 0) }
        let snapshot = meter.snapshot()
        // No energy: the denominator guard reports 0 rather than NaN.
        XCTAssertEqual(snapshot?.correlation ?? 1, 0.0, accuracy: 1e-6)
        XCTAssertTrue(snapshot?.correlation.isFinite == true)
    }

    func testMonoStreamSnapshot() {
        let meter = makeConfiguredMeter(channels: 1)
        push(meter, frames: 1000) { i in (sin(Float(i) * 0.01), 0) }
        let snapshot = meter.snapshot()
        XCTAssertEqual(snapshot?.isStereo, false)
        XCTAssertEqual(snapshot?.pointCount, 0)
        XCTAssertEqual(snapshot?.correlation, 0)
    }

    /// The trail decimates the stream to ~32 kHz so the displayed window is
    /// stable across rates: at 768 kHz the stride is 24 frames per point.
    func testTrailDecimationStride() {
        let meter = makeConfiguredMeter(sampleRate: 768_000)
        push(meter, frames: 24 * 100) { i in
            let v = sin(Float(i) * 0.001)
            return (v, v * 0.5)
        }
        let snapshot = meter.snapshot()
        XCTAssertEqual(snapshot?.pointCount, 100)
        // 100 points * 24-frame stride / 768 kHz = 3.125 ms window.
        XCTAssertEqual(snapshot?.windowSeconds ?? 0, 24 * 100 / 768_000, accuracy: 1e-9)
    }

    func testTrailFillsAndStopsAtCapacity() {
        let meter = makeConfiguredMeter()
        // 44.1 kHz -> stride 1; push well past the 1024-point ring.
        push(meter, frames: 5_000) { i in
            let v = sin(Float(i) * 0.01)
            return (v, v)
        }
        let snapshot = meter.snapshot()
        XCTAssertEqual(snapshot?.pointCount, 1_024)
        XCTAssertEqual(snapshot?.left.count, 1_024)
        XCTAssertEqual(snapshot?.right.count, 1_024)
    }

    func testFullScaleHasMinimumFloor() {
        let meter = makeConfiguredMeter()
        push(meter, frames: 1000) { _ in (0.001, -0.001) }
        let snapshot = meter.snapshot()
        // Quiet material still fills the display: autoscale never drops below
        // the minimum full-scale amplitude.
        XCTAssertGreaterThanOrEqual(snapshot?.fullScale ?? 0, 0.02)
    }

    func testResetClearsTrail() {
        let meter = makeConfiguredMeter()
        push(meter, frames: 500) { i in
            let v = sin(Float(i) * 0.01)
            return (v, v)
        }
        meter.reset()
        let snapshot = meter.snapshot()
        XCTAssertEqual(snapshot?.pointCount, 0)
        XCTAssertEqual(snapshot?.correlation ?? 1, 0.0, accuracy: 1e-6)
    }

    func testConcurrentSnapshotsAndPushesAreSafe() {
        let meter = makeConfiguredMeter(sampleRate: 32_000)
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            for i in 0..<5_000 {
                let value = Float(i % 1_000) / 1_000
                meter.pushStereo(left: value, right: value * 0.5)
            }
            group.leave()
        }
        for _ in 0..<5_000 {
            _ = meter.snapshot()
        }
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
        let snapshot = meter.snapshot()
        XCTAssertEqual(snapshot?.left.count, snapshot?.pointCount)
        XCTAssertEqual(snapshot?.right.count, snapshot?.pointCount)
    }
}