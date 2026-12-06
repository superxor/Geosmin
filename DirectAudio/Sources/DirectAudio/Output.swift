import AudioToolbox
import CoreAudio
import Foundation
import USBNative

private let savedDeviceKey = "directOutputSavedDevice"
private let savedRateKey = "directOutputSavedRate"

public final class DirectOutput: @unchecked Sendable {
    public private(set) var state: String = "stopped"
    public private(set) var signal: DirectSignal?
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
    public private(set) var pendingURL: URL?
    public private(set) var pendingEntryId: String?
    /// Same-rate joins completed without stopping the device.
    public private(set) var splices = 0

    public init() {}

    deinit { dopScratch.deallocate() }

    private struct Segment {
        let id: String
        let url: URL
        let startByte: Int
        let startOffsetFrames: Int64
        let duration: Double
        let signal: DirectSignal
    }

    private var source: SampleSource?
    private var deviceID = AudioDeviceID()
    private var procID: AudioDeviceIOProcID?
    private var ring = ByteRing(capacity: 8 * 1024 * 1024)
    private var thread: Thread?
    private var running = false
    private var paused = false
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
    private var nativeSession: UnsafeMutableRawPointer?
    private var hogged = false
    private var suppressFinish = false
    private var savedDefaultOutput: AudioDeviceID?
    private var savedSystemOutput: AudioDeviceID?

    public var volume: Float {
        get { hardwareVolume() }
        set { setHardwareVolume(newValue) }
    }

    public var progress: Double {
        advanceSegmentsIfNeeded()
        lock.lock()
        let current = segments.first
        lock.unlock()
        guard let current, current.signal.sampleRate > 0 else { return source?.position ?? 0 }
        if current.signal.transport == "native" { return source?.position ?? 0 }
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

    public static func outputDeviceNames() -> [String] {
        deviceList().map(\.name)
    }

    /// The output macOS is currently using. Direct mode uses this until a device is chosen.
    public static func defaultOutputDeviceName() -> String? {
        defaultOutputDevice()?.name
    }

    /// Dumps the named DAC's USB audio alternate settings, including any RAW_DATA one.
    public static func describeNativeUSB(deviceName: String) -> String {
        var buffer = [CChar](repeating: 0, count: 4096)
        deviceName.withCString { usb_native_describe($0, &buffer, buffer.count) }
        return String(cString: buffer)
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
        pendingURL = nil
        pendingEntryId = nil
        sessionGeneration &+= 1
        seekGeneration = 0
        lock.unlock()
        dopOutputFrame = 0
        do {
            let source = try AudioSource.open(url)
            let device = try resolveDevice(deviceName)
            if hogged && deviceID != 0 && deviceID != device.id {
                stop()
            }
            self.source = source
            lock.lock()
            signal = source.signal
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
            if source.signal.transport == "native" {
                try startNative(source, productName: device.name)
                running = true
                paused = false
                state = "playing"
                thread = Thread { [weak self] in self?.decodeLoop() }
                thread?.name = "DirectAudio decode"
                thread?.start()
            } else {
                try startHAL(source, device: device)
                running = true
                paused = false
                state = "playing"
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
        state = "paused"
    }

    public func resume() {
        lock.lock()
        paused = false
        lock.unlock()
        state = "playing"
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
        if let nativeSession {
            usb_native_close(nativeSession)
            self.nativeSession = nil
        }
        let deadline = Date().addingTimeInterval(2)
        while thread?.isFinished == false && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        thread = nil
        ring.clear()
        source = nil
        lock.lock()
        segments.removeAll()
        pendingURL = nil
        pendingEntryId = nil
        lock.unlock()
        state = "stopped"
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
            ring.clear()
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
        ring.clear()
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
        pendingURL = nil
        pendingEntryId = nil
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
            throw DirectFailure(message: "The DAC does not advertise \(Int(rate)) Hz, which this file needs")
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
        let format = (try? selectFormat(device.id, rate: rate, bits: source.signal.bitDepth))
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
        // High sample rates (DoP 352.8 / 705.6 kHz) have sub-millisecond callback
        // budgets at 512 frames; give the IOProc a larger slice so it never drops.
        setBufferFrames(device.id, target: rate >= 352_800 ? 2048 : 512)
        var proc: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcID(device.id, ioRender, Unmanaged.passUnretained(self).toOpaque(), &proc)
        guard status == noErr, let proc else {
            throw DirectFailure(message: "Couldn't start the audio callback (\(status))")
        }
        procID = proc
    }

    private func startNative(_ source: SampleSource, productName: String) throws {
        var session: UnsafeMutableRawPointer?
        var message = [CChar](repeating: 0, count: 512)
        let rate = UInt32(source.signal.sampleRate)
        let status = productName.withCString { usb_native_open($0, rate, &session, &message, message.count) }
        guard status == 0, let session else {
            throw DirectFailure(message: String(cString: message))
        }
        nativeSession = session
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
            if maxAhead < ring.capacity && ring.count >= maxAhead {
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
                    if !splice(expectedSeekGen: gen) {
                        if drain(expectedSeekGen: gen) { break }
                    }
                    continue
                }
                writePCM(pcm, frames: count)
                reader.unlock()
            } else if transport == "dop" {
                let count = source.readDSD(left: left, right: right, count: framesPerChunk * 2)
                if count < 2 {
                    reader.unlock()
                    if !splice(expectedSeekGen: gen) {
                        writeSilence(frames: 2048)
                        if drain(expectedSeekGen: gen) { break }
                    }
                    continue
                }
                writeDoP(left: left, right: right, bytes: count)
                reader.unlock()
            } else {
                let count = source.readDSD(left: left, right: right, count: framesPerChunk * 4)
                if count < 4 {
                    reader.unlock()
                    if !splice(expectedSeekGen: gen) {
                        if drain(expectedSeekGen: gen) { break }
                    }
                    continue
                }
                let frames = count / 4
                var packed = [UInt8](repeating: 0, count: frames * 8)
                for frame in 0..<frames {
                    for byte in 0..<4 {
                        packed[frame * 8 + byte] = left[frame * 4 + byte]
                        packed[frame * 8 + 4 + byte] = right[frame * 4 + byte]
                    }
                }
                reader.unlock()
                if usb_native_write(nativeSession, packed, UInt32(frames)) != 0 { break }
            }
        }
        advanceSegmentsIfNeeded()
        lock.lock()
        let shouldFinish = !suppressFinish
        let gen = sessionGeneration
        running = false
        lock.unlock()
        if shouldFinish {
            state = "stopped"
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
                pendingURL = candidate.url
                pendingEntryId = candidate.id.isEmpty ? nil : candidate.id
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
        pendingURL = nil
        pendingEntryId = nil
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
            signal = next.signal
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
        let alignedHigh = (deviceFormat.mFormatFlags & kAudioFormatFlagIsAlignedHigh) != 0
        guard alignedHigh, significantBits < 32 else { return 0 }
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
        while offset < bytes.count {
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
        for buffer in buffers {
            guard let data = buffer.mData else { continue }
            let needed = Int(buffer.mDataByteSize)
            if isDoP {
                renderDoP(data, count: needed, silenceOnly: isPaused)
            } else if isPaused {
                memset(data, 0, needed)
            } else {
                let got = ring.read(into: data, count: needed)
                if got < needed { memset(data.advanced(by: got), 0, needed - got) }
            }
        }
    }

    /// Markers are applied here, one per output frame, including the 0x69 DSD
    /// silence used when paused or when the decoder falls behind. Zero heap
    /// allocations and zero locks so 352.8/705.6 kHz callbacks never miss a slice.
    private func renderDoP(_ data: UnsafeMutableRawPointer, count: Int, silenceOnly: Bool) {
        let frameBytes = max(Int(deviceFormat.mBytesPerFrame), 8)
        let channels = max(Int(deviceFormat.mChannelsPerFrame), 1)
        let width = max(frameBytes / channels, 4)
        let shift = UInt32(containerShift(significantBits: 24))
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
            if whole < chunk * 4 { memset(raw.advanced(by: whole), 0x69, chunk * 4 - whole) }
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
        guard deviceID != 0 else { return }
        var scalar = Float32(min(max(value, 0), 1))
        for element: UInt32 in [1, 2] {
            var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioObjectPropertyScopeOutput, mElement: element)
            guard AudioObjectHasProperty(deviceID, &address) else { continue }
            AudioObjectSetPropertyData(deviceID, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &scalar)
        }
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

private func selectFormat(_ device: AudioDeviceID, rate: Double, bits: Int) throws -> AudioStreamBasicDescription {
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
    let matches = formats.filter { item in
        let format = item.mFormat
        let channels = max(format.mChannelsPerFrame, 1)
        let listedRate = abs(format.mSampleRate - rate) < 1
        let rangedRate = format.mSampleRate == 0 && item.mSampleRateRange.mMinimum - 1 <= rate && rate <= item.mSampleRateRange.mMaximum + 1
        return (listedRate || rangedRate)
            && format.mFormatID == kAudioFormatLinearPCM
            && format.mBitsPerChannel == wantBits
            && format.mBytesPerFrame >= channels * 4
            && (format.mFormatFlags & kAudioFormatFlagIsNonMixable) != 0
            && (format.mFormatFlags & kAudioFormatFlagIsFloat) == 0
    }
    guard let match = matches.max(by: { lhs, rhs in
        let leftHigh = (lhs.mFormat.mFormatFlags & kAudioFormatFlagIsAlignedHigh) != 0
        let rightHigh = (rhs.mFormat.mFormatFlags & kAudioFormatFlagIsAlignedHigh) != 0
        return rightHigh && !leftHigh
    }) else {
        throw DirectFailure(message: "The DAC has no non-mixable \(wantBits)-bit format at \(Int(rate)) Hz")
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

private final class ByteRing: @unchecked Sendable {
    private let storage: UnsafeMutableRawPointer
    let capacity: Int
    private var readIndex = 0
    private var writeIndex = 0
    private var lock = os_unfair_lock()

    init(capacity: Int) {
        var size = 1
        while size < capacity { size <<= 1 }
        self.capacity = size
        storage = .allocate(byteCount: size, alignment: 16)
        memset(storage, 0, size)
    }

    deinit { storage.deallocate() }

    func write(_ bytes: [UInt8], offset: Int) -> Int {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        let used = writeIndex - readIndex
        let free = capacity - used
        let count = min(free, bytes.count - offset)
        guard count > 0 else { return 0 }
        let mask = capacity - 1
        let start = writeIndex & mask
        let first = min(count, capacity - start)
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            memcpy(storage.advanced(by: start), base.advanced(by: offset), first)
            if count > first {
                memcpy(storage, base.advanced(by: offset + first), count - first)
            }
        }
        writeIndex += count
        return count
    }

    func read(into destination: UnsafeMutableRawPointer, count: Int) -> Int {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        let available = writeIndex - readIndex
        let n = min(available, count)
        guard n > 0 else { return 0 }
        let mask = capacity - 1
        let start = readIndex & mask
        let first = min(n, capacity - start)
        memcpy(destination, storage.advanced(by: start), first)
        if n > first {
            memcpy(destination.advanced(by: first), storage, n - first)
        }
        readIndex += n
        return n
    }

    var isEmpty: Bool {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return writeIndex == readIndex
    }

    var count: Int {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return writeIndex - readIndex
    }

    var totalRead: Int {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return readIndex
    }

    var totalWritten: Int {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return writeIndex
    }

    func clear() {
        os_unfair_lock_lock(&lock)
        readIndex = 0
        writeIndex = 0
        os_unfair_lock_unlock(&lock)
    }
}
