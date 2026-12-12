import DirectAudio
import Foundation

var seconds = 0.0
var nextPath: String?
var seekTo: Double?
var volume: Float?
var dumpFrames = 0
var dumpDSDFrames = 0
var dopMode = 0
var deviceName: String?
var arguments = Array(CommandLine.arguments.dropFirst())
while let flag = arguments.first, flag.hasPrefix("--") {
    if flag == "--device" {
        arguments.removeFirst()
        deviceName = arguments.first
        if !arguments.isEmpty { arguments.removeFirst() }
        continue
    }
    if flag == "--dsddump" {
        arguments.removeFirst()
        dumpDSDFrames = Int(arguments.first ?? "") ?? 0
        if !arguments.isEmpty { arguments.removeFirst() }
        break
    }
    if flag == "--dump" {
        arguments.removeFirst()
        dumpFrames = Int(arguments.first ?? "") ?? 0
        if !arguments.isEmpty { arguments.removeFirst() }
        break
    }
    arguments.removeFirst()
    if flag == "--dopmode", let value = arguments.first, let mode = Int(value) {
        arguments.removeFirst()
        dopMode = mode
        DoPDiagnostics.rightJustify = mode == 1 || mode == 3
        DoPDiagnostics.skipBitReverse = mode == 2 || mode == 3 || mode == 5
        DoPDiagnostics.allow24BitPacked = mode == 4 || mode == 5
        continue
    }
    if flag == "--seconds", let value = arguments.first {
        seconds = Double(value) ?? 0
        arguments.removeFirst()
    } else if flag == "--next", let value = arguments.first {
        nextPath = value
        arguments.removeFirst()
    } else if flag == "--seek", let value = arguments.first {
        seekTo = Double(value)
        arguments.removeFirst()
    } else if flag == "--volume", let value = arguments.first {
        volume = Float(value)
        arguments.removeFirst()
    } else if flag == "--device", let value = arguments.first {
        deviceName = value
        arguments.removeFirst()
    }
}
if dumpFrames > 0, let path = arguments.first {
    do {
        let words = try DirectDecode.pcmWords(URL(fileURLWithPath: path), frames: dumpFrames)
        print(words.map { String($0) }.joined(separator: " "))
        exit(0)
    } catch {
        fputs("\(error)\n", stderr)
        exit(1)
    }
}
if dumpDSDFrames > 0, let path = arguments.first {
    do {
        let source = try DirectDecode.openSource(URL(fileURLWithPath: path))
        let want = dumpDSDFrames
        var left = [UInt8](repeating: 0, count: want * 2)
        var right = [UInt8](repeating: 0, count: want * 2)
        let got = source.readDSD(left: &left, right: &right, count: want * 2)
        print("transport=\(source.signal.transport) dsdRate=\(source.signal.dsdRate ?? 0) readBytesPerChannel=\(got)")
        let frames = got / 2
        for frame in 0..<min(frames, 12) {
            let l0 = left[frame * 2], l1 = left[frame * 2 + 1]
            let r0 = right[frame * 2], r1 = right[frame * 2 + 1]
            // Replicate renderDoP packing with a 32-bit container (shift 8).
            // renderDoP uses ONE marker per frame for both channels, alternating.
            let marker: UInt32 = (frame & 1) == 0 ? 0x05 : 0xFA
            let wordL = ((marker << 16) | (UInt32(l0) << 8) | UInt32(l1)) << 8
            let wordR = ((marker << 16) | (UInt32(r0) << 8) | UInt32(r1)) << 8
            print(String(format: "frame %2d  L=%08X R=%08X   rawL=%02X %02X  rawR=%02X %02X", frame, wordL, wordR, l0, l1, r0, r1))
        }
        exit(0)
    } catch {
        fputs("\(error)\n", stderr)
        exit(1)
    }
}
guard let path = arguments.first else {
    fputs("usage: directplay [--device name] [--seconds N] [--seek seconds] [--next file] [--dump N] [--dsddump N] [--dopmode N] <file>\n", stderr)
    exit(2)
}

DirectOutput.restoreIfNeeded()
let output = DirectOutput()
if let nextPath {
    var handed = false
    output.nextURL = {
        if handed { return nil }
        handed = true
        return URL(fileURLWithPath: nextPath)
    }
    output.onSpliced = { url in
        print(String(format: "spliced to %@ at %.2f / %.2f, device left running", url.lastPathComponent, output.progress, output.duration))
    }
}
do {
    try output.start(URL(fileURLWithPath: path), deviceName: deviceName)
} catch {
    fputs("\(error)\n", stderr)
    exit(1)
}
if let seekTo {
    let target = seekTo < 0 ? max(0, output.duration + seekTo) : seekTo
    if !output.seek(to: target) {
        fputs("seek failed\n", stderr)
        output.stop()
        exit(1)
    }
}
if let volume { output.volume = volume }
print(output.signal?.summary ?? "")
print(String(format: "position %.2f / %.2f", output.progress, output.duration))
let limit = seconds > 0 ? seconds : max(output.duration, 0.1)
let started = Date()
while output.state == "playing" && Date().timeIntervalSince(started) < limit {
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
}
output.stop()
print("stopped after \(String(format: "%.1f", Date().timeIntervalSince(started)))s")
print("underruns: \(output.underruns), progress: \(String(format: "%.2f", output.progress))")
if output.splices > 0 { print("spliced \(output.splices), device left running") }
if let pending = output.pendingURL?.lastPathComponent { print("retune needed for \(pending)") }
