import CSACD
import Foundation

public struct SACDTrackInfo: Sendable {
    public let trackNumber: Int
    public let title: String
    public let performer: String
    public let composer: String
    public let arranger: String
    public let duration: Double
    public let startSeconds: Double
}

public struct SACDDiscInfo: Sendable {
    public let albumTitle: String
    public let albumArtist: String
    public let publisher: String
    public let year: Int?
    public let isDST: Bool
    public let sampleRate: Int
    public let channels: Int
    public let tracks: [SACDTrackInfo]
}

public enum SACDISOProbe {
    public static func isSACDISO(_ url: URL) -> Bool {
        url.path.withCString { csacd_is_sacd_iso($0) == 1 }
    }

    public static func probe(_ url: URL) -> SACDDiscInfo? {
        // Heap-allocate `csacd_disc_info_t` (~270 KB) so we never overflow
        // Swift Concurrency cooperative worker stacks (512 KB on macOS).
        let rawPtr = UnsafeMutablePointer<csacd_disc_info_t>.allocate(capacity: 1)
        defer { rawPtr.deallocate() }
        let status = url.path.withCString { csacd_probe_iso($0, rawPtr) }
        guard status == 0, rawPtr.pointee.track_count > 0 else { return nil }

        let albumTitle = cString(fromPointer: rawPtr.pointer(to: \.album_title)!)
        let albumArtist = cString(fromPointer: rawPtr.pointer(to: \.album_artist)!)
        let publisher = cString(fromPointer: rawPtr.pointer(to: \.album_publisher)!)
        let year: Int? = rawPtr.pointee.year > 0 ? Int(rawPtr.pointee.year) : nil
        let isDST = rawPtr.pointee.is_dst != 0
        let sampleRate = Int(rawPtr.pointee.sample_rate)
        let channels = Int(rawPtr.pointee.channels)
        let count = Int(rawPtr.pointee.track_count)

        var tracks: [SACDTrackInfo] = []
        tracks.reserveCapacity(count)
        let tracksPtr = UnsafeRawPointer(rawPtr.pointer(to: \.tracks)!)
            .assumingMemoryBound(to: csacd_track_info_t.self)
        for i in 0..<count {
            let tPtr = tracksPtr.advanced(by: i)
            tracks.append(SACDTrackInfo(
                trackNumber: Int(tPtr.pointee.track_number),
                title: cString(fromPointer: tPtr.pointer(to: \.title)!),
                performer: cString(fromPointer: tPtr.pointer(to: \.performer)!),
                composer: cString(fromPointer: tPtr.pointer(to: \.composer)!),
                arranger: cString(fromPointer: tPtr.pointer(to: \.arranger)!),
                duration: tPtr.pointee.duration_seconds,
                startSeconds: tPtr.pointee.start_seconds
            ))
        }

        return SACDDiscInfo(
            albumTitle: albumTitle,
            albumArtist: albumArtist,
            publisher: publisher,
            year: year,
            isDST: isDST,
            sampleRate: sampleRate,
            channels: channels,
            tracks: tracks
        )
    }

    private static func cString<T>(fromPointer ptr: UnsafePointer<T>) -> String {
        ptr.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
    }
}

final class SACDISOSource: SampleSource {
    let signal: DirectSignal
    let duration: Double
    var position: Double { csacd_get_position(reader) }
    private(set) var readErrorCount: Int64 = 0

    private let reader: OpaquePointer
    private let fileURL: URL

    init(url: URL, trackNumber: Int) throws {
        var err = [CChar](repeating: 0, count: 256)
        guard let handle = url.path.withCString({ csacd_open_track($0, Int32(trackNumber), &err, err.count) }) else {
            let msg = String(cString: err)
            throw DirectFailure(message: msg.isEmpty ? "Couldn't open SACD ISO track \(trackNumber)" : msg)
        }
        reader = handle
        fileURL = url
        duration = csacd_get_duration(handle)
        signal = DirectSignal(
            sampleRate: 176_400, // DSD64 (2.8224 MHz) over DoP
            channels: 2,
            sourceChannels: 2,
            bitDepth: 24,
            bitPerfect: true,
            transport: "dop",
            dsdRate: 2_822_400
        )
    }

    deinit {
        csacd_close(reader)
    }

    func readPCM(_ destination: UnsafeMutablePointer<Int32>, frames: Int) -> Int { 0 }

    func readDSD(left: UnsafeMutablePointer<UInt8>, right: UnsafeMutablePointer<UInt8>, count: Int) -> Int {
        let got = Int(csacd_read_dsd(reader, left, right, Int32(count)))
        // csacd_read_dsd returns 0 at track EOF and < 0 on error (csacd.h).
        // The old code collapsed both into 0, so a read error silently ended
        // the track, indistinguishable from a clean finish. Keep the graceful
        // EOF behavior (return 0) but count the error so the player can
        // surface it, matching the seek diagnostic in Source.swift.
        if got < 0 {
            readErrorCount += 1
            fputs("SACD ISO read error (\(got)) in \(fileURL.lastPathComponent) - treating as end of track\n", stderr)
        }
        return max(got, 0)
    }

    func seek(to seconds: Double) -> Bool {
        csacd_seek(reader, seconds) == 0
    }
}
