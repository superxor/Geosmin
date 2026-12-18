//
// PlaylistManager class extension
//
// This extension contains methods for updating individual tracks based on user
// interaction events like marking as favorite, play count, last played, etc.
// The methods internally also use DatabaseManager methods to work with database.
//

import Foundation
import GRDB

extension PlaylistManager {
    func reconcileRelocatedTracks() {
        var trackIds = Set(currentQueue.compactMap(\.trackId))
        if let currentTrackId = audioPlayer?.currentTrack?.trackId {
            trackIds.insert(currentTrackId)
        }
        guard !trackIds.isEmpty else { return }

        let relocatedTracks = libraryManager?.databaseManager.getTracks(byIds: Array(trackIds)) ?? []
        let tracksById = Dictionary(uniqueKeysWithValues: relocatedTracks.compactMap { track in
            track.trackId.map { ($0, track) }
        })
        for index in currentQueue.indices {
            guard let trackId = currentQueue[index].trackId,
                  let relocatedTrack = tracksById[trackId] else { continue }
            currentQueue[index] = relocatedTrack
        }

        if let trackId = audioPlayer?.currentTrack?.trackId,
           let relocatedTrack = tracksById[trackId] {
            audioPlayer?.currentTrack = relocatedTrack
        }
    }

    func updateTrackFavoriteStatus(track: Track, isFavorite: Bool) async {
        guard let trackId = track.trackId else {
            Logger.error("Cannot update favorite - track has no database ID")
            return
        }

        let updatedTrack = track.withFavoriteStatus(isFavorite)

        do {
            if let dbManager = libraryManager?.databaseManager {
                try await dbManager.updateTrackFavoriteStatus(trackId: trackId, isFavorite: isFavorite)

                Logger.info("Updated favorite status for track: \(track.title) to \(isFavorite)")
                
                await handleTrackPropertyUpdate(updatedTrack)
                
                await MainActor.run {
                    NotificationCenter.default.post(
                        name: .trackFavoriteStatusChanged,
                        object: nil,
                        userInfo: ["track": updatedTrack]
                    )
                }
                
                // Resolve the Favorites playlist on the main thread: `playlists`
                // is @Published state main mutates (and this async function runs
                // off-main), and the detached reload must not subscript a
                // captured index that can go stale (or out of bounds) before the
                // task runs. Pass the value snapshot instead.
                let favoritesPlaylist: Playlist? = await MainActor.run {
                    playlists.first(where: { $0.name == DefaultPlaylists.favorites && $0.type == .smart })
                }
                if let favoritesPlaylist {
                    Task.detached(priority: .background) { [weak self] in
                        guard let self else { return }
                        await self.loadSmartPlaylistTracks(favoritesPlaylist)
                    }
                }
            }
        } catch {
            Logger.error("Failed to update favorite status: \(error)")
        }
    }

    /// Add or remove a track from any playlist (handles both regular and smart playlists)
    func updateTrackInPlaylist(track: Track, playlist: Playlist, add: Bool) {
        Task {
            do {
                guard libraryManager?.databaseManager != nil else { return }

                // Handle smart playlists differently
                if playlist.type == .smart {
                    // For smart playlists, we update the track property that controls membership
                    if playlist.name == DefaultPlaylists.favorites && !playlist.isUserEditable {
                        // Update favorite status
                        await updateTrackFavoriteStatus(track: track, isFavorite: add)
                    }
                    // Other smart playlists are read-only
                    return
                }

                // For regular playlists, add/remove from playlist
                if add {
                    await addTrackToRegularPlaylist(track: track, playlistID: playlist.id)
                } else {
                    await removeTrackFromRegularPlaylist(track: track, playlistID: playlist.id)
                }
            }
        }
    }

    /// Update play count for a track
    func incrementPlayCount(for track: Track) {
        Task {
            guard let trackId = track.trackId else {
                Logger.error("Cannot update play count - track has no database ID")
                return
            }
            
            guard let dbManager = libraryManager?.databaseManager else {
                Logger.error("Cannot update play count - no database manager")
                return
            }

            do {
                let lastPlayedDate = Date()

                // Atomic increment: the old read-then-write-absolute sequence
                // spanned awaits, so two concurrent increments (or a scan/sync
                // touching the row in between) lost one via a stale snapshot.
                let newPlayCount = try await dbManager.incrementTrackPlayCount(
                    trackId: trackId,
                    lastPlayedDate: lastPlayedDate
                )

                Logger.info("Incremented play count for track: \(track.title) (now: \(newPlayCount))")

                // Lets listening-history-derived views know their contents are stale.
                await MainActor.run {
                    NotificationCenter.default.post(
                        name: .trackPlayCountUpdated,
                        object: nil,
                        userInfo: ["trackId": trackId]
                    )
                }

                updateSmartPlaylistCounts()
                
                // Refresh smart playlists affected by play count/last played changes
                for playlist in playlists where playlist.type == .smart && !playlist.isUserEditable {
                    if playlist.name == DefaultPlaylists.mostPlayed ||
                       playlist.name == DefaultPlaylists.recentlyPlayed {
                        await loadSmartPlaylistTracks(playlist)
                    }
                }
            } catch {
                Logger.error("Failed to update play count: \(error)")
            }
        }
    }

    /// Handle track property updates to refresh smart playlists and other dependent data
    internal func handleTrackPropertyUpdate(_ track: Track) async {
        // Update current queue if the track is in it
        await MainActor.run {
            if let queueIndex = self.currentQueue.firstIndex(where: { $0.trackId == track.trackId }) {
                self.currentQueue[queueIndex] = track
            }
        }

        // Update current track if it's the one being updated
        if let currentTrack = audioPlayer?.currentTrack, currentTrack.trackId == track.trackId {
            await MainActor.run {
                self.audioPlayer?.currentTrack = track
            }
        }
    }
}
