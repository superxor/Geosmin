//
// ABALoopController
//
// Pure state machine for the A-B repeat ("loop region") feature. Holds the two
// loop points and the phase they imply, with no dependency on the playback
// engine, so the transition and validation rules can be unit-tested in
// isolation. PlaybackManager owns an instance, mirrors its state into
// @Published properties for the UI, and drives the wrap timer and the engine
// seek. See docs/AB-REPEAT-SPEC.md.
//

import Foundation

/// Where the A-B loop currently is in its lifecycle.
enum ABALoopPhase: Int {
    /// No loop. Neither point set, or explicitly cleared.
    case off
    /// Point A set, waiting for point B.
    case aSet
    /// Both points set; the region loops while playback is active.
    case active
}

struct ABALoopController {
    /// A loop shorter than this is treated as a mis-set and refused, rather
    /// than looping so fast it sounds like a stuck note.
    static let minimumSpan: TimeInterval = 0.25
    /// Point B is clamped this far before the track end so the wrap always
    /// fires before natural end-of-track auto-advance can steal the moment.
    static let endSafetyMargin: TimeInterval = 0.05

    private(set) var phase: ABALoopPhase = .off
    private(set) var start: Double?
    private(set) var end: Double?

    var isActive: Bool { phase == .active && start != nil && end != nil }

    /// Sets (or replaces) point A at `position`. Any previous B is discarded,
    /// returning the loop to the "waiting for B" phase.
    mutating func setA(at position: Double) {
        start = max(0, position)
        end = nil
        phase = .aSet
    }

    /// Sets point B at `position`, activating the loop. B is clamped to just
    /// before the track end when a duration is known. Returns a human-readable
    /// reason when the point is refused (A unset, or B not meaningfully after
    /// A); returns nil on success.
    mutating func setB(at position: Double, duration: Double) -> String? {
        guard let a = start else {
            return String(localized: "Set point A first.")
        }
        var b = max(0, position)
        if duration > 0 {
            b = min(b, duration - Self.endSafetyMargin)
        }
        guard b > a + Self.minimumSpan else {
            return String(localized: "Point B must come after point A.")
        }
        end = b
        phase = .active
        return nil
    }

    /// Returns to the off phase, discarding both points.
    mutating func clear() {
        phase = .off
        start = nil
        end = nil
    }
}
