import AppKit
import Foundation

/// Metadata describing an available GitHub Release update for Touchmine.
struct AppUpdateRelease: Sendable, Equatable {
    struct Asset: Decodable, Sendable, Equatable {
        let name: String
        let browserDownloadURL: URL

        enum CodingKeys: String, CodingKey {
            case name
            case browserDownloadURL = "browser_download_url"
        }
    }

    let tagName: String
    let version: String
    let title: String
    let releaseNotes: String
    let htmlURL: URL
    let downloadAsset: Asset
}

/// Checks GitHub Releases (`Kiritoodomoru/Touchmine`) automatically on launch and periodically,
/// notifies the user with a native dialog, and safely self-updates + relaunches the app on approval.
@MainActor
final class UpdateService {
    private struct GitHubReleasePayload: Decodable, Sendable {
        let tagName: String
        let name: String?
        let body: String?
        let htmlURL: URL
        let draft: Bool?
        let prerelease: Bool?
        let assets: [AppUpdateRelease.Asset]

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case name
            case body
            case htmlURL = "html_url"
            case draft
            case prerelease
            case assets
        }
    }

    private static let latestReleaseURL = URL(string: "https://api.github.com/repos/Kiritoodomoru/Touchmine/releases/latest")!
    private static let skippedVersionKey = "com.touchlyrics.skippedUpdateVersion"
    private static let checkIntervalSeconds: TimeInterval = 6 * 60 * 60 // Every 6 hours

    private let session: URLSession
    private var periodicTimer: Timer?
    private var initialCheckTask: Task<Void, Never>?
    private var activeUpdateTask: Task<Void, Never>?
    private var isChecking = false
    private var isInstalling = false

    private(set) var availableUpdate: AppUpdateRelease?
    var onUpdateStateChange: ((_ availableUpdate: AppUpdateRelease?, _ statusText: String?) -> Void)?

    var currentVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.0.0"
    }

    init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 12
            config.timeoutIntervalForResource = 120
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.session = URLSession(configuration: config)
        }
    }

    /// Starts automatic update checks (shortly after launch, then every 6 hours).
    func startAutomaticChecks() {
        stopAutomaticChecks()

        initialCheckTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            await self?.checkForUpdates(userInitiated: false)
        }

        let timer = Timer(timeInterval: Self.checkIntervalSeconds, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.checkForUpdates(userInitiated: false)
            }
        }
        timer.tolerance = 60
        RunLoop.main.add(timer, forMode: .common)
        periodicTimer = timer
    }

    func stopAutomaticChecks() {
        initialCheckTask?.cancel()
        initialCheckTask = nil
        activeUpdateTask?.cancel()
        activeUpdateTask = nil
        periodicTimer?.invalidate()
        periodicTimer = nil
    }

    /// Checks GitHub Releases for a newer version. When `userInitiated` is false, errors and
    /// up-to-date states stay completely silent and skipped versions are respected.
    func checkForUpdates(userInitiated: Bool) async {
        guard !isChecking, !isInstalling else { return }
        isChecking = true
        defer { isChecking = false }

        if userInitiated {
            onUpdateStateChange?(availableUpdate, "Checking for Updates…")
        }

        do {
            let release = try await fetchLatestRelease()
            guard let release, Self.isNewerVersion(release.version, than: currentVersion) else {
                availableUpdate = nil
                onUpdateStateChange?(nil, nil)
                if userInitiated {
                    presentInfoAlert(
                        title: "Touchmine is Up to Date",
                        message: "You are already running the latest version (v\(currentVersion))."
                    )
                }
                return
            }

            availableUpdate = release
            onUpdateStateChange?(release, nil)

            let skipped = UserDefaults.standard.string(forKey: Self.skippedVersionKey)
            if !userInitiated, skipped == release.version {
                return
            }

            promptUserForUpdate(release)
        } catch {
            onUpdateStateChange?(availableUpdate, nil)
            if userInitiated {
                presentInfoAlert(
                    title: "Unable to Check for Updates",
                    message: "Could not reach GitHub Releases right now. Please check your internet connection and try again."
                )
            }
        }
    }

    /// Prompts the user to install the currently detected update.
    func promptUserForUpdate(_ release: AppUpdateRelease) {
        NSApp.activate(ignoringOtherApps: true)

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Touchmine v\(release.version) is Available"

        let notesPreview = Self.formatReleaseNotes(release.releaseNotes)
        if notesPreview.isEmpty {
            alert.informativeText = "You are currently running v\(currentVersion). Would you like to download, install, and relaunch Touchmine automatically?"
        } else {
            alert.informativeText = "You are currently running v\(currentVersion).\n\n\(notesPreview)"
        }

        alert.addButton(withTitle: "Update & Relaunch")
        alert.addButton(withTitle: "Later")
        alert.addButton(withTitle: "Skip This Version")

        let response = alert.runModal()
        switch response {
        case .alertFirstButtonReturn:
            installUpdate(release)
        case .alertThirdButtonReturn:
            UserDefaults.standard.set(release.version, forKey: Self.skippedVersionKey)
        default:
            break
        }
    }

    /// Downloads the release asset, extracts the updated app bundle, and hands off atomic
    /// replacement + relaunch to a detached helper process before terminating cleanly.
    func installUpdate(_ release: AppUpdateRelease) {
        guard !isInstalling else { return }
        isInstalling = true
        onUpdateStateChange?(release, "Downloading v\(release.version)…")

        activeUpdateTask = Task { [weak self] in
            guard let self else { return }
            do {
                let stagingDir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("TouchmineUpdate-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

                let assetURL = stagingDir.appendingPathComponent(release.downloadAsset.name)
                try await self.downloadFile(from: release.downloadAsset.browserDownloadURL, to: assetURL)

                self.onUpdateStateChange?(release, "Installing v\(release.version)…")

                let extractedAppURL = try await Task.detached(priority: .userInitiated) {
                    try Self.extractAppBundle(from: assetURL, stagingDir: stagingDir)
                }.value

                let targetAppURL = Self.resolveInstallDestination(
                    currentBundleURL: Bundle.main.bundleURL,
                    extractedAppName: extractedAppURL.lastPathComponent
                )
                let legacyAppURL: URL? = (Bundle.main.bundleURL.standardizedFileURL != targetAppURL.standardizedFileURL
                    && Bundle.main.bundleURL.lastPathComponent == "TouchLyrics.app")
                    ? Bundle.main.bundleURL
                    : nil

                try Self.launchDetachedSwapAndRelaunch(
                    currentPID: ProcessInfo.processInfo.processIdentifier,
                    extractedAppURL: extractedAppURL,
                    targetAppURL: targetAppURL,
                    legacyAppURL: legacyAppURL,
                    stagingDir: stagingDir
                )

                // Terminate cleanly so the helper swaps the bundle and relaunches the new version.
                NSApp.terminate(nil)
            } catch {
                self.isInstalling = false
                self.onUpdateStateChange?(release, nil)
                self.presentUpdateFailureAlert(release: release, error: error)
            }
        }
    }

    // MARK: - Pure Testable Helpers

    /// Compares two semantic version strings (ignoring leading `v`/`V`).
    nonisolated static func isNewerVersion(_ remote: String, than local: String) -> Bool {
        let rParts = parseVersionComponents(remote)
        let lParts = parseVersionComponents(local)
        let maxCount = max(rParts.count, lParts.count)
        guard maxCount > 0 else { return false }

        for i in 0..<maxCount {
            let r = i < rParts.count ? rParts[i] : 0
            let l = i < lParts.count ? lParts[i] : 0
            if r != l {
                return r > l
            }
        }
        return false
    }

    nonisolated static func normalizeVersion(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        return trimmed
    }

    nonisolated static func selectBestAsset(
        from assets: [AppUpdateRelease.Asset],
        hostArch: String? = nil
    ) -> AppUpdateRelease.Asset? {
        let lowerArch = (hostArch ?? currentHostArch()).lowercased()

        // Prefer .zip first (fast atomic extraction without disk mounting), then .dmg.
        let priorityChecks: [(AppUpdateRelease.Asset) -> Bool] = [
            { $0.name.lowercased().contains("universal") && $0.name.lowercased().hasSuffix(".zip") },
            { $0.name.lowercased().contains("universal") && $0.name.lowercased().hasSuffix(".dmg") },
            { $0.name.lowercased().contains(lowerArch) && $0.name.lowercased().hasSuffix(".zip") },
            { $0.name.lowercased().contains(lowerArch) && $0.name.lowercased().hasSuffix(".dmg") },
            { $0.name.lowercased().hasSuffix(".zip") },
            { $0.name.lowercased().hasSuffix(".dmg") },
        ]

        for predicate in priorityChecks {
            if let match = assets.first(where: predicate) {
                return match
            }
        }
        return nil
    }

    private nonisolated static func parseVersionComponents(_ raw: String) -> [Int] {
        let normalized = normalizeVersion(raw)
        let core = normalized.split(separator: "-", maxSplits: 1).first.map(String.init) ?? normalized
        return core.split(separator: ".").map { segment in
            let digits = segment.prefix { $0.isNumber }
            return Int(digits) ?? 0
        }
    }

    private nonisolated static func currentHostArch() -> String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }

    private nonisolated static func formatReleaseNotes(_ raw: String) -> String {
        let lines = raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let limited = lines.prefix(10).joined(separator: "\n")
        if limited.count > 480 {
            return String(limited.prefix(479)) + "…"
        }
        return limited
    }

    // MARK: - Networking & Extraction

    private func fetchLatestRelease() async throws -> AppUpdateRelease? {
        var request = URLRequest(url: Self.latestReleaseURL)
        request.httpMethod = "GET"
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Touchmine/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw NSError(domain: "TouchmineUpdater", code: 1, userInfo: [NSLocalizedDescriptionKey: "GitHub API returned an unexpected status."])
        }

        let payload = try JSONDecoder().decode(GitHubReleasePayload.self, from: data)
        if payload.draft == true || payload.prerelease == true {
            return nil
        }

        guard let asset = Self.selectBestAsset(from: payload.assets) else {
            return nil
        }

        let version = Self.normalizeVersion(payload.tagName)
        return AppUpdateRelease(
            tagName: payload.tagName,
            version: version,
            title: payload.name ?? "Touchmine v\(version)",
            releaseNotes: payload.body ?? "",
            htmlURL: payload.htmlURL,
            downloadAsset: asset
        )
    }

    private func downloadFile(from url: URL, to destination: URL) async throws {
        var request = URLRequest(url: url)
        request.setValue("Touchmine/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let (tempURL, response) = try await session.download(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw NSError(domain: "TouchmineUpdater", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to download update archive."])
        }

        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        try fm.moveItem(at: tempURL, to: destination)
    }

    private nonisolated static func extractAppBundle(from assetURL: URL, stagingDir: URL) throws -> URL {
        let fm = FileManager.default
        let extractDir = stagingDir.appendingPathComponent("extracted", isDirectory: true)
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)

        let ext = assetURL.pathExtension.lowercased()
        if ext == "zip" {
            try runSync("/usr/bin/ditto", arguments: ["-xk", assetURL.path, extractDir.path])
        } else if ext == "dmg" {
            let mountDir = stagingDir.appendingPathComponent("mount", isDirectory: true)
            try fm.createDirectory(at: mountDir, withIntermediateDirectories: true)
            try runSync("/usr/bin/hdiutil", arguments: [
                "attach", assetURL.path,
                "-nobrowse", "-readonly", "-quiet",
                "-mountpoint", mountDir.path,
            ])
            defer {
                _ = try? runSync("/usr/bin/hdiutil", arguments: ["detach", mountDir.path, "-quiet", "-force"])
            }
            guard let mountedApp = findAppBundle(in: mountDir) else {
                throw NSError(domain: "TouchmineUpdater", code: 3, userInfo: [NSLocalizedDescriptionKey: "No .app bundle found inside the downloaded DMG."])
            }
            let copiedApp = extractDir.appendingPathComponent(mountedApp.lastPathComponent)
            try runSync("/usr/bin/ditto", arguments: [mountedApp.path, copiedApp.path])
        } else {
            throw NSError(domain: "TouchmineUpdater", code: 4, userInfo: [NSLocalizedDescriptionKey: "Unsupported update archive format."])
        }

        guard let appURL = findAppBundle(in: extractDir) else {
            throw NSError(domain: "TouchmineUpdater", code: 5, userInfo: [NSLocalizedDescriptionKey: "No .app bundle found in the downloaded update."])
        }

        // Verify the extracted bundle actually contains an executable before replacing the installed app.
        let macOSDir = appURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let executables = (try? fm.contentsOfDirectory(at: macOSDir, includingPropertiesForKeys: nil)) ?? []
        guard !executables.isEmpty else {
            throw NSError(domain: "TouchmineUpdater", code: 6, userInfo: [NSLocalizedDescriptionKey: "Downloaded app bundle is missing its executable."])
        }

        return appURL
    }

    private nonisolated static func findAppBundle(in directory: URL) -> URL? {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return nil
        }
        if let direct = items.first(where: { $0.pathExtension.lowercased() == "app" }) {
            return direct
        }
        for item in items {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: item.path, isDirectory: &isDir), isDir.boolValue {
                if let nested = findAppBundle(in: item) {
                    return nested
                }
            }
        }
        return nil
    }

    private nonisolated static func resolveInstallDestination(
        currentBundleURL: URL,
        extractedAppName: String
    ) -> URL {
        let parentDir = currentBundleURL.deletingLastPathComponent()
        // If running inside /Applications (or another folder) under an older name like TouchLyrics.app,
        // upgrade smoothly to the new app bundle name (Touchmine.app) in the same folder.
        if currentBundleURL.lastPathComponent != extractedAppName {
            return parentDir.appendingPathComponent(extractedAppName)
        }
        return currentBundleURL
    }

    private nonisolated static func launchDetachedSwapAndRelaunch(
        currentPID: Int32,
        extractedAppURL: URL,
        targetAppURL: URL,
        legacyAppURL: URL?,
        stagingDir: URL
    ) throws {
        let scriptURL = stagingDir.appendingPathComponent("apply_update.sh")
        let script = """
        #!/bin/sh
        set -e
        PID="$1"
        NEW_APP="$2"
        TARGET_APP="$3"
        LEGACY_APP="$4"
        STAGING_DIR="$5"

        # Wait up to 10s for the running Touchmine process to exit cleanly.
        COUNT=0
        while kill -0 "$PID" 2>/dev/null; do
            COUNT=$((COUNT + 1))
            if [ "$COUNT" -ge 50 ]; then
                break
            fi
            sleep 0.2
        done

        xattr -dr com.apple.quarantine "$NEW_APP" 2>/dev/null || true

        BACKUP_APP="${STAGING_DIR}/backup.app"
        if [ -e "$TARGET_APP" ]; then
            mv "$TARGET_APP" "$BACKUP_APP"
        fi

        if /usr/bin/ditto "$NEW_APP" "$TARGET_APP"; then
            if [ -n "$LEGACY_APP" ] && [ "$LEGACY_APP" != "$TARGET_APP" ] && [ -e "$LEGACY_APP" ]; then
                rm -rf "$LEGACY_APP" 2>/dev/null || true
            fi
            rm -rf "$STAGING_DIR" 2>/dev/null || true
            open "$TARGET_APP"
        else
            # Restore original app if copy failed.
            if [ -e "$BACKUP_APP" ]; then
                mv "$BACKUP_APP" "$TARGET_APP" 2>/dev/null || true
            fi
            open "$TARGET_APP" 2>/dev/null || true
            exit 1
        fi
        """

        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            scriptURL.path,
            String(currentPID),
            extractedAppURL.path,
            targetAppURL.path,
            legacyAppURL?.path ?? "",
            stagingDir.path,
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    private nonisolated static func runSync(_ executable: String, arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "TouchmineUpdater", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "\(executable) exited with status \(process.terminationStatus)"])
        }
    }

    private func presentInfoAlert(title: String, message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private func presentUpdateFailureAlert(release: AppUpdateRelease, error: Error) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Automatic Update Failed"
        alert.informativeText = "\(error.localizedDescription)\n\nYou can download v\(release.version) manually from GitHub Releases."
        alert.addButton(withTitle: "Open GitHub Release")
        alert.addButton(withTitle: "Close")
        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(release.htmlURL)
        }
    }
}
