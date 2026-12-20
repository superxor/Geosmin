//
// AlbumCoverFetcher
//
// Fetches missing album covers from MusicBrainz (release search) and the
// Cover Art Archive (front cover, 500 px). Opt-in via Settings ->
// Integrations: the query sends the album's title and album artist to
// MusicBrainz, so it is off by default and rate-limited to their requested
// 1 request/second. One attempt per album, ever - a miss is stamped on the
// album (artwork_updated_at) so library refreshes never re-query it; a
// transient failure (offline, server error) leaves the album unstamped for
// a later run. Mirrors ArtistBioManager's breaker/flush discipline.
//

import Foundation

class AlbumCoverFetcher {
    // MARK: - Singleton

    static let shared = AlbumCoverFetcher()

    static let enabledKey = "albumCoverFetchEnabled"

    // MARK: - Constants

    private enum MusicBrainz {
        static let searchURL = "https://musicbrainz.org/ws/2/release/"
        // MusicBrainz asks clients for at most 1 request/second; 1.1 leaves margin.
        static let rateLimitDelay: TimeInterval = 1.1
    }

    private enum CoverArtArchive {
        static let releaseURL = "https://coverartarchive.org/release/"
    }

    /// A long run yielding neither cover nor match means "offline", not "no
    /// data exists" - same breaker as the artist image fetch.
    private static let maxConsecutiveFailures = 10
    private static let uiUpdateInterval: TimeInterval = 2

    private var fetchTask: Task<Void, Never>?

    private var isFetchEnabled: Bool {
        UserDefaults.standard.bool(forKey: Self.enabledKey)
    }

    // MARK: - Public Methods

    func fetchMissingAlbumCovers(using libraryManager: LibraryManager) {
        fetchTask?.cancel()

        let databaseManager = libraryManager.databaseManager

        fetchTask = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            guard self.isFetchEnabled else {
                Logger.info("Album cover fetching is disabled")
                return
            }

            let albums = databaseManager.getAlbumsNeedingArtwork()
            guard !albums.isEmpty else {
                Logger.info("No albums need cover fetching")
                return
            }

            Logger.info("Starting cover fetch for \(albums.count) albums")

            var pendingUpdates: [(albumId: Int64, name: String, artworkData: Data)] = []
            var lastUIUpdate = Date.distantPast
            var consecutiveFailures = 0
            var stoppedEarly = false

            // Labeled: the breaker's break must exit THIS loop, not just the
            // switch case (a plain break inside the switch would keep the
            // loop querying every remaining album after the breaker trips).
            coverLoop: for album in albums {
                guard !Task.isCancelled, self.isFetchEnabled else {
                    Logger.info("Cover fetch stopped")
                    stoppedEarly = true
                    break
                }

                // Placeholder titles never match anything meaningful on
                // MusicBrainz; skip without stamping so a retag can still fetch.
                let title = album.title.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !title.isEmpty,
                      title.caseInsensitiveCompare("Unknown Album") != .orderedSame else {
                    continue
                }

                try? await Task.sleep(nanoseconds: UInt64(Self.MusicBrainz.rateLimitDelay * 1_000_000_000))
                guard !Task.isCancelled else {
                    stoppedEarly = true
                    break coverLoop
                }

                switch await Self.fetchCover(title: title, artist: album.artist) {
                case let .success(data, releaseId):
                    consecutiveFailures = 0
                    // A downloaded cover that fails local compression is not a
                    // miss: leave the album unstamped so a later run retries
                    // instead of skipping it for good.
                    guard let compressed = ImageUtils.compressImage(from: data, source: "AlbumCoverFetcher/musicbrainz") else {
                        continue
                    }
                    databaseManager.updateAlbumCover(
                        albumId: album.albumId,
                        artworkData: compressed,
                        musicbrainzId: releaseId
                    )
                    pendingUpdates.append((albumId: album.albumId, name: title, artworkData: compressed))
                case .miss:
                    // Authoritative "no cover exists": stamp so this album is
                    // never re-queried; the breaker stays untouched.
                    databaseManager.markAlbumCoverAttempt(albumId: album.albumId)
                case .transientFailure:
                    // Network or server problem: no stamp (retry later), but
                    // stop a doomed run instead of timing out on every album.
                    consecutiveFailures += 1
                    if consecutiveFailures >= Self.maxConsecutiveFailures {
                        Logger.warning("Stopping cover fetch after \(Self.maxConsecutiveFailures) consecutive failures (likely offline)")
                        stoppedEarly = true
                        break coverLoop
                    }
                }

                // Flush pending UI updates every 2 seconds
                if !pendingUpdates.isEmpty && Date().timeIntervalSince(lastUIUpdate) >= Self.uiUpdateInterval {
                    await self.flushUIUpdates(pendingUpdates, using: libraryManager)
                    pendingUpdates.removeAll()
                    lastUIUpdate = Date()
                }
            }

            // Successes are DB-backed whatever the loop's exit: refresh the
            // cached entities for the ones fetched since the last flush.
            if !pendingUpdates.isEmpty {
                await self.flushUIUpdates(pendingUpdates, using: libraryManager)
            }

            Logger.info(stoppedEarly ? "Cover fetch stopped early" : "Finished cover fetch")
        }
    }

    // MARK: - Private: Fetch

    private enum CoverOutcome {
        case success(data: Data, musicbrainzId: String)
        /// MusicBrainz/CAO answered authoritatively: no cover exists.
        case miss
        /// Network or server problem: worth retrying later.
        case transientFailure
    }

    /// MusicBrainz release search, then the archive's front cover. The
    /// distinction between .miss (an HTTP answer that says "nothing") and
    /// .transientFailure (no trustworthy answer) is what makes stamping safe.
    private static func fetchCover(title: String, artist: String?) async -> CoverOutcome {
        var components = URLComponents(string: MusicBrainz.searchURL)
        components?.queryItems = [
            URLQueryItem(name: "query", value: Self.releaseQuery(title: title, artist: artist)),
            URLQueryItem(name: "fmt", value: "json"),
            URLQueryItem(name: "limit", value: "1"),
        ]
        guard let url = components?.url else { return .transientFailure }

        var request = URLRequest(url: url)
        request.setValue(AppInfo.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let searchData: Data
        do {
            let (data, response) = try await AppInfo.urlSession.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return .transientFailure
            }
            searchData = data
        } catch {
            return .transientFailure
        }

        guard
            let json = try? JSONSerialization.jsonObject(with: searchData) as? [String: Any],
            let releases = json["releases"] as? [[String: Any]],
            let releaseId = releases.first?["id"] as? String,
            !releaseId.isEmpty
        else {
            return .miss
        }

        guard let coverURL = URL(string: "\(CoverArtArchive.releaseURL)\(releaseId)/front-500") else {
            // A malformed id from a 200 response is not retryable.
            return .miss
        }
        var coverRequest = URLRequest(url: coverURL)
        coverRequest.setValue(AppInfo.userAgent, forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await AppInfo.urlSession.data(for: coverRequest)
            guard let http = response as? HTTPURLResponse else { return .transientFailure }
            // 404 = this release has no front cover on the archive: the
            // authoritative miss; anything else 4xx/5xx is worth a retry.
            guard http.statusCode == 200 else {
                return http.statusCode == 404 ? .miss : .transientFailure
            }
            guard isImage(data) else { return .miss }
            return .success(data: data, musicbrainzId: releaseId)
        } catch {
            return .transientFailure
        }
    }

    /// Lucene release query, mirroring the iOS album-art path: quoted terms,
    /// embedded quotes stripped, artist included when recorded.
    private static func releaseQuery(title: String, artist: String?) -> String {
        let cleanTitle = title.replacingOccurrences(of: "\"", with: "")
        guard let artistName = artist?.trimmingCharacters(in: .whitespacesAndNewlines),
              !artistName.isEmpty else {
            return "release:\"\(cleanTitle)\""
        }
        let cleanArtist = artistName.replacingOccurrences(of: "\"", with: "")
        return "release:\"\(cleanTitle)\" AND artist:\"\(cleanArtist)\""
    }

    private static func isImage(_ data: Data) -> Bool {
        data.starts(with: [0xFF, 0xD8, 0xFF]) || data.starts(with: [0x89, 0x50, 0x4E, 0x47])
    }

    private func flushUIUpdates(
        _ updates: [(albumId: Int64, name: String, artworkData: Data)],
        using libraryManager: LibraryManager
    ) async {
        await MainActor.run {
            for update in updates {
                libraryManager.updateAlbumEntityArtwork(albumId: update.albumId, artworkData: update.artworkData)
            }
        }
    }
}
