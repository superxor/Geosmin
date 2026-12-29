import AVFoundation
import DirectAudio
import Foundation
import Synchronization

/// Streams decoded DSD64 → 88.2 kHz Float32 PCM from an SACD ISO track through
/// standard macOS shared audio (`AVAudioEngine`), so SACD ISO playback works
/// without Direct mode (supporting volume, 10-band EQ, seeking, and device switches).
final class SACDSharedPlaybackSession: @unchecked Sendable {
    enum State {
        case stopped
        case ready
        case playing
        case paused
    }

    // MARK: - Callbacks (invoked on MainActor)

    @MainActor var onDidStartPlaying: (() -> Void)?
    @MainActor var onStateChanged: ((_ newState: State, _ previous: State) -> Void)?
    @MainActor var onDidFinishPlaying: ((_ progress: Double, _ duration: Double) -> Void)?
    @MainActor var onError: ((_ error: Error) -> Void)?

    // MARK: - Public state (MainActor)

    @MainActor private(set) var state: State = .stopped
    @MainActor private(set) var duration: Double = 0

    @MainActor var currentTime: Double {
        let frames = ring.playedFrames.load(ordering: .relaxed)
        let seconds = Double(frames) / SACDPCMDecoder.outputSampleRate
        if duration > 0 {
            return min(max(0, seconds), duration)
        }
        return max(0, seconds)
    }

    // MARK: - Audio graph & producer

    private let ring = StereoFloatRingBuffer(capacity: 131_072) // ~1.48 s at 88.2 kHz
    private let decodeQueue = DispatchQueue(label: "local.geosmin.sacd.pcm.decode", qos: .userInitiated)
    private let generation = Atomic<UInt64>(0)

    // Accessed only on `decodeQueue`.
    private var decoder: SACDPCMDecoder?
    private var producerTimer: DispatchSourceTimer?

    // Accessed only on `@MainActor`.
    @MainActor private var engine: AVAudioEngine?
    @MainActor private var eqNode: AVAudioUnitEQ?
    @MainActor private var configObserver: NSObjectProtocol?
    @MainActor private var volume: Float = 1.0
    @MainActor private var eqEnabled = false
    @MainActor private var eqBands: [Float] = Array(repeating: 0, count: 10)
    @MainActor private var eqPreamp: Float = 0

    deinit {
        generation.add(1, ordering: .relaxed)
        let timer = producerTimer
        timer?.cancel()
    }

    // MARK: - Controls (MainActor)

    @MainActor
    func load(url: URL, trackNumber: Int, startPaused: Bool) {
        let previous = state
        teardownActivePlaybackOnMain(resetState: false)

        let gen = generation.wrappingAdd(1, ordering: .relaxed).newValue
        duration = 0
        state = .ready
        if previous != .ready {
            onStateChanged?(.ready, previous)
        }

        decodeQueue.async { [weak self] in
            guard let self else { return }
            self.stopProducerTimerOnDecodeQueue()
            self.decoder = nil
            self.ring.reset(playedFrames: 0)

            guard self.generation.load(ordering: .relaxed) == gen else { return }

            do {
                let opened = try SACDPCMDecoder(url: url, trackNumber: trackNumber)
                guard self.generation.load(ordering: .relaxed) == gen else { return }
                self.decoder = opened
                let trackDuration = opened.duration

                // Pre-buffer ~0.2s so the first render callbacks never underrun.
                self.fillRingOnDecodeQueue(expectedGeneration: gen, targetFrames: 16_384)
                guard self.generation.load(ordering: .relaxed) == gen else { return }
                // A decoder failure schedules the main-thread error path; do
                // not configure or start an engine for a failed pre-buffer.
                if self.ring.decoderError.load(ordering: .acquiring) { return }

                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    MainActor.assumeIsolated {
                        guard self.generation.load(ordering: .relaxed) == gen else { return }
                        self.duration = trackDuration
                        self.ensureEngineConfiguredOnMain(generation: gen)
                        if startPaused {
                            let prev = self.state
                            self.state = .paused
                            self.onStateChanged?(.paused, prev)
                        } else {
                            self.startEngineAndProducerOnMain(generation: gen, emitStart: true)
                        }
                    }
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    MainActor.assumeIsolated {
                        guard self.generation.load(ordering: .relaxed) == gen else { return }
                        let prev = self.state
                        self.state = .stopped
                        if prev != .stopped {
                            self.onStateChanged?(.stopped, prev)
                        }
                        self.onError?(error)
                    }
                }
            }
        }
    }

    @MainActor
    func pause() {
        guard state == .playing else { return }
        engine?.pause()
        decodeQueue.sync {
            self.stopProducerTimerOnDecodeQueue()
        }
        let prev = state
        state = .paused
        onStateChanged?(.paused, prev)
    }

    @MainActor
    func resume() {
        guard state == .paused else { return }
        let gen = generation.load(ordering: .relaxed)
        startEngineAndProducerOnMain(generation: gen, emitStart: false)
    }

    @MainActor
    func stop(emitStateChange: Bool = false) {
        let prev = state
        teardownActivePlaybackOnMain(resetState: true)
        if emitStateChange, prev != .stopped {
            onStateChanged?(.stopped, prev)
        }
    }

    @MainActor
    func seek(to seconds: Double) -> Bool {
        guard state == .playing || state == .paused else { return false }
        let clamped = duration > 0 ? min(max(0, seconds), duration) : max(0, seconds)
        let wasPlaying = (state == .playing)

        engine?.stop()
        let gen = generation.wrappingAdd(1, ordering: .relaxed).newValue

        var sought = false
        decodeQueue.sync {
            self.stopProducerTimerOnDecodeQueue()
            guard let decoder = self.decoder else { return }
            sought = decoder.seek(to: clamped)
            if sought {
                let targetFrame = Int64((clamped * SACDPCMDecoder.outputSampleRate).rounded())
                self.ring.reset(playedFrames: targetFrame)
                self.fillRingOnDecodeQueue(expectedGeneration: gen, targetFrames: 16_384)
            }
        }

        let decodeFailed = ring.decoderError.load(ordering: .acquiring)
        guard sought, !decodeFailed else {
            if wasPlaying && !decodeFailed {
                startEngineAndProducerOnMain(generation: gen, emitStart: false)
            }
            return false
        }

        // Reconfigure engine callback generation so EOF uses the post-seek generation.
        rebuildEngineOnMain(generation: gen)
        if wasPlaying {
            startEngineAndProducerOnMain(generation: gen, emitStart: false)
        }
        return true
    }

    // MARK: - Effects & Volume (MainActor)

    @MainActor
    func setVolume(_ value: Float) {
        volume = max(0, min(1, value))
        engine?.mainMixerNode.outputVolume = volume
    }

    @MainActor
    func setEQ(enabled: Bool, bands: [Float], preamp: Float) {
        eqEnabled = enabled
        eqBands = bands
        eqPreamp = preamp
        applyEQSettingsOnMain()
    }

    // MARK: - Engine Management (MainActor)

    @MainActor
    private func teardownActivePlaybackOnMain(resetState: Bool) {
        generation.wrappingAdd(1, ordering: .relaxed)
        engine?.stop()
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
        engine = nil
        eqNode = nil

        decodeQueue.sync {
            self.stopProducerTimerOnDecodeQueue()
            self.decoder = nil
            self.ring.reset(playedFrames: 0)
        }

        if resetState {
            state = .stopped
            duration = 0
        }
    }

    @MainActor
    private func ensureEngineConfiguredOnMain(generation gen: UInt64) {
        rebuildEngineOnMain(generation: gen)
    }

    @MainActor
    private func rebuildEngineOnMain(generation gen: UInt64) {
        engine?.stop()
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }

        let newEngine = AVAudioEngine()
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: SACDPCMDecoder.outputSampleRate,
            channels: 2,
            interleaved: false
        )!

        let ringRef = ring
        let sourceNode = AVAudioSourceNode(format: format) { [weak self] _, _, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            guard abl.count >= 2,
                  let leftPtr = abl[0].mData?.assumingMemoryBound(to: Float.self),
                  let rightPtr = abl[1].mData?.assumingMemoryBound(to: Float.self) else {
                return noErr
            }
            let count = Int(frameCount)
            let popped = ringRef.read(left: leftPtr, right: rightPtr, frames: count)
            if popped < count {
                for i in popped..<count {
                    leftPtr[i] = 0
                    rightPtr[i] = 0
                }
                if ringRef.decoderEOF.load(ordering: .acquiring),
                   ringRef.availableToRead == 0,
                   !ringRef.eofSignaled.exchange(true, ordering: .acquiringAndReleasing) {
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated {
                            self?.handlePlaybackEOFOnMain(generation: gen)
                        }
                    }
                }
            }
            return noErr
        }

        let newEQ = AVAudioUnitEQ(numberOfBands: 10)
        let frequencies = EqualizerFrequency.allFrequencies
        for (index, freq) in frequencies.enumerated() where index < newEQ.bands.count {
            let band = newEQ.bands[index]
            band.filterType = .parametric
            band.frequency = freq
            band.bandwidth = 1.0
            band.bypass = false
        }

        newEngine.attach(sourceNode)
        newEngine.attach(newEQ)
        newEngine.connect(sourceNode, to: newEQ, format: format)
        newEngine.connect(newEQ, to: newEngine.mainMixerNode, format: format)
        newEngine.mainMixerNode.outputVolume = volume
        newEngine.prepare()

        engine = newEngine
        eqNode = newEQ
        applyEQSettingsOnMain()

        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: newEngine,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.state == .playing,
                      self.generation.load(ordering: .relaxed) == gen else { return }
                do {
                    try self.engine?.start()
                } catch {
                    Logger.warning("Failed to restart SACD audio engine after route change: \(error.localizedDescription)")
                }
            }
        }
    }

    @MainActor
    private func applyEQSettingsOnMain() {
        guard let eqNode else { return }
        eqNode.bypass = !eqEnabled
        eqNode.globalGain = eqEnabled ? eqPreamp : 0
        for index in 0..<min(eqNode.bands.count, eqBands.count) {
            eqNode.bands[index].gain = eqEnabled ? eqBands[index] : 0
        }
    }

    @MainActor
    private func startEngineAndProducerOnMain(generation gen: UInt64, emitStart: Bool) {
        guard let engine else { return }
        do {
            try engine.start()
        } catch {
            let prev = state
            state = .stopped
            if prev != .stopped {
                onStateChanged?(.stopped, prev)
            }
            onError?(error)
            return
        }

        decodeQueue.async { [weak self] in
            self?.startProducerTimerOnDecodeQueue(expectedGeneration: gen)
        }

        let prev = state
        state = .playing
        if emitStart {
            onDidStartPlaying?()
        }
        if prev != .playing {
            onStateChanged?(.playing, prev)
        }
    }

    @MainActor
    private func handleDecoderErrorOnMain(generation gen: UInt64) {
        guard generation.load(ordering: .relaxed) == gen else { return }
        let previous = state
        teardownActivePlaybackOnMain(resetState: true)
        if previous != .stopped {
            onStateChanged?(.stopped, previous)
        }
        onError?(DirectFailure(message: "SACD track read failed; the file may be corrupt."))
    }

    @MainActor
    private func handlePlaybackEOFOnMain(generation gen: UInt64) {
        guard generation.load(ordering: .relaxed) == gen, state == .playing else { return }
        if ring.decoderError.load(ordering: .acquiring) {
            handleDecoderErrorOnMain(generation: gen)
            return
        }
        let finalDuration = duration
        let finalProgress = finalDuration > 0 ? finalDuration : currentTime
        teardownActivePlaybackOnMain(resetState: true)
        onDidFinishPlaying?(finalProgress, finalDuration)
    }

    // MARK: - Producer Loop (decodeQueue only)

    private func startProducerTimerOnDecodeQueue(expectedGeneration gen: UInt64) {
        stopProducerTimerOnDecodeQueue()
        guard generation.load(ordering: .relaxed) == gen else { return }

        fillRingOnDecodeQueue(expectedGeneration: gen, targetFrames: ring.capacity - 4096)
        if ring.decoderError.load(ordering: .acquiring) { return }

        let timer = DispatchSource.makeTimerSource(queue: decodeQueue)
        timer.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20), leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            guard self.generation.load(ordering: .relaxed) == gen else {
                self.stopProducerTimerOnDecodeQueue()
                return
            }
            self.fillRingOnDecodeQueue(expectedGeneration: gen, targetFrames: self.ring.capacity - 4096)
        }
        timer.resume()
        producerTimer = timer
    }

    private func stopProducerTimerOnDecodeQueue() {
        producerTimer?.cancel()
        producerTimer = nil
    }

    private func fillRingOnDecodeQueue(expectedGeneration gen: UInt64, targetFrames: Int) {
        guard let decoder, !ring.decoderEOF.load(ordering: .relaxed) else { return }
        let chunkFrames = 4096
        var tempL = [Float](repeating: 0, count: chunkFrames)
        var tempR = [Float](repeating: 0, count: chunkFrames)

        while generation.load(ordering: .relaxed) == gen,
              ring.availableToRead < targetFrames,
              ring.availableToWrite >= chunkFrames {
            let got = tempL.withUnsafeMutableBufferPointer { lBuf in
                tempR.withUnsafeMutableBufferPointer { rBuf in
                    decoder.readPCM(left: lBuf.baseAddress!, right: rBuf.baseAddress!, maxFrames: chunkFrames)
                }
            }
            if got <= 0 {
                let failed = decoder.readErrorCount > 0
                if failed {
                    ring.decoderError.store(true, ordering: .releasing)
                }
                ring.decoderEOF.store(true, ordering: .releasing)
                stopProducerTimerOnDecodeQueue()
                if failed {
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        MainActor.assumeIsolated {
                            self.handleDecoderErrorOnMain(generation: gen)
                        }
                    }
                }
                break
            }
            tempL.withUnsafeBufferPointer { lBuf in
                tempR.withUnsafeBufferPointer { rBuf in
                    ring.write(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frames: got)
                }
            }
        }
    }
}

// MARK: - Lock-Free SPSC Ring Buffer

private final class StereoFloatRingBuffer: @unchecked Sendable {
    let capacity: Int
    private let mask: Int
    private let left: UnsafeMutablePointer<Float>
    private let right: UnsafeMutablePointer<Float>
    private let readIndex = Atomic<UInt64>(0)
    private let writeIndex = Atomic<UInt64>(0)

    let playedFrames = Atomic<Int64>(0)
    let decoderEOF = Atomic<Bool>(false)
    let decoderError = Atomic<Bool>(false)
    let eofSignaled = Atomic<Bool>(false)

    init(capacity: Int) {
        precondition(capacity > 0 && (capacity & (capacity - 1)) == 0, "Capacity must be a power of two")
        self.capacity = capacity
        self.mask = capacity - 1
        self.left = .allocate(capacity: capacity)
        self.right = .allocate(capacity: capacity)
    }

    deinit {
        left.deallocate()
        right.deallocate()
    }

    var availableToRead: Int {
        let w = writeIndex.load(ordering: .acquiring)
        let r = readIndex.load(ordering: .relaxed)
        return Int(w &- r)
    }

    var availableToWrite: Int {
        let w = writeIndex.load(ordering: .relaxed)
        let r = readIndex.load(ordering: .acquiring)
        return capacity - Int(w &- r)
    }

    /// Must only be called when neither producer nor consumer is running.
    func reset(playedFrames frames: Int64) {
        readIndex.store(0, ordering: .relaxed)
        writeIndex.store(0, ordering: .relaxed)
        playedFrames.store(frames, ordering: .relaxed)
        decoderEOF.store(false, ordering: .relaxed)
        decoderError.store(false, ordering: .relaxed)
        eofSignaled.store(false, ordering: .relaxed)
    }

    func write(left srcL: UnsafePointer<Float>, right srcR: UnsafePointer<Float>, frames: Int) {
        let writable = min(frames, availableToWrite)
        guard writable > 0 else { return }
        let w = writeIndex.load(ordering: .relaxed)
        let start = Int(w) & mask
        let first = min(writable, capacity - start)
        left.advanced(by: start).update(from: srcL, count: first)
        right.advanced(by: start).update(from: srcR, count: first)
        let second = writable - first
        if second > 0 {
            left.update(from: srcL.advanced(by: first), count: second)
            right.update(from: srcR.advanced(by: first), count: second)
        }
        writeIndex.store(w &+ UInt64(writable), ordering: .releasing)
    }

    func read(left dstL: UnsafeMutablePointer<Float>, right dstR: UnsafeMutablePointer<Float>, frames: Int) -> Int {
        let readable = min(frames, availableToRead)
        guard readable > 0 else { return 0 }
        let r = readIndex.load(ordering: .relaxed)
        let start = Int(r) & mask
        let first = min(readable, capacity - start)
        dstL.update(from: left.advanced(by: start), count: first)
        dstR.update(from: right.advanced(by: start), count: first)
        let second = readable - first
        if second > 0 {
            dstL.advanced(by: first).update(from: left, count: second)
            dstR.advanced(by: first).update(from: right, count: second)
        }
        readIndex.store(r &+ UInt64(readable), ordering: .releasing)
        playedFrames.add(Int64(readable), ordering: .relaxed)
        return readable
    }
}
