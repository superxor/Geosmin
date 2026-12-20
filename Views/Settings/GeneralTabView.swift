import Combine
import DirectAudio
import SwiftUI

struct GeneralTabView: View {
    @EnvironmentObject var libraryManager: LibraryManager
    @EnvironmentObject var playbackManager: PlaybackManager

    @State private var crossfadeEnabled = false
    @State private var crossfadeDuration: TimeInterval = 3.0
    @State private var replayGainEnabled = false
    @State private var replayGainMode: ReplayGainMode = .auto
    @State private var replayGainPreamp: Float = 0

    /// Leading inset used to nest the options that depend on the toggle above them.
    private let dependentIndent: CGFloat = 20

    /// Fixed label and value columns so the crossfade and preamp sliders start and
    /// end at the same place despite different labels and value formats. Sized off
    /// the widest of each ("Gain preamp" at 77pt, "-20 dB" at 48pt).
    private let sliderLabelWidth: CGFloat = 90
    private let sliderValueWidth: CGFloat = 54

    @AppStorage("startAtLogin")
    private var startAtLogin = false

    @AppStorage("closeToMenubar")
    private var closeToMenubar = true
    
    @AppStorage("hideDuplicateTracks")
    private var hideDuplicateTracks: Bool = true
    
    @AppStorage("automaticUpdatesEnabled")
    private var automaticUpdatesEnabled = false

    @AppStorage("preventSleepDuringPlayback")
    private var preventSleepDuringPlayback = true

    @AppStorage("directOutputEnabled")
    private var directOutputEnabled = false

    @AppStorage("directOutputDeviceName")
    private var directDeviceName = ""

    @AppStorage("directOutputBufferPreset")
    private var directBufferPreset: DirectBufferPreset = .automatic

    @State private var outputDevices: [String] = []
    @State private var showDACCapabilities = false

    private var directOutputBinding: Binding<Bool> {
        Binding(
            get: { directOutputEnabled },
            set: { enabled in
                directOutputEnabled = enabled
                playbackManager.setDirectOutputEnabled(enabled)
            }
        )
    }

    var body: some View {
        Form {
            Section("Behavior") {
                Toggle("Start at login", isOn: $startAtLogin)
                    .help("Starts app on login")
                    .onChange(of: startAtLogin) { _, enabled in
                        // Make the system registration real. On failure, put
                        // the toggle back and tell the user why.
                        if let error = LoginItemManager.setEnabled(enabled) {
                            startAtLogin = !enabled
                            NotificationManager.shared.addMessage(
                                .error,
                                String(localized: "Could not change the start-at-login setting: \(error.localizedDescription)")
                            )
                        }
                    }
                Toggle("Keep running in menubar on close", isOn: $closeToMenubar)
                    .help("Keeps the app running in the menubar even after closing")
                Toggle("Hide duplicate songs", isOn: $hideDuplicateTracks)
                    .help("Shows only the highest quality version in the library; explicit playlist entries remain visible")
                    .onChange(of: hideDuplicateTracks) {
                        // Filter is applied at query time; invalidate the load-once caches
                        // and reload affected state so it takes effect without a relaunch.
                        Logger.info("Hide duplicate songs setting changed to \(hideDuplicateTracks), refreshing library")
                        UserDefaults.standard.synchronize()
                        libraryManager.reloadForDuplicateVisibilityChange()
                    }
                Toggle("Check for updates automatically", isOn: $automaticUpdatesEnabled)
                    .help("Automatically check GitHub Releases for new versions")
                    .onChange(of: automaticUpdatesEnabled) { _, newValue in
                        if newValue {
                            UpdateChecker.shared.checkInBackgroundIfEnabled()
                        }
                    }
            }

            Section("Playback") {
                Toggle("Direct output to DAC", isOn: directOutputBinding)
                    // swiftlint:disable:next line_length
                    .help("Sends integer PCM and DSD-over-PCM straight to the DAC at the file's sample rate. EQ, crossfade, ReplayGain and software volume stay off, because they would change the bits.")
                if directOutputEnabled {
                    Picker("Output device", selection: $directDeviceName) {
                        Text("System output").tag("")
                        ForEach(outputDevices, id: \.self) { name in
                            Text(name).tag(name)
                        }
                    }
                    Picker("Buffer size", selection: $directBufferPreset) {
                        Text("Automatic").tag(DirectBufferPreset.automatic)
                        Text("Low latency").tag(DirectBufferPreset.lowLatency)
                        Text("Stable").tag(DirectBufferPreset.stable)
                    }
                    // swiftlint:disable:next line_length
                    .help("CoreAudio buffer size for direct output - the latency/stability trade-off. DoP carrier rates automatically get a larger buffer, and the value is clamped to what the device supports. Changes apply immediately.")
                    .onChange(of: directBufferPreset) { _, _ in
                        playbackManager.audioPlayer.applyBufferPreset()
                    }
                    if let signal = playbackManager.signalPath {
                        Text(signal)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }

                Button("Probe DAC rates…") { showDACCapabilities = true }
                    .help("Shows which sample rates the DAC accepts, and verifies them by setting the device to each rate in turn")

                Toggle("Crossfade tracks", isOn: $crossfadeEnabled)
                    .disabled(directOutputEnabled)
                    .help("Fades one track out as the next fades in")
                    .onChange(of: crossfadeEnabled) { _, newValue in
                        playbackManager.setCrossfadeEnabled(newValue)
                    }

                crossfadeDurationRow
                    .disabled(!crossfadeEnabled || directOutputEnabled)
                    .padding(.leading, dependentIndent)

                Toggle("Normalize volume (ReplayGain)", isOn: $replayGainEnabled)
                    .disabled(directOutputEnabled)
                    .help("Evens out loudness differences using the gain tagged in each file")
                    .onChange(of: replayGainEnabled) { _, newValue in
                        playbackManager.setReplayGainEnabled(newValue)
                    }

                replayGainSourceRow
                    .disabled(!replayGainEnabled || directOutputEnabled)
                    .padding(.leading, dependentIndent)

                replayGainPreampRow
                    .disabled(!replayGainEnabled || directOutputEnabled)
                    .padding(.leading, dependentIndent)

                Toggle("Prevent sleep during playback", isOn: $preventSleepDuringPlayback)
                    // swiftlint:disable:next line_length
                    .help("Keeps the Mac awake while a track is loaded or playing, so idle sleep can't interrupt playback or drop the DAC. Paused sessions count too; display sleep and manual sleep are unaffected.")
                    .onChange(of: preventSleepDuringPlayback) { _, _ in
                        playbackManager.refreshSleepPrevention()
                    }
            }
        }
        .formStyle(.grouped)
        .padding(5)
        .sheet(isPresented: $showDACCapabilities) {
            DACCapabilitiesView(playbackManager: playbackManager, dismissTitle: "Done") {
                showDACCapabilities = false
            }
        }
        .onAppear {
            outputDevices = DirectOutput.outputDeviceNames()
            crossfadeEnabled = playbackManager.isCrossfadeEnabled()

            let storedDuration = playbackManager.getCrossfadeDuration()
            crossfadeDuration = storedDuration.rounded()
            if crossfadeDuration != storedDuration {
                playbackManager.setCrossfadeDuration(crossfadeDuration)
            }

            replayGainEnabled = playbackManager.isReplayGainEnabled()
            replayGainMode = playbackManager.selectedReplayGainMode
            replayGainPreamp = playbackManager.getReplayGainPreamp()
        }
        .onReceive(NotificationCenter.default.publisher(for: .directDevicesChanged)) { _ in
            // Keep the picker live: a DAC plugged in or pulled mid-session
            // should show up without reopening Settings.
            outputDevices = DirectOutput.outputDeviceNames()
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("OpenDACProbe"))) { _ in
            // Routed here from the signal-path popover's "Probe DAC rates…"
            // button: stopping playback for a verify sweep would collapse that
            // popover, so the probe lives in this sheet instead.
            showDACCapabilities = true
        }
    }

    private var crossfadeDurationRow: some View {
        HStack(spacing: 10) {
            Text("Duration")
                .frame(width: sliderLabelWidth, alignment: .leading)

            Slider(
                value: $crossfadeDuration,
                in: playbackManager.crossfadeDurationRange,
                step: 1
            )
            .onChange(of: crossfadeDuration) { _, newValue in
                playbackManager.setCrossfadeDuration(newValue)
            }

            Text(crossfadeDurationLabel)
                .font(.system(.body, design: .monospaced))
                .frame(width: sliderValueWidth, alignment: .trailing)
                .foregroundColor(.secondary)
        }
        .help("Applies to the next track change")
    }

    private var crossfadeDurationLabel: String {
        String(format: "%.0fs", crossfadeDuration)
    }

    private var replayGainSourceRow: some View {
        Picker("Gain source", selection: $replayGainMode) {
            ForEach(ReplayGainMode.selectableCases, id: \.self) { mode in
                Text(mode.displayName).tag(mode)
            }
        }
        .pickerStyle(.menu)
        .help("Automatic prefers album gain and falls back to track gain")
        .onChange(of: replayGainMode) { _, newValue in
            playbackManager.setReplayGainMode(newValue)
        }
    }

    private var replayGainPreampRow: some View {
        HStack(spacing: 10) {
            Text("Gain preamp")
                .frame(width: sliderLabelWidth, alignment: .leading)

            Slider(
                value: $replayGainPreamp,
                in: playbackManager.replayGainPreampRange,
                step: 1
            )
            .onChange(of: replayGainPreamp) { _, newValue in
                playbackManager.setReplayGainPreamp(newValue)
            }

            Text(replayGainPreampLabel)
                .font(.system(.body, design: .monospaced))
                .frame(width: sliderValueWidth, alignment: .trailing)
                .foregroundColor(.secondary)
        }
        .help("Raises normalized playback, which ReplayGain otherwise aims low by modern standards")
    }

    private var replayGainPreampLabel: String {
        String(format: "%+.0f dB", replayGainPreamp)
    }
}

#Preview {
    GeneralTabView()
        .frame(width: 600, height: 500)
        .environmentObject(LibraryManager())
        .environmentObject(PlaybackManager(libraryManager: LibraryManager(), playlistManager: PlaylistManager()))
}
