import Foundation

/// Encodes and decodes virtual track locations inside a file path string so
/// multi-track containers (CUE sheets and SACD ISOs) store unique rows in the
/// `tracks` table while preserving `deletingLastPathComponent()` for folder views.
public struct TrackSourceLocator: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case file
        case cue(trackNumber: Int, startSeconds: Double, endSeconds: Double?, cueFilename: String?)
        case sacd(area: String, trackNumber: Int)
    }

    public let backingURL: URL
    public let kind: Kind

    public init(backingURL: URL, kind: Kind) {
        self.backingURL = backingURL
        self.kind = kind
    }

    public var isVirtual: Bool {
        switch kind {
        case .file: return false
        case .cue, .sacd: return true
        }
    }

    /// The path string persisted in `tracks.path` and wrapped in `URL(fileURLWithPath:)`.
    public var encodedPath: String {
        switch kind {
        case .file:
            return backingURL.path
        case let .cue(trackNumber, startSeconds, endSeconds, cueFilename):
            var parts = [
                "cue=\(trackNumber)",
                // Interpolation rather than String(format: "%.6f"): Swift's
                // Double interpolation is locale-independent by construction
                // and round-trips exactly, while printf-style formatting is
                // not guaranteed stable across Foundation versions/locales.
                "start=\(max(0, startSeconds))",
            ]
            if let endSeconds {
                parts.append("end=\(max(0, endSeconds))")
            }
            if let cueFilename, !cueFilename.isEmpty,
               let encoded = cueFilename.addingPercentEncoding(withAllowedCharacters: Self.sheetNameAllowedCharacters) {
                parts.append("sheet=\(encoded)")
            }
            return "\(backingURL.path)#\(parts.joined(separator: "&"))"
        case let .sacd(area, trackNumber):
            return "\(backingURL.path)#sacd=\(area)&track=\(trackNumber)"
        }
    }

    public var encodedURL: URL {
        URL(fileURLWithPath: encodedPath)
    }

    public var cueSheetURL: URL? {
        guard case let .cue(_, _, _, cueFilename) = kind,
              let cueFilename, !cueFilename.isEmpty else { return nil }
        return backingURL.deletingLastPathComponent().appendingPathComponent(cueFilename)
    }

    public static func parse(_ url: URL) -> TrackSourceLocator {
        parse(path: url.path)
    }

    public static func parse(path: String) -> TrackSourceLocator {
        guard let hashIndex = path.lastIndex(of: "#") else {
            return TrackSourceLocator(backingURL: URL(fileURLWithPath: path), kind: .file)
        }
        let basePath = String(path[..<hashIndex])
        let fragment = String(path[path.index(after: hashIndex)...])
        guard !basePath.isEmpty else {
            return TrackSourceLocator(backingURL: URL(fileURLWithPath: path), kind: .file)
        }

        if fragment.hasPrefix("cue=") {
            let params = parseQuery(fragment)
            // Double("nan")/Double("inf") parse successfully, so timestamps
            // need an explicit finiteness check: a corrupt or hand-edited
            // fragment must fall back to a plain file instead of yielding a
            // locator with unusable seek offsets.
            if let trackStr = params["cue"], let trackNum = Int(trackStr),
               let startStr = params["start"], let start = Double(startStr), start.isFinite {
                let end = params["end"].flatMap(Double.init)
                if end.map({ $0.isFinite }) ?? true {
                    let sheet = params["sheet"]?.removingPercentEncoding
                    return TrackSourceLocator(
                        backingURL: URL(fileURLWithPath: basePath),
                        kind: .cue(trackNumber: trackNum, startSeconds: start, endSeconds: end, cueFilename: sheet)
                    )
                }
            }
        } else if fragment.hasPrefix("sacd=") {
            let params = parseQuery(fragment)
            if let area = params["sacd"], !area.isEmpty,
               let trackStr = params["track"], let trackNum = Int(trackStr), trackNum >= 1 {
                return TrackSourceLocator(
                    backingURL: URL(fileURLWithPath: basePath),
                    kind: .sacd(area: area, trackNumber: trackNum)
                )
            }
        }

        return TrackSourceLocator(backingURL: URL(fileURLWithPath: path), kind: .file)
    }

    /// Allowed characters for the `sheet=` value. `urlQueryAllowed` alone
    /// would leave '&' raw, and the fragment parser splits pairs on '&', so
    /// a cue filename containing '&' (e.g. "Rock & Roll.cue") would be
    /// truncated on round-trip. Percent-encoding it keeps the value intact.
    private static let sheetNameAllowedCharacters: CharacterSet =
        CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&"))

    private static func parseQuery(_ fragment: String) -> [String: String] {
        var result: [String: String] = [:]
        for pair in fragment.split(separator: "&") {
            guard let eq = pair.firstIndex(of: "=") else { continue }
            let key = String(pair[..<eq])
            let value = String(pair[pair.index(after: eq)...])
            result[key] = value
        }
        return result
    }
}
