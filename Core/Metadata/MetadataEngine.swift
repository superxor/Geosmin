import DirectAudio
import Foundation

// MARK: - Track Metadata

struct TrackMetadata {
    let url: URL
    var title: String?
    var artist: String?
    var album: String?
    var composer: String?
    var genre: String?
    var year: String?
    var duration: Double = 0
    var artworkData: Data?
    var didInspectArtwork = false
    var canReplaceAlbumArtwork = false
    var albumArtist: String?
    var trackNumber: Int?
    var totalTracks: Int?
    var discNumber: Int?
    var totalDiscs: Int?
    var rating: Int?
    var compilation: Bool = false
    var releaseDate: String?
    var originalReleaseDate: String?
    var bpm: Int?
    var mediaType: String?
    var bitrate: Int?
    var sampleRate: Int?
    var channels: Int?
    var codec: String?
    var bitDepth: Int?
    var lossless: Bool?

    var sortTitle: String?
    var sortArtist: String?
    var sortAlbum: String?
    var sortAlbumArtist: String?

    var extended: ExtendedMetadata

    init(url: URL) {
        self.url = url
        self.extended = ExtendedMetadata()
    }
}

// MARK: - Artwork Compression Cache

/// Thread-safe cache for compressed artwork data within a processing chunk.
/// Avoids re-compressing identical album artwork across tracks in the same batch.
/// Keyed by full bytes, not `hashValue` (`Data` hashes only a prefix, so covers can collide).
actor ArtworkCompressionCache {
    private var cache: [Data: Data] = [:]

    func get(for data: Data) -> Data? {
        cache[data]
    }

    func store(original: Data, compressed: Data) {
        cache[original] = compressed
    }
}

// MARK: - Metadata Reader

/// Backend-agnostic contract for reading a file's tags, audio properties, and
/// artwork into a `TrackMetadata`. Concrete readers live in their own files and
/// hold only engine-specific code.
protocol MetadataReader {
    func extractMetadata(
        from url: URL,
        externalArtwork: Data?,
        artworkCache: ArtworkCompressionCache?
    ) async -> TrackMetadata
}

// MARK: - Metadata Engine

enum MetadataEngine {
    /// Extract metadata from an audio file using the selected backend's reader.
    /// - Parameters:
    ///   - url: The URL of the audio file
    ///   - externalArtwork: Optional external artwork to use if file has none
    ///   - artworkCache: Optional shared cache to avoid re-compressing identical artwork
    /// - Returns: TrackMetadata containing all extracted information
    static func extractMetadata(
        from url: URL,
        externalArtwork: Data? = nil,
        artworkCache: ArtworkCompressionCache? = nil
    ) async -> TrackMetadata {
        let locator = TrackSourceLocator.parse(url)
        switch locator.kind {
        case .cue(let trackNumber, let startSeconds, let endSeconds, let cueFilename):
            return await CueSheetParser.extractMetadata(
                for: url,
                backingURL: locator.backingURL,
                trackNumber: trackNumber,
                startSeconds: startSeconds,
                endSeconds: endSeconds,
                cueSheetFilename: cueFilename,
                externalArtwork: externalArtwork,
                artworkCache: artworkCache
            )
        case .sacd(_, let trackNumber):
            return extractSACDMetadata(
                for: url,
                backingURL: locator.backingURL,
                trackNumber: trackNumber,
                externalArtwork: externalArtwork
            )
        case .file:
            return await extractPlainFileMetadata(
                from: locator.backingURL,
                externalArtwork: externalArtwork,
                artworkCache: artworkCache
            )
        }
    }

    static func extractPlainFileMetadata(
        from url: URL,
        externalArtwork: Data? = nil,
        artworkCache: ArtworkCompressionCache? = nil
    ) async -> TrackMetadata {
        var metadata = await reader().extractMetadata(
            from: url,
            externalArtwork: externalArtwork,
            artworkCache: artworkCache
        )
        // If Crescendo could not read audio properties for a WavPack or APE file (e.g. 384 kHz DXD),
        // fill them in from DirectAudio's probe.
        let ext = url.pathExtension.lowercased()
        if (ext == "wv" || ext == "ape"),
           metadata.duration <= 0 || metadata.sampleRate == nil {
            if let probe = DirectAudioProbe.probe(url) {
                if metadata.duration <= 0 { metadata.duration = probe.duration }
                if metadata.sampleRate == nil { metadata.sampleRate = probe.sampleRate }
                if metadata.bitDepth == nil { metadata.bitDepth = probe.bitDepth }
                if metadata.channels == nil { metadata.channels = probe.channels }
                if metadata.codec == nil { metadata.codec = probe.codec }
                if metadata.lossless == nil { metadata.lossless = probe.lossless }
            }
        }
        return metadata
    }

    private static func extractSACDMetadata(
        for virtualURL: URL,
        backingURL: URL,
        trackNumber: Int,
        externalArtwork: Data?
    ) -> TrackMetadata {
        var metadata = TrackMetadata(url: virtualURL)
        metadata.codec = "dsd"
        metadata.lossless = true
        metadata.bitDepth = 1
        metadata.channels = 2
        metadata.sampleRate = 2_822_400
        metadata.bitrate = 5645 // DSD64 stereo: 2.8224 MHz * 2 ch = 5644.8 kbps
        metadata.trackNumber = trackNumber

        if let disc = SACDISOProbe.probe(backingURL) {
            metadata.sampleRate = disc.sampleRate
            metadata.channels = disc.channels
            metadata.totalTracks = disc.tracks.count
            if let year = disc.year {
                metadata.year = String(year)
                metadata.releaseDate = String(year)
            }
            let albumTitle = disc.albumTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            metadata.album = albumTitle.isEmpty
                ? backingURL.deletingPathExtension().lastPathComponent
                : albumTitle
            let albumArtist = disc.albumArtist.trimmingCharacters(in: .whitespacesAndNewlines)
            if !albumArtist.isEmpty {
                metadata.albumArtist = albumArtist
            }
            let publisher = disc.publisher.trimmingCharacters(in: .whitespacesAndNewlines)
            if !publisher.isEmpty {
                metadata.extended.publisher = publisher
            }

            if let track = disc.tracks.first(where: { $0.trackNumber == trackNumber }) {
                let title = track.title.trimmingCharacters(in: .whitespacesAndNewlines)
                metadata.title = title.isEmpty ? String(format: "Track %02d", trackNumber) : title
                let performer = track.performer.trimmingCharacters(in: .whitespacesAndNewlines)
                metadata.artist = performer.isEmpty ? (albumArtist.isEmpty ? nil : albumArtist) : performer
                let composer = track.composer.trimmingCharacters(in: .whitespacesAndNewlines)
                if !composer.isEmpty {
                    metadata.composer = composer
                }
                metadata.duration = track.duration
            } else {
                metadata.title = String(format: "Track %02d", trackNumber)
                metadata.artist = albumArtist.isEmpty ? nil : albumArtist
            }
        } else {
            metadata.title = String(format: "Track %02d", trackNumber)
            metadata.album = backingURL.deletingPathExtension().lastPathComponent
        }

        if let externalArtwork {
            metadata.artworkData = externalArtwork
        }
        metadata.didInspectArtwork = true
        return metadata
    }

    /// Every format the active backend can decode, with the extension and the
    /// engine's name for it. `AudioFormat` builds both the scanner's import filter
    /// and the user-facing format list from this, so neither can drift from what
    /// actually plays.
    static var supportedFormats: [SupportedAudioFormat] {
        CrescendoMetadataReader.supportedFormats
    }

    /// Builds the reader for the active backend.
    private static func reader() -> MetadataReader {
        CrescendoMetadataReader()
    }
}
