//
// DMStatistics
//
// Library analytics for the Statistics settings tab. Every figure is a plain
// SQL aggregation over the tracks table - no new schema, no writes. The
// duplicate filter is applied the same way as every other track query, so the
// numbers match what the user sees elsewhere in the app.
//

import Foundation
import GRDB

// MARK: - Result types

/// One bucket of a categorical distribution (format, sample-rate band, ...).
struct StatisticsBucket: Identifiable, Equatable {
    var id: String { label }
    let label: String
    let count: Int
    /// Sum of track durations in this bucket, in seconds.
    let totalDuration: Double
}

/// Headline figures for the library as a whole.
struct LibraryStatistics {
    let trackCount: Int
    let albumCount: Int
    let artistCount: Int
    let totalDuration: Double
    let totalFileSize: Int64
    /// Tracks with a sample rate above 48 kHz.
    let hiResCount: Int
    /// Tracks whose file format is DSD (dsf/dff).
    let dsdCount: Int
    let formatDistribution: [StatisticsBucket]
    let sampleRateDistribution: [StatisticsBucket]
    let bitDepthDistribution: [StatisticsBucket]
    let decadeDistribution: [StatisticsBucket]
    let genreDistribution: [StatisticsBucket]
    /// Tracks played at least once.
    let playedTrackCount: Int
    let totalPlayCount: Int
}

// MARK: - Queries

extension DatabaseManager {
    /// Computes every statistic the Settings tab shows. Runs as one read
    /// transaction so the snapshot is internally consistent.
    func loadLibraryStatistics(topN: Int = 8) -> LibraryStatistics? {
        do {
            return try dbQueue.read { db in
                let hideDuplicates = UserDefaults.standard.bool(forKey: "hideDuplicateTracks")
                let duplicateClause = hideDuplicates ? "AND is_duplicate = 0" : ""

                struct HeadlineRow: FetchableRecord {
                    let trackCount: Int
                    let albumCount: Int
                    let artistCount: Int
                    let totalDuration: Double
                    let totalFileSize: Int64
                    let hiResCount: Int
                    let dsdCount: Int
                    let playedTrackCount: Int
                    let totalPlayCount: Int

                    init(row: Row) throws {
                        trackCount = row["trackCount"] ?? 0
                        albumCount = row["albumCount"] ?? 0
                        artistCount = row["artistCount"] ?? 0
                        totalDuration = row["totalDuration"] ?? 0
                        totalFileSize = row["totalFileSize"] ?? 0
                        hiResCount = row["hiResCount"] ?? 0
                        dsdCount = row["dsdCount"] ?? 0
                        playedTrackCount = row["playedTrackCount"] ?? 0
                        totalPlayCount = row["totalPlayCount"] ?? 0
                    }
                }

                // Library size counts each physical file once. CUE/SACD tracks are
                // virtual rows that all share one backing file and each store that
                // file's full size, so a plain SUM(file_size) multiplies shared
                // backings by the number of tracks. Group by the backing path (the
                // part before `#cue=` / `#sacd=`) and take each backing's size once.
                let headlineSQL = """
                    SELECT
                        COUNT(*) as trackCount,
                        COUNT(DISTINCT album_id) as albumCount,
                        COUNT(DISTINCT artist) as artistCount,
                        COALESCE(SUM(duration), 0) as totalDuration,
                        (SELECT COALESCE(SUM(sz), 0) FROM (
                            SELECT MAX(file_size) AS sz
                            FROM tracks
                            WHERE 1 = 1 \(duplicateClause)
                            GROUP BY \(DatabaseManager.trackBackingKeySQL)
                        )) as totalFileSize,
                        SUM(CASE WHEN sample_rate > 48000 THEN 1 ELSE 0 END) as hiResCount,
                        SUM(CASE WHEN format IN ('dsf', 'dff') THEN 1 ELSE 0 END) as dsdCount,
                        SUM(CASE WHEN play_count > 0 THEN 1 ELSE 0 END) as playedTrackCount,
                        COALESCE(SUM(play_count), 0) as totalPlayCount
                    FROM tracks
                    WHERE 1 = 1 \(duplicateClause)
                """
                guard let headline = try HeadlineRow.fetchOne(db, sql: headlineSQL),
                      headline.trackCount > 0 else {
                    return nil
                }

                let formatDistribution = try bucketDistribution(
                    db: db,
                    column: "format",
                    topN: topN,
                    fallbackLabel: "Unknown",
                    duplicateClause: duplicateClause
                )
                let sampleRateDistribution = try sampleRateDistribution(
                    db: db,
                    duplicateClause: duplicateClause
                )
                let bitDepthDistribution = try bitDepthDistribution(
                    db: db,
                    duplicateClause: duplicateClause
                )
                let decadeDistribution = try decadeDistribution(
                    db: db,
                    duplicateClause: duplicateClause
                )
                let genreDistribution = try bucketDistribution(
                    db: db,
                    column: "genre",
                    topN: topN,
                    fallbackLabel: "Unknown",
                    duplicateClause: duplicateClause
                )

                return LibraryStatistics(
                    trackCount: headline.trackCount,
                    albumCount: headline.albumCount,
                    artistCount: headline.artistCount,
                    totalDuration: headline.totalDuration,
                    totalFileSize: headline.totalFileSize,
                    hiResCount: headline.hiResCount,
                    dsdCount: headline.dsdCount,
                    formatDistribution: formatDistribution,
                    sampleRateDistribution: sampleRateDistribution,
                    bitDepthDistribution: bitDepthDistribution,
                    decadeDistribution: decadeDistribution,
                    genreDistribution: genreDistribution,
                    playedTrackCount: headline.playedTrackCount,
                    totalPlayCount: headline.totalPlayCount
                )
            }
        } catch {
            Logger.error("Failed to load library statistics: \(error)")
            return nil
        }
    }

    // MARK: - Bucket helpers

    private struct CountRow: FetchableRecord {
        let label: String?
        let count: Int
        let duration: Double

        init(row: Row) throws {
            label = row["label"]
            count = row["count"] ?? 0
            duration = row["duration"] ?? 0
        }
    }

    /// Top-N distribution of a text column, with an "Other" rollup so the
    /// chart never hides the long tail silently.
    private func bucketDistribution(
        db: Database,
        column: String,
        topN: Int,
        fallbackLabel: String,
        duplicateClause: String
    ) throws -> [StatisticsBucket] {
        let sql = """
            SELECT COALESCE(NULLIF(\(column), ''), ?) as label,
                   COUNT(*) as count,
                   COALESCE(SUM(duration), 0) as duration
            FROM tracks
            WHERE 1 = 1 \(duplicateClause)
            GROUP BY label
            ORDER BY count DESC
            """
        let rows = try CountRow.fetchAll(db, sql: sql, arguments: [fallbackLabel])

        var buckets: [StatisticsBucket] = []
        var otherCount = 0
        var otherDuration = 0.0
        for (index, row) in rows.enumerated() {
            if index < topN {
                buckets.append(StatisticsBucket(
                    label: row.label ?? fallbackLabel, count: row.count, totalDuration: row.duration
                ))
            } else {
                otherCount += row.count
                otherDuration += row.duration
            }
        }
        if otherCount > 0 {
            buckets.append(StatisticsBucket(label: "Other", count: otherCount, totalDuration: otherDuration))
        }
        return buckets
    }

    /// Sample rates grouped into human bands: 44.1, 48, 88.2, 96, 176.4,
    /// 192, 352.8+, and anything unexpected rolled into Other. NULL rates
    /// (files without readable metadata) are excluded.
    private func sampleRateDistribution(
        db: Database, duplicateClause: String
    ) throws -> [StatisticsBucket] {
        let sql = """
            SELECT sample_rate as label,
                   COUNT(*) as count,
                   COALESCE(SUM(duration), 0) as duration
            FROM tracks
            WHERE sample_rate IS NOT NULL \(duplicateClause)
            GROUP BY sample_rate
            """
        let rows = try CountRow.fetchAll(db, sql: sql)

        var bands: [Int: (count: Int, duration: Double)] = [:]
        var otherCount = 0
        var otherDuration = 0.0
        for row in rows {
            guard let rate = Int(row.label ?? "") else { continue }
            let band: Int
            switch rate {
            case 44_100: band = 44
            case 48_000: band = 48
            case 88_200: band = 88
            case 96_000: band = 96
            case 176_400: band = 176
            case 192_000: band = 192
            case 352_800, 384_000: band = 352
            default:
                otherCount += row.count
                otherDuration += row.duration
                continue
            }
            var entry = bands[band] ?? (0, 0)
            entry.count += row.count
            entry.duration += row.duration
            bands[band] = entry
        }

        let labels: [(Int, String)] = [
            (44, "44.1 kHz"), (48, "48 kHz"), (88, "88.2 kHz"), (96, "96 kHz"),
            (176, "176.4 kHz"), (192, "192 kHz"), (352, "352.8+ kHz"),
        ]
        var buckets: [StatisticsBucket] = []
        for (key, label) in labels {
            if let entry = bands[key] {
                buckets.append(StatisticsBucket(label: label, count: entry.count, totalDuration: entry.duration))
            }
        }
        if otherCount > 0 {
            buckets.append(StatisticsBucket(label: "Other", count: otherCount, totalDuration: otherDuration))
        }
        return buckets
    }

    /// Bit depths grouped into 16/24/32. NULL depths (DSD files, files with
    /// unreadable metadata) are excluded - DSD is counted by format instead.
    private func bitDepthDistribution(
        db: Database, duplicateClause: String
    ) throws -> [StatisticsBucket] {
        let sql = """
            SELECT bit_depth as label,
                   COUNT(*) as count,
                   COALESCE(SUM(duration), 0) as duration
            FROM tracks
            WHERE bit_depth IS NOT NULL \(duplicateClause)
            GROUP BY bit_depth
            """
        let rows = try CountRow.fetchAll(db, sql: sql)

        var bands: [Int: (count: Int, duration: Double)] = [:]
        for row in rows {
            guard let depth = Int(row.label ?? "") else { continue }
            let band: Int
            switch depth {
            case ...16: band = 16
            case 17...32: band = 24
            default: band = 32
            }
            var entry = bands[band] ?? (0, 0)
            entry.count += row.count
            entry.duration += row.duration
            bands[band] = entry
        }

        let labels: [(Int, String)] = [(16, "16-bit"), (24, "24-bit"), (32, "32-bit")]
        return labels.compactMap { key, label in
            guard let entry = bands[key] else { return nil }
            return StatisticsBucket(label: label, count: entry.count, totalDuration: entry.duration)
        }
    }

    /// Tracks grouped by decade of the year tag. The year column is free
    /// text, so anything that isn't a four-digit year lands in "Unknown".
    private func decadeDistribution(
        db: Database, duplicateClause: String
    ) throws -> [StatisticsBucket] {
        let sql = """
            SELECT year as label,
                   COUNT(*) as count,
                   COALESCE(SUM(duration), 0) as duration
            FROM tracks
            WHERE 1 = 1 \(duplicateClause)
            GROUP BY year
            """
        let rows = try CountRow.fetchAll(db, sql: sql)

        var decades: [Int: (count: Int, duration: Double)] = [:]
        var unknownCount = 0
        var unknownDuration = 0.0
        for row in rows {
            let yearText = row.label
            guard let yearText, let year = Int(yearText.prefix(4)), year >= 1000 else {
                unknownCount += row.count
                unknownDuration += row.duration
                continue
            }
            let decade = (year / 10) * 10
            var entry = decades[decade] ?? (0, 0)
            entry.count += row.count
            entry.duration += row.duration
            decades[decade] = entry
        }

        var buckets = decades
            .sorted { $0.key < $1.key }
            .map { decade, entry in
                StatisticsBucket(label: "\(decade)s", count: entry.count, totalDuration: entry.duration)
            }
        if unknownCount > 0 {
            buckets.append(StatisticsBucket(label: "Unknown", count: unknownCount, totalDuration: unknownDuration))
        }
        return buckets
    }
}
