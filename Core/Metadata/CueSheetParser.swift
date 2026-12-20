import DirectAudio
import Foundation

/// Parsed representation of a single track inside a `.cue` sheet.
struct ParsedCueTrack: Sendable {
    let trackNumber: Int
    let title: String?
    let performer: String?
    let songwriter: String?
    let isrc: String?
    let fileReference: String
    let index00Seconds: Double?
    let index01Seconds: Double
}

/// Parsed representation of a `.cue` sheet (supports single-file and multi-file sheets).
struct ParsedCueSheet: Sendable {
    let cueURL: URL
    let title: String?
    let performer: String?
    let songwriter: String?
    let genre: String?
    let date: String?
    let comment: String?
    let label: String?
    let catalog: String?
    let discNumber: Int?
    let totalDiscs: Int?
    let tracks: [ParsedCueTrack]
}

/// Resolved virtual track emitted by a `.cue` sheet for library scanning.
struct ResolvedCueTrack: Sendable {
    let virtualURL: URL
    let backingURL: URL
    let track: ParsedCueTrack
    let startSeconds: Double
    let endSeconds: Double?
    let duration: Double
    let totalTracks: Int
}

enum CueSheetParser {
    /// Parse a `.cue` file from disk, supporting UTF-8 (with optional BOM), Windows-1252, and ISO-8859-1.
    static func parse(url cueURL: URL) -> ParsedCueSheet? {
        guard let data = try? Data(contentsOf: cueURL), !data.isEmpty else { return nil }
        guard let text = decodeText(data) else { return nil }
        return parse(text: text, cueURL: cueURL)
    }

    /// Resolve a `.cue` file into virtual track URLs and the set of referenced backing image paths.
    /// Returns `nil` if the CUE has no audio tracks or none of its referenced files exist on disk.
    static func resolveTracks(for cueURL: URL) -> (tracks: [ResolvedCueTrack], backingFilePaths: Set<String>)? {
        guard let sheet = parse(url: cueURL), !sheet.tracks.isEmpty else { return nil }

        let directory = cueURL.deletingLastPathComponent()
        let directoryEntries = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )) ?? []

        // Group tracks by consecutive FILE block while preserving track order.
        var groups: [(fileRef: String, backingURL: URL, tracks: [ParsedCueTrack])] = []
        var backingURLCache: [String: URL] = [:]
        var backingFilePaths: Set<String> = []

        for track in sheet.tracks {
            let resolvedURL: URL?
            if let cached = backingURLCache[track.fileReference] {
                resolvedURL = cached
            } else if let found = resolveBackingFile(
                reference: track.fileReference,
                in: directory,
                directoryEntries: directoryEntries
            ) {
                backingURLCache[track.fileReference] = found
                resolvedURL = found
            } else {
                resolvedURL = nil
            }

            guard let backingURL = resolvedURL else {
                Logger.warning("CUE sheet '\(cueURL.lastPathComponent)' references missing file '\(track.fileReference)'")
                return nil
            }

            backingFilePaths.insert(backingURL.path)
            if let last = groups.last, last.backingURL.path == backingURL.path {
                groups[groups.count - 1].tracks.append(track)
            } else {
                groups.append((fileRef: track.fileReference, backingURL: backingURL, tracks: [track]))
            }
        }

        // Probe each distinct backing file once to know its true duration.
        var fileDurations: [String: Double] = [:]
        for path in backingFilePaths {
            if let probe = DirectAudioProbe.probe(URL(fileURLWithPath: path)) {
                fileDurations[path] = probe.duration
            }
        }

        let totalTracks = sheet.tracks.count
        var resolved: [ResolvedCueTrack] = []
        resolved.reserveCapacity(totalTracks)

        for group in groups {
            let fileDuration = fileDurations[group.backingURL.path] ?? 0
            for idx in group.tracks.indices {
                let current = group.tracks[idx]
                let start = max(0, current.index01Seconds)
                let end: Double?
                let duration: Double

                if idx + 1 < group.tracks.count {
                    let nextTrack = group.tracks[idx + 1]
                    let nextStart = max(start, nextTrack.index01Seconds)
                    end = nextStart
                    duration = max(0, nextStart - start)
                } else {
                    end = nil
                    duration = fileDuration > start ? (fileDuration - start) : 0
                }

                let virtualURL = TrackSourceLocator(
                    backingURL: group.backingURL,
                    kind: .cue(
                        trackNumber: current.trackNumber,
                        startSeconds: start,
                        endSeconds: end,
                        cueFilename: cueURL.lastPathComponent
                    )
                ).encodedURL
                resolved.append(ResolvedCueTrack(
                    virtualURL: virtualURL,
                    backingURL: group.backingURL,
                    track: current,
                    startSeconds: start,
                    endSeconds: end,
                    duration: duration,
                    totalTracks: totalTracks
                ))
            }
        }

        guard !resolved.isEmpty else { return nil }
        return (tracks: resolved, backingFilePaths: backingFilePaths)
    }

    /// Build `TrackMetadata` for a virtual CUE track URL.
    static func extractMetadata(
        for virtualURL: URL,
        backingURL: URL,
        trackNumber: Int,
        startSeconds: Double,
        endSeconds: Double?,
        cueSheetFilename: String?,
        externalArtwork: Data?,
        artworkCache: ArtworkCompressionCache?
    ) async -> TrackMetadata {
        var metadata = TrackMetadata(url: virtualURL)

        let cueURL = cueSheetFilename.map {
            backingURL.deletingLastPathComponent().appendingPathComponent($0)
        }
        let sheet = cueURL.flatMap { parse(url: $0) }
        let cueTrack = sheet?.tracks.first { $0.trackNumber == trackNumber }

        // Audio properties from DirectAudioProbe (supports WavPack 32/384 DXD, FLAC, WAV, AIFF, ALAC, DSD)
        let probe = DirectAudioProbe.probe(backingURL)
        if let probe {
            metadata.sampleRate = probe.sampleRate
            metadata.bitDepth = probe.bitDepth
            metadata.channels = probe.channels
            metadata.codec = probe.codec
            metadata.lossless = probe.lossless
            if let endSeconds {
                metadata.duration = max(0, endSeconds - startSeconds)
            } else {
                metadata.duration = max(0, probe.duration - startSeconds)
            }
            if probe.duration > 0,
               let fileSize = (try? FileManager.default.attributesOfItem(atPath: backingURL.path)[.size] as? NSNumber)?.doubleValue {
                metadata.bitrate = Int(((fileSize * 8.0) / probe.duration / 1000.0).rounded())
            }
        } else if let endSeconds {
            metadata.duration = max(0, endSeconds - startSeconds)
        }

        // Metadata fields from CUE sheet
        let trackTitle = cueTrack?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        metadata.title = (trackTitle?.isEmpty == false)
            ? trackTitle
            : String(format: "Track %02d", trackNumber)

        let trackPerformer = cueTrack?.performer?.trimmingCharacters(in: .whitespacesAndNewlines)
        let discPerformer = sheet?.performer?.trimmingCharacters(in: .whitespacesAndNewlines)
        metadata.artist = (trackPerformer?.isEmpty == false)
            ? trackPerformer
            : ((discPerformer?.isEmpty == false) ? discPerformer : nil)
        metadata.albumArtist = (discPerformer?.isEmpty == false) ? discPerformer : metadata.artist

        let discTitle = sheet?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        metadata.album = (discTitle?.isEmpty == false)
            ? discTitle
            : backingURL.deletingPathExtension().lastPathComponent

        let songwriter = cueTrack?.songwriter ?? sheet?.songwriter
        if let songwriter, !songwriter.isEmpty {
            metadata.composer = songwriter
        }

        if let genre = sheet?.genre, !genre.isEmpty {
            metadata.genre = genre
        }

        if let date = sheet?.date, !date.isEmpty {
            metadata.releaseDate = date
            metadata.year = MetadataMapping.year(fromDateString: date)
        }

        metadata.trackNumber = trackNumber
        if let total = sheet?.tracks.count, total > 0 {
            metadata.totalTracks = total
        }
        metadata.discNumber = sheet?.discNumber
        metadata.totalDiscs = sheet?.totalDiscs

        metadata.extended.isrc = cueTrack?.isrc
        metadata.extended.label = sheet?.label
        metadata.extended.comment = sheet?.comment
        metadata.extended.catalogNumber = sheet?.catalog

        if let externalArtwork {
            metadata.artworkData = externalArtwork
            metadata.didInspectArtwork = true
        } else {
            // Fall back to embedded artwork in the backing file if present.
            let backingMeta = await MetadataEngine.extractPlainFileMetadata(
                from: backingURL,
                externalArtwork: nil,
                artworkCache: artworkCache
            )
            metadata.artworkData = backingMeta.artworkData
            metadata.didInspectArtwork = true
        }

        return metadata
    }

    // MARK: - Private Parsing Helpers

    private static func decodeText(_ data: Data) -> String? {
        if var utf8 = String(data: data, encoding: .utf8) {
            if utf8.hasPrefix("\u{FEFF}") {
                utf8.removeFirst()
            }
            return utf8
        }
        if let cp1252 = String(data: data, encoding: .windowsCP1252) {
            return cp1252
        }
        return String(data: data, encoding: .isoLatin1)
    }

    // The CUE grammar is one linear state machine: a single switch over the
    // sheet keywords (TITLE/PERFORMER/FILE/TRACK/INDEX/REM/...) with
    // per-state validation. Splitting it would fragment the parser state;
    // the complexity is breadth, not depth.
    // swiftlint:disable:next cyclomatic_complexity
    private static func parse(text: String, cueURL: URL) -> ParsedCueSheet? {
        var discTitle: String?
        var discPerformer: String?
        var discSongwriter: String?
        var discGenre: String?
        var discDate: String?
        var discComment: String?
        var discLabel: String?
        var discCatalog: String?
        var discNumber: Int?
        var totalDiscs: Int?

        var currentFile: String?
        var inTrack = false
        var isAudioTrack = false
        var currentTrackNumber = 0
        var currentTitle: String?
        var currentPerformer: String?
        var currentSongwriter: String?
        var currentISRC: String?
        var currentIndex00: Double?
        var currentIndex01: Double?

        var tracks: [ParsedCueTrack] = []

        func flushTrack() {
            guard inTrack, isAudioTrack, let file = currentFile, let idx01 = currentIndex01 else {
                return
            }
            tracks.append(ParsedCueTrack(
                trackNumber: currentTrackNumber,
                title: currentTitle,
                performer: currentPerformer,
                songwriter: currentSongwriter,
                isrc: currentISRC,
                fileReference: file,
                index00Seconds: currentIndex00,
                index01Seconds: idx01
            ))
        }

        let lines = text.components(separatedBy: .newlines)
        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }

            let (keyword, rest) = splitFirstToken(line)
            switch keyword.uppercased() {
            case "REM":
                let (remKey, remValRaw) = splitFirstToken(rest)
                let remVal = unquote(remValRaw)
                guard !remVal.isEmpty else { continue }
                switch remKey.uppercased() {
                case "GENRE":
                    if !inTrack { discGenre = remVal }
                case "DATE":
                    if !inTrack { discDate = remVal }
                case "COMMENT":
                    if !inTrack { discComment = remVal }
                case "LABEL":
                    if !inTrack { discLabel = remVal }
                case "DISCNUMBER":
                    if !inTrack { discNumber = Int(remVal) }
                case "TOTALDISCS":
                    if !inTrack { totalDiscs = Int(remVal) }
                default:
                    break
                }

            case "CATALOG":
                let val = unquote(rest)
                if !inTrack, !val.isEmpty { discCatalog = val }

            case "FILE":
                flushTrack()
                inTrack = false
                isAudioTrack = false
                if let fileName = extractFileReference(from: rest) {
                    currentFile = fileName
                }

            case "TRACK":
                flushTrack()
                let (numStr, modeStr) = splitFirstToken(rest)
                if let num = Int(numStr), num > 0 {
                    inTrack = true
                    isAudioTrack = modeStr.uppercased().hasPrefix("AUDIO")
                    currentTrackNumber = num
                    currentTitle = nil
                    currentPerformer = nil
                    currentSongwriter = nil
                    currentISRC = nil
                    currentIndex00 = nil
                    currentIndex01 = nil
                } else {
                    inTrack = false
                    isAudioTrack = false
                }

            case "TITLE":
                let val = unquote(rest)
                if inTrack {
                    currentTitle = val
                } else {
                    discTitle = val
                }

            case "PERFORMER":
                let val = unquote(rest)
                if inTrack {
                    currentPerformer = val
                } else {
                    discPerformer = val
                }

            case "SONGWRITER":
                let val = unquote(rest)
                if inTrack {
                    currentSongwriter = val
                } else {
                    discSongwriter = val
                }

            case "ISRC":
                let val = unquote(rest)
                if inTrack, !val.isEmpty {
                    currentISRC = val
                }

            case "INDEX":
                guard inTrack, isAudioTrack else { continue }
                let (idxStr, timeStr) = splitFirstToken(rest)
                guard let seconds = parseCueTime(timeStr) else { continue }
                if idxStr == "01" || idxStr == "1" {
                    currentIndex01 = seconds
                } else if idxStr == "00" || idxStr == "0" {
                    currentIndex00 = seconds
                }

            default:
                break
            }
        }
        flushTrack()

        guard !tracks.isEmpty else { return nil }
        return ParsedCueSheet(
            cueURL: cueURL,
            title: discTitle,
            performer: discPerformer,
            songwriter: discSongwriter,
            genre: discGenre,
            date: discDate,
            comment: discComment,
            label: discLabel,
            catalog: discCatalog,
            discNumber: discNumber,
            totalDiscs: totalDiscs,
            tracks: tracks
        )
    }

    private static func splitFirstToken(_ s: String) -> (String, String) {
        let trimmed = s.trimmingCharacters(in: .whitespaces)
        guard let spaceIdx = trimmed.firstIndex(where: { $0 == " " || $0 == "\t" }) else {
            return (trimmed, "")
        }
        let first = String(trimmed[..<spaceIdx])
        let rest = String(trimmed[spaceIdx...]).trimmingCharacters(in: .whitespaces)
        return (first, rest)
    }

    private static func unquote(_ s: String) -> String {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count >= 2, trimmed.hasPrefix("\""), trimmed.hasSuffix("\"") {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }

    private static func extractFileReference(from rest: String) -> String? {
        let trimmed = rest.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("\"") {
            let afterOpen = trimmed.index(after: trimmed.startIndex)
            if let closeIdx = trimmed[afterOpen...].lastIndex(of: "\"") {
                return String(trimmed[afterOpen..<closeIdx])
            }
        }
        // Unquoted: strip trailing file type token (WAVE, BINARY, MP3, AIFF, MOTOROLA)
        let parts = trimmed.split(separator: " ")
        guard !parts.isEmpty else { return nil }
        if parts.count >= 2 {
            return parts.dropLast().joined(separator: " ")
        }
        return String(parts[0])
    }

    private static func parseCueTime(_ token: String) -> Double? {
        let clean = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = clean.split(separator: ":")
        guard parts.count == 3,
              let minutes = Int(parts[0]),
              let seconds = Int(parts[1]),
              let frames = Int(parts[2]),
              minutes >= 0, seconds >= 0, seconds < 60, frames >= 0, frames < 75 else {
            return nil
        }
        return Double(minutes * 60 + seconds) + Double(frames) / 75.0
    }

    private static func resolveBackingFile(
        reference: String,
        in directory: URL,
        directoryEntries: [URL]
    ) -> URL? {
        let fileManager = FileManager.default
        // Normalize Windows backslashes in CUE paths
        let normalizedRef = reference.replacingOccurrences(of: "\\", with: "/")
        let baseName = (normalizedRef as NSString).lastPathComponent

        let directCandidate = directory.appendingPathComponent(baseName)
        if fileManager.isReadableFile(atPath: directCandidate.path) {
            return directCandidate
        }

        // Case-insensitive exact filename match
        let lowerTarget = baseName.lowercased()
        if let exact = directoryEntries.first(where: { $0.lastPathComponent.lowercased() == lowerTarget }),
           fileManager.isReadableFile(atPath: exact.path) {
            return exact
        }

        // Common CUE pattern: sheet says "Album.wav" while actual file is "Album.flac" or "Album.wv"
        let targetStem = (baseName as NSString).deletingPathExtension.lowercased()
        let allowedExts = Set(AudioFormat.supportedExtensions + ["wv", "flac", "wav", "aiff", "aif", "ape", "m4a", "dsf", "dff"])
        if let byStem = directoryEntries.first(where: {
            $0.deletingPathExtension().lastPathComponent.lowercased() == targetStem
                && allowedExts.contains($0.pathExtension.lowercased())
        }), fileManager.isReadableFile(atPath: byStem.path) {
            return byStem
        }

        return nil
    }
}
