//
// SleepPreventer.swift
//
// Holds a `PreventUserIdleSystemSleep` power assertion while a playback
// session is live, so macOS idle sleep cannot suspend the engine or drop a
// hogged DAC mid-album. Display sleep and deliberate sleep (Apple menu,
// closing the lid) are unaffected - only idle sleep is prevented.
//

import Foundation
import IOKit.pwr_mgt

final class SleepPreventer: @unchecked Sendable {
    /// User-defaults key for the Settings toggle. Unset means enabled.
    static let enabledDefaultsKey = "preventSleepDuringPlayback"

    private let lock = NSLock()
    private var assertionID: IOPMAssertionID = 0

    /// Whether the user wants sleep prevented during playback.
    static var isEnabled: Bool {
        guard UserDefaults.standard.object(forKey: enabledDefaultsKey) != nil else { return true }
        return UserDefaults.standard.bool(forKey: enabledDefaultsKey)
    }

    /// Re-evaluates the assertion against the current session state. Only the
    /// edge transitions touch IOKit, so calling this on every player state
    /// change is cheap. Thread-safe.
    func update(sessionLive: Bool) {
        let shouldHold = sessionLive && Self.isEnabled
        lock.lock()
        if shouldHold, assertionID == 0 {
            var id: IOPMAssertionID = 0
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Geosmin playback in progress" as CFString,
                &id
            )
            if result == kIOReturnSuccess {
                assertionID = id
                Logger.info("Sleep prevention asserted (idle system sleep blocked during playback)")
            } else {
                Logger.warning("Could not create the sleep-prevention assertion (IOR \(result))")
            }
        } else if !shouldHold, assertionID != 0 {
            IOPMAssertionRelease(assertionID)
            Logger.info("Sleep prevention released")
            assertionID = 0
        }
        lock.unlock()
    }

    /// Test-only: whether an assertion is currently held.
    var isHoldingAssertion: Bool {
        lock.lock()
        defer { lock.unlock() }
        return assertionID != 0
    }
}