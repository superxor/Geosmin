//
// PlaybackStatusBanner
//
// Shows transient playback status (DAC disconnected, device reconnected) as a
// macOS notification banner and keeps a persistent line in the player UI via
// PlaybackManager.directStatus, so device events are visible even when the
// in-app notification tray is not being watched. Device names always come
// from the live selection at call time - never hardcoded.
//

import AppKit
import UserNotifications

enum PlaybackStatusBanner {
    private static let categoryIdentifier = "GEOSMIN_PLAYBACK_STATUS"
    private static var permissionRequested = false

    /// Requests banner permission once per launch. Silently no-ops when the
    /// user declines; the persistent player status line still shows.
    static func requestPermissionIfNeeded() {
        guard !permissionRequested else { return }
        permissionRequested = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// Shows a macOS notification banner for `message`. No-ops when banner
    /// permission was denied; the persistent player status line still shows.
    static func show(message: String) {
        let center = UNUserNotificationCenter.current()
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Geosmin")
        content.body = message
        content.categoryIdentifier = categoryIdentifier
        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )
        center.add(request, withCompletionHandler: nil)
    }

    /// Shows the banner and updates the persistent player status line.
    static func announce(_ message: String) {
        show(message: message)
        DispatchQueue.main.async {
            AppCoordinator.shared?.playbackManager.directStatus = message
        }
    }

    /// Like `announce`, but the player status line auto-dismisses after
    /// `duration` seconds. Used for confirmatory messages (e.g. "reconnected")
    /// that shouldn't linger; the disconnect message stays until the user acts.
    static func announceTransient(_ message: String, duration: TimeInterval = 10) {
        show(message: message)
        DispatchQueue.main.async {
            guard let manager = AppCoordinator.shared?.playbackManager else { return }
            manager.directStatus = message
            // Only clear if this message is still the one on screen, so a newer
            // status (e.g. another disconnect) isn't wiped by a stale timer.
            DispatchQueue.main.asyncAfter(deadline: .now() + duration) {
                if manager.directStatus == message {
                    manager.directStatus = nil
                }
            }
        }
    }
}