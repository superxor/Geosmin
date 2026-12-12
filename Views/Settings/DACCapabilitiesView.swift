//
// DACCapabilitiesView
//
// Shows which sample rates the selected output device accepts. The advertised
// list is a read-only CoreAudio query that loads on appear; "Verify rates" goes
// further and actually sets the device to each rate in turn (stopping direct
// playback first when needed), mirroring the iOS app's DAC capabilities probe.
//
// Presented as a sheet from Settings → General (the signal-path popover's
// "Probe DAC rates…" button routes here too - an inline probe in that popover
// would vanish when a verify sweep stops playback and collapses its anchor).
// The dismiss button's title is a parameter.
//

import DirectAudio
import SwiftUI

struct DACCapabilitiesView: View {
    @ObservedObject var playbackManager: PlaybackManager

    let dismissTitle: String
    let onDismiss: () -> Void

    @AppStorage("directOutputDeviceName")
    private var deviceName = ""

    @State private var devices: [String] = []
    @State private var capabilities: [DACProbe.Capability] = []
    @State private var isVerifying = false
    @State private var errorMessage: String?
    @State private var showStopConfirmation = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("DAC CAPABILITIES")
                .font(.system(size: 9, weight: .semibold))
                .tracking(1)
                .foregroundColor(.secondary)

            Picker("Device", selection: $deviceName) {
                Text("System output").tag("")
                ForEach(devices, id: \.self) { name in
                    Text(name).tag(name)
                }
            }
            .onChange(of: deviceName) { _, _ in reload() }

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundColor(.orange)
            }

            ForEach(capabilities) { capability in
                capabilityRow(capability)
            }

            Text("Advertised comes from the device's own rate list. Verify sets the DAC to each rate in turn to check it locks; playback stops while it runs.")
                .font(.system(size: 10))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            // Inline stop confirmation. A confirmationDialog would present as a
            // separate window on top of the sheet; keeping the confirmation
            // inside this view guarantees it survives the playback stop that
            // the verify sweep triggers.
            if showStopConfirmation {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Verifying sets the DAC to each rate in turn, which interrupts whatever is playing.")
                        .font(.system(size: 11))
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("Stop and verify") {
                            showStopConfirmation = false
                            playbackManager.stop()
                            // Give direct output a moment to release the device before the sweep touches it.
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { startVerify() }
                        }
                        .controlSize(.small)
                        .keyboardShortcut(.defaultAction)
                        Button("Cancel") { showStopConfirmation = false }
                            .controlSize(.small)
                        Spacer()
                    }
                }
                .padding(10)
                .background(Color.orange.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            HStack {
                Spacer()
                Button(isVerifying ? "Verifying…" : "Verify rates") { requestVerify() }
                    .controlSize(.small)
                    .disabled(isVerifying || capabilities.isEmpty || showStopConfirmation)
                Button(dismissTitle, action: onDismiss)
                    .controlSize(.small)
                    .keyboardShortcut(showStopConfirmation ? nil : .defaultAction)
            }
        }
        .padding(14)
        .frame(width: 340)
        .onAppear {
            devices = DirectOutput.outputDeviceNames()
            reload()
        }
    }

    // MARK: - Rows

    private func capabilityRow(_ capability: DACProbe.Capability) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbolName(capability))
                .font(.system(size: 12))
                .foregroundColor(symbolColor(capability))
                .frame(width: 14)
            Text(capability.label)
                .font(.system(size: 11, weight: .medium))
            Spacer(minLength: 8)
            Text(detail(capability))
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundColor(.secondary)
        }
    }

    private func symbolName(_ capability: DACProbe.Capability) -> String {
        switch capability.verified {
        case true: return "checkmark.circle.fill"
        case false: return "xmark.circle.fill"
        case nil: return capability.advertised ? "checkmark.circle" : "minus.circle"
        }
    }

    private func symbolColor(_ capability: DACProbe.Capability) -> Color {
        switch capability.verified {
        case true: return .green
        case false: return capability.advertised ? .orange : .secondary
        case nil: return capability.advertised ? .green : .secondary
        }
    }

    private func detail(_ capability: DACProbe.Capability) -> String {
        switch capability.verified {
        case true: return "Locked at \(Int(capability.rate)) Hz"
        case false: return capability.advertised ? "Advertised, didn't lock" : "Not listed, didn't lock"
        case nil: return capability.advertised ? "Advertised" : "Not listed"
        }
    }

    // MARK: - Actions

    private func reload() {
        errorMessage = nil
        do {
            capabilities = try DACProbe.advertised(deviceName: deviceName)
        } catch {
            capabilities = []
            errorMessage = error.localizedDescription
        }
    }

    private func requestVerify() {
        errorMessage = nil
        // A paused direct track still holds the device hog, so verify can't
        // touch the DAC until it's stopped. Treat "a track is loaded" the same
        // as "playing" and force the stop through the confirmation.
        if playbackManager.isPlaying || playbackManager.currentTrack != nil {
            showStopConfirmation = true
            return
        }
        startVerify()
    }

    private func startVerify() {
        isVerifying = true
        let name = deviceName
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try DACProbe.verify(deviceName: name) }
            DispatchQueue.main.async {
                isVerifying = false
                switch result {
                case .success(let rows):
                    capabilities = rows
                case .failure(let error):
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}