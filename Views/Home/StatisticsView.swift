//
// StatisticsView
//
// Library analytics: headline figures plus charted distributions over the
// track metadata the scanner already stores (format, sample rate, bit depth,
// decade, genre). Lives in the Home sidebar as a fixed row below the pins.
// Read-only - everything comes from one aggregation query in DMStatistics.swift.
//

import Charts
import SwiftUI

struct StatisticsView: View {
    @EnvironmentObject var libraryManager: LibraryManager
    @State private var statistics: LibraryStatistics?
    @State private var isLoading = false
    /// Set when a reload is requested while one is already running, so the
    /// request is coalesced into a follow-up pass instead of being dropped.
    @State private var reloadPending = false

    var body: some View {
        Group {
            if isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let statistics {
                statisticsContent(statistics)
            } else {
                emptyState
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { reload() }
        .onReceive(NotificationCenter.default.publisher(for: .libraryDataDidChange)) { _ in
            reload()
        }
    }

    // MARK: - Content

    private func statisticsContent(_ stats: LibraryStatistics) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                headlineCards(stats)
                Divider()
                chartSection(
                    title: "Formats",
                    buckets: stats.formatDistribution,
                    note: nil
                )
                chartSection(
                    title: "Sample rates",
                    buckets: stats.sampleRateDistribution,
                    note: "Hi-res means above 48 kHz."
                )
                chartSection(
                    title: "Bit depth",
                    buckets: stats.bitDepthDistribution,
                    note: nil
                )
                chartSection(
                    title: "Decades",
                    buckets: stats.decadeDistribution,
                    note: nil
                )
                chartSection(
                    title: "Genres",
                    buckets: stats.genreDistribution,
                    note: nil
                )
            }
            .padding(20)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: Icons.chartBar)
                .font(.system(size: 40))
                .foregroundColor(.secondary)
            Text(String(localized: "No library data yet"))
                .font(.headline)
            Text(String(localized: "Add folders in Settings → Library and rescan to see statistics."))
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(40)
    }

    // MARK: - Headline cards

    private func headlineCards(_ stats: LibraryStatistics) -> some View {
        let hiResPercent = stats.trackCount > 0
            ? Int((Double(stats.hiResCount) / Double(stats.trackCount) * 100).rounded())
            : 0
        let dsdPercent = stats.trackCount > 0
            ? Int((Double(stats.dsdCount) / Double(stats.trackCount) * 100).rounded())
            : 0

        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12)], spacing: 12) {
            headlineCard(
                title: String(localized: "Tracks"),
                value: stats.trackCount.formatted(),
                subtitle: String(localized: "\(stats.albumCount) albums · \(stats.artistCount) artists")
            )
            headlineCard(
                title: String(localized: "Listening time"),
                value: formatDuration(stats.totalDuration),
                subtitle: String(localized: "\(stats.playedTrackCount.formatted()) tracks played")
            )
            headlineCard(
                title: String(localized: "Hi-res"),
                value: "\(hiResPercent)%",
                subtitle: String(localized: "\(stats.hiResCount.formatted()) above 48 kHz")
            )
            headlineCard(
                title: "DSD",
                value: "\(dsdPercent)%",
                subtitle: String(localized: "\(stats.dsdCount.formatted()) DSD files")
            )
            headlineCard(
                title: String(localized: "Library size"),
                value: formatBytes(stats.totalFileSize),
                subtitle: String(localized: "\(stats.totalPlayCount.formatted()) total plays")
            )
        }
    }

    private func headlineCard(title: String, value: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title.uppercased())
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.secondary)
            Text(value)
                .font(.system(size: 24, weight: .semibold, design: .rounded))
            Text(subtitle)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
    }

    // MARK: - Charts

    private func chartSection(title: String, buckets: [StatisticsBucket], note: String?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
            if let note {
                Text(note)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
            if buckets.isEmpty {
                Text(String(localized: "No data"))
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
            } else {
                Chart(buckets) { bucket in
                    BarMark(
                        x: .value("Tracks", bucket.count),
                        y: .value("Category", bucket.label)
                    )
                    .cornerRadius(3)
                }
                .chartYAxis {
                    AxisMarks(preset: .extended) { _ in
                        AxisValueLabel()
                    }
                }
                .frame(height: max(120, CGFloat(buckets.count) * 28))
            }
        }
    }

    // MARK: - Loading

    private func reload() {
        guard !isLoading else {
            // A library change landed while a load is in flight. Don't drop
            // it (that would leave the view showing statistics computed
            // before the change with nothing to re-trigger): coalesce it into
            // one follow-up pass when the current load completes.
            reloadPending = true
            return
        }
        isLoading = true
        reloadPending = false
        Task.detached(priority: .utility) { [libraryManager] in
            let stats = libraryManager.databaseManager.loadLibraryStatistics()
            await MainActor.run {
                self.statistics = stats
                self.isLoading = false
                // Pick up any change that arrived during the load.
                if self.reloadPending {
                    self.reloadPending = false
                    self.reload()
                }
            }
        }
    }

    // MARK: - Formatting

    private func formatDuration(_ seconds: Double) -> String {
        let total = Int(seconds)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        if hours > 0 {
            return String(localized: "\(hours)h \(minutes)m")
        }
        return String(localized: "\(minutes)m")
    }

    private func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useGB, .useMB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}

#Preview {
    StatisticsView()
        .environmentObject(LibraryManager())
        .frame(width: 640, height: 600)
}
