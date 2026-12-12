//
// MeasurementExporter.swift
//
// Exports the offline per-track measurements — official true-DR, EBU R128
// integrated loudness, and Tech 3342 Loudness Range — as a flat CSV for
// spreadsheets and comparison against published DR meters. Read-only over
// the database and display-only over the measurements: nothing here changes
// a track or touches the audio path.
//
// The query selects just the exported columns (no artwork blobs), and every
// numeric field is formatted locale-independently with a dot decimal so the
// CSV stays valid in any region.
//

import AppKit
import Foundation
import GRDB

enum MeasurementExporter {
    // MARK: - Entry point

    /// Shows a save panel and writes every measured track to a CSV file.
    @MainActor
    static func exportAllMeasuredTracks() {
        guard let dbQueue = AppCoordinator.shared?.libraryManager.databaseManager.dbQueue else { return }

        let panel = NSSavePanel()
        panel.title = String(localized: "Export Analysis CSV")
        panel.message = String(localized: "Choose where to save the measured DR, loudness, and loudness-range data")
        panel.nameFieldStringValue = suggestedFilename()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.canCreateDirectories = true

        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            writeCSV(to: url, dbQueue: dbQueue)
        }
    }

    // MARK: - Query

    private static let querySQL = """
        SELECT filename, title, artist, album, album_artist, duration,
               sample_rate, bit_depth, format, track_number, disc_number,
               dr_value, dr_measured_at, loudness_lufs, loudness_measured_at, lra
        FROM tracks
        WHERE dr_value IS NOT NULL OR loudness_lufs IS NOT NULL OR lra IS NOT NULL
        """

    /// One measured track, narrowed to the exported columns so the query
    /// never loads artwork blobs.
    private struct MeasurementRow: FetchableRecord {
        let filename: String
        let title: String
        let artist: String
        let album: String
        let albumArtist: String?
        let duration: Double
        let sampleRate: Int?
        let bitDepth: Int?
        let format: String
        let trackNumber: Int?
        let discNumber: Int?
        let drValue: Double?
        let drMeasuredAt: Date?
        let loudnessLufs: Double?
        let loudnessMeasuredAt: Date?
        let lra: Double?

        init(row: Row) {
            filename = row["filename"]
            title = row["title"]
            artist = row["artist"]
            album = row["album"]
            albumArtist = row["album_artist"]
            duration = row["duration"]
            sampleRate = row["sample_rate"]
            bitDepth = row["bit_depth"]
            format = row["format"]
            trackNumber = row["track_number"]
            discNumber = row["disc_number"]
            drValue = row["dr_value"]
            drMeasuredAt = row["dr_measured_at"]
            loudnessLufs = row["loudness_lufs"]
            loudnessMeasuredAt = row["loudness_measured_at"]
            lra = row["lra"]
        }
    }

    // MARK: - CSV

    private static let csvHeader = [
        "filename", "title", "artist", "album", "duration_seconds",
        "sample_rate_hz", "bit_depth", "format", "dr", "lufs_integrated",
        "lra", "dr_measured_at", "loudness_measured_at"
    ].joined(separator: ",")

    private static let iso8601Formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static func writeCSV(to url: URL, dbQueue: DatabaseQueue) {
        do {
            let rows = try dbQueue.read { db in
                try MeasurementRow.fetchAll(db, sql: querySQL)
            }
            guard !rows.isEmpty else {
                NotificationManager.shared.addMessage(
                    .error,
                    String(localized: "No measured tracks yet — measure a track first (right-click → Measure Dynamic Range).")
                )
                return
            }
            let csv = csvString(from: rows)
            try csv.write(to: url, atomically: true, encoding: .utf8)
            Logger.info("Exported \(rows.count) track measurements to \(url.path)")
            NotificationManager.shared.addMessage(
                .info,
                String(localized: "Exported \(rows.count) track measurements to \(url.lastPathComponent)")
            )
        } catch {
            Logger.error("Failed to export analysis CSV: \(error)")
            NotificationManager.shared.addMessage(
                .error,
                String(localized: "Failed to export analysis CSV: \(error.localizedDescription)")
            )
        }
    }

    /// Album-artist → album → disc → track order, so the CSV reads like the
    /// library rather than like insertion order.
    private static func csvString(from rows: [MeasurementRow]) -> String {
        let sorted = rows.sorted { lhs, rhs in
            let lhsArtist = lhs.albumArtist ?? lhs.artist
            let rhsArtist = rhs.albumArtist ?? rhs.artist
            if lhsArtist != rhsArtist { return lhsArtist < rhsArtist }
            if lhs.album != rhs.album { return lhs.album < rhs.album }
            if (lhs.discNumber ?? 1) != (rhs.discNumber ?? 1) {
                return (lhs.discNumber ?? 1) < (rhs.discNumber ?? 1)
            }
            return (lhs.trackNumber ?? 0) < (rhs.trackNumber ?? 0)
        }

        var lines = [csvHeader]
        lines.reserveCapacity(sorted.count + 1)
        for row in sorted {
            lines.append([
                csvField(row.filename),
                csvField(row.title),
                csvField(row.artist),
                csvField(row.album),
                csvNumber(row.duration, decimals: 1),
                row.sampleRate.map(String.init) ?? "",
                row.bitDepth.map(String.init) ?? "",
                csvField(row.format),
                csvNumber(row.drValue, decimals: 0),
                csvNumber(row.loudnessLufs, decimals: 2),
                csvNumber(row.lra, decimals: 1),
                row.drMeasuredAt.map { iso8601Formatter.string(from: $0) } ?? "",
                row.loudnessMeasuredAt.map { iso8601Formatter.string(from: $0) } ?? "",
            ].joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// RFC 4180 quoting: fields with commas, quotes, or newlines are wrapped
    /// in double quotes with embedded quotes doubled.
    private static func csvField(_ value: String) -> String {
        guard value.contains(",") || value.contains("\"") || value.contains("\n") || value.contains("\r") else {
            return value
        }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// Locale-independent decimal formatting (String(Double) always uses a
    /// dot), rounded to `decimals` places; `decimals: 0` writes a plain
    /// integer. Nil reads as an empty field.
    private static func csvNumber(_ value: Double?, decimals: Int) -> String {
        guard let value else { return "" }
        if decimals == 0 { return String(Int(value.rounded())) }
        let factor = pow(10.0, Double(decimals))
        return String((value * factor).rounded() / factor)
    }

    private static func suggestedFilename() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return "Geosmin-Analysis-\(formatter.string(from: Date())).csv"
    }
}
