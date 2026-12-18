import Foundation

/// Lock-free byte ring between the decode thread (producer) and the render
/// callback (consumer).
///
/// The data path takes no locks: monotonically increasing single-word
/// indices, accessed through the module's `Atomic` helpers from a heap
/// block (the same lock-free pattern the integrity counters use, minus the
/// inout-pointer form TSAN's Swift access-race detector flags on overlap).
/// `writeIndex` is only ever stored by the producer, `readIndex` only by the
/// consumer, so the two never contend; a producer store is a single CAS,
/// which fails - and drops the chunk - only if `reset()` landed underneath
/// a zombie producer.
///
/// Two control operations replace the old whole-ring mutex:
///
/// - `discardBuffered()` (seek): the caller excludes the producer (it
///   holds DirectOutput's `reader.lock` across the call). The write
///   position is snapshotted into `clearBase` and the epoch bumps; the
///   consumer adopts the snapshot on its next callback. Bytes buffered
///   before the snapshot are dropped, bytes the producer writes after it
///   are kept - no duplication, no loss, and the callback never blocks.
///
/// - `reset()` (halt): the caller guarantees quiescence - the IOProc is
///   destroyed and the decode thread has been joined - so every index can
///   be zeroed directly. The epoch still bumps, which self-heals a stray
///   consumer store from an in-flight callback of the dead session.
final class ByteRing: @unchecked Sendable {
    // Heap state block: [write, read, clearBase, clearEpoch, localEpoch].
    private static let idxWrite = 0
    private static let idxRead = 1
    private static let idxBase = 2
    private static let idxEpoch = 3
    private static let idxLocalEpoch = 4

    private let storage: UnsafeMutableRawPointer
    let capacity: Int
    private let state: UnsafeMutablePointer<Int64>

    init(capacity: Int) {
        var size = 1
        while size < capacity { size <<= 1 }
        self.capacity = size
        storage = .allocate(byteCount: size, alignment: 16)
        memset(storage, 0, size)
        state = .allocate(capacity: 5)
        for i in 0..<5 { state.advanced(by: i).initialize(to: 0) }
    }

    deinit {
        for i in 0..<5 { state.advanced(by: i).deinitialize(count: 1) }
        state.deallocate()
        storage.deallocate()
    }

    private var writeIndex: Int64 {
        get { Atomic.load(state.advanced(by: Self.idxWrite)) }
    }
    private var readIndex: Int64 {
        get { Atomic.load(state.advanced(by: Self.idxRead)) }
    }

    func write(_ bytes: [UInt8], offset: Int) -> Int {
        let want = Int64(bytes.count - offset)
        guard want > 0 else { return 0 }
        let w = writeIndex
        // The consumer's index only ever moves forward, so a free-space
        // computed from its current snapshot is conservative: bytes claimed
        // here can never overlap what the consumer is about to read.
        let free = Int64(capacity) - (w - readIndex)
        guard free > 0 else { return 0 }
        let count = Int(min(free, want))
        let mask = Int64(capacity - 1)
        let start = Int(w & mask)
        let first = min(count, capacity - start)
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            memcpy(storage.advanced(by: start), base.advanced(by: offset), first)
            if count > first {
                memcpy(storage, base.advanced(by: offset + first), count - first)
            }
        }
        // Publish after the copy. A failed CAS means reset() landed under
        // this write - the chunk belonged to a dead session, so drop it
        // instead of resurrecting the pre-reset index.
        guard Atomic.cas(state.advanced(by: Self.idxWrite), expected: w, desired: w + Int64(count)) else {
            return 0
        }
        return count
    }

    func read(into destination: UnsafeMutableRawPointer, count: Int) -> Int {
        resyncIfNeeded()
        let r = readIndex
        let w = writeIndex
        let available = w - r
        guard count > 0, available > 0 else { return 0 }
        let n = Int(min(Int64(count), available))
        let mask = Int64(capacity - 1)
        let start = Int(r & mask)
        let first = min(n, capacity - start)
        memcpy(destination, storage.advanced(by: start), first)
        if n > first {
            memcpy(destination.advanced(by: first), storage, n - first)
        }
        Atomic.store(r + Int64(n), to: state.advanced(by: Self.idxRead))
        return n
    }

    var isEmpty: Bool {
        writeIndex == readIndex
    }

    /// Bytes buffered right now. Across a discard this can transiently
    /// include pre-discard bytes the consumer has not resynced past; every
    /// caller treats it as advisory (prebuffer wait, headroom check, level
    /// display).
    var count: Int {
        Int(writeIndex - readIndex)
    }

    /// Bytes the consumer has read since the last discard/reset. Can be
    /// negative for the one callback between a discard and the consumer's
    /// resync; callers clamp.
    var totalRead: Int {
        Int(readIndex - Atomic.load(state.advanced(by: Self.idxBase)))
    }

    /// Bytes the producer has written since the last discard/reset.
    var totalWritten: Int {
        Int(writeIndex - Atomic.load(state.advanced(by: Self.idxBase)))
    }

    /// Seek path. Requires the producer to be excluded by the caller.
    func discardBuffered() {
        let w = writeIndex
        // Base before epoch: the consumer reads the epoch, then the base.
        Atomic.store(w, to: state.advanced(by: Self.idxBase))
        Atomic.store(Atomic.load(state.advanced(by: Self.idxEpoch)) + 1, to: state.advanced(by: Self.idxEpoch))
    }

    /// Halt path. Requires both sides quiescent (see class docs).
    func reset() {
        Atomic.store(0, to: state.advanced(by: Self.idxWrite))
        Atomic.store(0, to: state.advanced(by: Self.idxRead))
        Atomic.store(0, to: state.advanced(by: Self.idxBase))
        Atomic.store(Atomic.load(state.advanced(by: Self.idxEpoch)) + 1, to: state.advanced(by: Self.idxEpoch))
    }

    /// Consumer-side adoption of the latest discard/reset snapshot. Only
    /// the render callback calls this (through `read`), so `localEpoch` is
    /// consumer-private state.
    private func resyncIfNeeded() {
        let epoch = Atomic.load(state.advanced(by: Self.idxEpoch))
        guard epoch != Atomic.load(state.advanced(by: Self.idxLocalEpoch)) else { return }
        Atomic.store(epoch, to: state.advanced(by: Self.idxLocalEpoch))
        Atomic.store(Atomic.load(state.advanced(by: Self.idxBase)), to: state.advanced(by: Self.idxRead))
    }
}
