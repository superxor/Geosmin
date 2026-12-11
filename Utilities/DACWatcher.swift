//
// DACWatcher
//
// Watches the system's output-device list and posts a DirectDevicesChanged
// notification (added/removed device names) when hardware connects or
// disconnects, so direct output can re-select a DAC that came back and stop
// gracefully when one goes away. Read-only: nothing here changes device state.
//

import CoreAudio
import DirectAudio
import Foundation

extension Notification.Name {
    static let directDevicesChanged = Notification.Name("DirectDevicesChanged")
}

final class DACWatcher {
    static let shared = DACWatcher()

    /// userInfo keys carried by `DirectDevicesChanged`.
    static let addedKey = "addedDevices"
    static let removedKey = "removedDevices"

    private var lastNames: Set<String> = []
    private var pending: DispatchWorkItem?
    private var listening = false
    private let queue = DispatchQueue(label: "geosmin.dacwatcher", qos: .utility)

    private init() {}

    func start() {
        guard !listening else { return }
        listening = true
        lastNames = Set(DirectOutput.outputDeviceNames())

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            queue
        ) { [weak self] _, _ in
            self?.scheduleCheck()
        }
        Logger.info("DAC device watcher started")
    }

    /// Device-list changes arrive in bursts (one unplug can fire several
    /// times); settle for a second before diffing so each event reports once.
    private func scheduleCheck() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.check() }
        pending = work
        queue.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    private func check() {
        let current = Set(DirectOutput.outputDeviceNames())
        let added = current.subtracting(lastNames)
        let removed = lastNames.subtracting(current)
        lastNames = current
        guard !added.isEmpty || !removed.isEmpty else { return }

        Logger.info("Output devices changed: +\(added.sorted()) -\(removed.sorted())")
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: .directDevicesChanged,
                object: nil,
                userInfo: [
                    Self.addedKey: Array(added),
                    Self.removedKey: Array(removed),
                ]
            )
        }
    }
}