import XCTest

@testable import DirectAudio

/// Lock-free byte ring between the decode thread and the render callback.
/// These tests pin the data-path contract: exact bytes in, exact bytes out,
/// wrap-around transparency, partial writes when full, and the discard/reset
/// control paths the seek and halt flows depend on.
final class ByteRingTests: XCTestCase {
    func testCapacityRoundsUpToPowerOfTwo() {
        XCTAssertEqual(ByteRing(capacity: 1).capacity, 1)
        XCTAssertEqual(ByteRing(capacity: 1000).capacity, 1024)
        XCTAssertEqual(ByteRing(capacity: 1024).capacity, 1024)
        XCTAssertEqual(ByteRing(capacity: 1025).capacity, 2048)
    }

    func testWriteReadRoundTrip() {
        let ring = ByteRing(capacity: 256)
        let payload = (0..<100).map { UInt8($0 % 251) }
        XCTAssertEqual(ring.write(payload, offset: 0), 100)
        XCTAssertEqual(ring.count, 100)
        XCTAssertFalse(ring.isEmpty)

        var buffer = [UInt8](repeating: 0, count: 100)
        let got = buffer.withUnsafeMutableBytes { ring.read(into: $0.baseAddress!, count: 100) }
        XCTAssertEqual(got, 100)
        XCTAssertEqual(buffer, payload)
        XCTAssertTrue(ring.isEmpty)
        XCTAssertEqual(ring.count, 0)
    }

    func testWrapAroundTransparency() {
        // Force the write cursor near the end of the ring, then write across
        // the wrap point: the consumer must see one contiguous sequence.
        let ring = ByteRing(capacity: 64)
        let filler = [UInt8](repeating: 0xAA, count: 60)
        XCTAssertEqual(ring.write(filler, offset: 0), 60)

        var drain = [UInt8](repeating: 0, count: 60)
        _ = drain.withUnsafeMutableBytes { ring.read(into: $0.baseAddress!, count: 60) }

        let payload = (0..<30).map { UInt8(0x10 + $0) }
        XCTAssertEqual(ring.write(payload, offset: 0), 30)
        var out = [UInt8](repeating: 0, count: 30)
        let got = out.withUnsafeMutableBytes { ring.read(into: $0.baseAddress!, count: 30) }
        XCTAssertEqual(got, 30)
        XCTAssertEqual(out, payload)
    }

    func testPartialWriteWhenFull() {
        let ring = ByteRing(capacity: 64)
        let payload = [UInt8](repeating: 0x5A, count: 100)
        // Only 64 bytes fit; the rest must be reported as unwritten, not lost
        // silently or corrupting the ring.
        XCTAssertEqual(ring.write(payload, offset: 0), 64)
        XCTAssertEqual(ring.count, 64)

        var out = [UInt8](repeating: 0, count: 64)
        _ = out.withUnsafeMutableBytes { ring.read(into: $0.baseAddress!, count: 64) }
        XCTAssertEqual(out, Array(payload.prefix(64)))
    }

    func testReadLargerThanAvailableReturnsOnlyAvailable() {
        let ring = ByteRing(capacity: 64)
        let payload = [UInt8](repeating: 0x33, count: 10)
        _ = ring.write(payload, offset: 0)
        var out = [UInt8](repeating: 0xFF, count: 32)
        let got = out.withUnsafeMutableBytes { ring.read(into: $0.baseAddress!, count: 32) }
        XCTAssertEqual(got, 10)
        XCTAssertEqual(Array(out.prefix(10)), payload)
    }

    func testEmptyReadReturnsZero() {
        let ring = ByteRing(capacity: 64)
        var out = [UInt8](repeating: 0, count: 8)
        let got = out.withUnsafeMutableBytes { ring.read(into: $0.baseAddress!, count: 8) }
        XCTAssertEqual(got, 0)
        XCTAssertTrue(ring.isEmpty)
    }

    func testTotalsTrackProgress() {
        let ring = ByteRing(capacity: 256)
        XCTAssertEqual(ring.totalWritten, 0)
        XCTAssertEqual(ring.totalRead, 0)

        let a = [UInt8](repeating: 0x01, count: 40)
        let b = [UInt8](repeating: 0x02, count: 60)
        _ = ring.write(a, offset: 0)
        _ = ring.write(b, offset: 0)
        XCTAssertEqual(ring.totalWritten, 100)

        var out = [UInt8](repeating: 0, count: 40)
        _ = out.withUnsafeMutableBytes { ring.read(into: $0.baseAddress!, count: 40) }
        XCTAssertEqual(ring.totalRead, 40)
        XCTAssertEqual(out, Array(a))

        _ = out.withUnsafeMutableBytes { ring.read(into: $0.baseAddress!, count: 60) }
        XCTAssertEqual(ring.totalRead, 100)
        XCTAssertEqual(ring.totalWritten, 100)
    }

    /// Seek path: bytes buffered before `discardBuffered()` are dropped, bytes
    /// written after the snapshot are kept, and the consumer adopts the
    /// snapshot on its next read without the callback ever blocking.
    func testDiscardBufferedDropsPreDiscardBytes() {
        let ring = ByteRing(capacity: 256)
        let preDiscard = [UInt8](repeating: 0xEE, count: 100)
        _ = ring.write(preDiscard, offset: 0)

        ring.discardBuffered()

        let postDiscard = (0..<50).map { UInt8(0xC0 + $0) }
        XCTAssertEqual(ring.write(postDiscard, offset: 0), 50)

        // The consumer resyncs on read: pre-discard bytes are skipped.
        var out = [UInt8](repeating: 0, count: 50)
        let got = out.withUnsafeMutableBytes { ring.read(into: $0.baseAddress!, count: 50) }
        XCTAssertEqual(got, 50)
        XCTAssertEqual(out, postDiscard)
        // totalRead is measured from the discard snapshot.
        XCTAssertEqual(ring.totalRead, 50)
    }

    func testDiscardBufferedWithEmptyRing() {
        let ring = ByteRing(capacity: 64)
        ring.discardBuffered()
        let payload = [UInt8](repeating: 0x77, count: 8)
        _ = ring.write(payload, offset: 0)
        var out = [UInt8](repeating: 0, count: 8)
        let got = out.withUnsafeMutableBytes { ring.read(into: $0.baseAddress!, count: 8) }
        XCTAssertEqual(got, 8)
        XCTAssertEqual(out, payload)
    }

    /// Halt path: after quiescence, everything is zeroed and a fresh session
    /// starts clean.
    func testResetClearsEverything() {
        let ring = ByteRing(capacity: 64)
        _ = ring.write([UInt8](repeating: 0x99, count: 32), offset: 0)
        ring.reset()
        XCTAssertTrue(ring.isEmpty)
        XCTAssertEqual(ring.count, 0)
        XCTAssertEqual(ring.totalRead, 0)
        XCTAssertEqual(ring.totalWritten, 0)

        let payload = [UInt8](repeating: 0x12, count: 16)
        _ = ring.write(payload, offset: 0)
        var out = [UInt8](repeating: 0, count: 16)
        _ = out.withUnsafeMutableBytes { ring.read(into: $0.baseAddress!, count: 16) }
        XCTAssertEqual(out, payload)
    }

    /// Producer/consumer stress: a writer thread pushes a known byte sequence
    /// in chunks (retrying partial writes), a reader thread drains it, and the
    /// reassembled stream must match byte for byte with no duplicates or
    /// gaps. This is the lock-free contract the render callback relies on,
    /// exercised under real contention.
    func testConcurrentProducerConsumerIntegrity() {
        let ring = ByteRing(capacity: 64 * 1024)
        let chunkSize = 4096
        let chunkCount = 200
        var sequence = [UInt8]()
        sequence.reserveCapacity(chunkSize * chunkCount)
        var hasher: UInt64 = 0x9E3779B97F4A7C15
        for _ in 0..<(chunkSize * chunkCount) {
            hasher = hasher &* 6364136223846793005 &+ 1442695040888963407
            sequence.append(UInt8(truncatingIfNeeded: hasher >> 33))
        }

        let received = ReceivedBox()
        let writerDone = Flag()
        let doneReading = XCTestExpectation(description: "reader finished")

        DispatchQueue.global().async {
            var offset = 0
            while offset < sequence.count {
                let take = min(chunkSize, sequence.count - offset)
                let written = ring.write(Array(sequence[offset..<offset + take]), offset: 0)
                if written == 0 {
                    // Ring full: yield and retry, like the decode thread does.
                    Thread.sleep(forTimeInterval: 0.0001)
                    continue
                }
                offset += written
            }
            writerDone.set()
        }

        DispatchQueue.global().async {
            var buffer = [UInt8](repeating: 0, count: chunkSize)
            var idleRounds = 0
            while true {
                let got = buffer.withUnsafeMutableBytes { ring.read(into: $0.baseAddress!, count: chunkSize) }
                if got > 0 {
                    received.append(Array(buffer.prefix(got)))
                    idleRounds = 0
                } else {
                    idleRounds += 1
                    // Stop only once the writer is done and the ring has
                    // stayed drained for several rounds.
                    if writerDone.value, idleRounds > 20 { break }
                    Thread.sleep(forTimeInterval: 0.0001)
                }
            }
            doneReading.fulfill()
        }

        wait(for: [doneReading], timeout: 60)
        let receivedBytes = received.snapshot()
        XCTAssertEqual(receivedBytes.count, sequence.count)
        XCTAssertEqual(receivedBytes, sequence)
    }
}

/// Thread-safe accumulator for the concurrency test.
private final class ReceivedBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = [UInt8]()

    func append(_ bytes: [UInt8]) {
        lock.lock()
        storage.append(contentsOf: bytes)
        lock.unlock()
    }

    func snapshot() -> [UInt8] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

/// Thread-safe boolean flag.
private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false

    func set() {
        lock.lock()
        stored = true
        lock.unlock()
    }

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}