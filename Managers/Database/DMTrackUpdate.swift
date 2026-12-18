//
// DatabaseManager class extension
//
// This extension contains methods for updating individual tracks based on user
// interaction events like marking as favorite, play count, last played, etc.
//

import Foundation
import GRDB

extension DatabaseManager {
    // Updates a track's favorite status
    func updateTrackFavoriteStatus(trackId: Int64, isFavorite: Bool) async throws {
        _ = try await dbQueue.write { db in
            try Track
                .filter(Track.Columns.trackId == trackId)
                .updateAll(db, Track.Columns.isFavorite.set(to: isFavorite))
        }
    }

    // Updates a track's play count and last played date
    func updatePlayingTrackMetadata(trackId: Int64, playCount: Int, lastPlayedDate: Date) async throws {
        _ = try await dbQueue.write { db in
            try Track
                .filter(Track.Columns.trackId == trackId)
                .updateAll(
                    db,
                    Track.Columns.playCount.set(to: playCount),
                    Track.Columns.lastPlayedDate.set(to: lastPlayedDate)
                )
        }
    }

    /// Batch update for track properties
    func updateTrack(_ track: Track) async throws {
        guard track.trackId != nil else {
            throw DatabaseError.invalidTrackId
        }

        try await dbQueue.write { db in
            try track.update(db)
        }
    }
    
    /// Updates a track's lyrics in extended_metadata.
    /// Writes only that column: a whole-record update from the caller's
    /// snapshot would silently revert play count, favorite, duplicate and
    /// merge-flag changes made after the snapshot was fetched - the lyrics
    /// save can happen minutes after the track was loaded.
    func updateTrackLyrics(for fullTrack: FullTrack, lyrics: String) async throws {
        guard let trackId = fullTrack.trackId else {
            throw DatabaseError.invalidTrackId
        }
        
        var metadata = fullTrack.extendedMetadata ?? ExtendedMetadata()
        metadata.lyrics = lyrics
        // Snapshot to an immutable value so the write closure does not
        // capture a mutable var, and write only this column.
        let metadataJSON = metadata.toJSON()
        
        _ = try await dbQueue.write { db in
            try FullTrack
                .filter(FullTrack.Columns.trackId == trackId)
                .updateAll(db, FullTrack.Columns.extendedMetadata.set(to: metadataJSON))
        }
    }
}
