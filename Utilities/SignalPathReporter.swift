//
// SignalPathReporter
//
// Collects a live snapshot of the whole playback chain - file, processing,
// engine and CoreAudio device - and turns it into the signal-path panel's
// rows plus its bit-perfect verdict. Read-only: every value is either app
// state or a CoreAudio query; nothing here touches the audio path.
//

import CoreAudio
import Foundation

// MARK: - Snapshot

struct SignalPathSnapshot {
    struct Row: Identifiable {
        let id = UUID()
        let label: String
        let value: String
        var dimmed = false
    }

    struct Section: Identifiable {
        let id = UUID()
        let title: String
        let rows: [Row]
    }

    let capturedAt: Date
    let sections: [Section]
    /// Extra line above the verdict, e.g. the DoP carrier note for DSD files.
    let transportNote: String?
    let bitPerfect: Bool
    let headline: String
    let reasons: [String]

    /// Human-readable report for the clipboard, meant for bug reports and
    /// forums. The full machine-readable snapshot already rides along with
    /// the "Report a Problem" attachment, so this stays compact.
    var reportText: String {
        var lines: [String] = [
            "\(AppInfo.name) \(AppInfo.version) - signal path report",
            Self.reportDate.string(from: capturedAt),
            ""
        ]
        for section in sections {
            for row in section.rows {
                lines.append("\(row.label): \(row.value)")
            }
            lines.append("")
        }
        if let transportNote {
            lines.append(transportNote)
            lines.append("")
        }
        if bitPerfect {
            lines.append("VERDICT: BIT-PERFECT - no resampling, no volume math, no EQ between file and DAC.")
        } else {
            lines.append("VERDICT: \(headline.uppercased())")
            lines.append(contentsOf: reasons.map { "  - \($0)" })
        }
        return lines.joined(separator: "\n")
    }

    private static let reportDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .medium
        return formatter
    }()
}

// MARK: - Reporter

enum SignalPathReporter {
    static func capture(_ manager: PlaybackManager) -> SignalPathSnapshot {
        let direct = manager.audioPlayer.usesDirectOutput
        let stream = manager.audioPlayer.currentStreamFormat
        let track = manager.currentTrack
        let deviceID = resolveDeviceID(direct: direct)
        let info = deviceID.map { DirectDeviceProbe.info($0) }

        let eq = manager.isEQEnabled()
        let replayGain = manager.isReplayGainEnabled()
        let crossfade = manager.isCrossfadeEnabled()

        var sections: [SignalPathSnapshot.Section] = []

        // MARK: Source
        var sourceRows: [SignalPathSnapshot.Row] = []
        if let track {
            let title = [track.title, track.artist]
                .filter { !$0.isEmpty }
                .joined(separator: " - ")
            sourceRows.append(.init(label: "Track", value: title))
            sourceRows.append(.init(label: "File", value: fileDescription(track)))
            // Direct mode drops everything but front L/R from multichannel
            // files (a downmix would process the samples). Say what was
            // dropped instead of letting the missing channels go unnoticed.
            if let sourceChannels = manager.audioPlayer.multichannelSourceChannels {
                sourceRows.append(.init(label: "Channels", value: "\(sourceChannels) in file - front left/right sent"))
            }
        } else {
            sourceRows.append(.init(label: "Track", value: "Nothing playing", dimmed: true))
        }
        sections.append(.init(title: "Source", rows: sourceRows))

        // MARK: Processing
        let bypass = "Bypassed - direct mode"
        var processingRows: [SignalPathSnapshot.Row] = [
            .init(label: "Equalizer", value: direct ? bypass : (eq ? "Active" : "Off")),
            .init(
                label: "ReplayGain",
                value: direct ? bypass : (replayGain ? "Active (\(manager.selectedReplayGainMode.rawValue))" : "Off")
            ),
            .init(label: "Crossfade", value: direct ? bypass : (crossfade ? "On - \(Int(manager.getCrossfadeDuration()))s" : "Off"))
        ]
        if direct {
            let volumeValue: String
            if let info, info.exposesHardwareVolume {
                volumeValue = "Hardware (DAC)"
            } else if info != nil {
                volumeValue = "Hardware - not exposed by device"
            } else {
                volumeValue = "Unknown"
            }
            processingRows.append(.init(label: "Volume", value: volumeValue))
        } else {
            processingRows.append(.init(
                label: "Volume",
                value: "System mixer - \(Int((manager.volume * 100).rounded()))%"
            ))
        }
        sections.append(.init(title: "Processing", rows: processingRows))

        // MARK: Engine and device
        var engineRows: [SignalPathSnapshot.Row] = []
        if direct {
            var engine = "Direct output"
            if let pid = info?.hogOwnerPID {
                if pid == getpid() {
                    engine += " - exclusive (hog)"
                } else if pid > 0 {
                    engine += " - hog held by \(DirectDeviceProbe.processName(pid: pid) ?? "another process")"
                }
            }
            engineRows.append(.init(label: "Engine", value: engine))
        } else {
            engineRows.append(.init(label: "Engine", value: "System engine (shared mixer)"))
        }
        if let info {
            engineRows.append(.init(label: "Device", value: info.name))
            if let rate = info.nominalRate {
                engineRows.append(.init(label: "Output rate", value: formatRate(rate)))
            }
            let format = direct ? info.physicalFormat : info.virtualFormat
            if let format {
                engineRows.append(.init(label: "Format", value: formatDescription(format)))
            }
            if let frames = info.bufferFrames {
                engineRows.append(.init(label: "Buffer", value: "\(frames) frames"))
            }
        } else {
            engineRows.append(.init(label: "Device", value: "Unreadable", dimmed: true))
        }
        appendIntegrityRows(&engineRows, manager: manager, direct: direct)
        sections.append(.init(title: "Output", rows: engineRows))

        // MARK: Verdict
        var reasons: [String] = []
        if direct {
            if let stream, let info {
                if let physical = info.physicalFormat,
                   (physical.mFormatFlags & kAudioFormatFlagIsFloat) != 0 {
                    reasons.append("The output format is float - the system mixer is in the path")
                }
                if let nominal = info.nominalRate, abs(nominal - stream.sampleRate) > 1 {
                    reasons.append(
                        "The device runs at \(formatRate(nominal)), the stream is \(formatRate(stream.sampleRate))"
                    )
                }
                // CoreAudio returns -1 when the device is not hogged; that is a
                // free device, not "another process". Only a positive pid names a
                // real owner, mirroring the engine-row guard above.
                if let pid = info.hogOwnerPID, pid > 0, pid != getpid() {
                    reasons.append(
                        "Exclusive access is held by \(DirectDeviceProbe.processName(pid: pid) ?? "another process")"
                    )
                }
            } else {
                reasons.append("The output device could not be read")
            }
            if stream == nil {
                reasons.append("Nothing is playing")
            }
        } else {
            reasons.append("The system mixer is in the path - enable Direct output for bit-perfect playback")
            if eq { reasons.append("The equalizer is processing the audio") }
            if replayGain { reasons.append("ReplayGain is adjusting the level") }
            if crossfade { reasons.append("Crossfade overlaps the tracks") }
            if let fileRate = track?.sampleRate, let nominal = info?.nominalRate,
               abs(Double(fileRate) - nominal) > 1 {
                reasons.append("macOS resamples \(formatRate(Double(fileRate))) to \(formatRate(nominal))")
            }
        }
        let bitPerfect = direct && reasons.isEmpty

        // MARK: Transport note
        var transportNote: String?
        if direct, let dsd = track?.dsdSpeedDisplay, let stream {
            transportNote = "\(dsd) via DoP at \(formatRate(stream.sampleRate)) carrier"
        }

        return SignalPathSnapshot(
            capturedAt: Date(),
            sections: sections,
            transportNote: transportNote,
            bitPerfect: bitPerfect,
            headline: direct ? (bitPerfect ? "Bit-perfect" : "Not bit-perfect") : "System output",
            reasons: reasons
        )
    }

    // MARK: - Helpers

    /// Signal integrity: measured, not asserted. The underrun counter is
    /// written by the render callback and counts callbacks that padded with
    /// silence because the decoder fell behind. Direct mode only - the shared
    /// mixer has no application-level ring to measure.
    private static func appendIntegrityRows(
        _ rows: inout [SignalPathSnapshot.Row],
        manager: PlaybackManager,
        direct: Bool
    ) {
        guard direct, let underruns = manager.audioPlayer.underruns else { return }
        let value: String
        if underruns == 0 {
            value = "0 - decoder kept ahead"
        } else {
            value = "\(underruns) silence-padded callback\(underruns == 1 ? "" : "s")"
        }
        rows.append(.init(label: "Underruns", value: value, dimmed: underruns == 0))
        if let buffered = manager.audioPlayer.bufferedBytes {
            rows.append(.init(label: "Buffered", value: "\(buffered / 1024) KB", dimmed: true))
        }
        // DoP marker integrity: the tap verifies the 0x05/0xFA cadence on every
        // word it hands the DAC. Zero violations is measured proof of the
        // bit-perfect claim; any violation means corrupted DoP bytes.
        if let markers = manager.audioPlayer.dopMarkerIntegrity {
            let verified: String
            if markers.violated == 0 {
                verified = "100% - \(markers.checked / 2) frames verified"
            } else {
                verified = "\(markers.violated) of \(markers.checked) words bad"
            }
            rows.append(.init(
                label: "DoP markers",
                value: verified,
                dimmed: markers.violated == 0
            ))
        }
    }

    /// Direct mode uses the chosen device, falling back to the system default;
    /// system mode always runs on whatever macOS outputs to.
    private static func resolveDeviceID(direct: Bool) -> AudioDeviceID? {
        let stored = UserDefaults.standard.string(forKey: "directOutputDeviceName") ?? ""
        if direct, !stored.isEmpty, let id = DirectDeviceProbe.device(named: stored) {
            return id
        }
        return DirectDeviceProbe.defaultOutputID()
    }

    private static func fileDescription(_ track: Track) -> String {
        var parts: [String] = []
        if let codec = track.dsdSpeedDisplay ?? track.codecDisplay { parts.append(codec) }
        if let rate = track.rateBitDepthDisplay { parts.append(rate) }
        if let channels = track.channelsDisplay { parts.append(channels) }
        if !track.isLossless, let bitrate = track.bitrateDisplay { parts.append(bitrate) }
        return parts.joined(separator: " · ")
    }

    private static func formatDescription(_ format: AudioStreamBasicDescription) -> String {
        let isFloat = (format.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let kind = isFloat ? "Float" : "Integer PCM"
        let channels = max(format.mChannelsPerFrame, 1)
        return "\(kind) \(format.mBitsPerChannel)-bit · \(channels) ch"
    }
}

/// Same rendering as DirectSignal's badge text: "96 kHz", "176.4 kHz".
func formatRate(_ hz: Double) -> String {
    if hz >= 1000 {
        let khz = hz / 1000
        return khz == khz.rounded() ? "\(Int(khz)) kHz" : String(format: "%.1f kHz", khz)
    }
    return "\(Int(hz)) Hz"
}
