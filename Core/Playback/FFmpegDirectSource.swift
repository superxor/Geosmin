import CFFmpeg
import Darwin
import DirectAudio
import Foundation

/// Decodes integer PCM formats that macOS AudioToolbox does not handle natively
/// (currently Monkey's Audio `.ape`) using the bundled `CFFmpeg` framework so
/// Direct mode and CUE sheet playback stay bit-perfect without extra SDKs.
final class FFmpegDirectSource: SampleSource {
    let signal: DirectSignal
    let duration: Double
    private(set) var position: Double = 0
    private(set) var readErrorCount: Int64 = 0

    private var formatContext: UnsafeMutablePointer<AVFormatContext>?
    private var codecContext: UnsafeMutablePointer<AVCodecContext>?
    private var packet: UnsafeMutablePointer<AVPacket>?
    private var frame: UnsafeMutablePointer<AVFrame>?

    private let streamIndex: Int32
    private let streamTimeBase: AVRational
    private let sampleRateInt: Int32
    private let channels: Int
    private let bitDepth: Int
    private let totalSamples: Int64

    private var frameOffset: Int = 0
    private var frameSamples: Int = 0
    private var currentSample: Int64 = 0
    private var lastPacketStartSample: Int64?
    private var flushed = false
    private var eof = false

    private static let eagain = -Int32(EAGAIN)

    static func register() {
        DirectAudioDecoders.register(extensions: ["ape"]) { url in
            try FFmpegDirectSource(url: url)
        }
    }

    init(url: URL) throws {
        var fmt: UnsafeMutablePointer<AVFormatContext>?
        var ctx: UnsafeMutablePointer<AVCodecContext>?
        var pkt: UnsafeMutablePointer<AVPacket>?
        var frm: UnsafeMutablePointer<AVFrame>?
        var succeeded = false
        defer {
            if !succeeded {
                if frm != nil { av_frame_free(&frm) }
                if pkt != nil { av_packet_free(&pkt) }
                if ctx != nil { avcodec_free_context(&ctx) }
                if fmt != nil { avformat_close_input(&fmt) }
            }
        }

        let openStatus = avformat_open_input(&fmt, url.path, nil, nil)
        guard openStatus >= 0, let openedFmt = fmt else {
            throw DirectFailure(message: "Direct mode couldn't open \(url.lastPathComponent): \(Self.ffmpegError(openStatus))")
        }

        let infoStatus = avformat_find_stream_info(openedFmt, nil)
        guard infoStatus >= 0 else {
            throw DirectFailure(message: "Couldn't read stream info for \(url.lastPathComponent): \(Self.ffmpegError(infoStatus))")
        }

        let best = av_find_best_stream(openedFmt, AVMEDIA_TYPE_AUDIO, -1, -1, nil, 0)
        guard best >= 0, let stream = openedFmt.pointee.streams[Int(best)], let codecpar = stream.pointee.codecpar else {
            throw DirectFailure(message: "\(url.lastPathComponent) has no audio stream")
        }

        guard let decoder = avcodec_find_decoder(codecpar.pointee.codec_id) else {
            throw DirectFailure(message: "Direct mode has no decoder for \(url.lastPathComponent)")
        }

        ctx = avcodec_alloc_context3(decoder)
        guard let openedCtx = ctx else {
            throw DirectFailure(message: "Out of memory opening \(url.lastPathComponent)")
        }

        let copyStatus = avcodec_parameters_to_context(openedCtx, codecpar)
        guard copyStatus >= 0 else {
            throw DirectFailure(message: "Couldn't configure decoder for \(url.lastPathComponent): \(Self.ffmpegError(copyStatus))")
        }

        let codecOpenStatus = avcodec_open2(openedCtx, decoder, nil)
        guard codecOpenStatus >= 0 else {
            throw DirectFailure(message: "Direct mode couldn't decode \(url.lastPathComponent): \(Self.ffmpegError(codecOpenStatus))")
        }

        let rate = openedCtx.pointee.sample_rate > 0 ? openedCtx.pointee.sample_rate : codecpar.pointee.sample_rate
        let ch = Int(openedCtx.pointee.ch_layout.nb_channels > 0 ? openedCtx.pointee.ch_layout.nb_channels : codecpar.pointee.ch_layout.nb_channels)
        guard rate > 0, ch >= 1 else {
            throw DirectFailure(message: "\(url.lastPathComponent) has an invalid audio header")
        }

        let sampleFmt = openedCtx.pointee.sample_fmt
        switch sampleFmt {
        case AV_SAMPLE_FMT_FLT, AV_SAMPLE_FMT_FLTP, AV_SAMPLE_FMT_DBL, AV_SAMPLE_FMT_DBLP:
            throw DirectFailure(message: "Direct mode does not play floating-point \(url.pathExtension.uppercased()) (\(url.lastPathComponent)). Turn Direct mode off to play it.")
        default:
            break
        }

        let rawBits = Int(openedCtx.pointee.bits_per_raw_sample)
        let codedBits = Int(codecpar.pointee.bits_per_coded_sample)
        let formatBits: Int
        switch sampleFmt {
        case AV_SAMPLE_FMT_U8, AV_SAMPLE_FMT_U8P: formatBits = 8
        case AV_SAMPLE_FMT_S16, AV_SAMPLE_FMT_S16P: formatBits = 16
        case AV_SAMPLE_FMT_S32, AV_SAMPLE_FMT_S32P: formatBits = 32
        default: formatBits = 16
        }
        let sourceBits = rawBits > 0 ? rawBits : (codedBits > 0 ? codedBits : formatBits)
        let targetBits = sourceBits >= 32 ? 32 : sourceBits > 16 ? 24 : 16

        pkt = av_packet_alloc()
        frm = av_frame_alloc()
        guard let allocatedPkt = pkt, let allocatedFrm = frm else {
            throw DirectFailure(message: "Out of memory allocating buffers for \(url.lastPathComponent)")
        }

        let tb = stream.pointee.time_base
        let computedDuration: Double
        if stream.pointee.duration != CRESCENDO_AV_NOPTS_VALUE, stream.pointee.duration > 0,
           tb.num > 0, tb.den > 0 {
            computedDuration = Double(stream.pointee.duration) * Double(tb.num) / Double(tb.den)
        } else if openedFmt.pointee.duration != CRESCENDO_AV_NOPTS_VALUE, openedFmt.pointee.duration > 0 {
            computedDuration = Double(openedFmt.pointee.duration) / Double(AV_TIME_BASE)
        } else {
            computedDuration = 0
        }

        formatContext = openedFmt
        codecContext = openedCtx
        packet = allocatedPkt
        frame = allocatedFrm
        streamIndex = best
        streamTimeBase = tb
        sampleRateInt = rate
        channels = ch
        bitDepth = targetBits
        duration = computedDuration
        totalSamples = computedDuration > 0 ? Int64((computedDuration * Double(rate)).rounded()) : 0
        signal = DirectSignal(
            sampleRate: Double(rate),
            channels: min(ch, 2),
            sourceChannels: ch,
            bitDepth: targetBits,
            bitPerfect: true,
            transport: "pcm",
            dsdRate: nil
        )
        succeeded = true
    }

    deinit {
        cleanup()
    }

    private func cleanup() {
        if frame != nil { av_frame_free(&frame) }
        if packet != nil { av_packet_free(&packet) }
        if codecContext != nil { avcodec_free_context(&codecContext) }
        if formatContext != nil { avformat_close_input(&formatContext) }
    }

    func readPCM(_ destination: UnsafeMutablePointer<Int32>, frames: Int) -> Int {
        guard frames > 0, !eof else { return 0 }
        var produced = 0

        while produced < frames {
            if frameOffset >= frameSamples {
                guard decodeNextFrame() else { break }
            }
            let avail = frameSamples - frameOffset
            if avail <= 0 { continue }
            let count = min(frames - produced, avail)
            let copied = copySamples(into: destination.advanced(by: produced * 2), startOffset: frameOffset, count: count)
            frameOffset += count
            produced += copied
            if copied == 0 { break }
        }

        currentSample += Int64(produced)
        position = Double(currentSample) / signal.sampleRate
        return produced
    }

    func readDSD(left: UnsafeMutablePointer<UInt8>, right: UnsafeMutablePointer<UInt8>, count: Int) -> Int { 0 }

    func seek(to seconds: Double) -> Bool {
        guard let fmt = formatContext, let ctx = codecContext else { return false }
        let clamped = max(0, seconds)
        var targetSample = Int64((clamped * signal.sampleRate).rounded())
        if totalSamples > 0 {
            targetSample = min(targetSample, totalSamples)
        }

        let sampleBase = AVRational(num: 1, den: sampleRateInt)
        let targetTS = av_rescale_q(targetSample, sampleBase, streamTimeBase)
        guard av_seek_frame(fmt, streamIndex, targetTS, AVSEEK_FLAG_BACKWARD) >= 0 else {
            return false
        }

        avcodec_flush_buffers(ctx)
        frameOffset = 0
        frameSamples = 0
        lastPacketStartSample = nil
        flushed = false
        eof = false

        if targetSample > 0 {
            if decodeNextFrame(), let frm = frame {
                let landedSample: Int64
                if frm.pointee.pts != CRESCENDO_AV_NOPTS_VALUE {
                    landedSample = av_rescale_q(frm.pointee.pts, streamTimeBase, sampleBase)
                } else if let pktSample = lastPacketStartSample {
                    landedSample = pktSample
                } else {
                    landedSample = targetSample
                }

                var toSkip = max(0, targetSample - landedSample)
                while toSkip > 0 {
                    if frameOffset >= frameSamples {
                        guard decodeNextFrame() else { break }
                    }
                    let avail = frameSamples - frameOffset
                    let skip = Int(min(Int64(avail), toSkip))
                    frameOffset += skip
                    toSkip -= Int64(skip)
                }
            }
        }

        currentSample = targetSample
        position = Double(currentSample) / signal.sampleRate
        return true
    }

    private func decodeNextFrame() -> Bool {
        guard let fmt = formatContext, let ctx = codecContext, let pkt = packet, let frm = frame else {
            eof = true
            return false
        }

        let sampleBase = AVRational(num: 1, den: sampleRateInt)

        while true {
            let receive = avcodec_receive_frame(ctx, frm)
            if receive == 0 {
                frameOffset = 0
                frameSamples = Int(frm.pointee.nb_samples)
                if frameSamples > 0 {
                    return true
                }
                continue
            }
            if receive == CRESCENDO_AVERROR_EOF {
                eof = true
                frameOffset = 0
                frameSamples = 0
                return false
            }
            if receive != Self.eagain {
                eof = true
                frameOffset = 0
                frameSamples = 0
                return false
            }

            if flushed {
                eof = true
                frameOffset = 0
                frameSamples = 0
                return false
            }

            // Pull packets until one belongs to our audio stream or we hit EOF.
            while true {
                let readStatus = av_read_frame(fmt, pkt)
                if readStatus < 0 {
                    flushed = true
                    _ = avcodec_send_packet(ctx, nil)
                    break
                }
                if pkt.pointee.stream_index != streamIndex {
                    av_packet_unref(pkt)
                    continue
                }
                if pkt.pointee.pts != CRESCENDO_AV_NOPTS_VALUE {
                    lastPacketStartSample = av_rescale_q(pkt.pointee.pts, streamTimeBase, sampleBase)
                }
                let sendStatus = avcodec_send_packet(ctx, pkt)
                av_packet_unref(pkt)
                if sendStatus < 0 && sendStatus != Self.eagain {
                    // Corrupted packet: try the next one instead of aborting
                    // playback, but count it - a track that keeps skipping
                    // corrupt packets should be audible to the listener too.
                    // (av_read_frame failures are not counted: a negative
                    // status there is normally the clean AVERROR_EOF, which
                    // the loop below treats as end of stream.)
                    readErrorCount += 1
                    continue
                }
                break
            }
        }
    }

    private func copySamples(into destination: UnsafeMutablePointer<Int32>, startOffset: Int, count: Int) -> Int {
        guard let frm = frame, let planes = frm.pointee.extended_data else { return 0 }
        let fmt = AVSampleFormat(rawValue: frm.pointee.format)
        let ch = max(Int(frm.pointee.ch_layout.nb_channels), channels)

        switch fmt {
        case AV_SAMPLE_FMT_S16P:
            guard let leftRaw = planes[0] else { return 0 }
            let left = UnsafeRawPointer(leftRaw).assumingMemoryBound(to: Int16.self)
            let right: UnsafePointer<Int16>
            if ch > 1, let rightRaw = planes[1] {
                right = UnsafeRawPointer(rightRaw).assumingMemoryBound(to: Int16.self)
            } else {
                right = left
            }
            for i in 0..<count {
                let idx = startOffset + i
                destination[i * 2] = Int32(left[idx])
                destination[i * 2 + 1] = Int32(right[idx])
            }
            return count

        case AV_SAMPLE_FMT_S16:
            guard let dataRaw = planes[0] else { return 0 }
            let samples = UnsafeRawPointer(dataRaw).assumingMemoryBound(to: Int16.self)
            for i in 0..<count {
                let base = (startOffset + i) * ch
                let l = Int32(samples[base])
                destination[i * 2] = l
                destination[i * 2 + 1] = ch > 1 ? Int32(samples[base + 1]) : l
            }
            return count

        case AV_SAMPLE_FMT_S32P:
            guard let leftRaw = planes[0] else { return 0 }
            let left = UnsafeRawPointer(leftRaw).assumingMemoryBound(to: Int32.self)
            let right: UnsafePointer<Int32>
            if ch > 1, let rightRaw = planes[1] {
                right = UnsafeRawPointer(rightRaw).assumingMemoryBound(to: Int32.self)
            } else {
                right = left
            }
            let shift: Int32 = bitDepth == 24 ? 8 : 0
            for i in 0..<count {
                let idx = startOffset + i
                destination[i * 2] = left[idx] >> shift
                destination[i * 2 + 1] = right[idx] >> shift
            }
            return count

        case AV_SAMPLE_FMT_S32:
            guard let dataRaw = planes[0] else { return 0 }
            let samples = UnsafeRawPointer(dataRaw).assumingMemoryBound(to: Int32.self)
            let shift: Int32 = bitDepth == 24 ? 8 : 0
            for i in 0..<count {
                let base = (startOffset + i) * ch
                let l = samples[base] >> shift
                destination[i * 2] = l
                destination[i * 2 + 1] = ch > 1 ? (samples[base + 1] >> shift) : l
            }
            return count

        case AV_SAMPLE_FMT_U8P:
            guard let leftRaw = planes[0] else { return 0 }
            let rightRaw = (ch > 1 ? planes[1] : nil) ?? leftRaw
            for i in 0..<count {
                let idx = startOffset + i
                destination[i * 2] = (Int32(leftRaw[idx]) - 128) << 8
                destination[i * 2 + 1] = (Int32(rightRaw[idx]) - 128) << 8
            }
            return count

        case AV_SAMPLE_FMT_U8:
            guard let dataRaw = planes[0] else { return 0 }
            for i in 0..<count {
                let base = (startOffset + i) * ch
                let l = (Int32(dataRaw[base]) - 128) << 8
                destination[i * 2] = l
                destination[i * 2 + 1] = ch > 1 ? ((Int32(dataRaw[base + 1]) - 128) << 8) : l
            }
            return count

        default:
            return 0
        }
    }

    private static func ffmpegError(_ code: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 128)
        av_strerror(code, &buffer, buffer.count)
        return String(cString: buffer)
    }
}
