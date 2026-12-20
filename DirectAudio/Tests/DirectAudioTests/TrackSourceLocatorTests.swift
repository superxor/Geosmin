import XCTest

@testable import DirectAudio

/// Virtual track locations inside multi-track containers (CUE sheets, SACD
/// ISOs). The encoded path is what lands in the database, so encode/parse
/// must round-trip every field exactly - including timestamps, which the app
/// intentionally formats with locale-independent interpolation.
final class TrackSourceLocatorTests: XCTestCase {
    func testPlainFileRoundTrip() {
        let locator = TrackSourceLocator(backingURL: URL(fileURLWithPath: "/Music/album/01.flac"), kind: .file)
        XCTAssertFalse(locator.isVirtual)
        XCTAssertEqual(locator.encodedPath, "/Music/album/01.flac")

        let parsed = TrackSourceLocator.parse(URL(fileURLWithPath: locator.encodedPath))
        XCTAssertEqual(parsed.kind, .file)
        XCTAssertEqual(parsed.backingURL.path, "/Music/album/01.flac")
    }

    func testCueEncodeParseRoundTrip() {
        let backing = URL(fileURLWithPath: "/Music/album/image.flac")
        let locator = TrackSourceLocator(
            backingURL: backing,
            kind: .cue(trackNumber: 3, startSeconds: 372.8375, endSeconds: 401.2, cueFilename: "Album.cue")
        )
        XCTAssertTrue(locator.isVirtual)

        let parsed = TrackSourceLocator.parse(URL(fileURLWithPath: locator.encodedPath))
        XCTAssertEqual(parsed.backingURL.path, backing.path)
        guard case let .cue(track, start, end, sheet) = parsed.kind else {
            return XCTFail("Expected a .cue kind, got \(parsed.kind)")
        }
        XCTAssertEqual(track, 3)
        XCTAssertEqual(start, 372.8375)
        XCTAssertEqual(end, 401.2)
        XCTAssertEqual(sheet, "Album.cue")
    }

    func testCueWithoutEndOrSheet() {
        let locator = TrackSourceLocator(
            backingURL: URL(fileURLWithPath: "/Music/live.flac"),
            kind: .cue(trackNumber: 1, startSeconds: 0, endSeconds: nil, cueFilename: nil)
        )
        let parsed = TrackSourceLocator.parse(URL(fileURLWithPath: locator.encodedPath))
        guard case let .cue(track, start, end, sheet) = parsed.kind else {
            return XCTFail("Expected a .cue kind, got \(parsed.kind)")
        }
        XCTAssertEqual(track, 1)
        XCTAssertEqual(start, 0)
        XCTAssertNil(end)
        XCTAssertNil(sheet)
        XCTAssertNil(locator.cueSheetURL)
    }

    func testCueSheetURLResolvesBesideBackingFile() {
        let locator = TrackSourceLocator(
            backingURL: URL(fileURLWithPath: "/Music/Album/image.flac"),
            kind: .cue(trackNumber: 2, startSeconds: 100.5, endSeconds: nil, cueFilename: "Side Two.cue")
        )
        XCTAssertEqual(
            locator.cueSheetURL?.path,
            "/Music/Album/Side Two.cue"
        )
    }

    /// Timestamps must survive the string round-trip exactly. The encoder uses
    /// Swift's locale-independent Double interpolation precisely so a machine
    /// with a comma decimal separator cannot corrupt stored cue offsets.
    func testCueTimestampsRoundTripExactly() {
        let values: [Double] = [0, 0.001, 1.234567, 372.8375, 3599.999999, 123456.789012]
        for value in values {
            let locator = TrackSourceLocator(
                backingURL: URL(fileURLWithPath: "/m.flac"),
                kind: .cue(trackNumber: 1, startSeconds: value, endSeconds: value + 0.000001, cueFilename: nil)
            )
            let parsed = TrackSourceLocator.parse(URL(fileURLWithPath: locator.encodedPath))
            guard case let .cue(_, start, end, _) = parsed.kind else {
                return XCTFail("Expected a .cue kind for \(value)")
            }
            XCTAssertEqual(start, value, "start timestamp drifted for \(value)")
            XCTAssertEqual(end, value + 0.000001, "end timestamp drifted for \(value)")
        }
    }

    /// A cue filename containing '&' or spaces must survive percent-encoding:
    /// the fragment parser splits on '&', so an unescaped ampersand in the
    /// sheet name would truncate it.
    func testCueFilenameWithSpecialCharacters() {
        for name in ["A & B.cue", "Side 1.cue", "100% .cue", "AC/DC.cue"] {
            let locator = TrackSourceLocator(
                backingURL: URL(fileURLWithPath: "/Music/image.flac"),
                kind: .cue(trackNumber: 1, startSeconds: 0, endSeconds: nil, cueFilename: name)
            )
            let parsed = TrackSourceLocator.parse(URL(fileURLWithPath: locator.encodedPath))
            guard case let .cue(_, _, _, sheet) = parsed.kind else {
                return XCTFail("Expected a .cue kind for sheet '\(name)'")
            }
            XCTAssertEqual(sheet, name, "sheet name '\(name)' did not round-trip")
        }
    }

    func testSACDEncodeParseRoundTrip() {
        let locator = TrackSourceLocator(
            backingURL: URL(fileURLWithPath: "/Music/disc.iso"),
            kind: .sacd(area: "CDDA", trackNumber: 5)
        )
        XCTAssertTrue(locator.isVirtual)
        let parsed = TrackSourceLocator.parse(URL(fileURLWithPath: locator.encodedPath))
        XCTAssertEqual(parsed.backingURL.path, "/Music/disc.iso")
        XCTAssertEqual(parsed.kind, .sacd(area: "CDDA", trackNumber: 5))
    }

    func testMalformedFragmentsFallBackToPlainFile() {
        // Unknown fragment kind.
        XCTAssertEqual(TrackSourceLocator.parse(path: "/Music/track.flac#garbage").kind, .file)
        // Cue missing required fields.
        XCTAssertEqual(TrackSourceLocator.parse(path: "/Music/track.flac#cue=abc&start=0").kind, .file)
        XCTAssertEqual(TrackSourceLocator.parse(path: "/Music/track.flac#cue=1&start=nan").kind, .file)
        // SACD with a non-positive track number.
        XCTAssertEqual(TrackSourceLocator.parse(path: "/Music/disc.iso#sacd=CDDA&track=0").kind, .file)
        XCTAssertEqual(TrackSourceLocator.parse(path: "/Music/disc.iso#sacd=&track=1").kind, .file)
        // Empty base path.
        XCTAssertEqual(TrackSourceLocator.parse(path: "#cue=1&start=0").kind, .file)
    }

    func testEncodedPathKeepsFilePathIntact() {
        // A real file whose name contains '#' must not be mistaken for a
        // virtual locator when the fragment is not one of ours.
        let path = "/Music/Sharp # Song.flac"
        let parsed = TrackSourceLocator.parse(path: path)
        XCTAssertEqual(parsed.kind, .file)
        XCTAssertEqual(parsed.backingURL.path, path)
    }
}