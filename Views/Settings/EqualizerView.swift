import SwiftUI

struct EqualizerView: View {
    @EnvironmentObject var playbackManager: PlaybackManager
    
    // MARK: - State

    @State private var isEnabled = false
    @State private var stereoWideningEnabled = false
    @State private var selectedPreset: EqualizerPreset = .flat
    @State private var isCustomMode = false
    @State private var customGains: [Float] = Array(repeating: 0.0, count: 10)
    @State private var preampGain: Float = 0.0

    // User presets: named slots saved from the current slider settings.
    @State private var userPresets: [UserEQPreset] = []
    @State private var selectedUserPresetId: UUID?
    @State private var showSaveSheet = false
    @State private var presetNameDraft = ""
    @State private var presetToDelete: UserEQPreset?

    /// What the picker shows: a builtin, a saved user preset, or the
    /// anonymous custom slot. User presets win over the other two.
    private enum EQSelection: Hashable {
        case builtin(EqualizerPreset)
        case user(UUID)
        case custom
    }

    private var selection: EQSelection {
        if let selectedUserPresetId { return .user(selectedUserPresetId) }
        if isCustomMode { return .custom }
        return .builtin(selectedPreset)
    }

    private var selectedUserPreset: UserEQPreset? {
        guard let selectedUserPresetId else { return nil }
        return userPresets.first(where: { $0.id == selectedUserPresetId })
    }

    @AppStorage("directOutputEnabled")
    private var directOutputEnabled = false

    // MARK: - Constants

    private let frequencies = EqualizerFrequency.allCases

    var body: some View {
        VStack(spacing: 20) {
            if directOutputEnabled {
                Text("Direct output is on, so the equalizer and stereo widening are bypassed. The bits going to the DAC are the file's bits.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            topControlsRow
                .disabled(directOutputEnabled)
            
            eqSlidersSection
                .disabled(!isEnabled || directOutputEnabled)
                .opacity(isEnabled && !directOutputEnabled ? 1.0 : 0.5)
        }
        .padding(20)
        .frame(width: 500, height: 300)
        .onAppear {
            loadCurrentSettings()
        }
        .sheet(isPresented: $showSaveSheet) {
            savePresetSheet
        }
        .alert(
            String(localized: "Delete Preset"),
            isPresented: Binding(
                get: { presetToDelete != nil },
                set: { if !$0 { presetToDelete = nil } }
            )
        ) {
            Button("Cancel", role: .cancel) { }
            Button("Delete", role: .destructive) { deleteSelectedUserPreset() }
        } message: {
            if let preset = presetToDelete {
                Text(String(localized: "Delete the preset \"\(preset.name)\"?"))
            }
        }
        .configureEqualizerWindow()
    }

    // MARK: - Save Preset Sheet

    private var savePresetSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Save Preset")
                .font(.headline)

            TextField("Preset name", text: $presetNameDraft)
                .textFieldStyle(.roundedBorder)
                .frame(width: 280)

            if let duplicate = duplicateWarningName {
                Text("A preset named \(duplicate) exists - saving replaces it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Button("Cancel", role: .cancel) { }
                Spacer()
                Button("Save") { commitSave() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(presetNameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
    }

    // MARK: - Top Controls Row

    private var topControlsRow: some View {
        HStack {
            Toggle("On", isOn: $isEnabled)
                .toggleStyle(.checkbox)
                .onChange(of: isEnabled) {
                    playbackManager.setEQEnabled(isEnabled)
                }
            
            Spacer()

            Toggle("Stereo Widening", isOn: $stereoWideningEnabled)
                .toggleStyle(.checkbox)
                .disabled(!isEnabled)
                .onChange(of: stereoWideningEnabled) {
                    playbackManager.setStereoWidening(
                        enabled: stereoWideningEnabled
                    )
                }

            presetPicker
                .disabled(!isEnabled)

            presetManageMenu
        }
    }

    // MARK: - Preset Management

    /// Icon-only menu (Save as… / Delete) next to the picker. Mirrors the
    /// C1 lesson: an icon-only control needs both a help tooltip and an
    /// explicit accessibility label.
    private var presetManageMenu: some View {
        Menu {
            Button("Save as…") { openSaveSheet() }
            Button("Delete", role: .destructive) { presetToDelete = selectedUserPreset }
                .disabled(selectedUserPresetId == nil)
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 12, weight: .medium))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        // swiftlint:disable:next line_length
        .help("Save the current slider settings as a named preset, or delete the selected user preset")
        .accessibilityLabel(String(localized: "Save the current slider settings as a named preset, or delete the selected user preset"))
        .disabled(!isEnabled)
    }

    // MARK: - Preset Picker

    private var presetPicker: some View {
        Picker("", selection: Binding(
            get: { selection },
            set: { select($0) }
        )) {
            Text("Custom").tag(EQSelection.custom)

            Divider()

            ForEach(EqualizerPreset.allCases, id: \.self) { preset in
                Text(preset.displayName).tag(EQSelection.builtin(preset))
            }

            if !userPresets.isEmpty {
                Divider()

                ForEach(userPresets) { preset in
                    Text(preset.name).tag(EQSelection.user(preset.id))
                }
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .frame(width: 140)
        .disabled(!isEnabled)
    }

    // MARK: - EQ Sliders Section

    private var eqSlidersSection: some View {
        HStack(alignment: .top, spacing: 16) {
            preampSlider
            
            VStack(spacing: 0) {
                Text("+12 dB")
                    .font(.caption)
                    .lineLimit(1)
                Spacer()
                Text("0 dB")
                    .font(.caption)
                    .lineLimit(1)
                Spacer()
                Text("-12 dB")
                    .font(.caption)
                    .lineLimit(1)
            }
            .padding(.top, 1)
            .padding(.bottom, 25)
            .fixedSize(horizontal: true, vertical: false)

            ForEach(Array(frequencies.enumerated()), id: \.offset) { index, frequency in
                bandSlider(index: index, frequency: frequency)
            }
        }
        .padding(.top, 8)
    }

    // MARK: - Preamp Slider

    private var preampSlider: some View {
        VerticalSlider(
            value: Binding(
                get: { preampGain },
                set: { newValue in
                    preampGain = newValue.rounded(.toNearestOrAwayFromZero)
                    playbackManager.setPreamp(newValue)
                }
            ),
            label: "Preamp"
        )
    }

    // MARK: - Band Slider

    private func bandSlider(index: Int, frequency: EqualizerFrequency) -> some View {
        VerticalSlider(
            value: Binding(
                get: { customGains[index] },
                set: { newValue in
                    customGains[index] = newValue.rounded(.toNearestOrAwayFromZero)
                    handleGainChange()
                }
            ),
            label: frequency.label
        )
    }

    // MARK: - Helper Methods
    
    private func loadSavedCustomGains() -> [Float] {
        if let gains = UserDefaults.standard.array(forKey: "customEQGains") as? [Float],
           gains.count == 10 {
            return gains
        }
        return Array(repeating: 0.0, count: 10)
    }

    private func loadCurrentSettings() {
        isEnabled = playbackManager.isEQEnabled()
        stereoWideningEnabled = playbackManager.isStereoWideningEnabled()
        preampGain = playbackManager.getPreamp()
        userPresets = UserEQPresetStore.load()

        if let presetRawValue = UserDefaults.standard.string(forKey: "eqPreset") {
            if presetRawValue == "custom" {
                isCustomMode = true
                customGains = loadSavedCustomGains()
            } else if presetRawValue.hasPrefix("user:"),
                      let id = UUID(uuidString: String(presetRawValue.dropFirst("user:".count))),
                      let preset = userPresets.first(where: { $0.id == id }) {
                selectedUserPresetId = id
                customGains = preset.sanitizedGains
            } else if let preset = EqualizerPreset(rawValue: presetRawValue) {
                isCustomMode = false
                selectedPreset = preset
                customGains = preset.gains
            } else {
                // Unknown value or a user id whose preset is gone: the
                // anonymous custom slot is the safe landing.
                isCustomMode = true
                customGains = loadSavedCustomGains()
            }
        } else {
            isCustomMode = false
            selectedPreset = .flat
            customGains = EqualizerPreset.flat.gains
        }
    }

    private func applyPreset(_ preset: EqualizerPreset) {
        withAnimation(.easeInOut(duration: 0.1)) {
            customGains = preset.gains
        }
        playbackManager.applyEQPreset(preset)
    }

    private func select(_ newValue: EQSelection) {
        switch newValue {
        case .custom:
            isCustomMode = true
            selectedUserPresetId = nil
            customGains = loadSavedCustomGains()
            playbackManager.applyEQCustom(gains: customGains)
        case .builtin(let preset):
            isCustomMode = false
            selectedUserPresetId = nil
            selectedPreset = preset
            applyPreset(preset)
        case .user(let id):
            guard let preset = userPresets.first(where: { $0.id == id }) else { return }
            isCustomMode = false
            selectedUserPresetId = id
            withAnimation(.easeInOut(duration: 0.1)) {
                customGains = preset.sanitizedGains
            }
            playbackManager.applyEQCustom(gains: customGains)
        }
        persistSelection()
    }

    /// The selection survives relaunches in the same "eqPreset" key as
    /// before: builtin raw values and "custom" are unchanged, a user
    /// selection serializes as "user:<uuid>".
    private func persistSelection() {
        let stored: String
        switch selection {
        case .builtin(let preset): stored = preset.rawValue
        case .user(let id): stored = "user:\(id.uuidString)"
        case .custom: stored = "custom"
        }
        UserDefaults.standard.set(stored, forKey: "eqPreset")
    }

    private func openSaveSheet() {
        presetNameDraft = selectedUserPreset?.name ?? ""
        showSaveSheet = true
    }

    /// Inline warning for the sheet: saving over a *differently* selected
    /// preset with the same name replaces it. Same-name-as-selected is the
    /// rename/edit path and needs no warning.
    private var duplicateWarningName: String? {
        let draft = presetNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !draft.isEmpty,
              draft.caseInsensitiveCompare(selectedUserPreset?.name ?? "") != .orderedSame,
              let duplicate = UserEQPresetStore.first(withName: draft, in: userPresets) else {
            return nil
        }
        return duplicate.name
    }

    private func commitSave() {
        let name = presetNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }

        var presets = userPresets
        if let selectedUserPreset,
           let index = presets.firstIndex(where: { $0.id == selectedUserPreset.id }) {
            // Saving over the selected preset edits or renames it in place.
            presets[index].name = name
            presets[index].gains = customGains
        } else if let duplicate = UserEQPresetStore.first(withName: name, in: presets),
                  let index = presets.firstIndex(where: { $0.id == duplicate.id }) {
            // The sheet's warning said saving replaces a same-name preset;
            // replace it and select the result.
            presets[index].name = name
            presets[index].gains = customGains
            selectedUserPresetId = duplicate.id
        } else {
            let preset = UserEQPreset(name: name, gains: customGains)
            presets.append(preset)
            selectedUserPresetId = preset.id
        }

        userPresets = presets
        UserEQPresetStore.save(presets)
        isCustomMode = false
        showSaveSheet = false
        persistSelection()
    }

    private func deleteSelectedUserPreset() {
        guard let selectedUserPreset,
              let index = userPresets.firstIndex(where: { $0.id == selectedUserPreset.id }) else { return }
        userPresets.remove(at: index)
        UserEQPresetStore.save(userPresets)
        // The listener's current slider positions become the anonymous
        // custom slot: deleting a preset never changes what is playing.
        selectedUserPresetId = nil
        isCustomMode = true
        UserDefaults.standard.set(customGains, forKey: "customEQGains")
        persistSelection()
    }

    private func handleGainChange() {
        playbackManager.applyEQCustom(gains: customGains)
        switch selection {
        case .custom:
            // Anonymous slot: persist immediately, as before.
            UserDefaults.standard.set(customGains, forKey: "customEQGains")
        case .user:
            // Editing a user preset's sliders leaves it selected; "Save
            // as..." (pre-filled with its name) writes the edit back.
            break
        case .builtin:
            // Any edit to a builtin drops into the anonymous custom slot.
            // applyEQCustom no longer persists (it serves user-preset
            // selection too), so the slot and the selection key are
            // written here.
            isCustomMode = true
            UserDefaults.standard.set(customGains, forKey: "customEQGains")
            UserDefaults.standard.set("custom", forKey: "eqPreset")
        }
    }
}

extension View {
    func configureEqualizerWindow() -> some View {
        self.background(EqualizerWindowConfigurator())
    }
}

private struct EqualizerWindowConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        
        DispatchQueue.main.async {
            if let window = view.window {
                window.styleMask.insert(.utilityWindow)
                window.standardWindowButton(.miniaturizeButton)?.isEnabled = false
                window.isMovable = true
            }
        }
        
        return view
    }
    
    func updateNSView(_ nsView: NSView, context: Context) {}
}


#Preview {
    EqualizerView()
        .environmentObject({
            let libraryManager = LibraryManager()
            let playlistManager = PlaylistManager()
            return PlaybackManager(
                libraryManager: libraryManager,
                playlistManager: playlistManager
            )
        }())
        .frame(width: 500, height: 300)
}
