//
// DACProbe
//
// Queries an output device for the sample rates it accepts, used by the DAC
// capabilities sheet (Settings → General, and from the signal-path panel).
// Mirrors the iOS app's DAC capabilities probe. Two modes:
//
// - advertised(): read-only check of kAudioDevicePropertyAvailableNominalSampleRates.
//   Never interrupts playback, so it is safe to run at any time.
// - verify(): actually sets the device's nominal rate to each standard rate and
//   checks whether it sticks. Needs exclusive use of the device, so the caller
//   must stop playback first. Restores the original rate before returning.
//
// Mirrors the query patterns in DirectAudio's Output.swift; nothing here changes
// device state except verify().
//

import CoreAudio
import Foundation

enum DACProbe {
    // MARK: - Model

    struct Capability: Identifiable {
        let id = UUID()
        /// Display name, e.g. "192 kHz PCM" or "DSD128 (DoP128)".
        let label: String
        /// Nominal rate the device has to run at for this format. DSD arrives as
        /// DoP, so its rate is the DoP carrier.
        let rate: Double
        /// Whether the device lists this rate (read-only check).
        let advertised: Bool
        /// nil until verify() ran; true means the device locked onto the rate.
        var verified: Bool?
    }

    enum ProbeError: LocalizedError {
        case deviceNotFound(name: String)
        case hoggedByOther(processName: String)
        case hoggedByGeosmin

        var errorDescription: String? {
            switch self {
            case .deviceNotFound(let name):
                return "Couldn't find the output device \"\(name)\""
            case .hoggedByOther(let processName):
                return "\(processName) is using the DAC exclusively; quit it or pick another device"
            case .hoggedByGeosmin:
                return "Stop playback before verifying rates"
            }
        }
    }

    /// The standard rates to check, mirroring the iOS probe list.
    static let standardRates: [(label: String, rate: Double)] = [
        ("96 kHz PCM", 96_000),
        ("192 kHz PCM", 192_000),
        ("384 kHz PCM", 384_000),
        ("32-bit 768 kHz", 768_000),
        ("DSD64 (DoP64)", 176_400),
        ("DSD128 (DoP128)", 352_800),
        ("DSD256 (DoP256)", 705_600),
    ]

    // MARK: - Advertised (read-only)

    /// Which standard rates the device lists. Touches no device state.
    static func advertised(deviceName: String) throws -> [Capability] {
        let device = try resolve(deviceName)
        let ranges = advertisedRanges(device)
        return standardRates.map { item in
            Capability(
                label: item.label,
                rate: item.rate,
                advertised: ranges.contains { item.rate >= $0.mMinimum - 1 && item.rate <= $0.mMaximum + 1 },
                verified: nil
            )
        }
    }

    // MARK: - Verify (live sweep)

    /// Sets the device to each standard rate in turn and checks whether it sticks.
    /// Blocking; call from a background thread with nothing hogging the device.
    /// Restores the original rate before returning.
    static func verify(deviceName: String) throws -> [Capability] {
        let device = try resolve(deviceName)
        let info = DirectDeviceProbe.info(device)
        if let owner = info.hogOwnerPID, owner != -1 {
            if owner == getpid() {
                throw ProbeError.hoggedByGeosmin
            }
            throw ProbeError.hoggedByOther(
                processName: DirectDeviceProbe.processName(pid: owner) ?? "Another process"
            )
        }

        let ranges = advertisedRanges(device)
        let original = info.nominalRate
        var rows: [Capability] = []
        for item in standardRates {
            setNominalRate(device, item.rate)
            let locked = nominalRate(device).map { abs($0 - item.rate) < 1 } ?? false
            rows.append(Capability(
                label: item.label,
                rate: item.rate,
                advertised: ranges.contains { item.rate >= $0.mMinimum - 1 && item.rate <= $0.mMaximum + 1 },
                verified: locked
            ))
            // A DAC keeps the previous rate for a moment. Let it drop before the next ask.
            Thread.sleep(forTimeInterval: 0.25)
        }
        if let original {
            setNominalRate(device, original)
        }
        return rows
    }

    // MARK: - Helpers

    private static func resolve(_ deviceName: String) throws -> AudioDeviceID {
        let device: AudioDeviceID?
        if deviceName.isEmpty {
            device = DirectDeviceProbe.defaultOutputID()
        } else {
            device = DirectDeviceProbe.device(named: deviceName)
        }
        guard let device else {
            throw ProbeError.deviceNotFound(name: deviceName.isEmpty ? "System output" : deviceName)
        }
        return device
    }

    private static func nominalRate(_ device: AudioDeviceID) -> Double? {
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

    private static func advertisedRanges(_ device: AudioDeviceID) -> [AudioValueRange] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyAvailableNominalSampleRates,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioValueRange>.size
        var ranges = [AudioValueRange](repeating: AudioValueRange(mMinimum: 0, mMaximum: 0), count: count)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &ranges) == noErr else {
            return []
        }
        return ranges
    }

    private static func setNominalRate(_ device: AudioDeviceID, _ rate: Double) {
        var value = rate
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        _ = AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<Float64>.size), &value)
        let deadline = Date().addingTimeInterval(1)
        while Date() < deadline && abs((nominalRate(device) ?? 0) - rate) > 1 {
            Thread.sleep(forTimeInterval: 0.02)
        }
    }
}