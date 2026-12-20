//
// LoginItemManager.swift
//
// Makes the "Start at login" setting real: registers/unregisters Geosmin
// as a login item through SMAppService, the macOS 13+ replacement for the
// legacy login-item APIs. No helper app or Info.plist keys are required.
//

import Foundation
import ServiceManagement

enum LoginItemManager {
    /// UserDefaults key backing the Settings toggle. Unset means off.
    static let defaultsKey = "startAtLogin"

    /// Whether the user wants the app to start at login.
    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: defaultsKey)
    }

    /// The system's current registration state for this app.
    static var status: SMAppService.Status {
        SMAppService.mainApp.status
    }

    /// Whether Geosmin is currently registered to start at login.
    static var isRegistered: Bool {
        status == .enabled
    }

    /// Brings the system registration in line with `enabled`.
    ///
    /// Idempotent: asking for the state the system already reports is a
    /// no-op that returns nil. `.requiresApproval` means the registration
    /// exists but the user still has to approve it in System Settings, so
    /// re-registering on top of it is pointless; unregistering a pending
    /// approval is attempted so toggling off actually clears it.
    /// Returns the SMAppService error when the registration could not be
    /// changed, so the caller can surface it.
    @discardableResult
    static func setEnabled(_ enabled: Bool) -> Error? {
        let service = SMAppService.mainApp
        do {
            if enabled {
                guard service.status == .notRegistered || service.status == .notFound else {
                    // .enabled: already registered. .requiresApproval: waiting
                    // on the user in System Settings. Nothing to redo.
                    return nil
                }
                try service.register()
            } else {
                guard service.status == .enabled || service.status == .requiresApproval else {
                    return nil
                }
                try service.unregister()
            }
            return nil
        } catch {
            Logger.warning(
                "Login item \(enabled ? "registration" : "unregistration") failed (status: \(service.status)): \(error.localizedDescription)"
            )
            return error
        }
    }

    /// Reconciles the system registration with the stored preference at
    /// launch. A preference that is on but was never registered (a failed
    /// registration, a moved app bundle, a system reset) gets another
    /// attempt. A preference that is off leaves an existing registration
    /// alone - the user may have enabled it from System Settings directly.
    static func syncWithPreferencesAtLaunch() {
        guard isEnabled, !isRegistered else { return }
        _ = setEnabled(true)
    }
}
