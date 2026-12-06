import DirectAudio
import Foundation

var seconds = 0.0
var nextPath: String?
var seekTo: Double?
var volume: Float?
var describe = false
var dumpFrames = 0
var deviceName: String?
var arguments = Array(CommandLine.arguments.dropFirst())
while let flag = arguments.first, flag.hasPrefix("--") {
    if flag == "--device" {
        arguments.removeFirst()
        deviceName = arguments.first
        if !arguments.isEmpty { arguments.removeFirst() }
        continue
    }
    if flag == "--describe" {
        describe = true
        arguments.removeFirst()
        continue
    }
    if flag == "--dump" {
        arguments.removeFirst()
        dumpFrames = Int(arguments.first ?? "") ?? 0
        if !arguments.isEmpty { arguments.removeFirst() }
        break
    }
    arguments.removeFirst()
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
if describe {
    let name = deviceName ?? DirectOutput.defaultOutputDeviceName() ?? ""
    let text = DirectOutput.describeNativeUSB(deviceName: name)
    print(text)
    exit(text.contains("RAW_DATA") ? 0 : 1)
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
guard let path = arguments.first else {
    fputs("usage: directplay [--device name] [--describe | --seconds N] [--seek seconds] [--next file] <file>\n", stderr)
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
if output.splices > 0 { print("spliced \(output.splices), device left running") }
if let pending = output.pendingURL?.lastPathComponent { print("retune needed for \(pending)") }
