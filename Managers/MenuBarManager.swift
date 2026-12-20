//
// MenuBarManager class
//
// This class handles the menu bar options and interactions for the app.
//


import AppKit
import SwiftUI

class MenuBarManager: NSObject {
    private var statusItem: NSStatusItem?
    private let playbackManager: PlaybackManager
    private let playlistManager: PlaylistManager

    init(playbackManager: PlaybackManager, playlistManager: PlaylistManager) {
        self.playbackManager = playbackManager
        self.playlistManager = playlistManager
        super.init()

        // Observe the UserDefaults change
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleCloseToMenubarChange),
            name: UserDefaults.didChangeNotification,
            object: nil
        )

        // Observe playback state changes
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(updateMenuBarIcon),
            name: NSNotification.Name("PlaybackStateChanged"),
            object: nil
        )

        // Observe signal-path changes (direct output format, DAC reconnects)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(updateMenuBarIcon),
            name: NSNotification.Name("DirectStatusChanged"),
            object: nil
        )

        // Defer menubar setup until app is fully launched
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            if UserDefaults.standard.bool(forKey: "closeToMenubar") {
                self?.setupMenuBar()
            }
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc
    private func handleCloseToMenubarChange() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if UserDefaults.standard.bool(forKey: "closeToMenubar") {
                self.setupMenuBar()
            } else {
                self.removeMenuBar()
            }
        }
    }

    private func setupMenuBar() {
        guard statusItem == nil else { return }
        
        guard !NSApp.windows.isEmpty else {
            // Retry after a delay if app isn't ready
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.setupMenuBar()
            }
            return
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        updateMenuBarIcon()
        updateMenu()

        Logger.info("Menubar setup complete")
    }

    @objc
    private func updateMenuBarIcon() {
        guard let button = statusItem?.button else { return }

        // Use play/pause circle icons based on playback state
        let iconName = playbackManager.isPlaying ? Icons.playCircleFill : Icons.pauseCircleFill

        if let image = NSImage(systemSymbolName: iconName, accessibilityDescription: "Geosmin") {
            image.size = NSSize(width: 18, height: 18)
            image.isTemplate = true

            // While direct output is playing, append a live format badge
            // (e.g. "DSD" or "192k") so the DAC state is visible at a glance.
            if let badge = directBadgeText() {
                button.image = statusImage(base: image, badge: badge)
            } else {
                button.image = image
            }
        }

        // Also update the menu when playback state changes
        updateMenu()
    }

    /// Short live format label for the menubar badge, or nil when direct
    /// output is not actively playing. The signal-path popover carries the
    /// full detail; this is the at-a-glance version.
    private func directBadgeText() -> String? {
        guard playbackManager.audioPlayer.usesDirectOutput,
              playbackManager.isPlaying,
              let format = playbackManager.audioPlayer.currentStreamFormat else { return nil }
        if format.codec?.hasPrefix("DoP") == true { return "DSD" }
        if format.sampleRate >= 1000 {
            return String(format: "%.0fk", format.sampleRate / 1000)
        }
        return nil
    }

    /// Composes the play/pause symbol with a small text badge into one
    /// template image, so the system tints both together.
    private func statusImage(base: NSImage, badge: String) -> NSImage {
        let text = NSAttributedString(
            string: badge,
            attributes: [
                .font: NSFont.systemFont(ofSize: 9, weight: .bold),
                .foregroundColor: NSColor.black,
            ]
        )
        let textSize = text.size()
        let spacing: CGFloat = 3
        let size = NSSize(
            width: base.size.width + spacing + ceil(textSize.width),
            height: max(base.size.height, ceil(textSize.height))
        )

        let image = NSImage(size: size)
        image.lockFocus()
        base.draw(in: NSRect(origin: .zero, size: base.size))
        text.draw(at: NSPoint(x: base.size.width + spacing, y: (size.height - textSize.height) / 2))
        image.unlockFocus()
        image.isTemplate = true
        return image
    }

    private func removeMenuBar() {
        if let statusItem = statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
        }
    }

    @objc
    private func updateMenu() {
        guard let statusItem = statusItem else { return }

        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.minimumWidth = 180

        // A stream stops rather than pauses, and has nothing to skip to.
        let isStream = playbackManager.hasStation

        // Play/Pause
        let playPauseItem = NSMenuItem(
            title: playbackManager.playPauseActionTitle,
            action: #selector(togglePlayPause),
            keyEquivalent: ""
        )
        playPauseItem.target = self
        playPauseItem.isEnabled = true
        if #available(macOS 26.0, *) {
            playPauseItem.image = NSImage(systemSymbolName: Icons.playPauseFill, accessibilityDescription: nil)
            playPauseItem.image?.size = NSSize(width: 16, height: 16)
            playPauseItem.image?.isTemplate = true
        }
        menu.addItem(playPauseItem)

        // Next
        let nextItem = NSMenuItem(
            title: String(localized: "Next"),
            action: #selector(playNext),
            keyEquivalent: ""
        )
        nextItem.target = self
        nextItem.isEnabled = !isStream
        if #available(macOS 26.0, *) {
            nextItem.image = NSImage(systemSymbolName: Icons.nextFill, accessibilityDescription: nil)
            nextItem.image?.size = NSSize(width: 16, height: 16)
            nextItem.image?.isTemplate = true
        }
        menu.addItem(nextItem)

        // Previous
        let previousItem = NSMenuItem(
            title: String(localized: "Previous"),
            action: #selector(playPrevious),
            keyEquivalent: ""
        )
        previousItem.target = self
        previousItem.isEnabled = !isStream
        if #available(macOS 26.0, *) {
            previousItem.image = NSImage(systemSymbolName: Icons.previousFIll, accessibilityDescription: nil)
            previousItem.image?.size = NSSize(width: 16, height: 16)
            previousItem.image?.isTemplate = true
        }
        menu.addItem(previousItem)

        menu.addItem(NSMenuItem.separator())

        // Shuffle
        let shuffleItem = NSMenuItem(
            title: String(localized: "Shuffle"),
            action: #selector(toggleShuffle),
            keyEquivalent: ""
        )
        shuffleItem.target = self
        shuffleItem.state = playlistManager.isShuffleEnabled ? .on : .off
        shuffleItem.isEnabled = true
        if #available(macOS 26.0, *) {
            shuffleItem.image = NSImage(systemSymbolName: Icons.shuffleFill, accessibilityDescription: nil)
            shuffleItem.image?.size = NSSize(width: 16, height: 16)
            shuffleItem.image?.isTemplate = true
        }
        menu.addItem(shuffleItem)

        menu.addItem(NSMenuItem.separator())

        // Show App Window
        let showWindowItem = NSMenuItem(
            title: String(localized: "Show Geosmin"),
            action: #selector(showMainWindow),
            keyEquivalent: ""
        )
        showWindowItem.target = self
        showWindowItem.isEnabled = true
        menu.addItem(showWindowItem)

        // Show Mini Player
        let showMiniPlayerItem = NSMenuItem(
            title: String(localized: "Show Mini Player"),
            action: #selector(showMiniPlayer),
            keyEquivalent: ""
        )
        showMiniPlayerItem.target = self
        showMiniPlayerItem.isEnabled = playbackManager.hasPlayableContent
        menu.addItem(showMiniPlayerItem)

        // Settings. In .accessory mode there is no app menu, so the usual
        // entry point (Cmd+,) doesn't exist; this is the only way in.
        let settingsItem = NSMenuItem(
            title: String(localized: "Settings"),
            action: #selector(openSettings),
            keyEquivalent: ""
        )
        settingsItem.target = self
        settingsItem.isEnabled = true
        if #available(macOS 26.0, *) {
            settingsItem.image = NSImage(systemSymbolName: Icons.settings, accessibilityDescription: nil)
            settingsItem.image?.size = NSSize(width: 16, height: 16)
            settingsItem.image?.isTemplate = true
        }
        menu.addItem(settingsItem)

        menu.addItem(NSMenuItem.separator())

        // Quit
        let quitItem = NSMenuItem(
            title: String(localized: "Quit Geosmin"),
            action: #selector(quitApp),
            keyEquivalent: ""
        )
        quitItem.target = self
        quitItem.isEnabled = true
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    // MARK: - Actions

    @objc
    private func togglePlayPause() {
        playbackManager.togglePlayPause()
        updateMenu()
    }

    @objc
    private func playNext() {
        playlistManager.playNextTrack()
        updateMenu()
    }

    @objc
    private func playPrevious() {
        playlistManager.playPreviousTrack()
        updateMenu()
    }

    @objc
    private func toggleShuffle() {
        playlistManager.toggleShuffle()
        updateMenu()
    }

    @objc
    private func showMainWindow() {
        Logger.info("Showing main window from menubar")

        // First restore dock icon
        NSApp.setActivationPolicy(.regular)

        // Then show the window
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            if let window = WindowManager.shared.mainWindow {
                window.makeKeyAndOrderFront(nil)
                window.level = .floating // Temporarily float

                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    window.level = .normal // Return to normal
                }
            } else if let window = NSApp.windows.first {
                window.makeKeyAndOrderFront(nil)
                window.level = .floating // Temporarily float

                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    window.level = .normal // Return to normal
                }
            }
        }
    }

    @objc
    private func openSettings() {
        // Settings is a sheet on the main window (ContentView listens for the
        // OpenSettings notification). In .accessory mode the window is hidden
        // and there is no app menu, so restore the full UI first, then post
        // the notification once the window is on screen - a sheet attached to
        // an orderOut'd window would be invisible.
        showMainWindow()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            NotificationCenter.default.post(name: NSNotification.Name("OpenSettings"), object: nil)
        }
    }

    @MainActor
    @objc
    private func showMiniPlayer() {
        MiniPlayerWindowManager.shared.show()
    }

    @objc
    private func quitApp() {
        NSApp.terminate(nil)
    }
}
