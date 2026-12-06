import AppKit
import Foundation

/// Checks GitHub Releases for a newer Geosmin tag and opens the release page for download.
@MainActor
final class UpdateChecker {
    static let shared = UpdateChecker()

    private static let automaticUpdatesKey = "automaticUpdatesEnabled"
    private static let lastCheckKey = "lastUpdateCheckDate"
    private static let skippedVersionKey = "skippedUpdateVersion"
    private static let backgroundCheckInterval: TimeInterval = 24 * 60 * 60

    private struct GitHubRelease: Decodable {
        let tagName: String
        let htmlUrl: String
        let draft: Bool?
        let prerelease: Bool?
    }

    private var isChecking = false

    private init() {}

    /// Runs a silent check when automatic update checks are enabled and at least 24 hours
    /// have elapsed since the previous check.
    func checkInBackgroundIfEnabled() {
        guard UserDefaults.standard.bool(forKey: Self.automaticUpdatesKey) else { return }

        if let lastCheck = UserDefaults.standard.object(forKey: Self.lastCheckKey) as? Date,
           Date().timeIntervalSince(lastCheck) < Self.backgroundCheckInterval {
            return
        }

        checkForUpdates(userInitiated: false)
    }

    /// Queries GitHub Releases for the latest release and notifies the user if appropriate.
    func checkForUpdates(userInitiated: Bool) {
        guard !isChecking else { return }
        isChecking = true

        Task {
            defer { self.isChecking = false }
            await performCheck(userInitiated: userInitiated)
        }
    }

    private func performCheck(userInitiated: Bool) async {
        guard let endpoint = URL(string: About.latestReleaseAPI) else { return }

        var request = URLRequest(url: endpoint)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue(AppInfo.userAgent, forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await AppInfo.urlSession.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                Logger.warning("Update check received HTTP \(code)")
                if userInitiated {
                    presentErrorAlert()
                }
                return
            }

            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            let release = try decoder.decode(GitHubRelease.self, from: data)

            UserDefaults.standard.set(Date(), forKey: Self.lastCheckKey)

            guard release.draft != true, release.prerelease != true else {
                if userInitiated {
                    presentUpToDateAlert(currentVersion: currentComparableVersion())
                }
                return
            }

            let remoteVersion = Self.normalizedVersion(release.tagName)
            let currentVersion = currentComparableVersion()

            if Self.isNewer(remoteVersion, than: currentVersion) {
                if !userInitiated,
                   UserDefaults.standard.string(forKey: Self.skippedVersionKey) == remoteVersion {
                    Logger.info("Skipping update \(remoteVersion) per user preference")
                    return
                }

                let downloadURL = URL(string: release.htmlUrl) ?? URL(string: About.releases)
                presentUpdateAvailableAlert(
                    remoteVersion: remoteVersion,
                    currentVersion: currentVersion,
                    downloadURL: downloadURL,
                    allowSkip: !userInitiated
                )
            } else if userInitiated {
                presentUpToDateAlert(currentVersion: currentVersion)
            }
        } catch {
            Logger.warning("Update check failed: \(error.localizedDescription)")
            if userInitiated {
                presentErrorAlert()
            }
        }
    }

    private func currentComparableVersion() -> String {
        let bundleVersion = Self.normalizedVersion(AppInfo.version)
        if Self.versionComponents(bundleVersion) != nil {
            return bundleVersion
        }
        return Self.normalizedVersion(About.appVersion)
    }

    private static func normalizedVersion(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            return String(trimmed.dropFirst())
        }
        return trimmed
    }

    private static func versionComponents(_ version: String) -> [Int]? {
        let core = version.split(separator: "-", maxSplits: 1).first.map(String.init) ?? version
        let parts = core.split(separator: ".")
        guard !parts.isEmpty else { return nil }
        var numbers: [Int] = []
        numbers.reserveCapacity(parts.count)
        for part in parts {
            guard let value = Int(part) else { return nil }
            numbers.append(value)
        }
        return numbers
    }

    static func isNewer(_ remote: String, than current: String) -> Bool {
        guard let remoteParts = versionComponents(remote),
              let currentParts = versionComponents(current) else {
            return false
        }
        let count = max(remoteParts.count, currentParts.count)
        for index in 0..<count {
            let r = index < remoteParts.count ? remoteParts[index] : 0
            let c = index < currentParts.count ? currentParts[index] : 0
            if r != c {
                return r > c
            }
        }
        return false
    }

    private func presentUpdateAvailableAlert(
        remoteVersion: String,
        currentVersion: String,
        downloadURL: URL?,
        allowSkip: Bool
    ) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(localized: "Update Available")
        alert.informativeText = String(
            localized: "Geosmin \(remoteVersion) is available on GitHub (you are running \(currentVersion))."
        )
        alert.addButton(withTitle: String(localized: "Download on GitHub"))
        alert.addButton(withTitle: String(localized: "Later"))
        if allowSkip {
            alert.addButton(withTitle: String(localized: "Skip This Version"))
        }

        let response = alert.runModal()
        switch response {
        case .alertFirstButtonReturn:
            if let downloadURL {
                NSWorkspace.shared.open(downloadURL)
            }
        case .alertThirdButtonReturn:
            UserDefaults.standard.set(remoteVersion, forKey: Self.skippedVersionKey)
        default:
            break
        }
    }

    private func presentUpToDateAlert(currentVersion: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(localized: "You're Up to Date")
        alert.informativeText = String(
            localized: "Geosmin \(currentVersion) is currently the newest version available."
        )
        alert.addButton(withTitle: String(localized: "OK"))
        alert.runModal()
    }

    private func presentErrorAlert() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Unable to Check for Updates")
        alert.informativeText = String(
            localized: "Could not reach GitHub to check for a new release. You can check the releases page directly."
        )
        alert.addButton(withTitle: String(localized: "Open Releases Page"))
        alert.addButton(withTitle: String(localized: "OK"))

        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: About.releases) {
            NSWorkspace.shared.open(url)
        }
    }
}
