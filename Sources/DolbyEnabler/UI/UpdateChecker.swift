import AppKit
import Foundation

@MainActor
public final class UpdateChecker {
    private static let latestReleaseURL = URL(string: "https://api.github.com/repos/TejasKathuria/sony-spatial/releases/latest")!
    private static let releasesPageURL = URL(string: "https://github.com/TejasKathuria/sony-spatial/releases")!

    private struct GitHubRelease: Decodable {
        struct Asset: Decodable {
            let name: String
            let browser_download_url: String
        }
        let tag_name: String
        let name: String?
        let html_url: String
        let body: String?
        let assets: [Asset]
    }

    public static func checkForUpdates() {
        let currentVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"

        var req = URLRequest(url: latestReleaseURL)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("Sony-Spatial/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 10

        Task {
            do {
                let (data, response) = try await URLSession.shared.data(for: req)
                if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                    showAlert(
                        title: "Unable to Check for Updates",
                        message: "GitHub returned status \(http.statusCode). You can check releases manually.",
                        downloadURL: releasesPageURL,
                        downloadLabel: "Open Releases"
                    )
                    return
                }

                let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
                let latestVersion = release.tag_name.trimmingCharacters(in: CharacterSet(charactersIn: "vV "))

                if isNewerVersion(latestVersion, than: currentVersion) {
                    let dmgAsset = release.assets.first { $0.name.lowercased().hasSuffix(".dmg") }
                    let targetURL = URL(string: dmgAsset?.browser_download_url ?? release.html_url) ?? releasesPageURL
                    showAlert(
                        title: "Update Available: \(release.name ?? release.tag_name)",
                        message: "A newer version (\(latestVersion)) is available. You are currently running \(currentVersion).",
                        downloadURL: targetURL,
                        downloadLabel: dmgAsset != nil ? "Download DMG" : "View Release"
                    )
                } else {
                    let alert = NSAlert()
                    alert.messageText = "You’re Up to Date"
                    alert.informativeText = "Sony Spatial \(currentVersion) is currently the newest version available."
                    alert.alertStyle = .informational
                    alert.addButton(withTitle: "OK")
                    NSApp.activate(ignoringOtherApps: true)
                    alert.runModal()
                }
            } catch {
                showAlert(
                    title: "Update Check Failed",
                    message: "Could not reach GitHub (\(error.localizedDescription)).",
                    downloadURL: releasesPageURL,
                    downloadLabel: "Open Releases"
                )
            }
        }
    }

    private static func isNewerVersion(_ candidate: String, than current: String) -> Bool {
        let a = candidate.split(separator: ".").compactMap { Int($0) }
        let b = current.split(separator: ".").compactMap { Int($0) }
        let count = max(a.count, b.count)
        for i in 0..<count {
            let va = i < a.count ? a[i] : 0
            let vb = i < b.count ? b[i] : 0
            if va != vb { return va > vb }
        }
        return false
    }

    private static func showAlert(title: String, message: String, downloadURL: URL, downloadLabel: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .informational
        alert.addButton(withTitle: downloadLabel)
        alert.addButton(withTitle: "Later")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(downloadURL)
        }
    }
}
