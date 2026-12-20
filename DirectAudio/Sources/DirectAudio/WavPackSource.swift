import CWavPack
import Foundation

final class WavPackSource: SampleSource {
    let signal: DirectSignal
    let duration: Double
    private(set) var position: Double = 0
    private(set) var readErrorCount: Int64 = 0

    private let context: OpaquePointer
    private let channels: Int
    private let isDSD: Bool
    private let dsdRate: Int
    private let pcmRate: Double
    private let totalSamples: Int64
    private var currentSample: Int64 = 0
    private var notedBitstreamErrors = 0

    init(url: URL) throws {
        var errorBuffer = [CChar](repeating: 0, count: 128)
        let flags = Int32(OPEN_WVC | OPEN_2CH_MAX | OPEN_DSD_NATIVE)
        guard let ctx = url.path.withCString({ WavpackOpenFileInput($0, &errorBuffer, flags, 0) }) else {
            let reason = String(cString: errorBuffer)
            throw DirectFailure(message: "Couldn't open WavPack \(url.lastPathComponent): \(reason)")
        }
        context = ctx

        let mode = WavpackGetMode(ctx)
        let qmode = WavpackGetQualifyMode(ctx)
        let ch = Int(WavpackGetNumChannels(ctx))
        let samples = WavpackGetNumSamples64(ctx)
        let rawRate = Double(WavpackGetSampleRate(ctx))
        guard ch >= 1, rawRate > 0 else {
            WavpackCloseFile(ctx)
            throw DirectFailure(message: "\(url.lastPathComponent) has an invalid WavPack stream header")
        }

        channels = ch
        totalSamples = max(samples, 0)

        if (qmode & Int32(QMODE_DSD_AUDIO)) != 0 {
            isDSD = true
            let rateDSD = Int(rawRate) * 8
            dsdRate = rateDSD
            let carrier = Double(rateDSD) / 16.0
            // DoP carriers above 768 kHz (DSD512+) exceed what CoreAudio and DACs
            // accept, and native USB DSD is not supported, so refuse the file.
            guard carrier <= 768_000 else {
                WavpackCloseFile(context)
                throw DirectFailure(message: "Direct mode can't play DSD\(rateDSD / 44_100) in WavPack. Turn Direct mode off to play it.")
            }
            pcmRate = carrier
            signal = DirectSignal(
                sampleRate: pcmRate,
                channels: min(ch, 2),
                sourceChannels: 2,
                bitDepth: 24,
                bitPerfect: true,
                transport: "dop",
                dsdRate: rateDSD
            )
            duration = totalSamples > 0 ? Double(totalSamples) / rawRate : 0
        } else {
            if (mode & Int32(MODE_FLOAT)) != 0 {
                WavpackCloseFile(ctx)
                throw DirectFailure(message: "Direct mode does not play 32-bit float WavPack (\(url.lastPathComponent)). Turn Direct mode off to play it.")
            }
            isDSD = false
            dsdRate = 0
            pcmRate = rawRate
            let sourceBits = Int(WavpackGetBitsPerSample(ctx))
            let bits = sourceBits >= 32 ? 32 : sourceBits > 16 ? 24 : 16
            let lossless = (mode & Int32(MODE_LOSSLESS)) != 0
            signal = DirectSignal(
                sampleRate: rawRate,
                channels: min(ch, 2),
                sourceChannels: ch,
                bitDepth: bits,
                bitPerfect: lossless,
                transport: "pcm",
                dsdRate: nil
            )
            duration = totalSamples > 0 ? Double(totalSamples) / rawRate : 0
        }
    }

    deinit {
        WavpackCloseFile(context)
    }

    func readPCM(_ destination: UnsafeMutablePointer<Int32>, frames: Int) -> Int {
        guard !isDSD, frames > 0 else { return 0 }
        if channels == 2 {
            let unpacked = Int(WavpackUnpackSamples(context, destination, UInt32(frames)))
            noteBitstreamErrors()
            currentSample += Int64(unpacked)
            position = Double(currentSample) / pcmRate
            return unpacked
        }
        let temp = UnsafeMutablePointer<Int32>.allocate(capacity: frames * channels)
        defer { temp.deallocate() }
        let unpacked = Int(WavpackUnpackSamples(context, temp, UInt32(frames)))
        noteBitstreamErrors()
        for frame in 0..<unpacked {
            let base = frame * channels
            destination[frame * 2] = temp[base]
            destination[frame * 2 + 1] = channels > 1 ? temp[base + 1] : temp[base]
        }
        currentSample += Int64(unpacked)
        position = Double(currentSample) / pcmRate
        return unpacked
    }

    func readDSD(left: UnsafeMutablePointer<UInt8>, right: UnsafeMutablePointer<UInt8>, count: Int) -> Int {
        guard isDSD, count > 0 else { return 0 }
        let temp = UnsafeMutablePointer<Int32>.allocate(capacity: count * channels)
        defer { temp.deallocate() }
        let unpacked = Int(WavpackUnpackSamples(context, temp, UInt32(count)))
        noteBitstreamErrors()
        for i in 0..<unpacked {
            let base = i * channels
            left[i] = UInt8(truncatingIfNeeded: temp[base])
            right[i] = channels > 1 ? UInt8(truncatingIfNeeded: temp[base + 1]) : left[i]
        }
        currentSample += Int64(unpacked)
        position = Double(currentSample * 8) / Double(dsdRate)
        return unpacked
    }

    /// WavpackUnpackSamples records bitstream errors on the context instead of
    /// returning them; delta them so each corrupt frame is counted once.
    private func noteBitstreamErrors() {
        let errors = Int(WavpackGetNumErrors(context))
        if errors > notedBitstreamErrors {
            readErrorCount += Int64(errors - notedBitstreamErrors)
            notedBitstreamErrors = errors
        }
    }

    func seek(to seconds: Double) -> Bool {
        let clamped = max(0, seconds)
        let target: Int64
        if isDSD {
            let byteRate = Double(dsdRate) / 8.0
            var bytePos = Int64((clamped * byteRate).rounded())
            // DoP frames are 16-bit words; keep the target on a word boundary.
            let align: Int64 = 2
            bytePos = min(bytePos, totalSamples)
            target = bytePos - (bytePos % align)
        } else {
            target = min(Int64((clamped * pcmRate).rounded()), totalSamples)
        }
        guard WavpackSeekSample64(context, target) != 0 else { return false }
        currentSample = target
        position = isDSD ? Double(target * 8) / Double(dsdRate) : Double(target) / pcmRate
        return true
    }
}

/// Wraps a `SampleSource` to expose a sample-accurate `[startSeconds, endSeconds)`
/// slice for CUE sheet tracks, enabling gapless transitions across tracks in the
/// same backing file or consecutive backing files.
final class RangeSampleSource: SampleSource {
    let signal: DirectSignal
    let duration: Double
    private(set) var position: Double = 0
    /// Errors belong to the backing file, so CUE slices report whatever the
    /// inner source saw.
    var readErrorCount: Int64 { inner.readErrorCount }

    private let inner: SampleSource
    private let startUnits: Int64
    private let endUnits: Int64
    private let unitsPerSecond: Double
    private let isDSD: Bool
    private var currentUnits: Int64

    init(inner: SampleSource, startSeconds: Double, endSeconds: Double?) throws {
        self.inner = inner
        self.signal = inner.signal
        self.isDSD = inner.signal.transport != "pcm"
        let rate: Double
        if isDSD, let dsdRate = inner.signal.dsdRate {
            rate = Double(dsdRate) / 8.0
        } else {
            rate = inner.signal.sampleRate
        }
        self.unitsPerSecond = max(rate, 1)

        let totalUnits = Int64((inner.duration * unitsPerSecond).rounded())
        var start = max(0, Int64((max(0, startSeconds) * unitsPerSecond).rounded()))
        let end: Int64
        if let endSeconds {
            end = min(totalUnits > 0 ? totalUnits : Int64.max, max(start, Int64((endSeconds * unitsPerSecond).rounded())))
        } else {
            end = totalUnits
        }
        if isDSD {
            let align: Int64 = 2
            start -= start % align
        }
        self.startUnits = start
        self.endUnits = end
        self.currentUnits = start
        self.duration = end > start ? Double(end - start) / unitsPerSecond : 0

        if start > 0 {
            _ = inner.seek(to: Double(start) / unitsPerSecond)
        }
    }

    func readPCM(_ destination: UnsafeMutablePointer<Int32>, frames: Int) -> Int {
        guard !isDSD else { return 0 }
        let remaining = endUnits > 0 ? max(0, endUnits - currentUnits) : Int64(frames)
        guard remaining > 0 else { return 0 }
        let toRead = min(frames, Int(min(remaining, Int64(Int.max))))
        let got = inner.readPCM(destination, frames: toRead)
        currentUnits += Int64(got)
        position = Double(currentUnits - startUnits) / unitsPerSecond
        return got
    }

    func readDSD(left: UnsafeMutablePointer<UInt8>, right: UnsafeMutablePointer<UInt8>, count: Int) -> Int {
        guard isDSD else { return 0 }
        let remaining = endUnits > 0 ? max(0, endUnits - currentUnits) : Int64(count)
        let align: Int64 = 2
        let alignedRemaining = remaining - (remaining % align)
        guard alignedRemaining >= align else { return 0 }
        let toRead = min(count, Int(min(alignedRemaining, Int64(Int.max))))
        let got = inner.readDSD(left: left, right: right, count: toRead)
        currentUnits += Int64(got)
        position = Double(currentUnits - startUnits) / unitsPerSecond
        return got
    }

    func seek(to seconds: Double) -> Bool {
        let span = max(0, endUnits - startUnits)
        var offset = min(max(0, Int64((seconds * unitsPerSecond).rounded())), span)
        if isDSD {
            let align: Int64 = 2
            offset -= offset % align
        }
        let target = startUnits + offset
        guard inner.seek(to: Double(target) / unitsPerSecond) else { return false }
        currentUnits = target
        position = Double(offset) / unitsPerSecond
        return true
    }
}

/// Lightweight metadata probe for the scanner (CUE backing files, WavPack, etc.).
public struct DirectFileProbe: Sendable {
    public let duration: Double
    public let sampleRate: Int
    public let bitDepth: Int
    public let channels: Int
    public let lossless: Bool
    public let codec: String
}

public enum DirectAudioProbe {
    public static func probe(_ url: URL) -> DirectFileProbe? {
        guard let source = try? AudioSource.open(url) else { return nil }
        let sig = source.signal
        let ext = TrackSourceLocator.parse(url).backingURL.pathExtension.lowercased()
        let codec: String
        switch ext {
        case "wv": codec = "wavpack"
        case "ape": codec = "ape"
        case "flac": codec = "flac"
        case "wav", "wave": codec = "wav"
        case "aif", "aiff", "aifc": codec = "aiff"
        case "dsf": codec = "dsf"
        case "dff": codec = "dsdiff"
        case "iso": codec = "dsd"
        case "m4a": codec = sig.bitPerfect ? "alac" : "aac"
        default: codec = ext
        }
        let rate = sig.dsdRate ?? Int(sig.sampleRate.rounded())
        return DirectFileProbe(
            duration: source.duration,
            sampleRate: rate,
            bitDepth: sig.bitDepth,
            channels: sig.channels,
            lossless: sig.bitPerfect,
            codec: codec
        )
    }
}
