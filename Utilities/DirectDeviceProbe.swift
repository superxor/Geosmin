//
// DirectDeviceProbe
//
// Read-only CoreAudio queries about an output device, used by the signal-path
// panel to show what the DAC is actually receiving. Mirrors the query
// patterns in DirectAudio's Output.swift; nothing here changes device state.
//

import AppKit
import CoreAudio
import Foundation

enum DirectDeviceProbe {
    struct Info {
        let id: AudioDeviceID
        let name: String
        let nominalRate: Double?
        let physicalFormat: AudioStreamBasicDescription?
        let virtualFormat: AudioStreamBasicDescription?
        let bufferFrames: UInt32?
        /// pid holding hog mode, -1 when nobody does, nil when unreadable.
        let hogOwnerPID: pid_t?
        let exposesHardwareVolume: Bool
    }

    static func info(_ id: AudioDeviceID) -> Info {
        Info(
            id: id,
            name: name(id) ?? "Output",
            nominalRate: nominalRate(id),
            physicalFormat: streamFormat(id, kAudioStreamPropertyPhysicalFormat),
            virtualFormat: streamFormat(id, kAudioStreamPropertyVirtualFormat),
            bufferFrames: bufferFrameSize(id),
            hogOwnerPID: hogOwner(id),
            exposesHardwareVolume: hasVolumeScalar(id)
        )
    }

    static func defaultOutputID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var identifier = AudioDeviceID()
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &identifier
        ) == noErr, identifier != 0 else { return nil }
        return identifier
    }

    static func device(named name: String) -> AudioDeviceID? {
        // Composite USB devices (e.g. Kiwi Ears Allegro Mini) expose several
        // CoreAudio devices under one name - an input-only twin and the output
        // twin. Name resolution must skip devices without an output stream so
        // the panel and the DAC probe read the same device the engine plays.
        deviceList().first { $0.name == name && outputStream($0.id) != nil }?.id
    }

    static func processName(pid: pid_t) -> String? {
        NSRunningApplication(processIdentifier: pid)?.localizedName
    }
}

// MARK: - Individual property reads

private func name(_ device: AudioDeviceID) -> String? {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioObjectPropertyName,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else {
        return nil
    }
    return value?.takeRetainedValue() as String?
}

private func deviceList() -> [(id: AudioDeviceID, name: String)] {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(
        AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size
    ) == noErr, size > 0 else { return [] }
    let count = Int(size) / MemoryLayout<AudioDeviceID>.size
    var ids = [AudioDeviceID](repeating: 0, count: count)
    guard AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids
    ) == noErr else { return [] }
    return ids.compactMap { id in
        guard let n = name(id) else { return nil }
        return (id: id, name: n)
    }
}

private func nominalRate(_ device: AudioDeviceID) -> Double? {
    var rate: Float64 = 0
    var size = UInt32(MemoryLayout<Float64>.size)
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyNominalSampleRate,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate) == noErr else {
        return nil
    }
    return rate
}

private func outputStream(_ device: AudioDeviceID) -> AudioStreamID? {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyStreams,
        mScope: kAudioObjectPropertyScopeOutput,
        mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr,
          size >= UInt32(MemoryLayout<AudioStreamID>.size) else { return nil }
    var stream = AudioStreamID()
    guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &stream) == noErr else {
        return nil
    }
    return stream
}

private func streamFormat(_ device: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> AudioStreamBasicDescription? {
    guard let stream = outputStream(device) else { return nil }
    var format = AudioStreamBasicDescription()
    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    var address = AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    guard AudioObjectGetPropertyData(stream, &address, 0, nil, &size, &format) == noErr else {
        return nil
    }
    return format
}

private func bufferFrameSize(_ device: AudioDeviceID) -> UInt32? {
    var frames: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyBufferFrameSize,
        mScope: kAudioObjectPropertyScopeOutput,
        mElement: kAudioObjectPropertyElementMain)
    guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &frames) == noErr else {
        return nil
    }
    return frames
}

private func hogOwner(_ device: AudioDeviceID) -> pid_t? {
    var pid: pid_t = -1
    var size = UInt32(MemoryLayout<pid_t>.size)
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyHogMode,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &pid) == noErr else {
        return nil
    }
    return pid
}

private func hasVolumeScalar(_ device: AudioDeviceID) -> Bool {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyVolumeScalar,
        mScope: kAudioObjectPropertyScopeOutput,
        mElement: kAudioObjectPropertyElementMain)
    return AudioObjectHasProperty(device, &address)
}