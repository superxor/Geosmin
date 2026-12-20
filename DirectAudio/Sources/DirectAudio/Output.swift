import AudioToolbox
import CoreAudio
import Foundation

private let savedDeviceKey = "directOutputSavedDevice"
private let savedRateKey = "directOutputSavedRate"

/// Bytes of ring headroom reserved before the decoder starts a chunk write,
/// so `enqueue` inside `reader.lock` always has room to finish without
/// waiting on the render callback.
private let enqueueHeadroom = 256 * 1024

/// Lock-free single-word load/store for the signal-integrity counters and the
/// spectrum publisher. The audio thread writes, the main thread reads; atomic
/// accesses keep the render callback allocation- and lock-free without data
/// races. Shared with `SpectrumAnalyzer` in this module.
enum Atomic {
    static func load(_ pointer: UnsafeMutablePointer<Int64>) -> Int64 {
        OSAtomicAdd64(0, pointer)
    }

    static func store(_ value: Int64, to pointer: UnsafeMutablePointer<Int64>) {
        OSAtomicCompareAndSwap64Barrier(pointer.pointee, value, pointer)
    }

    /// Compare-and-swap publish for the producer's ring index: fails (and
    /// the caller drops the chunk) only if a concurrent reset() replaced
    /// the expected value underneath it.
    static func cas(_ pointer: UnsafeMutablePointer<Int64>, expected: Int64, desired: Int64) -> Bool {
        OSAtomicCompareAndSwap64Barrier(expected, desired, pointer)
    }
}

/// Diagnostic knobs for DoP packing experiments, set from `directplay` only.
/// Production playback picks the container the DAC exposes (true 24-bit when
/// that's all it offers, otherwise 32-bit with the DoP word left-justified)
/// and bit-reverses DSF bytes into DoP bit order. Some DAC firmware expects
/// different packing, so the alternatives stay reachable for A/B listening
/// tests.
public enum DoPDiagnostics {
    /// Keep the DoP word right-justified (marker at bits 16-23, high byte
    /// zero) instead of left-justifying it into the full 32-bit word.
    public static var rightJustify = false
    /// Send DSF DSD bytes as stored (LSB-first) without reversing them into
    /// DoP bit order.
    public static var skipBitReverse = false
    /// Allow 24-bit packed device formats (3 bytes per channel) in format
    /// selection, so DoP can ride in a true 24-bit container instead of a
    /// 32-bit one. Some DAC firmware only demodulates DoP at 24-bit width.
    public static var allow24BitPacked = false
}

/// CoreAudio buffer-size policy for a direct session's IOProc callback.
/// The frame targets below are clamped to the device's own buffer range
/// (see setBufferFrames), so a preset is a preference, never a demand.
public enum DirectBufferPreset: String, CaseIterable, Sendable {
    /// The historical heuristic: 512 frames, or 2048 once the rate reaches
    /// the DoP carriers (352.8 kHz and above), whose sub-millisecond
    /// callback budgets are too tight for a small slice.
    case automatic
    /// Half the target for lower latency; can drop out on busy systems.
    case lowLatency
    /// Double the target for headroom on slower disks and systems.
    case stable

    /// Target frames per callback for an output rate in Hz.
    public func targetFrames(rate: Double) -> UInt32 {
        let base: UInt32 = rate >= 352_800 ? 2048 : 512
        switch self {
        case .automatic:
            return base
        case .lowLatency:
            return max(base / 2, 128)
        case .stable:
            return base * 2
        }
    }
}

public final class DirectOutput: @unchecked Sendable {
    // Written by the control thread and by the decode thread at track end,
    // and read by observers (e.g. directplay's poll loop). A plain String
    // assignment is two non-atomic stores — TSAN-confirmed torn access —
    // so guard it with a dedicated lock. No caller holds `lock` or
    // `reader.lock` across a state access, so there is no lock ordering
    // to violate.
    private let stateLock = NSLock()
    private var _state = "stopped"

    public var state: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _state
    }

    private func setState(_ value: String) {
        stateLock.lock()
        _state = value
        stateLock.unlock()
    }
    /// Written under `lock` (start, segment advance) and read by the decode
    /// thread plus app code polling `currentStreamFormat`. A multi-word struct
    /// (two Strings inside) torn across threads is undefined behavior, and
    /// the accesses were inconsistent: some under `lock`, some bare. Guard
    /// every access with a dedicated lock, mirroring `state`. Lock order is
    /// `lock` -> `signalLock`; no path takes them in the reverse order, and
    /// the render callback never touches `signal`.
    private let signalLock = NSLock()
    private var _signal: DirectSignal?

    public var signal: DirectSignal? {
        signalLock.lock()
        defer { signalLock.unlock() }
        return _signal
    }

    private func setSignal(_ value: DirectSignal?) {
        signalLock.lock()
        _signal = value
        signalLock.unlock()
    }

    /// Called on the decode thread. Return the next file to try. A file with the
    /// same rate and transport is spliced; anything else is remembered in
    /// `pendingURL` and playback stops so the caller can retune the DAC.
    public var nextURL: (() -> URL?)?
    /// Optional entry-aware successor lookup used by queue-backed players so
    /// duplicate URLs (e.g. repeat-one) and pre-decoded segments stay unambiguous.
    public var nextEntry: ((_ afterId: String) -> (id: String, url: URL)?)?
    public var onSpliced: ((URL) -> Void)?
    /// Fired on the main queue when audio playback actually crosses a spliced
    /// track boundary at the DAC (not when the decoder finishes reading ahead).
    public var onAdvance: ((_ finishedId: String, _ finishedDuration: Double, _ nextId: String, _ nextURL: URL) -> Void)?
    public var onFinished: (() -> Void)?
    /// Called on the decode thread when a source records new read errors - a
    /// track ended early on a decoder failure instead of a clean end of file.
    /// Carries the session-wide total. Callers are expected to hop to the
    /// main thread before doing any UI work.
    public var onDecodeError: ((Int64) -> Void)?
    /// Called on the control thread at the end of a successful start when the
    /// device exposes no hardware volume scalar at all: the volume slider has
    /// nothing to drive in Direct mode (setHardwareVolume drops the write),
    /// so the caller should tell the listener instead of letting the slider
    /// look broken. Carries the device name.
    public var onHardwareVolumeUnavailable: ((String) -> Void)?
    /// Successor a splice refused because its signal didn't match: the DAC
    /// keeps playing the current track and the caller is expected to stop
    /// and retune to this URL.
    ///
    /// Written under `lock` (decode thread during a splice, control thread
    /// during start/halt/seek) and read from other threads - a bare read of
    /// a multi-word `URL` would race those writes, the same torn-access
    /// class the `state`/`signal` locks were added for. The getters take
    /// the same lock.
    private var pendingURLState: URL?
    private var pendingEntryIdState: String?

    public var pendingURL: URL? {
        lock.lock()
        defer { lock.unlock() }
        return pendingURLState
    }

    public var pendingEntryId: String? {
        lock.lock()
        defer { lock.unlock() }
        return pendingEntryIdState
    }
    /// Same-rate joins completed without stopping the device.
    public private(set) var splices = 0

    // MARK: - Signal integrity counters

    // Written from the audio thread in the render callback, read by the UI on
    // the main thread. Accessed through Atomic so there are no data races and
    // no locks in the callback.

    /// Render callbacks that had to pad with silence because the ring buffer
    /// ran dry. Each callback that hits a short read counts once, so a
    /// sustained stall counts per callback rather than per zeroed byte.
    private var underrunsRaw: Int64 = 0
    /// The ring's fill level (bytes) as seen by the last callback, for the panel.
    private var lastBufferedBytesRaw: Int64 = 0
    /// Read errors recorded by the current session's sources; see
    /// `noteSourceReadErrors`. Written by the decode thread, read by the UI.
    private var decodeErrorsRaw: Int64 = 0

    /// Render callbacks that padded with silence since the last reset.
    public var underruns: Int64 {
        withUnsafeMutablePointer(to: &underrunsRaw) { Atomic.load($0) }
    }

    /// Decode errors recorded since the last reset (per session). Nonzero
    /// means at least one track ended early on a decoder failure rather than
    /// a clean end of file.
    public var decodeErrors: Int64 {
        withUnsafeMutablePointer(to: &decodeErrorsRaw) { Atomic.load($0) }
    }

    /// Bytes currently buffered in the ring, as reported by the last callback.
    public var bufferedBytes: Int64 {
        withUnsafeMutablePointer(to: &lastBufferedBytesRaw) { Atomic.load($0) }
    }

    /// Total ring capacity in bytes, so the UI can show fill as a percentage.
    /// Fixed at construction; safe to read from any thread.
    public var ringCapacity: Int64 { Int64(ring.capacity) }

    /// Buffer-size policy for the IOProc callback, applied when a session
    /// starts and by reapplyBufferFrames() while one runs. Written from the
    /// control thread (before start(), and on setting changes) and read in
    /// startHAL on that same thread - plain storage, matching the procID
    /// discipline below.
    public var bufferPreset: DirectBufferPreset = .automatic

    /// Re-applies bufferPreset to a live session. CoreAudio picks the new
    /// buffer size up on the next render callback and the ring absorbs the
    /// transition; no-op when nothing is running. Main-thread only, like the
    /// rest of the session lifecycle.
    public func reapplyBufferFrames() {
        guard procID != nil, let signal else { return }
        setBufferFrames(deviceID, target: bufferPreset.targetFrames(rate: signal.sampleRate))
    }

    // MARK: - Spectrum tap

    /// Read-only spectrum tap over the samples the render callback hands to the
    /// DAC. Never modifies audio; the callback only feeds it preallocated,
    /// lock-free buffers.
    private let spectrumAnalyzer = SpectrumAnalyzer()

    /// Latest spectrum frame, or nil when stopped / DoP transport / no audio yet.
    /// Safe to poll from any thread.
    public var spectrum: SpectrumSnapshot? {
        spectrumAnalyzer.snapshot()
    }

    /// DoP marker integrity from the render callback's read-only tap: words
    /// checked and marker violations counted since the last reset. Nil in PCM
    /// mode or before any DoP audio flowed. Direct mode only.
    public var dopMarkerIntegrity: (checked: Int64, violated: Int64)? {
        spectrumAnalyzer.dopMarkerIntegrity()
    }

    /// Live level meter from the render callback's read-only tap: true-peak,
    /// ~100 ms RMS and crest factor since the last reset. Nil before any audio
    /// has flowed. Direct mode only; works for PCM and DoP alike.
    public var levels: LevelSnapshot? {
        spectrumAnalyzer.levelSnapshot()
    }

    /// Live stereo phase frame from the render callback's read-only tap:
    /// Lissajous trail plus correlation meter. Nil before the stream is
    /// configured. Direct mode only; works for PCM and DoP alike.
    public var phase: PhaseSnapshot? {
        spectrumAnalyzer.phaseSnapshot()
    }

    /// Clears both counters. Called when a new playback session starts.
    public func resetIntegrityCounters() {
        withUnsafeMutablePointer(to: &underrunsRaw) { Atomic.store(0, to: $0) }
        withUnsafeMutablePointer(to: &lastBufferedBytesRaw) { Atomic.store(0, to: $0) }
        withUnsafeMutablePointer(to: &decodeErrorsRaw) { Atomic.store(0, to: $0) }
        // Decode-thread bookkeeping for noteSourceReadErrors; start() calls
        // this after halt() joined the previous decode thread, and before the
        // new one exists, so the plain writes are race-free.
        lastErrorSource = nil
        lastErrorSourceCount = 0
        spectrumAnalyzer.resetMarkerCounters()
        spectrumAnalyzer.resetLevelMeter()
    }

    public init() {
        pausedPtr.initialize(to: 0)
    }

    deinit {
        // Safety net: the IOProc refCon is an unretained pointer, so releasing
        // this object while HAL still runs (no stop()/halt() call) would leave
        // the render callback firing against freed memory - including the
        // scratch buffer deallocated right below. Tear the callback down first.
        // Every production path stops before release; the decode thread holds
        // `self` strongly only inside decodeLoop, so it is already gone here.
        // Hog release / mixer restore stay with stop(): they are policy, not
        // memory safety.
        if let procID {
            AudioDeviceStop(deviceID, procID)
            AudioDeviceDestroyIOProcID(deviceID, procID)
        }
        pausedPtr.deinitialize(count: 1)
        pausedPtr.deallocate()
        dopScratch.deallocate()
    }

    private struct Segment {
        let id: String
        let url: URL
        let startByte: Int
        let startOffsetFrames: Int64
        let duration: Double
        let signal: DirectSignal
    }

    /// The active decoder. The reference is swapped on the decode thread
    /// (splice) and on the control/main thread (start, seek, halt) and read
    /// from all of them - an unsynchronized read/write of an object reference
    /// is not atomic (over-release risk), so every access goes through this
    /// `sourceLock`-guarded property. The lock is only ever held for the
    /// reference copy and is always the innermost lock (never held while
    /// acquiring `reader` or `lock`). Values read off the returned snapshot
    /// (e.g. `position` while the decoder advances it) can be a frame stale,
    /// which is fine for progress readouts.
    private let sourceLock = NSLock()
    private var sourceState: SampleSource?

    private var source: SampleSource? {
        get {
            sourceLock.lock()
            defer { sourceLock.unlock() }
            return sourceState
        }
        set {
            sourceLock.lock()
            sourceState = newValue
            sourceLock.unlock()
        }
    }
    private var deviceID = AudioDeviceID()
    private var procID: AudioDeviceIOProcID?
    private var ring = ByteRing(capacity: 8 * 1024 * 1024)
    private var thread: Thread?
    private var running = false
    /// Written by the control thread (start/pause/resume/halt) and read by the
    /// render callback: a plain Bool there was a TSAN-confirmed data race
    /// (halt <-> render). A heap single word accessed through the same
    /// lock-free Atomic helpers as the integrity counters keeps the callback
    /// lock-free and race-free; going through a heap pointer (rather than
    /// withUnsafeMutablePointer on a stored property) also keeps TSAN's Swift
    /// access-race detector quiet on the overlapping inout-style accesses.
    private let pausedPtr = UnsafeMutablePointer<Int64>.allocate(capacity: 1)
    private var paused: Bool {
        get { Atomic.load(pausedPtr) != 0 }
        set { Atomic.store(newValue ? 1 : 0, to: pausedPtr) }
    }
    private let lock = NSLock()
    /// Held across a decode read and the queue write that follows it, so a seek
    /// cannot move the file between those two steps.
    private let reader = NSLock()
    private var segments: [Segment] = []
    private var sessionGeneration: UInt64 = 0
    private var seekGeneration: UInt64 = 0
    private var isDoPTransport = false
    private var deviceFormat = AudioStreamBasicDescription()
    private var savedFormat: AudioStreamBasicDescription?
    /// DoP marker phase. Only the audio callback advances it, so an underrun
    /// cannot disagree with frames already queued.
    private var dopOutputFrame: Int64 = 0
    private let dopScratch = UnsafeMutablePointer<UInt8>.allocate(capacity: 65536 * 4)
    private var hogged = false
    private var suppressFinish = false
    private var savedDefaultOutput: AudioDeviceID?
    private var savedSystemOutput: AudioDeviceID?

    public var volume: Float {
        get {
            // Before the first start there is no device to read: report the
            // pending level so UI and reality agree (the setter below keeps
            // it for start()).
            guard deviceID != 0 else { return pendingHardwareVolume ?? 1 }
            return hardwareVolume()
        }
        set { setHardwareVolume(newValue) }
    }

    /// Level set while no device exists yet (fresh backend, before the first
    /// start): the `deviceID != 0` guard in setHardwareVolume used to drop it
    /// silently, so a backend switch or an early slider move lost the user's
    /// volume. Control-thread only: the setter runs on the UI/control thread
    /// and start() consumes it on the same thread.
    private var pendingHardwareVolume: Float?

    public var progress: Double {
        advanceSegmentsIfNeeded()
        lock.lock()
        let current = segments.first
        lock.unlock()
        guard let current, current.signal.sampleRate > 0 else { return source?.position ?? 0 }
        let readBytes = ring.totalRead
        let frameBytes = ringBytesPerFrame(for: current.signal)
        let playedInSegment = Int64(max(0, readBytes - current.startByte) / frameBytes)
        let seconds = Double(current.startOffsetFrames + playedInSegment) / current.signal.sampleRate
        if current.duration > 0 { return min(seconds, current.duration) }
        return seconds
    }

    public var duration: Double {
        advanceSegmentsIfNeeded()
        lock.lock()
        let current = segments.first
        lock.unlock()
        return current?.duration ?? source?.duration ?? 0
    }

    /// Compares the device's current virtual stream format against the layout
    /// the render callback is writing (`deviceFormat`). Hog mode makes
    /// external changes unlikely, but a device sleep/wake or a coreaudiod
    /// reconfiguration could move the format underneath a running stream, and
    /// the callback would then write the wrong byte layout. The control
    /// thread can poll this cheaply (one property read; never call it from
    /// the render callback) and restart cleanly when it no longer matches.
    /// `false` also covers "the device is gone" - the disconnect path owns
    /// the UX for that case.
    public func verifyDeviceFormat() -> Bool {
        // deviceID is written on the control thread at start/halt. The poller
        // only runs while a session is live (started after start() finished
        // writing it, cancelled at stop()), so the read cannot race a write.
        guard deviceID != 0, let live = currentVirtualFormat(deviceID) else { return false }
        return live.mSampleRate == deviceFormat.mSampleRate
            && live.mFormatID == deviceFormat.mFormatID
            && live.mFormatFlags == deviceFormat.mFormatFlags
            && live.mChannelsPerFrame == deviceFormat.mChannelsPerFrame
            && live.mBytesPerFrame == deviceFormat.mBytesPerFrame
            && live.mBitsPerChannel == deviceFormat.mBitsPerChannel
    }

    public static func outputDeviceNames() -> [String] {
        deviceList().map(\.name)
    }

    /// The output macOS is currently using. Direct mode uses this until a device is chosen.
    public static func defaultOutputDeviceName() -> String? {
        defaultOutputDevice()?.name
    }

    public static func restoreIfNeeded() {
        let defaults = UserDefaults.standard
        guard let name = defaults.string(forKey: savedDeviceKey), defaults.object(forKey: savedRateKey) != nil else { return }
        let rate = defaults.double(forKey: savedRateKey)
        guard let device = deviceList().first(where: { $0.name == name }) else { return }
        if hogOwner(device.id) == -1 {
            try? takeHog(device.id)
            returnToMixer(device.id, rate: rate, preferred: nil)
            DirectAudio_releaseHog(device.id)
        }
        defaults.removeObject(forKey: savedDeviceKey)
        defaults.removeObject(forKey: savedRateKey)
    }

    public func start(_ url: URL, id: String = "", deviceName: String?) throws {
        halt()
        lock.lock()
        suppressFinish = false
        pendingURLState = nil
        pendingEntryIdState = nil
        sessionGeneration &+= 1
        seekGeneration = 0
        lock.unlock()
        dopOutputFrame = 0
        resetIntegrityCounters()
        do {
            let source = try AudioSource.open(url)
            let device = try resolveDevice(deviceName)
            if hogged && deviceID != 0 && deviceID != device.id {
                stop()
            }
            self.source = source
            lock.lock()
            setSignal(source.signal)
            isDoPTransport = source.signal.transport == "dop"
            segments = [Segment(
                id: id,
                url: url,
                startByte: 0,
                startOffsetFrames: 0,
                duration: source.duration,
                signal: source.signal
            )]
            lock.unlock()
            try startHAL(source, device: device)
            // startHAL just set deviceID: apply any level the UI set before
            // the device existed instead of dropping it.
            if let pending = pendingHardwareVolume {
                pendingHardwareVolume = nil
                setHardwareVolume(pending)
            }
            running = true
            paused = false
            setState("playing")
            thread = Thread { [weak self] in self?.decodeLoop() }
            thread?.name = "DirectAudio decode"
            thread?.start()
            let deadline = Date().addingTimeInterval(0.5)
            while running && ring.count < 256 * 1024 && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
            let startDeadline = Date().addingTimeInterval(1.5)
            var startStatus: OSStatus = -1
            while Date() < startDeadline {
                guard let procID else { startStatus = -1; break }
                startStatus = AudioDeviceStart(device.id, procID)
                if startStatus == noErr { break }
                Thread.sleep(forTimeInterval: 0.05)
            }
            guard startStatus == noErr else {
                throw DirectFailure(message: "The DAC refused to start")
            }
        } catch {
            stop()
            throw error
        }
    }

    public func pause() {
        lock.lock()
        paused = true
        lock.unlock()
        setState("paused")
    }

    public func resume() {
        lock.lock()
        paused = false
        lock.unlock()
        setState("playing")
    }

    public func stop() {
        let format = savedFormat
        let device = deviceID
        let held = hogged
        halt()
        if device != 0, held || format != nil {
            // Must happen before exclusive access is released. A DAC left in the
            // non-mixable format can't take system audio, so macOS moves the
            // default output elsewhere and the DAC can't be reopened.
            returnToMixer(device, rate: format?.mSampleRate ?? nominalRate(device), preferred: format)
        }
        if held { DirectAudio_releaseHog(device) }
        hogged = false
        savedFormat = nil
        restoreDefaultOutputs()
        UserDefaults.standard.removeObject(forKey: savedDeviceKey)
        UserDefaults.standard.removeObject(forKey: savedRateKey)
    }

    private func restoreDefaultOutputs() {
        defer {
            savedDefaultOutput = nil
            savedSystemOutput = nil
        }
        if let savedDefaultOutput, isAlive(savedDefaultOutput) {
            setDefault(kAudioHardwarePropertyDefaultOutputDevice, savedDefaultOutput)
        }
        if let savedSystemOutput, isAlive(savedSystemOutput) {
            setDefault(kAudioHardwarePropertyDefaultSystemOutputDevice, savedSystemOutput)
        }
    }

    /// Stop the callback and the decoder without returning the DAC to its previous rate.
    /// Starting another file uses this so the DAC is not switched away and back.
    private func halt() {
        lock.lock()
        suppressFinish = true
        running = false
        paused = false
        sessionGeneration &+= 1
        lock.unlock()
        if let procID {
            AudioDeviceStop(deviceID, procID)
            AudioDeviceDestroyIOProcID(deviceID, procID)
            self.procID = nil
        }
        // Callback is stopped, so the reset can't race a feed.
        spectrumAnalyzer.reset()
        let deadline = Date().addingTimeInterval(2)
        while thread?.isFinished == false && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        thread = nil
        // Both producer and consumer are quiescent (IOProc destroyed above,
        // decode thread joined) - the ring can take the direct reset.
        ring.reset()
        source = nil
        lock.lock()
        segments.removeAll()
        pendingURLState = nil
        pendingEntryIdState = nil
        lock.unlock()
        setState("stopped")
    }

    @discardableResult
    public func seek(to seconds: Double) -> Bool {
        advanceSegmentsIfNeeded()
        reader.lock()
        lock.lock()
        defer {
            lock.unlock()
            reader.unlock()
        }
        guard let currentSeg = segments.first else {
            guard let source, source.seek(to: seconds) else { return false }
            // Producer is excluded (reader.lock held above); the consumer
        // resyncs to this snapshot on its next callback.
        ring.discardBuffered()
            return true
        }
        // If the decoder already spliced ahead to a successor track while the
        // current track is still audible in the ring, reopen the audible track
        // so seeking moves within what the listener is actually hearing.
        let targetSource: SampleSource
        if segments.count > 1 {
            guard let reopened = try? AudioSource.open(currentSeg.url) else { return false }
            targetSource = reopened
            source = reopened
        } else {
            guard let source else { return false }
            targetSource = source
        }
        guard targetSource.seek(to: seconds) else { return false }
        // Producer is excluded (reader.lock held above); the consumer
        // resyncs to this snapshot on its next callback.
        ring.discardBuffered()
        let clampedSeconds = max(0, seconds)
        let offsetFrames = Int64(clampedSeconds * currentSeg.signal.sampleRate)
        segments = [Segment(
            id: currentSeg.id,
            url: currentSeg.url,
            startByte: 0,
            startOffsetFrames: offsetFrames,
            duration: currentSeg.duration,
            signal: currentSeg.signal
        )]
        pendingURLState = nil
        pendingEntryIdState = nil
        seekGeneration &+= 1
        return true
    }

    private func resolveDevice(_ deviceName: String?) throws -> AudioDeviceRecord {
        if let deviceName, !deviceName.isEmpty {
            guard let match = deviceList().first(where: { $0.name == deviceName }) else {
                throw DirectFailure(message: "\(deviceName) is not connected")
            }
            return match
        }
        guard let device = defaultOutputDevice() else {
            throw DirectFailure(message: "No output device is connected")
        }
        return device
    }

    private func startHAL(_ source: SampleSource, device: AudioDeviceRecord) throws {
        deviceID = device.id
        let rate = source.signal.sampleRate
        guard supportsRate(device.id, rate) else {
            throw DirectFailure(message: rateGateMessage(transport: source.signal.transport, rate: rate))
        }
        if savedDefaultOutput == nil {
            savedDefaultOutput = defaultDevice(kAudioHardwarePropertyDefaultOutputDevice)
            savedSystemOutput = defaultDevice(kAudioHardwarePropertyDefaultSystemOutputDevice)
        }
        if savedFormat == nil {
            let previous = currentFormat(device.id)
            savedFormat = previous
            if UserDefaults.standard.object(forKey: savedRateKey) == nil {
                UserDefaults.standard.set(device.name, forKey: savedDeviceKey)
                UserDefaults.standard.set(previous?.mSampleRate ?? nominalRate(device.id), forKey: savedRateKey)
            }
        }
        try takeHog(device.id)
        hogged = true
        let format = (try? selectFormat(device.id, rate: rate, bits: source.signal.bitDepth, dop: isDoPTransport))
            ?? fallbackFormat(rate: rate, bits: source.signal.bitDepth)
        guard applyPhysicalFormat(device.id, format) == noErr else {
            throw DirectFailure(message: "The DAC rejected \(Int(rate)) Hz")
        }
        if let live = currentVirtualFormat(device.id) {
            if (live.mFormatFlags & kAudioFormatFlagIsFloat) != 0 && source.signal.transport == "dop" {
                throw DirectFailure(message: "The DAC stayed in a mixable format, so DoP markers would be destroyed")
            }
            deviceFormat = live
        } else {
            deviceFormat = format
        }
        spectrumAnalyzer.configure(
            sampleRate: deviceFormat.mSampleRate,
            channels: Int(deviceFormat.mChannelsPerFrame),
            bytesPerFrame: Int(deviceFormat.mBytesPerFrame),
            bitsPerChannel: Int(deviceFormat.mBitsPerChannel),
            alignedHigh: (deviceFormat.mFormatFlags & kAudioFormatFlagIsAlignedHigh) != 0,
            dop: isDoPTransport,
            dsdRate: source.signal.dsdRate.map { Double($0) }
        )
        // High sample rates (DoP 352.8 / 705.6 kHz) have sub-millisecond callback
        // budgets at 512 frames; give the IOProc a larger slice so it never drops.
        setBufferFrames(device.id, target: bufferPreset.targetFrames(rate: rate))
        var proc: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcID(device.id, ioRender, Unmanaged.passUnretained(self).toOpaque(), &proc)
        guard status == noErr, let proc else {
            throw DirectFailure(message: "Couldn't start the audio callback (\(status))")
        }
        procID = proc
        // The session is fully live; tell the caller if the device has no
        // hardware volume for the slider to drive (see setHardwareVolume).
        if !deviceHasHardwareVolume(device.id) {
            onHardwareVolumeUnavailable?(device.name)
        }
    }

    private func decodeLoop() {
        let framesPerChunk = 4096
        let pcm = UnsafeMutablePointer<Int32>.allocate(capacity: framesPerChunk * 2)
        let left = UnsafeMutablePointer<UInt8>.allocate(capacity: framesPerChunk * 4)
        let right = UnsafeMutablePointer<UInt8>.allocate(capacity: framesPerChunk * 4)
        defer {
            pcm.deallocate()
            left.deallocate()
            right.deallocate()
        }
        while true {
            advanceSegmentsIfNeeded()
            lock.lock()
            let keepRunning = running
            let hold = paused
            let activeSignal = segments.last?.signal ?? signal
            lock.unlock()
            if !keepRunning { break }
            if hold {
                Thread.sleep(forTimeInterval: 0.01)
                continue
            }
            let maxAhead = maxBufferBytes(for: activeSignal)
            // Never begin a chunk write that could block inside `reader.lock`:
            // the callback is the only drain, and if it stalls (DAC unplugged,
            // hog taken elsewhere) an unbounded enqueue would pin the lock and
            // freeze any seek on the main thread. High-rate DoP needs more than
            // the whole ring for 3 s of prebuffer, so the maxAhead check alone
            // can never fire - always keep chunk-sized headroom for the write.
            if ring.count + enqueueHeadroom >= ring.capacity
                || (maxAhead < ring.capacity && ring.count >= maxAhead) {
                Thread.sleep(forTimeInterval: 0.01)
                continue
            }
            reader.lock()
            lock.lock()
            let gen = seekGeneration
            lock.unlock()
            guard let source else {
                reader.unlock()
                break
            }
            let transport = source.signal.transport
            if transport == "pcm" {
                let count = source.readPCM(pcm, frames: framesPerChunk)
                if count == 0 {
                    reader.unlock()
                    noteSourceReadErrors(source)
                    if !splice(expectedSeekGen: gen) {
                        if drain(expectedSeekGen: gen) { break }
                    }
                    continue
                }
                writePCM(pcm, frames: count)
                reader.unlock()
            } else {
                let count = source.readDSD(left: left, right: right, count: framesPerChunk * 2)
                if count < 2 {
                    reader.unlock()
                    noteSourceReadErrors(source)
                    if !splice(expectedSeekGen: gen) {
                        // Under reader.lock like every other producer write:
                        // seek's ring discard snapshots the write position
                        // and relies on the producer being excluded across
                        // it, or pre-seek silence could leak past the resync.
                        reader.lock()
                        writeSilence(frames: 2048)
                        reader.unlock()
                        if drain(expectedSeekGen: gen) { break }
                    }
                    continue
                }
                writeDoP(left: left, right: right, bytes: count)
                reader.unlock()
            }
        }
        advanceSegmentsIfNeeded()
        lock.lock()
        let shouldFinish = !suppressFinish
        let gen = sessionGeneration
        running = false
        lock.unlock()
        if shouldFinish {
            setState("stopped")
            let finished = onFinished
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let valid = self.sessionGeneration == gen
                self.lock.unlock()
                guard valid else { return }
                finished?()
            }
        }
    }

    // MARK: - Decode error accounting

    /// Bookkeeping for `noteSourceReadErrors`; decode-thread only. Weak so a
    /// dead source's decoder context is not held between notes.
    private weak var lastErrorSource: AnyObject?
    private var lastErrorSourceCount: Int64 = 0

    /// When a source reports apparent EOF, check whether it actually hit a
    /// read error: sources count decoder failures in `readErrorCount` instead
    /// of surfacing them, because the graceful-EOF behavior keeps playback
    /// alive. Folding those counts into the session total here is what lets
    /// the player tell the listener "that track ended early - the file may
    /// be corrupt" instead of advancing the queue as if it finished.
    ///
    /// Each source instance is opened per track, so a new instance starts
    /// from its own count; the same instance is only re-noted when its count
    /// grows (a re-read after a refused splice, say).
    private func noteSourceReadErrors(_ src: SampleSource) {
        let errors = src.readErrorCount
        guard errors > 0 else { return }
        let delta: Int64
        if let last = lastErrorSource, last === src {
            guard errors > lastErrorSourceCount else { return }
            delta = errors - lastErrorSourceCount
        } else {
            delta = errors
        }
        lastErrorSource = src
        lastErrorSourceCount = errors
        withUnsafeMutablePointer(to: &decodeErrorsRaw) { p in
            let total = Atomic.load(p) + delta
            Atomic.store(total, to: p)
            onDecodeError?(total)
        }
    }

    /// The DAC is still playing what the decoder has already queued.
    /// Returns true when draining completed normally, or false if interrupted by a seek.
    private func drain(expectedSeekGen: UInt64) -> Bool {
        while true {
            advanceSegmentsIfNeeded()
            lock.lock()
            let keep = running
            let seeked = seekGeneration != expectedSeekGen
            lock.unlock()
            if !keep { return true }
            if seeked { return false }
            if ring.isEmpty { break }
            Thread.sleep(forTimeInterval: 0.02)
        }
        advanceSegmentsIfNeeded()
        return true
    }

    private func splice(expectedSeekGen: UInt64) -> Bool {
        lock.lock()
        let decoded = segments.last
        let alreadySeeked = seekGeneration != expectedSeekGen
        lock.unlock()
        if alreadySeeked { return true }
        guard let decoded else { return false }
        let candidate: (id: String, url: URL)?
        if let nextEntry {
            candidate = nextEntry(decoded.id)
        } else if let url = nextURL?() {
            candidate = (id: "", url: url)
        } else {
            candidate = nil
        }
        guard let candidate, let next = try? AudioSource.open(candidate.url) else { return false }
        guard next.signal.matches(decoded.signal) else {
            lock.lock()
            if seekGeneration == expectedSeekGen {
                pendingURLState = candidate.url
                pendingEntryIdState = candidate.id.isEmpty ? nil : candidate.id
            }
            lock.unlock()
            return false
        }
        reader.lock()
        lock.lock()
        if seekGeneration != expectedSeekGen || !running {
            lock.unlock()
            reader.unlock()
            return true
        }
        let boundaryByte = ring.totalWritten
        pendingURLState = nil
        pendingEntryIdState = nil
        source = next
        segments.append(Segment(
            id: candidate.id,
            url: candidate.url,
            startByte: boundaryByte,
            startOffsetFrames: 0,
            duration: next.duration,
            signal: next.signal
        ))
        splices += 1
        lock.unlock()
        reader.unlock()
        return true
    }

    /// Pops segments whose audio has already finished playing through the DAC and
    /// notifies the main queue right when playback crosses the track boundary.
    private func advanceSegmentsIfNeeded() {
        let readBytes = ring.totalRead
        var transitions: [(finished: Segment, next: Segment)] = []
        lock.lock()
        let gen = sessionGeneration
        while segments.count > 1 && readBytes >= segments[1].startByte {
            let finished = segments.removeFirst()
            let next = segments[0]
            setSignal(next.signal)
            transitions.append((finished: finished, next: next))
        }
        lock.unlock()
        guard !transitions.isEmpty else { return }
        let advance = onAdvance
        let spliced = onSpliced
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let valid = self.sessionGeneration == gen
            self.lock.unlock()
            guard valid else { return }
            for transition in transitions {
                advance?(transition.finished.id, transition.finished.duration, transition.next.id, transition.next.url)
                spliced?(transition.next.url)
            }
        }
    }

    private func ringBytesPerFrame(for signal: DirectSignal) -> Int {
        if signal.transport == "dop" { return 4 }
        return max(Int(deviceFormat.mBytesPerFrame), 8)
    }

    private func maxBufferBytes(for signal: DirectSignal?) -> Int {
        guard let signal, signal.sampleRate > 0 else { return ring.capacity }
        let frameBytes = ringBytesPerFrame(for: signal)
        let threeSeconds = Int(signal.sampleRate * 3.0) * frameBytes
        return min(ring.capacity, max(512 * 1024, threeSeconds))
    }

    private func writePCM(_ samples: UnsafeMutablePointer<Int32>, frames: Int) {
        var bytes = [UInt8](repeating: 0, count: frames * Int(deviceFormat.mBytesPerFrame))
        let sampleShift = containerShift(significantBits: signal?.bitDepth ?? 24)
        for frame in 0..<frames {
            store(samples[frame * 2], into: &bytes, frame: frame, channel: 0, shift: sampleShift)
            store(samples[frame * 2 + 1], into: &bytes, frame: frame, channel: 1, shift: sampleShift)
        }
        enqueue(bytes)
    }

    private func writeDoP(left: UnsafeMutablePointer<UInt8>, right: UnsafeMutablePointer<UInt8>, bytes: Int) {
        let frames = bytes / 2
        var raw = [UInt8](repeating: 0x69, count: frames * 4)
        for frame in 0..<frames {
            raw[frame * 4] = left[frame * 2]
            raw[frame * 4 + 1] = left[frame * 2 + 1]
            raw[frame * 4 + 2] = right[frame * 2]
            raw[frame * 4 + 3] = right[frame * 2 + 1]
        }
        enqueue(raw)
    }

    private func writeSilence(frames: Int) {
        if signal?.transport == "dop" {
            enqueue([UInt8](repeating: 0x69, count: frames * 4))
        } else {
            enqueue([UInt8](repeating: 0, count: frames * Int(max(deviceFormat.mBytesPerFrame, 8))))
        }
    }

    private func containerShift(significantBits: Int) -> Int {
        // Every container format selection can pick is 32 bits wide per
        // channel (packed 32-bit or 24-in-32 aligned-high), so narrow
        // sources are always left-justified into the full 32-bit word.
        // The alignedHigh flag must NOT gate this: DACs that only expose
        // packed 32-bit integer formats need the same shift or 16/24-bit
        // content lands in the low bits.
        let bytesPerChannel = Int(deviceFormat.mBytesPerFrame) / max(Int(deviceFormat.mChannelsPerFrame), 1)
        guard bytesPerChannel >= 4, significantBits < 32 else { return 0 }
        return 32 - significantBits
    }

    private func store(_ sample: Int32, into bytes: inout [UInt8], frame: Int, channel: Int, shift: Int) {
        let value = sample << shift
        let channels = Int(deviceFormat.mChannelsPerFrame == 0 ? 2 : deviceFormat.mChannelsPerFrame)
        let width = Int(deviceFormat.mBytesPerFrame) / max(channels, 1)
        let offset = frame * Int(deviceFormat.mBytesPerFrame) + channel * width
        guard offset + 3 < bytes.count else { return }
        bytes[offset] = UInt8(truncatingIfNeeded: value)
        bytes[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
        bytes[offset + 2] = UInt8(truncatingIfNeeded: value >> 16)
        bytes[offset + 3] = UInt8(truncatingIfNeeded: value >> 24)
    }

    private func enqueue(_ bytes: [UInt8]) {
        var offset = 0
        // Bounded backstop: the headroom check above keeps this from ever
        // blocking under normal operation, but if the callback stops draining
        // anyway (device vanished between check and write) the wait must end
        // so `reader.lock` is released and seeks cannot deadlock the app.
        let deadline = Date().addingTimeInterval(5)
        while offset < bytes.count {
            if Date() >= deadline {
                NSLog("DirectOutput: ring stayed full for 5s; dropping %d undecoded bytes", bytes.count - offset)
                return
            }
            advanceSegmentsIfNeeded()
            lock.lock()
            let keep = running
            let hold = paused
            lock.unlock()
            if !keep { return }
            if hold {
                Thread.sleep(forTimeInterval: 0.01)
                continue
            }
            let wrote = ring.write(bytes, offset: offset)
            offset += wrote
            if wrote == 0 {
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
    }

    fileprivate func render(_ list: UnsafeMutablePointer<AudioBufferList>) {
        let buffers = UnsafeMutableAudioBufferListPointer(list)
        let isPaused = paused
        let isDoP = isDoPTransport
        var shortRead = false
        for buffer in buffers {
            guard let data = buffer.mData else { continue }
            let needed = Int(buffer.mDataByteSize)
            if isDoP {
                renderDoP(data, count: needed, silenceOnly: isPaused)
                // Read-only tap: demodulates the DoP frames the DAC is about
                // to play. Lock-free; silence padding dips the spectrum.
                spectrumAnalyzer.feed(data, byteCount: needed)
            } else if isPaused {
                memset(data, 0, needed)
            } else {
                let got = ring.read(into: data, count: needed)
                if got < needed {
                    memset(data.advanced(by: got), 0, needed - got)
                    shortRead = true
                }
                // Read-only tap of exactly what the DAC is about to play.
                // Allocation- and lock-free; silence padding is included, so
                // an underrun visibly dips the spectrum.
                spectrumAnalyzer.feed(data, byteCount: needed)
            }
        }
        // Integrity counters: one atomic store per callback, never in a loop.
        // A short read means the decoder fell behind and silence was padded.
        if shortRead {
            withUnsafeMutablePointer(to: &underrunsRaw) { Atomic.store(Atomic.load($0) + 1, to: $0) }
        }
        withUnsafeMutablePointer(to: &lastBufferedBytesRaw) { Atomic.store(Int64(ring.count), to: $0) }
    }

    /// Markers are applied here, one per output frame, including the 0x69 DSD
    /// silence used when paused or when the decoder falls behind. Zero heap
    /// allocations and zero locks so 352.8/705.6 kHz callbacks never miss a slice.
    private func renderDoP(_ data: UnsafeMutableRawPointer, count: Int, silenceOnly: Bool) {
        let channels = max(Int(deviceFormat.mChannelsPerFrame), 1)
        let frameBytes = max(Int(deviceFormat.mBytesPerFrame), channels * 3)
        let width = frameBytes / channels
        let shift = DoPDiagnostics.rightJustify ? 0 : UInt32(containerShift(significantBits: 24))
        let frames = count / frameBytes
        guard frames > 0 else {
            if count > 0 { memset(data, 0, count) }
            return
        }
        let chunk = min(frames, 65536)
        let raw = dopScratch
        let whole: Int
        if silenceOnly {
            memset(raw, 0x69, chunk * 4)
            whole = 0
        } else {
            let got = ring.read(into: raw, count: chunk * 4)
            whole = got - (got % 4)
            if whole < chunk * 4 {
                memset(raw.advanced(by: whole), 0x69, chunk * 4 - whole)
                // DoP padding is silence too: the decoder fell behind.
                withUnsafeMutablePointer(to: &underrunsRaw) { Atomic.store(Atomic.load($0) + 1, to: $0) }
            }
        }
        if channels == 2 && frameBytes == 8 && width == 4 {
            let out32 = data.assumingMemoryBound(to: UInt32.self)
            var i = 0
            var o = 0
            let limit = chunk * 4
            while i < limit {
                let marker: UInt32 = (dopOutputFrame & 1) == 0 ? 0x05 : 0xFA
                dopOutputFrame &+= 1
                let wordL = ((marker << 16) | (UInt32(raw[i]) << 8) | UInt32(raw[i + 1])) << shift
                let wordR = ((marker << 16) | (UInt32(raw[i + 2]) << 8) | UInt32(raw[i + 3])) << shift
                out32[o] = wordL.littleEndian
                out32[o + 1] = wordR.littleEndian
                i += 4
                o += 2
            }
        } else if channels == 2 && width == 3 {
            // True 24-bit DoP container: 3-byte little-endian
            // words, low byte first: [second DSD byte, first DSD byte,
            // marker]. containerShift returns 0 for sub-4-byte channels, so
            // the word is already (marker << 16 | b0 << 8 | b1).
            let out8 = data.bindMemory(to: UInt8.self, capacity: count)
            for frame in 0..<chunk {
                let marker: UInt32 = (dopOutputFrame & 1) == 0 ? 0x05 : 0xFA
                dopOutputFrame &+= 1
                let i = frame * 4
                let base0 = frame * 6
                out8[base0] = raw[i + 1]
                out8[base0 + 1] = raw[i]
                out8[base0 + 2] = UInt8(truncatingIfNeeded: marker)
                out8[base0 + 3] = raw[i + 3]
                out8[base0 + 4] = raw[i + 2]
                out8[base0 + 5] = UInt8(truncatingIfNeeded: marker)
            }
        } else {
            for frame in 0..<chunk {
                let marker: UInt32 = (dopOutputFrame & 1) == 0 ? 0x05 : 0xFA
                dopOutputFrame &+= 1
                let i = frame * 4
                let wordL = ((marker << 16) | (UInt32(raw[i]) << 8) | UInt32(raw[i + 1])) << shift
                let wordR = ((marker << 16) | (UInt32(raw[i + 2]) << 8) | UInt32(raw[i + 3])) << shift
                let base0 = frame * frameBytes
                data.storeBytes(of: wordL.littleEndian, toByteOffset: base0, as: UInt32.self)
                if channels > 1 {
                    data.storeBytes(of: wordR.littleEndian, toByteOffset: base0 + width, as: UInt32.self)
                }
            }
        }
        let used = chunk * frameBytes
        if used < count { renderDoP(data.advanced(by: used), count: count - used, silenceOnly: silenceOnly) }
    }

    private func hardwareVolume() -> Float {
        var value: Float32 = 1
        var size = UInt32(MemoryLayout<Float32>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioObjectPropertyScopeOutput, mElement: 1)
        guard deviceID != 0, AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr else { return 1 }
        return value
    }

    private func setHardwareVolume(_ value: Float) {
        let clamped = min(max(value, 0), 1)
        guard deviceID != 0 else {
            pendingHardwareVolume = clamped
            return
        }
        var scalar = Float32(clamped)
        for element: UInt32 in [1, 2] {
            var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioObjectPropertyScopeOutput, mElement: element)
            guard AudioObjectHasProperty(deviceID, &address) else { continue }
            AudioObjectSetPropertyData(deviceID, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &scalar)
        }
    }

    /// Whether the device exposes a hardware volume scalar on any element
    /// setHardwareVolume drives. Devices without one (many USB DACs) leave
    /// the volume slider inert in Direct mode; start() reports that via
    /// onHardwareVolumeUnavailable so the caller can say so.
    private func deviceHasHardwareVolume(_ device: AudioDeviceID) -> Bool {
        for element: UInt32 in [1, 2] {
            var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioObjectPropertyScopeOutput, mElement: element)
            if AudioObjectHasProperty(device, &address) { return true }
        }
        return false
    }
}

private func ioRender(inDevice: AudioObjectID, _ inNow: UnsafePointer<AudioTimeStamp>, _ inInputData: UnsafePointer<AudioBufferList>, _ inInputTime: UnsafePointer<AudioTimeStamp>, _ outOutputData: UnsafeMutablePointer<AudioBufferList>, _ inOutputTime: UnsafePointer<AudioTimeStamp>, _ inClientData: UnsafeMutableRawPointer?) -> OSStatus {
    guard let inClientData else { return noErr }
    Unmanaged<DirectOutput>.fromOpaque(inClientData).takeUnretainedValue().render(outOutputData)
    return noErr
}

private struct AudioDeviceRecord {
    let id: AudioDeviceID
    let name: String
}

private func defaultOutputDevice() -> AudioDeviceRecord? {
    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var identifier = AudioDeviceID()
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &identifier) == noErr, identifier != 0 else { return nil }
    return deviceList().first { $0.id == identifier }
}

private func deviceList() -> [AudioDeviceRecord] {
    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr, size > 0 else { return [] }
    let count = Int(size) / MemoryLayout<AudioDeviceID>.size
    var ids = [AudioDeviceID](repeating: 0, count: count)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return [] }
    return ids.compactMap { id in
        var streamAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var streamSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &streamAddress, 0, nil, &streamSize) == noErr, streamSize > 0 else { return nil }
        var nameAddress = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var name: Unmanaged<CFString>?
        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        AudioObjectGetPropertyData(id, &nameAddress, 0, nil, &nameSize, &name)
        return AudioDeviceRecord(id: id, name: name?.takeRetainedValue() as String? ?? "Output")
    }
}

private func supportsRate(_ device: AudioDeviceID, _ rate: Double) -> Bool {
    var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyAvailableNominalSampleRates, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return false }
    let count = Int(size) / MemoryLayout<AudioValueRange>.size
    var ranges = [AudioValueRange](repeating: AudioValueRange(mMinimum: 0, mMaximum: 0), count: count)
    guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &ranges) == noErr else { return false }
    return ranges.contains { rate >= $0.mMinimum - 1 && rate <= $0.mMaximum + 1 }
}

/// Names the refused format so the error says "can't open DSD256" instead of
/// just quoting a DoP carrier rate the listener won't recognize.
private func rateGateMessage(transport: String, rate: Double) -> String {
    guard transport == "dop" else {
        return "The DAC doesn't advertise \(Int(rate)) Hz, which this file needs"
    }
    let speed: String
    switch rate {
    case ..<200_000: speed = "DSD64"
    case ..<400_000: speed = "DSD128"
    case ..<800_000: speed = "DSD256"
    default: speed = "DSD512"
    }
    // Hand-built so 705600 never renders as "705.600 Hz" in locales that use
    // a dot as the thousands separator.
    let carrier: String
    switch Int(rate.rounded()) {
    case 176_400: carrier = "176.4 kHz"
    case 352_800: carrier = "352.8 kHz"
    case 705_600: carrier = "705.6 kHz"
    default: carrier = "\(Int(rate)) Hz"
    }
    // Kept short on purpose: this surfaces in a macOS notification banner,
    // which truncates anything beyond ~2 lines.
    return "The DAC can't play \(speed) - it lacks the \(carrier) DoP carrier"
}

private func nominalRate(_ device: AudioDeviceID) -> Double {
    var rate: Float64 = 0
    var size = UInt32(MemoryLayout<Float64>.size)
    var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate)
    return rate
}

private func outputStream(_ device: AudioDeviceID) -> AudioStreamID? {
    var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size >= UInt32(MemoryLayout<AudioStreamID>.size) else { return nil }
    var stream = AudioStreamID()
    guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &stream) == noErr else { return nil }
    return stream
}

private func currentFormat(_ device: AudioDeviceID) -> AudioStreamBasicDescription? {
    guard let stream = outputStream(device) else { return nil }
    var format = AudioStreamBasicDescription()
    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    var address = AudioObjectPropertyAddress(mSelector: kAudioStreamPropertyPhysicalFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    guard AudioObjectGetPropertyData(stream, &address, 0, nil, &size, &format) == noErr else { return nil }
    return format
}

private func selectFormat(_ device: AudioDeviceID, rate: Double, bits: Int, dop: Bool) throws -> AudioStreamBasicDescription {
    guard let stream = outputStream(device) else { throw DirectFailure(message: "The output device has no stream") }
    var address = AudioObjectPropertyAddress(mSelector: kAudioStreamPropertyAvailablePhysicalFormats, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(stream, &address, 0, nil, &size) == noErr else {
        throw DirectFailure(message: "Couldn't read the DAC's formats")
    }
    let count = Int(size) / MemoryLayout<AudioStreamRangedDescription>.size
    var formats = [AudioStreamRangedDescription](repeating: AudioStreamRangedDescription(), count: count)
    guard AudioObjectGetPropertyData(stream, &address, 0, nil, &size, &formats) == noErr else {
        throw DirectFailure(message: "Couldn't read the DAC's formats")
    }
    let wantBits: UInt32 = bits >= 32 ? 32 : 24
    // DoP is defined over 24-bit samples. Some DACs only expose packed
    // 24-bit entries and their firmware only demodulates DoP at true 24-bit
    // width (wider containers decode to noise), so allow the 3-byte-per-channel
    // entries the normal >= 4-byte check would reject when riding DoP. PCM
    // keeps the 4-byte floor: writePCM/store left-justify each sample into a
    // full 32-bit word and write 4 bytes per channel, so a 3-byte (24-bit
    // packed) PCM slot would overrun into the neighbouring channel and drop
    // the final sample. The 3-byte floor is therefore gated strictly on the
    // DoP transport - not on DoPDiagnostics.allow24BitPacked, which would let
    // a PCM track select a width the PCM writer cannot handle.
    let channelFloor: UInt32 = dop ? 3 : 4
    let candidate = { (width: UInt32) in
        formats.filter { item in
            let format = item.mFormat
            let channels = max(format.mChannelsPerFrame, 1)
            let listedRate = abs(format.mSampleRate - rate) < 1
            let rangedRate = format.mSampleRate == 0 && item.mSampleRateRange.mMinimum - 1 <= rate && rate <= item.mSampleRateRange.mMaximum + 1
            return (listedRate || rangedRate)
                && format.mFormatID == kAudioFormatLinearPCM
                && format.mBitsPerChannel == width
                && format.mBytesPerFrame >= channels * channelFloor
                && (format.mFormatFlags & kAudioFormatFlagIsNonMixable) != 0
                && (format.mFormatFlags & kAudioFormatFlagIsFloat) == 0
        }
    }
    let matches = candidate(wantBits)
    // DACs that only expose packed integer formats (no 24-in-32
    // aligned-high entry) have nothing at the requested width. Widen to
    // 32-bit instead of failing: writePCM/renderDoP left-justify narrow
    // samples into the 32-bit word, so the content stays bit-perfect.
    let usable = matches.isEmpty ? candidate(32) : matches
    guard let match = usable.max(by: { lhs, rhs in
        let leftHigh = (lhs.mFormat.mFormatFlags & kAudioFormatFlagIsAlignedHigh) != 0
        let rightHigh = (rhs.mFormat.mFormatFlags & kAudioFormatFlagIsAlignedHigh) != 0
        return rightHigh && !leftHigh
    }) else {
        throw DirectFailure(message: "The DAC has no non-mixable integer format at \(Int(rate)) Hz")
    }
    var format = match.mFormat
    if format.mSampleRate == 0 { format.mSampleRate = rate }
    return format
}

private func fallbackFormat(rate: Double, bits: Int) -> AudioStreamBasicDescription {
    let wide = bits >= 32
    let flags: UInt32 = wide
        ? kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonMixable
        : kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsAlignedHigh | kAudioFormatFlagIsNonMixable
    return AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: flags, mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: wide ? 32 : 24, mReserved: 0)
}

private func setNominalRate(_ device: AudioDeviceID, _ rate: Double) {
    var value = rate
    var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    _ = AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<Float64>.size), &value)
    let deadline = Date().addingTimeInterval(2)
    while Date() < deadline && abs(nominalRate(device) - rate) > 1 {
        Thread.sleep(forTimeInterval: 0.02)
    }
}

private func currentVirtualFormat(_ device: AudioDeviceID) -> AudioStreamBasicDescription? {
    guard let stream = outputStream(device) else { return nil }
    var format = AudioStreamBasicDescription()
    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    var address = AudioObjectPropertyAddress(mSelector: kAudioStreamPropertyVirtualFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    guard AudioObjectGetPropertyData(stream, &address, 0, nil, &size, &format) == noErr else { return nil }
    return format
}

private func setBufferFrames(_ device: AudioDeviceID, target: UInt32) {
    var range = AudioValueRange(mMinimum: 64, mMaximum: 4096)
    var rangeSize = UInt32(MemoryLayout<AudioValueRange>.size)
    var rangeAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyBufferFrameSizeRange, mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    _ = AudioObjectGetPropertyData(device, &rangeAddress, 0, nil, &rangeSize, &range)
    var frames = UInt32(min(max(Double(target), range.mMinimum), range.mMaximum))
    var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyBufferFrameSize, mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    _ = AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &frames)
}

/// Switches the stream's physical format directly to a non-mixable integer format.
/// Do NOT write `kAudioStreamPropertyVirtualFormat` here: CoreAudio automatically
/// switches the virtual format to match, whereas writing virtual format explicitly
/// reverts the stream to mixable float.
@discardableResult
private func applyPhysicalFormat(_ device: AudioDeviceID, _ requested: AudioStreamBasicDescription) -> OSStatus {
    guard let stream = outputStream(device) else { return -1 }
    var physical = requested
    var physicalAddress = AudioObjectPropertyAddress(mSelector: kAudioStreamPropertyPhysicalFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    let status = AudioObjectSetPropertyData(stream, &physicalAddress, 0, nil, UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &physical)
    let deadline = Date().addingTimeInterval(2)
    while Date() < deadline {
        var check = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        AudioObjectGetPropertyData(stream, &physicalAddress, 0, nil, &size, &check)
        let physReady = abs(check.mSampleRate - requested.mSampleRate) < 1 && check.mFormatFlags == requested.mFormatFlags
        let virt = currentVirtualFormat(device)
        let virtReady = virt.map { abs($0.mSampleRate - requested.mSampleRate) < 1 && ($0.mFormatFlags & kAudioFormatFlagIsFloat) == 0 } ?? false
        if physReady && virtReady { break }
        Thread.sleep(forTimeInterval: 0.02)
    }
    return status
}

/// Puts the DAC back into a mixable integer physical format and a float virtual
/// format at `rate`, so macOS can send system audio to it again.
private func returnToMixer(_ device: AudioDeviceID, rate: Double, preferred: AudioStreamBasicDescription?) {
    guard let stream = outputStream(device) else { return }
    setNominalRate(device, rate)
    let physical = rangedFormats(stream, kAudioStreamPropertyAvailablePhysicalFormats).filter {
        abs($0.mSampleRate - rate) < 1
            && $0.mFormatID == kAudioFormatLinearPCM
            && ($0.mFormatFlags & kAudioFormatFlagIsNonMixable) == 0
    }
    let preferredMixable = preferred.flatMap { saved in
        physical.first { $0.mFormatFlags == saved.mFormatFlags && $0.mBitsPerChannel == saved.mBitsPerChannel }
    }
    if var format = preferredMixable ?? physical.max(by: { $0.mBitsPerChannel < $1.mBitsPerChannel }) {
        var address = AudioObjectPropertyAddress(mSelector: kAudioStreamPropertyPhysicalFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        _ = AudioObjectSetPropertyData(stream, &address, 0, nil, UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &format)
    }
    let virtual = rangedFormats(stream, kAudioStreamPropertyAvailableVirtualFormats).first {
        abs($0.mSampleRate - rate) < 1 && ($0.mFormatFlags & kAudioFormatFlagIsFloat) != 0
    }
    if var format = virtual {
        var address = AudioObjectPropertyAddress(mSelector: kAudioStreamPropertyVirtualFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        _ = AudioObjectSetPropertyData(stream, &address, 0, nil, UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &format)
    }
    let deadline = Date().addingTimeInterval(0.5)
    while Date() < deadline {
        if let live = currentVirtualFormat(device), (live.mFormatFlags & kAudioFormatFlagIsFloat) != 0 { break }
        Thread.sleep(forTimeInterval: 0.02)
    }
}

private func rangedFormats(_ stream: AudioStreamID, _ selector: AudioObjectPropertySelector) -> [AudioStreamBasicDescription] {
    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(stream, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
    var items = [AudioStreamRangedDescription](repeating: AudioStreamRangedDescription(), count: Int(size) / MemoryLayout<AudioStreamRangedDescription>.size)
    guard AudioObjectGetPropertyData(stream, &address, 0, nil, &size, &items) == noErr else { return [] }
    return items.map { item in
        var format = item.mFormat
        if format.mSampleRate == 0 { format.mSampleRate = item.mSampleRateRange.mMinimum }
        return format
    }
}

private func hogOwner(_ device: AudioDeviceID) -> pid_t {
    var pid: pid_t = -1
    var size = UInt32(MemoryLayout<pid_t>.size)
    var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyHogMode, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    AudioObjectGetPropertyData(device, &address, 0, nil, &size, &pid)
    return pid
}

private func defaultDevice(_ selector: AudioObjectPropertySelector) -> AudioDeviceID? {
    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var identifier = AudioDeviceID()
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &identifier) == noErr, identifier != 0 else { return nil }
    return identifier
}

private func setDefault(_ selector: AudioObjectPropertySelector, _ device: AudioDeviceID) {
    guard defaultDevice(selector) != device else { return }
    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var identifier = device
    _ = AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &identifier)
}

private func isAlive(_ device: AudioDeviceID) -> Bool {
    var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsAlive, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var value: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr && value != 0
}

private func takeHog(_ device: AudioDeviceID) throws {
    var pid: pid_t = -1
    var size = UInt32(MemoryLayout<pid_t>.size)
    var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyHogMode, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    AudioObjectGetPropertyData(device, &address, 0, nil, &size, &pid)
    if pid == getpid() { return }
    if pid != -1 {
        throw DirectFailure(message: "The DAC is already in exclusive use by process \(pid)")
    }
    var ignored: pid_t = 0
    let status = AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<pid_t>.size), &ignored)
    guard status == noErr else { throw DirectFailure(message: "Couldn't take exclusive access to the DAC (\(status))") }
}

private func releaseHog(_ device: AudioDeviceID) {
    var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyHogMode, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var pid: pid_t = -1
    var size = UInt32(MemoryLayout<pid_t>.size)
    AudioObjectGetPropertyData(device, &address, 0, nil, &size, &pid)
    guard pid == getpid() else { return }
    var ignored: pid_t = 0
    AudioObjectSetPropertyData(device, &address, 0, nil, size, &ignored)
}

private extension DirectOutput {
    func releaseHog() { DirectAudio_releaseHog(deviceID) }
}

private func DirectAudio_releaseHog(_ device: AudioDeviceID) { releaseHog(device) }
