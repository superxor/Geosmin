import AudioToolbox
import Foundation

public struct DirectSignal: Equatable {
    public let sampleRate: Double
    /// Channels the DAC actually receives. Direct mode sends front left and
    /// right only, so a multichannel file reports 2 here.
    public let channels: Int
    /// Channels the file carries before any truncation - 2 for stereo, 6 for
    /// 5.1, and so on. `sourceChannels > channels` means the player dropped
    /// channels; the app surfaces that as a warning (downmixing inside direct
    /// mode would process the samples and break bit-perfect).
    public let sourceChannels: Int
    public let bitDepth: Int
    public let bitPerfect: Bool
    /// pcm or dop
    public let transport: String
    public let dsdRate: Int?

    public init(
        sampleRate: Double,
        channels: Int,
        sourceChannels: Int,
        bitDepth: Int,
        bitPerfect: Bool,
        transport: String,
        dsdRate: Int?
    ) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.sourceChannels = sourceChannels
        self.bitDepth = bitDepth
        self.bitPerfect = bitPerfect
        self.transport = transport
        self.dsdRate = dsdRate
    }

    public var summary: String {
        if transport == "dop", let dsdRate {
            return "DSD\(dsdRate / 44100) via DoP at \(Self.rate(sampleRate)), bit-perfect"
        }
        let quality = bitPerfect ? "bit-perfect" : "not bit-perfect"
        return "\(Self.rate(sampleRate)) / \(bitDepth)-bit, \(quality)"
    }

    /// Short badge-style description: the transport only. The file badges
    /// already carry format, rate and depth, and "Direct" implies bit-perfect.
    public var marker: String {
        if transport == "dop", dsdRate != nil {
            return "DoP \(Self.rate(sampleRate))"
        }
        return "Direct"
    }

    /// Stream-format identity for gapless-splice decisions: what the DAC
    /// receives, not what the file carried. sourceChannels is deliberately
    /// excluded - a 5.1 track truncated to front L/R presents the same stereo
    /// signal as a stereo track, so splicing them must not restart the stream.
    public func matches(_ other: DirectSignal?) -> Bool {
        guard let other else { return false }
        return sampleRate == other.sampleRate && bitDepth == other.bitDepth && transport == other.transport && channels == other.channels
    }

    private static func rate(_ hz: Double) -> String {
        if hz >= 1000 { return String(format: "%.1f kHz", hz / 1000).replacingOccurrences(of: ".0 kHz", with: " kHz") }
        return "\(Int(hz)) Hz"
    }
}

public enum DirectDecode {
    /// First decoded PCM frames, interleaved, right-aligned. For checking a file
    /// against an independent decoder.
    public static func pcmWords(_ url: URL, frames: Int) throws -> [Int32] {
        let source = try AudioSource.open(url)
        let buffer = UnsafeMutablePointer<Int32>.allocate(capacity: max(frames, 1) * 2)
        defer { buffer.deallocate() }
        let count = source.readPCM(buffer, frames: frames)
        return (0..<(count * 2)).map { buffer[$0] }
    }

    /// Open any source the direct-mode stack can decode (PCM, DSD, WavPack,
    /// SACD ISO, cue slices, registered custom decoders). Used by the offline
    /// analysis scan; playback itself goes through the audio backend.
    public static func openSource(_ url: URL) throws -> SampleSource {
        try AudioSource.open(url)
    }
}

public struct DirectFailure: Error, CustomStringConvertible, LocalizedError {
    public let message: String
    public init(message: String) { self.message = message }
    public var description: String { message }
    // Without this, `error.localizedDescription` falls back to Foundation's
    // default "The operation couldn't be completed. (DirectFailure error 1.)",
    // which hid the real reason (device refused, rate gate, hog conflict) from
    // both the logs and any caller that reads `localizedDescription` directly.
    public var errorDescription: String? { message }
}

public protocol SampleSource: AnyObject {
    var signal: DirectSignal { get }
    var duration: Double { get }
    var position: Double { get }
    /// Read errors since the source was opened: incremented whenever the
    /// underlying decoder reports a failure instead of a clean end of file.
    /// A track that ends with a nonzero count did not finish cleanly, and the
    /// player can tell the listener about it. Accessed from the decode thread
    /// (the same thread that calls the read methods), so implementations may
    /// use plain stored properties.
    var readErrorCount: Int64 { get }
    func readPCM(_ destination: UnsafeMutablePointer<Int32>, frames: Int) -> Int
    func readDSD(left: UnsafeMutablePointer<UInt8>, right: UnsafeMutablePointer<UInt8>, count: Int) -> Int
    func seek(to seconds: Double) -> Bool
}

extension SampleSource {
    /// Sources that only ever end cleanly report no errors.
    var readErrorCount: Int64 { 0 }
}

public enum DirectAudioDecoders {
    private static let lock = NSLock()
    private static var openers: [String: (URL) throws -> SampleSource] = [:]

    public static func register(extensions: [String], opener: @escaping (URL) throws -> SampleSource) {
        lock.lock()
        defer { lock.unlock() }
        for ext in extensions {
            openers[ext.lowercased()] = opener
        }
    }

    static func open(_ url: URL, extension ext: String) throws -> SampleSource? {
        lock.lock()
        let opener = openers[ext.lowercased()]
        lock.unlock()
        guard let opener else { return nil }
        return try opener(url)
    }
}

enum AudioSource {
    static func open(_ url: URL) throws -> SampleSource {
        let locator = TrackSourceLocator.parse(url)
        switch locator.kind {
        case .file:
            return try openRawFile(locator.backingURL)
        case let .cue(_, startSeconds, endSeconds, _):
            let inner = try openRawFile(locator.backingURL)
            return try RangeSampleSource(inner: inner, startSeconds: startSeconds, endSeconds: endSeconds)
        case let .sacd(_, trackNumber):
            return try SACDISOSource(url: locator.backingURL, trackNumber: trackNumber)
        }
    }

    private static func openRawFile(_ url: URL) throws -> SampleSource {
        let ext = url.pathExtension.lowercased()
        if ext == "dsf" || ext == "dff" { return try DSDSource(url: url) }
        if ext == "wv" { return try WavPackSource(url: url) }
        if ext == "iso" { return try SACDISOSource(url: url, trackNumber: 1) }
        if let custom = try DirectAudioDecoders.open(url, extension: ext) {
            return custom
        }
        let ffmpegOnly: Set<String> = ["ape", "tak", "tta", "wma", "shn", "mpc", "mka", "dts", "ac3", "eac3", "amr", "awb", "spx"]
        if ffmpegOnly.contains(ext) {
            throw DirectFailure(message: "Direct mode can't decode .\(ext). Turn Direct mode off to play it.")
        }
        return try PCMSource(url: url)
    }
}

private let bitReverse: [UInt8] = {
    (0...255).map { value in
        var input = UInt8(value)
        var reversed: UInt8 = 0
        for _ in 0..<8 {
            reversed = (reversed << 1) | (input & 1)
            input >>= 1
        }
        return reversed
    }
}()

final class PCMSource: SampleSource {
    let signal: DirectSignal
    let duration: Double
    private(set) var position: Double = 0
    private(set) var readErrorCount: Int64 = 0
    private let file: ExtAudioFileRef
    private let channels: Int
    private let bits: Int
    private var clientIsWide24 = false

    init(url: URL) throws {
        var opened: ExtAudioFileRef?
        let status = ExtAudioFileOpenURL(url as CFURL, &opened)
        guard status == noErr, let opened else {
            throw DirectFailure(message: "Direct mode can't open \(url.lastPathComponent). Turn Direct mode off to play it.")
        }
        file = opened
        var fileFormat = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        // Every throw below happens before init completes, so deinit never
        // runs and the opened handle must be released here explicitly.
        guard ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileDataFormat, &size, &fileFormat) == noErr else {
            ExtAudioFileDispose(file)
            throw DirectFailure(message: "Couldn't read the format of \(url.lastPathComponent)")
        }
        let rate = fileFormat.mSampleRate
        guard rate > 0 else {
            ExtAudioFileDispose(file)
            throw DirectFailure(message: "\(url.lastPathComponent) has no sample rate")
        }
        channels = max(Int(fileFormat.mChannelsPerFrame), 1)
        let sourceBits = Self.sourceBitDepth(file) ?? Int(fileFormat.mBitsPerChannel)
        let losslessIDs: Set<AudioFormatID> = [kAudioFormatLinearPCM, kAudioFormatFLAC, kAudioFormatAppleLossless]
        let bitPerfect = losslessIDs.contains(fileFormat.mFormatID)
        bits = bitPerfect ? (sourceBits >= 32 ? 32 : sourceBits > 16 ? 24 : 16) : 16
        var frames = Int64(0)
        var frameSize = UInt32(MemoryLayout<Int64>.size)
        ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileLengthFrames, &frameSize, &frames)
        duration = frames > 0 ? Double(frames) / rate : 0

        let wide24 = bits == 24
        var client = AudioStreamBasicDescription(
            mSampleRate: rate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | (wide24 ? kAudioFormatFlagIsAlignedHigh : kAudioFormatFlagIsPacked),
            mBytesPerPacket: UInt32((wide24 ? 4 : bits / 8) * channels),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32((wide24 ? 4 : bits / 8) * channels),
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: UInt32(bits),
            mReserved: 0
        )
        clientIsWide24 = wide24
        let set = ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat, UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &client)
        guard set == noErr else {
            ExtAudioFileDispose(file)
            throw DirectFailure(message: "Couldn't decode \(url.lastPathComponent) without converting it")
        }
        signal = DirectSignal(sampleRate: rate, channels: min(channels, 2), sourceChannels: channels, bitDepth: bits, bitPerfect: bitPerfect, transport: "pcm", dsdRate: nil)
    }

    deinit { ExtAudioFileDispose(file) }

    func readPCM(_ destination: UnsafeMutablePointer<Int32>, frames: Int) -> Int {
        let bytesPerFrame = (clientIsWide24 ? 4 : bits / 8) * channels
        let raw = UnsafeMutableRawPointer.allocate(byteCount: frames * bytesPerFrame, alignment: 16)
        defer { raw.deallocate() }
        let buffer = AudioBuffer(mNumberChannels: UInt32(channels), mDataByteSize: UInt32(frames * bytesPerFrame), mData: raw)
        var list = AudioBufferList(mNumberBuffers: 1, mBuffers: buffer)
        var count = UInt32(frames)
        let status = ExtAudioFileRead(file, &count, &list)
        // ExtAudioFileRead returns noErr on success (count is 0 at EOF) and a
        // negative OSStatus on error. The old guard collapsed both into 0, so
        // a genuine decode error silently ended the track, indistinguishable
        // from a clean finish. Count the error so the player can surface it,
        // keep the graceful EOF return, and leave the decode loop's behavior
        // untouched.
        guard status == noErr else {
            readErrorCount += 1
            fputs("ExtAudioFileRead failed (\(status)) - treating as end of track\n", stderr)
            return 0
        }
        guard count > 0 else { return 0 }  // clean EOF
        let n = Int(count)
        let stride = clientIsWide24 ? 4 : max(bits / 8, 1)
        for frame in 0..<n {
            let base = frame * channels * stride
            destination[frame * 2] = load(raw, base)
            destination[frame * 2 + 1] = channels > 1 ? load(raw, base + stride) : destination[frame * 2]
        }
        position += Double(n) / signal.sampleRate
        return n
    }

    private func load(_ raw: UnsafeMutableRawPointer, _ offset: Int) -> Int32 {
        if bits == 16 {
            return Int32(raw.loadUnaligned(fromByteOffset: offset, as: Int16.self))
        }
        if bits == 24 {
            let word = raw.loadUnaligned(fromByteOffset: offset, as: Int32.self)
            return clientIsWide24 ? word >> 8 : word
        }
        return raw.loadUnaligned(fromByteOffset: offset, as: Int32.self)
    }

    func readDSD(left: UnsafeMutablePointer<UInt8>, right: UnsafeMutablePointer<UInt8>, count: Int) -> Int { 0 }

    private static func sourceBitDepth(_ file: ExtAudioFileRef) -> Int? {
        var audioFile: AudioFileID?
        var size = UInt32(MemoryLayout<AudioFileID>.size)
        guard ExtAudioFileGetProperty(file, kExtAudioFileProperty_AudioFile, &size, &audioFile) == noErr, let audioFile else { return nil }
        var depth: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioFileGetProperty(audioFile, kAudioFilePropertySourceBitDepth, &size, &depth) == noErr, depth > 0 else { return nil }
        return Int(depth)
    }

    func seek(to seconds: Double) -> Bool {
        // Round to the nearest frame: Int64(...) truncates, so times whose
        // product lands a hair below the integer (4.35 s * 44100 =
        // 191834.99999999997) seeked one frame early. WavPackSource already
        // rounds.
        let frame = Int64((max(0, seconds) * signal.sampleRate).rounded())
        guard ExtAudioFileSeek(file, frame) == noErr else { return false }
        var tell: Int64 = 0
        ExtAudioFileTell(file, &tell)
        if abs(tell - frame) > 1 {
            fputs("seek asked \(frame) landed \(tell)\n", stderr)
        }
        position = Double(frame) / signal.sampleRate
        return true
    }
}

final class DSDSource: SampleSource {
    let signal: DirectSignal
    let duration: Double
    private(set) var position: Double = 0
    private(set) var readErrorCount: Int64 = 0
    private let handle: FileHandle
    private let dsdRate: Int
    private let blockSize: Int
    private let dataStart: UInt64
    private let validBytes: Int
    private let interleaved: Bool
    private let reverseBits: Bool
    private var byteCursor: Int = 0
    private var leftBlock = Data()
    private var rightBlock = Data()
    private var loadedBlock = -1

    init(url: URL) throws {
        if url.pathExtension.lowercased() == "dff" {
            let parsed = try Self.parseDFF(url)
            handle = parsed.handle
            dsdRate = parsed.rate
            blockSize = 4096
            dataStart = parsed.dataStart
            validBytes = parsed.validBytes
            interleaved = true
            reverseBits = false
        } else {
            let parsed = try Self.parseDSF(url)
            handle = parsed.handle
            dsdRate = parsed.rate
            blockSize = parsed.blockSize
            dataStart = parsed.dataStart
            validBytes = parsed.validBytes
            interleaved = false
            reverseBits = true
        }
        let carrier = Double(dsdRate) / 16
        // DoP carriers above 768 kHz (DSD512+) exceed what CoreAudio and DACs
        // accept, and native USB DSD is not supported, so refuse the file.
        guard carrier <= 768_000 else {
            throw DirectFailure(message: "Direct mode can't play DSD\(dsdRate / 44_100). Turn Direct mode off to play it.")
        }
        signal = DirectSignal(
            sampleRate: carrier,
            channels: 2,
            sourceChannels: 2,
            bitDepth: 24,
            bitPerfect: true,
            transport: "dop",
            dsdRate: dsdRate
        )
        duration = Double(validBytes) * 8.0 / Double(dsdRate)
    }

    func readPCM(_ destination: UnsafeMutablePointer<Int32>, frames: Int) -> Int { 0 }

    func readDSD(left: UnsafeMutablePointer<UInt8>, right: UnsafeMutablePointer<UInt8>, count: Int) -> Int {
        if interleaved {
            let available = max(0, validBytes - byteCursor)
            let n = min(count, available)
            guard n > 0 else { return 0 }
            try? handle.seek(toOffset: dataStart + UInt64(byteCursor * 2))
            let data = handle.readData(ofLength: n * 2)
            // A short read inside the declared data range means the file is
            // truncated or the handle failed - count it so the player can
            // surface an early track end instead of passing it off as EOF.
            if data.count < n * 2 {
                readErrorCount += 1
            }
            let pairs = data.count / 2
            for i in 0..<pairs {
                left[i] = data[i * 2]
                right[i] = data[i * 2 + 1]
            }
            byteCursor += pairs
            position = Double(byteCursor) * 8.0 / Double(dsdRate)
            return pairs
        }
        var produced = 0
        while produced < count && byteCursor < validBytes {
            loadBlock(byteCursor / blockSize)
            let start = byteCursor % blockSize
            let n = min(count - produced, blockSize - start, validBytes - byteCursor)
            for i in 0..<n {
                let leftByte = start + i < leftBlock.count ? leftBlock[start + i] : 0
                let rightByte = start + i < rightBlock.count ? rightBlock[start + i] : 0
                if reverseBits && !DoPDiagnostics.skipBitReverse {
                    left[produced + i] = bitReverse[Int(leftByte)]
                    right[produced + i] = bitReverse[Int(rightByte)]
                } else {
                    left[produced + i] = leftByte
                    right[produced + i] = rightByte
                }
            }
            produced += n
            byteCursor += n
        }
        position = Double(byteCursor) * 8.0 / Double(dsdRate)
        return produced
    }

    func seek(to seconds: Double) -> Bool {
        // Nearest byte, not truncated (the word-boundary snap below limits
        // the difference, but rounding is strictly closer).
        var byte = Int((max(0, seconds) * Double(dsdRate) / 8).rounded())
        byte = min(byte, validBytes)
        // DoP frames are 16-bit words; keep the cursor on a word boundary.
        byteCursor = byte - (byte % 2)
        position = Double(byteCursor) * 8.0 / Double(dsdRate)
        return true
    }

    private func loadBlock(_ block: Int) {
        guard block != loadedBlock else { return }
        loadedBlock = block
        if interleaved {
            let offset = dataStart + UInt64(block * blockSize * 2)
            try? handle.seek(toOffset: offset)
            let data = handle.readData(ofLength: blockSize * 2)
            // Short read inside the declared data range: truncated file or
            // failed handle. The zero-padding below keeps playback graceful,
            // but the count lets the player report an early track end.
            if data.count < blockSize * 2 {
                readErrorCount += 1
            }
            var left = Data(count: blockSize)
            var right = Data(count: blockSize)
            for i in 0..<min(blockSize, data.count / 2) {
                left[i] = data[i * 2]
                right[i] = data[i * 2 + 1]
            }
            leftBlock = left
            rightBlock = right
        } else {
            let offset = dataStart + UInt64(block * blockSize * 2)
            try? handle.seek(toOffset: offset)
            leftBlock = handle.readData(ofLength: blockSize)
            rightBlock = handle.readData(ofLength: blockSize)
            if leftBlock.count < blockSize || rightBlock.count < blockSize {
                readErrorCount += 1
            }
        }
    }

    private struct Parsed {
        let handle: FileHandle
        let rate: Int
        let blockSize: Int
        let dataStart: UInt64
        let validBytes: Int
    }

    private static func parseDSF(_ url: URL) throws -> Parsed {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw DirectFailure(message: "Couldn't open \(url.lastPathComponent)")
        }
        let header = handle.readData(ofLength: 96)
        guard header.count >= 96, header.prefix(4) == Data("DSD ".utf8) else {
            throw DirectFailure(message: "\(url.lastPathComponent) is not a DSF file")
        }
        // loadUnaligned, not load: a Data storage base carries no alignment
        // guarantee, and load(as:) traps on a misaligned base (reproduced under
        // Thread Sanitizer, whose allocation layout shifts it). The formats pin
        // byte order, not pointer alignment.
        let channels = Int(header.subdata(in: 52..<56).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
        let rate = Int(header.subdata(in: 56..<60).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
        let samples = header.subdata(in: 64..<72).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
        let block = Int(header.subdata(in: 72..<76).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
        guard channels == 2, rate > 0, block > 0 else {
            throw DirectFailure(message: "\(url.lastPathComponent) is not stereo DSD")
        }
        guard header.subdata(in: 80..<84) == Data("data".utf8) else {
            throw DirectFailure(message: "\(url.lastPathComponent) has no DSD data chunk")
        }
        // "data" id at 80, 8-byte size at 84, samples begin at 92. A declared
        // sample count that exceeds the real file must produce an error, not an
        // integer-conversion or *8 duration trap downstream.
        if let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int, fileSize >= 92 {
            guard samples / 8 <= UInt64(fileSize - 92) else {
                throw DirectFailure(message: "\(url.lastPathComponent) has a malformed DSF header")
            }
        }
        return Parsed(handle: handle, rate: rate, blockSize: block, dataStart: 92, validBytes: Int(samples / 8))
    }

    private static func parseDFF(_ url: URL) throws -> Parsed {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw DirectFailure(message: "Couldn't open \(url.lastPathComponent)")
        }
        let form = handle.readData(ofLength: 16)
        guard form.count >= 16, form.prefix(4) == Data("FRM8".utf8), form.subdata(in: 12..<16) == Data("DSD ".utf8) else {
            throw DirectFailure(message: "\(url.lastPathComponent) is not a DSDIFF file")
        }
        var rate = 0
        var dataStart: UInt64 = 0
        var dataBytes = 0
        while true {
            let chunk = handle.readData(ofLength: 12)
            guard chunk.count == 12 else { break }
            let id = String(data: chunk.prefix(4), encoding: .ascii) ?? ""
            // loadUnaligned: Data bases carry no alignment guarantee (see parseDSF).
            let size = chunk.subdata(in: 4..<12).withUnsafeBytes { UInt64(bigEndian: $0.loadUnaligned(as: UInt64.self)) }
            // Malformed sizes must error cleanly, not trap the Int conversions
            // (readData below, dataBytes, and the seek in the else branch).
            guard size <= UInt64(Int.max) else {
                throw DirectFailure(message: "\(url.lastPathComponent) has a malformed DSDIFF header")
            }
            let start = handle.offsetInFile
            if id == "PROP" {
                let body = handle.readData(ofLength: Int(size))
                if let text = String(data: body, encoding: .ascii), text.contains("DST ") {
                    throw DirectFailure(message: "\(url.lastPathComponent) is DST-compressed DSD, which Direct mode does not play")
                }
                var cursor = 4
                while cursor + 12 <= body.count {
                    let child = String(data: body.subdata(in: cursor..<cursor + 4), encoding: .ascii) ?? ""
                    let childSize = body.subdata(in: cursor + 4..<cursor + 12).withUnsafeBytes { UInt64(bigEndian: $0.loadUnaligned(as: UInt64.self)) }
                    guard childSize <= UInt64(Int.max) else {
                        throw DirectFailure(message: "\(url.lastPathComponent) has a malformed DSDIFF header")
                    }
                    if child == "FS  ", cursor + 16 <= body.count {
                        rate = Int(body.subdata(in: cursor + 12..<cursor + 16).withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)) })
                    }
                    if child == "CHNL", childSize >= 2, cursor + 14 <= body.count {
                        // DSDIFF 1.5 spec 3.2.2: big-endian u16 channel count, then
                        // one 4-byte channel ID per channel. This reader only handles
                        // interleaved stereo; a multichannel file would play scrambled
                        // with a doubled duration, so refuse it like the DSF parser does.
                        let numChannels = Int(body.subdata(in: cursor + 12..<cursor + 14).withUnsafeBytes { UInt16(bigEndian: $0.loadUnaligned(as: UInt16.self)) })
                        guard numChannels == 2 else {
                            throw DirectFailure(message: "\(url.lastPathComponent) is not stereo DSD")
                        }
                    }
                    cursor += 12 + Int(childSize) + (childSize % 2 == 1 ? 1 : 0)
                }
            } else if id == "DST " {
                throw DirectFailure(message: "\(url.lastPathComponent) is DST-compressed DSD, which Direct mode does not play")
            } else if id == "DSD " {
                dataStart = start
                dataBytes = Int(size)
                // The declared data length must fit in the real file, or the
                // duration math downstream would be working on garbage.
                if let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int, fileSize >= Int(dataStart) {
                    guard UInt64(fileSize - Int(dataStart)) >= size else {
                        throw DirectFailure(message: "\(url.lastPathComponent) has a malformed DSDIFF header")
                    }
                }
                break
            } else {
                try? handle.seek(toOffset: start + size + (size % 2 == 1 ? 1 : 0))
            }
        }
        guard rate > 0, dataBytes > 0 else {
            throw DirectFailure(message: "\(url.lastPathComponent) has no uncompressed DSD audio")
        }
        return Parsed(handle: handle, rate: rate, blockSize: 4096, dataStart: dataStart, validBytes: dataBytes / 2)
    }
}
