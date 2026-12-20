//
// UserEQPreset
//
// Named equalizer presets the listener saves from the EQ window's custom
// settings. Built-ins are the EqualizerPreset enum; these live in
// UserDefaults as a JSON array (the EQ view's other state - the selected
// preset and the anonymous custom gains - is UserDefaults too, so no
// database migration is involved). A preset is its name and ten band
// gains; preamp stays independent, matching how builtin presets work.
//

import Foundation

struct UserEQPreset: Identifiable, Codable, Equatable {
    /// Stable identity across renames (the selection persists by id).
    var id: UUID
    var name: String
    /// Ten band gains in dB, one per EqualizerFrequency band.
    var gains: [Float]

    init(id: UUID = UUID(), name: String, gains: [Float]) {
        self.id = id
        self.name = name
        self.gains = gains
    }

    /// Gains usable for the UI: exactly ten entries, clamped to the slider
    /// range. Hand-edited or truncated storage must not crash the sliders.
    var sanitizedGains: [Float] {
        var result = gains.prefix(10).map { min(max($0, -12), 12) }
        if result.count < 10 {
            result.append(contentsOf: repeatElement(0, count: 10 - result.count))
        }
        return result
    }
}

enum UserEQPresetStore {
    static let storageKey = "userEQPresets"

    /// Presets in save order. Invalid entries (wrong band count is tolerated
    /// via sanitizedGains, but un-decodable JSON drops the whole list) never
    /// surface as errors - the EQ view degrades to "no user presets".
    static func load() -> [UserEQPreset] {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let presets = try? JSONDecoder().decode([UserEQPreset].self, from: data) else {
            return []
        }
        return presets
    }

    static func save(_ presets: [UserEQPreset]) {
        if let data = try? JSONEncoder().encode(presets) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }

    /// Case-insensitive duplicate lookup for the save/rename flow.
    static func first(withName name: String, in presets: [UserEQPreset]) -> UserEQPreset? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return presets.first { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }
    }
}
