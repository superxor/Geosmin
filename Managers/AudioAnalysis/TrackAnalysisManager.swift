//
// TrackAnalysisManager.swift
//
// Coordinates the offline per-track analysis scan (true-DR + EBU R128
// loudness). One track at a time, on request only — never a library-wide
// sweep. Measurements run on a background queue through `TrackAnalysisScan`,
// are written to the tracks table, and notify `TrackAnalysisUpdated` so open
// detail views refresh. Results are display-only; nothing here ever touches
// the audio path.
//
// Not `@MainActor` (AppCoordinator's init is nonisolated); all published
// state is mutated on the main thread — `measure`/`cancelScan` are called
// from UI code, and background completions hop back via `MainActor.run`.
//

import Foundation

extension Notification.Name {
    /// Posted by the track context menu to request a measurement.
    static let measureTrackAnalysis = Notification.Name("MeasureTrackAnalysis")
    /// Posted after a measurement is stored; carries `trackId`.
    static let trackAnalysisUpdated = Notification.Name("TrackAnalysisUpdated")
}

final class TrackAnalysisManager: ObservableObject {
    /// Track id currently being measured, if any.
    @Published private(set) var scanningTrackId: Int64?
    /// 0…1 progress of the current scan, or nil while the source can't report.
    @Published private(set) var scanProgress: Double?
    /// Last failure message for the current/previous scan, cleared on start.
    @Published private(set) var lastError: String?

    private let libraryManager: LibraryManager
    private var scanTask: Task<Void, Never>?
    private var scanGeneration: UInt64 = 0

    init(libraryManager: LibraryManager) {
        self.libraryManager = libraryManager
    }

    // MARK: - Scanning

    /// Measure one track. Cancels any scan already in flight.
    func measure(track: Track) {
        guard let trackId = track.trackId else { return }
        scanTask?.cancel()
        scanGeneration += 1
        let generation = scanGeneration

        scanningTrackId = trackId
        scanProgress = nil
        lastError = nil

        let url = track.url
        let dbQueue = libraryManager.databaseManager.dbQueue

        scanTask = Task.detached(priority: .utility) { [weak self] in
            var lastReported = -1.0
            do {
                let result = try TrackAnalysisScan.analyze(url: url) { progress in
                    // Coalesce: at most one main-actor hop per 0.5% of the track.
                    guard progress - lastReported >= 0.005 || progress >= 1.0 else { return }
                    lastReported = progress
                    Task { @MainActor [weak self] in
                        guard let self, self.scanGeneration == generation else { return }
                        self.scanProgress = progress
                    }
                }
                try Task.checkCancellation()

                // Timelines as compact JSON arrays, rounded to display
                // precision (loudness 2 decimals, DR 1) — far finer than the
                // graph needs and keeps the stored text small even for
                // hour-long tracks.
                func timelineJSON(_ values: [Double], decimals: Int) -> String? {
                    guard !values.isEmpty else { return nil }
                    let factor = pow(10.0, Double(decimals))
                    let rounded = values.map { ($0 * factor).rounded() / factor }
                    guard let data = try? JSONEncoder().encode(rounded) else { return nil }
                    return String(data: data, encoding: .utf8)
                }
                let loudnessTimelineJSON = timelineJSON(result.loudnessTimeline, decimals: 2)
                let drTimelineJSON = timelineJSON(result.dr.blockDR, decimals: 1)

                let now = Date()
                try await dbQueue.write { db in
                    try db.execute(
                        sql: "UPDATE tracks SET dr_value = ?, dr_measured_at = ?, lra = ?, loudness_timeline = ?, dr_timeline = ? WHERE id = ?",
                        arguments: [Double(result.dr.dr), now, result.lra, loudnessTimelineJSON, drTimelineJSON, trackId]
                    )
                    if let lufs = result.loudnessLUFS {
                        try db.execute(
                            sql: "UPDATE tracks SET loudness_lufs = ?, loudness_measured_at = ? WHERE id = ?",
                            arguments: [lufs, now, trackId]
                        )
                    }
                }

                guard let strongSelf = self else { return }
                await MainActor.run {
                    guard strongSelf.scanGeneration == generation else { return }
                    strongSelf.scanTask = nil
                    strongSelf.scanningTrackId = nil
                    strongSelf.scanProgress = nil
                    NotificationCenter.default.post(
                        name: .trackAnalysisUpdated,
                        object: nil,
                        userInfo: ["trackId": trackId]
                    )
                }
            } catch is CancellationError {
                // Superseded by a newer scan or app shutdown; state stays put.
            } catch {
                Logger.error("Track analysis failed for \(url.lastPathComponent): \(error)")
                guard let strongSelf = self else { return }
                await MainActor.run {
                    guard strongSelf.scanGeneration == generation else { return }
                    strongSelf.scanTask = nil
                    strongSelf.scanningTrackId = nil
                    strongSelf.scanProgress = nil
                    strongSelf.lastError = (error as? LocalizedError).flatMap { $0.errorDescription }
                        ?? error.localizedDescription
                }
            }
        }
    }

    /// Cancel the in-flight scan (e.g. when the detail view goes away).
    func cancelScan() {
        scanTask?.cancel()
        scanTask = nil
        scanGeneration += 1
        scanningTrackId = nil
        scanProgress = nil
    }

    /// True when the given track is the one currently being measured.
    func isScanning(trackId: Int64?) -> Bool {
        guard let trackId else { return false }
        return scanningTrackId == trackId
    }
}