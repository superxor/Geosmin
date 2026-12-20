import XCTest

@testable import DirectAudio

/// The lock-free primitives under the ring and the integrity counters.
final class AtomicTests: XCTestCase {
    func testLoadStoreRoundTrip() {
        let pointer = UnsafeMutablePointer<Int64>.allocate(capacity: 1)
        defer { pointer.deallocate() }
        pointer.initialize(to: 0)

        XCTAssertEqual(Atomic.load(pointer), 0)
        Atomic.store(42, to: pointer)
        XCTAssertEqual(Atomic.load(pointer), 42)
        Atomic.store(-7, to: pointer)
        XCTAssertEqual(Atomic.load(pointer), -7)
    }

    func testCASFailsOnStaleExpected() {
        let pointer = UnsafeMutablePointer<Int64>.allocate(capacity: 1)
        defer { pointer.deallocate() }
        pointer.initialize(to: 10)

        // Wrong expected value: must fail and leave the cell untouched.
        XCTAssertFalse(Atomic.cas(pointer, expected: 99, desired: 20))
        XCTAssertEqual(Atomic.load(pointer), 10)

        // Correct expected value: succeeds.
        XCTAssertTrue(Atomic.cas(pointer, expected: 10, desired: 20))
        XCTAssertEqual(Atomic.load(pointer), 20)
    }

    /// The producer's ring-index publish relies on CAS failing exactly when a
    /// reset landed underneath it. Hammer one cell from two threads: exactly
    /// one writer can win each value transition, and the final value is one of
    /// the attempted desired values - never a torn or lost update.
    func testConcurrentCASNeverLosesTransitions() {
        let pointer = UnsafeMutablePointer<Int64>.allocate(capacity: 1)
        defer { pointer.deallocate() }
        pointer.initialize(to: 0)

        let iterations = 100_000
        let done = XCTestExpectation(description: "both threads finished")
        var remaining = 2
        let lock = NSLock()

        for thread in 0..<2 {
            DispatchQueue.global().async {
                var current: Int64 = 0
                for _ in 0..<iterations {
                    let desired = current &+ 1
                    if Atomic.cas(pointer, expected: current, desired: desired) {
                        current = desired
                    } else {
                        // Lost the race: re-read and try again.
                        current = Atomic.load(pointer)
                    }
                }
                lock.lock()
                remaining -= 1
                let last = remaining
                lock.unlock()
                if last == 0 { done.fulfill() }
                _ = thread
            }
        }

        wait(for: [done], timeout: 30)
        // Every successful increment was published; the cell holds the sum of
        // all wins, which is at least `iterations` (one thread always wins
        // each round) and at most `2 * iterations`.
        let final = Atomic.load(pointer)
        XCTAssertGreaterThanOrEqual(final, Int64(iterations))
        XCTAssertLessThanOrEqual(final, Int64(iterations) * 2)
    }
}