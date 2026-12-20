//
// DatabaseManager class extension
//
// This extension contains the queries and writes behind the opt-in online
// album cover fetch (MusicBrainz release search -> Cover Art Archive). The
// attempt state lives on the albums table (artwork_updated_at): an album is
// queried at most once, so a MusicBrainz miss never turns into a repeated
// query on every library refresh.
//

import Foundation
import GRDB

/// One album the cover fetcher should look up: enough identity for the
/// MusicBrainz query plus the row key to stamp on success or failure.
struct AlbumCoverFetchInfo {
    let albumId: Int64
    let title: String
    /// The album's primary album artist from its tracks, when recorded;
    /// the fetcher queries MusicBrainz with the album alone otherwise.
    let artist: String?
}

extension DatabaseManager {
    /// Albums with no artwork that the online fetcher has never looked at.
    /// Newest first: recent library additions are the likeliest to have a
    /// Cover Art Archive match. Albums without tracks are skipped (nothing
    /// displays their artwork); the artist subquery picks the first recorded
    /// album artist by track order.
    func getAlbumsNeedingArtwork() -> [AlbumCoverFetchInfo] {
        do {
            return try dbQueue.read { db in
                try Row.fetchAll(db, sql: """
                    SELECT a.id AS album_id, a.title AS title,
                           (SELECT t.album_artist FROM tracks t
                             WHERE t.album_id = a.id
                               AND t.album_artist IS NOT NULL AND t.album_artist != ''
                             ORDER BY t.track_number LIMIT 1) AS artist
                    FROM albums a
                    WHERE (a.artwork_data IS NULL OR a.artwork_data = '')
                      AND a.artwork_updated_at IS NULL
                      AND EXISTS (SELECT 1 FROM tracks t2 WHERE t2.album_id = a.id)
                    ORDER BY a.created_at DESC
                    """)
                    .map { row in
                        AlbumCoverFetchInfo(
                            albumId: row["album_id"],
                            title: row["title"],
                            artist: row["artist"]
                        )
                    }
            }
        } catch {
            Logger.error("Failed to fetch albums needing artwork: \(error.localizedDescription)")
            return []
        }
    }

    /// Records a successful online cover: the image, the MusicBrainz release
    /// it came from, and the attempt timestamp.
    func updateAlbumCover(albumId: Int64, artworkData: Data, musicbrainzId: String) {
        do {
            _ = try dbQueue.write { db in
                try Album
                    .filter(Album.Columns.id == albumId)
                    .updateAll(
                        db,
                        Album.Columns.artworkData.set(to: artworkData),
                        Album.Columns.musicbrainzId.set(to: musicbrainzId),
                        Album.Columns.artworkUpdatedAt.set(to: Date()),
                        Album.Columns.updatedAt.set(to: Date())
                    )
            }
        } catch {
            Logger.error("Failed to save album cover \(albumId): \(error.localizedDescription)")
        }
    }

    /// Stamps an album the fetcher considered without downloading anything
    /// (no MusicBrainz match, no Cover Art Archive image). Deliberately does
    /// not touch updated_at: a failed lookup is not a content change and must
    /// not reshuffle album lists.
    func markAlbumCoverAttempt(albumId: Int64) {
        do {
            _ = try dbQueue.write { db in
                try Album
                    .filter(Album.Columns.id == albumId)
                    .updateAll(db, Album.Columns.artworkUpdatedAt.set(to: Date()))
            }
        } catch {
            Logger.error("Failed to stamp album cover attempt \(albumId): \(error.localizedDescription)")
        }
    }
}
