import AppKit
import Foundation

/// User-selectable playback source lock mode. Defaults to YouTube Music (Safari) [Locked].
enum PlaybackSourceMode: String, Sendable, Equatable, CaseIterable {
    case safariYouTubeMusic = "safari_ytm"
    case spotify = "spotify"
    case auto = "auto"

    var menuTitle: String {
        switch self {
        case .safariYouTubeMusic:
            return "YouTube Music (Safari) [Locked]"
        case .spotify:
            return "Spotify [Locked]"
        case .auto:
            return "Auto (Active Player)"
        }
    }
}

/// Diagnostics describing the active source lock or why playback may be unavailable.
enum MonitorDiagnostic: Sendable, Equatable {
    case ready(mode: PlaybackSourceMode, activeSource: PlaybackSource)
    case safariNotRunning
    case noYouTubeMusicTab
    case javascriptFromAppleEventsDisabled
    case automationPermissionDenied(appName: String)
    case spotifyNotRunning
    case noActiveMedia

    var touchBarMessage: String {
        switch self {
        case .ready(let mode, let activeSource):
            switch mode {
            case .safariYouTubeMusic:
                return "♪ YouTube Music (Safari)"
            case .spotify:
                return "♪ Spotify"
            case .auto:
                return activeSource == .none ? "♪ TouchLyrics (Auto)" : "♪ \(activeSource.rawValue)"
            }
        case .safariNotRunning:
            return "♪ Open YouTube Music in Safari"
        case .noYouTubeMusicTab:
            return "♪ Open music.youtube.com in Safari"
        case .javascriptFromAppleEventsDisabled:
            return "♪ Enable Safari: Allow JS from Apple Events"
        case .automationPermissionDenied(let appName):
            return "♪ Allow \(appName) Automation in Privacy"
        case .spotifyNotRunning:
            return "♪ Open Spotify"
        case .noActiveMedia:
            return "♪ No Track Playing"
        }
    }

    var menuBarMessage: String {
        switch self {
        case .ready(let mode, let activeSource):
            switch mode {
            case .safariYouTubeMusic:
                return "Locked: YouTube Music (Safari)"
            case .spotify:
                return "Locked: Spotify"
            case .auto:
                return activeSource == .none
                    ? "Auto: Listening for Active Player"
                    : "Auto: \(activeSource.rawValue)"
            }
        case .safariNotRunning:
            return "Safari Not Running (Locked to YT Music)"
        case .noYouTubeMusicTab:
            return "No music.youtube.com Tab in Safari"
        case .javascriptFromAppleEventsDisabled:
            return "Enable Safari → Develop → Allow JS from Apple Events"
        case .automationPermissionDenied(let appName):
            return "Grant \(appName) Automation Permission in System Settings"
        case .spotifyNotRunning:
            return "Spotify Not Running (Locked)"
        case .noActiveMedia:
            return "Auto: No Active Player"
        }
    }
}

/// Parses JSON responses returned by the YouTube Music Safari tab inspector script.
enum SafariYouTubeMusicParser {
    /// Parses a `PLAYING:{json}` or `PAUSED:{json}` payload from Safari into a `NowPlayingTrack`.
    static func parse(rawOutput: String, receivedAt: Date = Date()) -> NowPlayingTrack? {
        let trimmed = rawOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "NO_YTM_TAB" else { return nil }

        let jsonString: String
        let prefixPlaying: Bool?

        if trimmed.hasPrefix("PLAYING:") {
            jsonString = String(trimmed.dropFirst("PLAYING:".count))
            prefixPlaying = true
        } else if trimmed.hasPrefix("PAUSED:") {
            jsonString = String(trimmed.dropFirst("PAUSED:".count))
            prefixPlaying = false
        } else {
            jsonString = trimmed
            prefixPlaying = nil
        }

        guard let data = jsonString.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data, options: []),
              let dict = obj as? [String: Any]
        else {
            return nil
        }

        guard let rawTitle = dict["title"] as? String else { return nil }
        let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }

        let artist = (dict["artist"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let album = (dict["album"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawArtwork = (dict["artworkURL"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let artworkURL = (rawArtwork?.isEmpty == false) ? rawArtwork : nil

        let duration = doubleValue(dict["duration"]) ?? 0
        let elapsedTime = doubleValue(dict["elapsedTime"]) ?? 0

        let playing = (dict["playing"] as? Bool) ?? prefixPlaying ?? false
        let rawRate = doubleValue(dict["playbackRate"]) ?? (playing ? 1.0 : 0.0)
        let playbackRate = playing ? max(0.01, rawRate) : 0.0

        return NowPlayingTrack(
            title: title,
            artist: artist,
            album: album,
            artworkURL: artworkURL,
            duration: max(0, duration),
            elapsedTime: max(0, elapsedTime),
            playbackRate: playbackRate,
            timestamp: receivedAt,
            source: .safariYouTubeMusic
        )
    }

    private static func doubleValue(_ value: Any?) -> Double? {
        guard let value else { return nil }
        if let d = value as? Double { return d.isFinite ? d : nil }
        if let i = value as? Int { return Double(i) }
        if let n = value as? NSNumber {
            let d = n.doubleValue
            return d.isFinite ? d : nil
        }
        if let s = value as? String, let d = Double(s) {
            return d.isFinite ? d : nil
        }
        return nil
    }
}

/// Stateful parser for NDJSON lines emitted by `media-control stream` (used in `auto` mode when installed).
struct MediaControlStreamParser: Sendable {
    private var title: String?
    private var artist: String?
    private var album: String?
    private var duration: TimeInterval = 0
    private var elapsedTime: TimeInterval = 0
    private var playbackRate: Double = 0
    private var playingFlag: Bool = false
    private var timestamp: Date = Date()

    mutating func reset() {
        title = nil
        artist = nil
        album = nil
        duration = 0
        elapsedTime = 0
        playbackRate = 0
        playingFlag = false
        timestamp = Date()
    }

    mutating func consume(line: String, receivedAt: Date = Date()) -> NowPlayingTrack?? {
        guard let data = line.data(using: .utf8),
              let jsonObject = try? JSONSerialization.jsonObject(with: data, options: []),
              let root = jsonObject as? [String: Any]
        else {
            return nil
        }

        let isDiff = (root["diff"] as? Bool) ?? false
        let payload: [String: Any]

        if let nested = root["payload"] as? [String: Any] {
            payload = nested
        } else if root["payload"] is NSNull {
            reset()
            return .some(nil)
        } else if root["title"] != nil || root["playing"] != nil || root["playbackRate"] != nil {
            payload = root
        } else {
            return nil
        }

        if !isDiff {
            reset()
        }

        if payload.isEmpty && !isDiff {
            return .some(nil)
        }

        applyStringField("title", from: payload, into: &title)
        applyStringField("artist", from: payload, into: &artist)
        applyStringField("album", from: payload, into: &album)

        if let val = payload["duration"] {
            duration = (val is NSNull) ? 0 : (Self.doubleValue(val) ?? duration)
        }

        var updatedElapsed = false
        if let val = payload["elapsedTimeNow"] {
            if val is NSNull {
                elapsedTime = 0
            } else if let num = Self.doubleValue(val) {
                elapsedTime = num
                timestamp = receivedAt
                updatedElapsed = true
            }
        }
        if !updatedElapsed, let val = payload["elapsedTime"] {
            if val is NSNull {
                elapsedTime = 0
            } else if let num = Self.doubleValue(val) {
                elapsedTime = num
                timestamp = receivedAt
            }
        }

        if let val = payload["playing"] {
            if let boolVal = val as? Bool {
                playingFlag = boolVal
            } else if val is NSNull {
                playingFlag = false
            }
        }

        if let val = payload["playbackRate"] {
            if val is NSNull {
                playbackRate = playingFlag ? 1.0 : 0.0
            } else if let num = Self.doubleValue(val) {
                playbackRate = num
                playingFlag = num > 0.001
            }
        } else if payload["playing"] != nil {
            playbackRate = playingFlag ? 1.0 : 0.0
        }

        if let val = payload["timestamp"], !(val is NSNull) {
            if let parsedDate = Self.parseDate(val) {
                timestamp = parsedDate
            }
        }

        guard let currentTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines),
              !currentTitle.isEmpty
        else {
            return .some(nil)
        }

        let track = NowPlayingTrack(
            title: currentTitle,
            artist: artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            album: album?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            duration: max(0, duration),
            elapsedTime: max(0, elapsedTime),
            playbackRate: max(0, playbackRate),
            timestamp: timestamp,
            source: .mediaControl
        )
        return .some(track)
    }

    private func applyStringField(_ key: String, from dict: [String: Any], into target: inout String?) {
        guard let value = dict[key] else { return }
        if value is NSNull {
            target = nil
        } else if let str = value as? String {
            target = str
        }
    }

    private static func doubleValue(_ value: Any) -> Double? {
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String { return Double(s) }
        return nil
    }

    private static func parseDate(_ value: Any) -> Date? {
        if let seconds = doubleValue(value) {
            return seconds > 1_000_000_000_000
                ? Date(timeIntervalSince1970: seconds / 1000.0)
                : Date(timeIntervalSince1970: seconds)
        }
        guard let str = value as? String else { return nil }

        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: str) {
            return date
        }

        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: str)
    }
}

/// Monitors Now Playing metadata & timing according to the active `PlaybackSourceMode`:
/// - `safariYouTubeMusic` (default): strictly locked to `music.youtube.com` tabs in Safari.
/// - `spotify`: strictly locked to the Spotify desktop app.
/// - `auto`: uses `media-control stream` if available, otherwise picks the actively playing
///   player across YouTube Music (Safari), Spotify, and Apple Music.
@MainActor
final class NowPlayingMonitor {
    enum PlaybackCommand: String, Sendable {
        case togglePlayPause
        case nextTrack
        case previousTrack
    }

    var onTrackUpdate: ((NowPlayingTrack?) -> Void)?
    var onDiagnosticChange: ((MonitorDiagnostic) -> Void)?

    private(set) var sourceMode: PlaybackSourceMode

    private let streamQueue = DispatchQueue(label: "com.touchlyrics.mediacontrol.stream", qos: .utility)
    private var mediaControlPath: String?
    private var streamProcess: Process?
    private var streamPipe: Pipe?

    private var pollTimer: Timer?
    private var isPolling = false
    private var isRunning = false
    private var lastDiagnostic: MonitorDiagnostic
    private var activeAutoSource: PlaybackSource = .none

    init(sourceMode: PlaybackSourceMode = .safariYouTubeMusic) {
        self.sourceMode = sourceMode
        self.lastDiagnostic = .ready(mode: sourceMode, activeSource: .none)
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        configurePipelineForCurrentMode()
    }

    func stop() {
        isRunning = false
        stopAllPipelines()
    }

    /// Switches between YouTube Music (Safari) [Locked], Spotify [Locked], and Auto.
    func setSourceMode(_ mode: PlaybackSourceMode) {
        guard sourceMode != mode else { return }
        sourceMode = mode
        activeAutoSource = .none

        guard isRunning else {
            emitDiagnostic(.ready(mode: mode, activeSource: .none))
            return
        }

        stopAllPipelines()
        emitDiagnostic(.ready(mode: mode, activeSource: .none))
        configurePipelineForCurrentMode()
    }

    /// Forces an immediate poll for the active source mode.
    func pollNow() {
        guard isRunning else { return }
        if sourceMode == .auto, streamProcess != nil {
            return
        }
        pollOnceForCurrentMode()
    }

    /// Sends Play/Pause, Next, or Previous strictly to the locked source (or active Auto source).
    func sendCommand(_ command: PlaybackCommand) {
        switch sourceMode {
        case .safariYouTubeMusic:
            sendSafariYouTubeMusicCommand(command)
        case .spotify:
            sendAppAppleScriptCommand(command, appName: "Spotify", bundleID: "com.spotify.client")
        case .auto:
            if let path = mediaControlPath, streamProcess != nil {
                sendMediaControlCommand(command, binaryPath: path)
                return
            }
            switch activeAutoSource {
            case .safariYouTubeMusic:
                sendSafariYouTubeMusicCommand(command)
            case .spotify:
                sendAppAppleScriptCommand(command, appName: "Spotify", bundleID: "com.spotify.client")
            case .appleMusic:
                sendAppAppleScriptCommand(command, appName: "Music", bundleID: "com.apple.Music")
            case .mediaControl:
                if let path = mediaControlPath {
                    sendMediaControlCommand(command, binaryPath: path)
                }
            case .none:
                if isAppRunning(bundleIdentifier: "com.apple.Safari") {
                    sendSafariYouTubeMusicCommand(command)
                } else if isAppRunning(bundleIdentifier: "com.spotify.client") {
                    sendAppAppleScriptCommand(command, appName: "Spotify", bundleID: "com.spotify.client")
                } else if isAppRunning(bundleIdentifier: "com.apple.Music") {
                    sendAppAppleScriptCommand(command, appName: "Music", bundleID: "com.apple.Music")
                }
            }
        }
    }

    // MARK: - Pipeline Lifecycle

    private func configurePipelineForCurrentMode() {
        switch sourceMode {
        case .safariYouTubeMusic, .spotify:
            startPollingTimer()
        case .auto:
            mediaControlPath = Self.locateMediaControlBinary()
            if let path = mediaControlPath {
                startMediaControlStream(binaryPath: path)
            } else {
                startPollingTimer()
            }
        }
    }

    private func stopAllPipelines() {
        pollTimer?.invalidate()
        pollTimer = nil
        isPolling = false
        stopMediaControlStream()
    }

    private func startPollingTimer() {
        guard pollTimer == nil else { return }
        pollOnceForCurrentMode()

        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pollOnceForCurrentMode()
            }
        }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func isAppRunning(bundleIdentifier: String) -> Bool {
        NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier == bundleIdentifier
        }
    }

    private func emitDiagnostic(_ diagnostic: MonitorDiagnostic) {
        guard diagnostic != lastDiagnostic else { return }
        lastDiagnostic = diagnostic
        onDiagnosticChange?(diagnostic)
    }

    // MARK: - Polling Dispatch

    private func pollOnceForCurrentMode() {
        guard isRunning, !isPolling else { return }

        switch sourceMode {
        case .safariYouTubeMusic:
            pollSafariYouTubeMusicLocked()
        case .spotify:
            pollSpotifyLocked()
        case .auto:
            pollAutoPlayers()
        }
    }

    private func pollSafariYouTubeMusicLocked() {
        guard isAppRunning(bundleIdentifier: "com.apple.Safari") else {
            emitDiagnostic(.safariNotRunning)
            onTrackUpdate?(nil)
            return
        }

        isPolling = true
        Task.detached(priority: .utility) { [weak self] in
            let outcome = Self.querySafariYouTubeMusic()
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isPolling = false
                guard self.isRunning, self.sourceMode == .safariYouTubeMusic else { return }

                switch outcome {
                case .track(let track):
                    self.emitDiagnostic(.ready(mode: .safariYouTubeMusic, activeSource: .safariYouTubeMusic))
                    self.onTrackUpdate?(track)
                case .emptyTab:
                    self.emitDiagnostic(.ready(mode: .safariYouTubeMusic, activeSource: .none))
                    self.onTrackUpdate?(nil)
                case .noYouTubeMusicTab:
                    self.emitDiagnostic(.noYouTubeMusicTab)
                    self.onTrackUpdate?(nil)
                case .javascriptDisabled:
                    self.emitDiagnostic(.javascriptFromAppleEventsDisabled)
                    self.onTrackUpdate?(nil)
                case .permissionDenied:
                    self.emitDiagnostic(.automationPermissionDenied(appName: "Safari"))
                    self.onTrackUpdate?(nil)
                case .failed:
                    self.onTrackUpdate?(nil)
                }
            }
        }
    }

    private func pollSpotifyLocked() {
        guard isAppRunning(bundleIdentifier: "com.spotify.client") else {
            emitDiagnostic(.spotifyNotRunning)
            onTrackUpdate?(nil)
            return
        }

        isPolling = true
        Task.detached(priority: .utility) { [weak self] in
            let outcome = Self.querySpotify()
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isPolling = false
                guard self.isRunning, self.sourceMode == .spotify else { return }

                switch outcome {
                case .track(let track):
                    self.emitDiagnostic(.ready(mode: .spotify, activeSource: .spotify))
                    self.onTrackUpdate?(track)
                case .stopped:
                    self.emitDiagnostic(.ready(mode: .spotify, activeSource: .none))
                    self.onTrackUpdate?(nil)
                case .permissionDenied:
                    self.emitDiagnostic(.automationPermissionDenied(appName: "Spotify"))
                    self.onTrackUpdate?(nil)
                case .failed:
                    self.onTrackUpdate?(nil)
                }
            }
        }
    }

    private func pollAutoPlayers() {
        let safariRunning = isAppRunning(bundleIdentifier: "com.apple.Safari")
        let spotifyRunning = isAppRunning(bundleIdentifier: "com.spotify.client")
        let musicRunning = isAppRunning(bundleIdentifier: "com.apple.Music")

        guard safariRunning || spotifyRunning || musicRunning else {
            activeAutoSource = .none
            emitDiagnostic(.noActiveMedia)
            onTrackUpdate?(nil)
            return
        }

        isPolling = true
        Task.detached(priority: .utility) { [weak self] in
            var candidates: [NowPlayingTrack] = []

            if safariRunning, case .track(let ytmTrack) = Self.querySafariYouTubeMusic() {
                candidates.append(ytmTrack)
            }
            if spotifyRunning, case .track(let spotifyTrack) = Self.querySpotify() {
                candidates.append(spotifyTrack)
            }
            if musicRunning, let musicTrack = Self.queryAppleMusic() {
                candidates.append(musicTrack)
            }

            let chosen = candidates.first(where: { $0.isPlaying }) ?? candidates.first

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isPolling = false
                guard self.isRunning, self.sourceMode == .auto else { return }

                if let chosen {
                    self.activeAutoSource = chosen.source
                    self.emitDiagnostic(.ready(mode: .auto, activeSource: chosen.source))
                    self.onTrackUpdate?(chosen)
                } else {
                    self.activeAutoSource = .none
                    self.emitDiagnostic(.noActiveMedia)
                    self.onTrackUpdate?(nil)
                }
            }
        }
    }

    // MARK: - Playback Commands

    private func sendSafariYouTubeMusicCommand(_ command: PlaybackCommand) {
        guard isAppRunning(bundleIdentifier: "com.apple.Safari") else { return }

        let jsAction: String
        switch command {
        case .togglePlayPause: jsAction = Self.jsTogglePlayPause
        case .nextTrack: jsAction = Self.jsNextTrack
        case .previousTrack: jsAction = Self.jsPreviousTrack
        }

        Task.detached(priority: .userInitiated) {
            _ = Self.runOsaScript(Self.appleScriptCommandYouTubeMusic, arguments: [jsAction])
            try? await Task.sleep(for: .milliseconds(220))
            await MainActor.run { [weak self] in
                self?.pollNow()
            }
        }
    }

    private func sendAppAppleScriptCommand(
        _ command: PlaybackCommand,
        appName: String,
        bundleID: String
    ) {
        guard isAppRunning(bundleIdentifier: bundleID) else { return }

        let action: String
        switch command {
        case .togglePlayPause: action = "playpause"
        case .nextTrack: action = "next track"
        case .previousTrack: action = "previous track"
        }

        let script = "tell application \"\(appName)\" to \(action)"
        Task.detached(priority: .userInitiated) {
            _ = Self.runOsaScript(script, arguments: [])
            try? await Task.sleep(for: .milliseconds(220))
            await MainActor.run { [weak self] in
                self?.pollNow()
            }
        }
    }

    private func sendMediaControlCommand(_ command: PlaybackCommand, binaryPath: String) {
        let subcommand: String
        switch command {
        case .togglePlayPause: subcommand = "toggle-play-pause"
        case .nextTrack: subcommand = "next-track"
        case .previousTrack: subcommand = "previous-track"
        }
        Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: binaryPath)
            process.arguments = [subcommand]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try? process.run()
            process.waitUntilExit()
        }
    }

    // MARK: - media-control Stream (Auto Mode)

    private static func locateMediaControlBinary() -> String? {
        var candidates: [String] = []
        if let bundled = Bundle.main.path(forResource: "media-control", ofType: nil) {
            candidates.append(bundled)
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/media-control",
            "/usr/local/bin/media-control",
            "/usr/bin/media-control",
        ])
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                candidates.append("\(dir)/media-control")
            }
        }
        let fm = FileManager.default
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    private func startMediaControlStream(binaryPath: String) {
        stopMediaControlStream()

        let process = Process()
        let stdoutPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: binaryPath)
        process.arguments = ["stream"]
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice

        final class StreamBufferBox: @unchecked Sendable {
            var buffer = Data()
            var parser = MediaControlStreamParser()
        }
        let stateBox = StreamBufferBox()

        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return
            }

            self?.streamQueue.async {
                stateBox.buffer.append(chunk)
                let newline = UInt8(ascii: "\n")

                while let nlIndex = stateBox.buffer.firstIndex(of: newline) {
                    let lineData = stateBox.buffer.subdata(in: stateBox.buffer.startIndex..<nlIndex)
                    stateBox.buffer.removeSubrange(stateBox.buffer.startIndex...nlIndex)

                    guard let line = String(data: lineData, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                          !line.isEmpty
                    else { continue }

                    if let parsedUpdate = stateBox.parser.consume(line: line, receivedAt: Date()) {
                        Task { @MainActor [weak self] in
                            guard let self, self.isRunning, self.sourceMode == .auto else { return }
                            self.activeAutoSource = parsedUpdate?.source ?? .none
                            self.emitDiagnostic(.ready(mode: .auto, activeSource: self.activeAutoSource))
                            self.onTrackUpdate?(parsedUpdate)
                        }
                    }
                }
            }
        }

        process.terminationHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, self.sourceMode == .auto else { return }
                self.stopMediaControlStream()
                self.startPollingTimer()
            }
        }

        do {
            try process.run()
            self.streamProcess = process
            self.streamPipe = stdoutPipe
        } catch {
            stopMediaControlStream()
            startPollingTimer()
        }
    }

    private func stopMediaControlStream() {
        streamPipe?.fileHandleForReading.readabilityHandler = nil
        if let process = streamProcess, process.isRunning {
            process.terminate()
        }
        streamProcess = nil
        streamPipe = nil
    }

    // MARK: - Player Queries

    private enum SafariQueryOutcome: Sendable {
        case track(NowPlayingTrack)
        case emptyTab
        case noYouTubeMusicTab
        case javascriptDisabled
        case permissionDenied
        case failed
    }

    private enum SpotifyQueryOutcome: Sendable {
        case track(NowPlayingTrack)
        case stopped
        case permissionDenied
        case failed
    }

    private nonisolated static func querySafariYouTubeMusic() -> SafariQueryOutcome {
        let result = runOsaScript(appleScriptQueryYouTubeMusic, arguments: [jsInspectYouTubeMusic])
        let capturedAt = Date()

        if result.exitCode != 0 {
            let errLower = result.stderr.lowercased()
            if errLower.contains("allow javascript from apple events") {
                return .javascriptDisabled
            }
            if errLower.contains("not authorized") || errLower.contains("-1743") {
                return .permissionDenied
            }
            return .failed
        }

        let trimmed = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "NO_YTM_TAB" {
            return .noYouTubeMusicTab
        }
        if trimmed.isEmpty {
            return .emptyTab
        }

        if let track = SafariYouTubeMusicParser.parse(rawOutput: trimmed, receivedAt: capturedAt) {
            return .track(track)
        }
        return .emptyTab
    }

    private nonisolated static func querySpotify() -> SpotifyQueryOutcome {
        let script = """
        tell application "Spotify"
            if player state is stopped then return ""
            set st to (player state as string)
            set trName to name of current track
            set trArtist to artist of current track
            set trAlbum to album of current track
            set trArt to ""
            try
                set trArt to artwork url of current track
            end try
            set trDur to duration of current track
            set trPos to player position
            return st & "|||" & trName & "|||" & trArtist & "|||" & trAlbum & "|||" & trArt & "|||" & (trDur as string) & "|||" & (trPos as string)
        end tell
        """
        let result = runOsaScript(script, arguments: [])
        let capturedAt = Date()

        if result.exitCode != 0 {
            let errLower = result.stderr.lowercased()
            if errLower.contains("not authorized") || errLower.contains("-1743") {
                return .permissionDenied
            }
            return .failed
        }

        let output = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !output.isEmpty else { return .stopped }

        if let track = parseAppleScriptOutput(
            output,
            source: .spotify,
            durationInMilliseconds: true,
            capturedAt: capturedAt
        ) {
            return .track(track)
        }
        return .stopped
    }

    private nonisolated static func queryAppleMusic() -> NowPlayingTrack? {
        let script = """
        tell application "Music"
            if player state is stopped then return ""
            set st to (player state as string)
            set trName to name of current track
            set trArtist to artist of current track
            set trAlbum to album of current track
            set trDur to duration of current track
            set trPos to player position
            return st & "|||" & trName & "|||" & trArtist & "|||" & trAlbum & "||||||" & (trDur as string) & "|||" & (trPos as string)
        end tell
        """
        let result = runOsaScript(script, arguments: [])
        guard result.exitCode == 0 else { return nil }
        let output = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !output.isEmpty else { return nil }
        return parseAppleScriptOutput(
            output,
            source: .appleMusic,
            durationInMilliseconds: false,
            capturedAt: Date()
        )
    }

    nonisolated static func parseAppleScriptOutput(
        _ raw: String,
        source: PlaybackSource,
        durationInMilliseconds: Bool,
        capturedAt: Date = Date()
    ) -> NowPlayingTrack? {
        let parts = raw.components(separatedBy: "|||")
        guard parts.count >= 7 else { return nil }

        let state = parts[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let title = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }

        let artist = parts[2].trimmingCharacters(in: .whitespacesAndNewlines)
        let album = parts[3].trimmingCharacters(in: .whitespacesAndNewlines)
        let rawArtwork = parts[4].trimmingCharacters(in: .whitespacesAndNewlines)
        let artworkURL = rawArtwork.isEmpty ? nil : rawArtwork

        let rawDuration = Double(parts[5].replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        let duration = durationInMilliseconds ? (rawDuration / 1000.0) : rawDuration
        let elapsed = Double(parts[6].replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        let rate = (state == "playing") ? 1.0 : 0.0

        return NowPlayingTrack(
            title: title,
            artist: artist,
            album: album,
            artworkURL: artworkURL,
            duration: max(0, duration),
            elapsedTime: max(0, elapsed),
            playbackRate: rate,
            timestamp: capturedAt,
            source: source
        )
    }

    // MARK: - AppleScript & JavaScript Payloads

    private struct ScriptResult: Sendable {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    private nonisolated static let appleScriptQueryYouTubeMusic = """
    on run argv
        set jsCode to item 1 of argv
        tell application "Safari"
            set foundTab to false
            set fallbackPayload to ""
            repeat with w in windows
                repeat with t in tabs of w
                    set tabURL to ""
                    try
                        set tabURL to (URL of t as string)
                    end try
                    if tabURL contains "music.youtube.com" then
                        set foundTab to true
                        set jsResult to (do JavaScript jsCode in t)
                        if jsResult is not missing value then
                            set resultText to (jsResult as string)
                            if resultText is not "" then
                                if resultText starts with "PLAYING:" then
                                    return resultText
                                else if fallbackPayload is "" then
                                    set fallbackPayload to resultText
                                end if
                            end if
                        end if
                    end if
                end repeat
            end repeat
            if fallbackPayload is not "" then
                return fallbackPayload
            end if
            if foundTab then
                return ""
            end if
            return "NO_YTM_TAB"
        end tell
    end run
    """

    private nonisolated static let appleScriptCommandYouTubeMusic = """
    on run argv
        set jsCode to item 1 of argv
        tell application "Safari"
            set firstYTMTab to missing value
            repeat with w in windows
                repeat with t in tabs of w
                    set tabURL to ""
                    try
                        set tabURL to (URL of t as string)
                    end try
                    if tabURL contains "music.youtube.com" then
                        if firstYTMTab is missing value then
                            set firstYTMTab to t
                        end if
                        set isPlaying to (do JavaScript "(() => { const v = document.querySelector('video'); return v && !v.paused && !v.ended ? '1' : '0'; })()" in t)
                        if (isPlaying as string) is "1" then
                            do JavaScript jsCode in t
                            return "OK"
                        end if
                    end if
                end repeat
            end repeat
            if firstYTMTab is not missing value then
                do JavaScript jsCode in firstYTMTab
                return "OK"
            end if
            return ""
        end tell
    end run
    """

    private nonisolated static let jsInspectYouTubeMusic = """
    (() => {
      const video = document.querySelector('video');
      const ms = (navigator.mediaSession && navigator.mediaSession.metadata) || null;

      const isAd = Boolean(
        document.querySelector('.ad-showing, ytmusic-player-bar[is-advertisement]')
      );
      if (isAd) return '';

      const titleEl = document.querySelector('ytmusic-player-bar .title.ytmusic-player-bar');
      const domTitle = (titleEl && titleEl.textContent) ? titleEl.textContent.trim() : '';

      const bylineEl = document.querySelector('ytmusic-player-bar .byline.ytmusic-player-bar');
      let domArtist = '';
      let domAlbum = '';
      if (bylineEl && bylineEl.textContent) {
        const parts = bylineEl.textContent
          .split('•')
          .map(s => s.trim())
          .filter(Boolean);
        if (parts.length >= 1) domArtist = parts[0];
        if (
          parts.length >= 2 &&
          !/^\\d{4}$/.test(parts[1]) &&
          !/\\b(views|plays|subscribers)\\b/i.test(parts[1])
        ) {
          domAlbum = parts[1];
        }
      }

      const rawPageTitle = (document.title || '')
        .replace(/\\s*-\\s*YouTube Music\\s*$/i, '')
        .trim();
      const fallbackPageTitle = rawPageTitle === 'YouTube Music' ? '' : rawPageTitle;

      const title = (domTitle || (ms && ms.title) || fallbackPageTitle || '').trim();
      const artist = (domArtist || (ms && ms.artist) || '').trim();
      const album = (domAlbum || (ms && ms.album) || '').trim();

      const domImg = document.querySelector(
        'ytmusic-player-bar img.image.ytmusic-player-bar, ytmusic-player-bar .thumbnail-image-wrapper img'
      );
      let artworkURL = '';
      if (domImg && domImg.src && /^https?:\\/\\//i.test(domImg.src)) {
        artworkURL = domImg.src.replace(/=w\\d+-h\\d+/, '=w120-h120');
      } else if (ms && Array.isArray(ms.artwork) && ms.artwork.length > 0) {
        const bestArt = ms.artwork[ms.artwork.length - 1];
        if (bestArt && bestArt.src && /^https?:\\/\\//i.test(bestArt.src)) {
          artworkURL = bestArt.src.replace(/=w\\d+-h\\d+/, '=w120-h120');
        }
      }

      if (!title) return '';

      const hasVideo = Boolean(video);
      const playing = hasVideo ? (!video.paused && !video.ended) : false;
      const duration = (hasVideo && Number.isFinite(video.duration)) ? video.duration : 0;
      const elapsedTime = (hasVideo && Number.isFinite(video.currentTime)) ? video.currentTime : 0;
      const playbackRate = playing
        ? (Number.isFinite(video.playbackRate) && video.playbackRate > 0 ? video.playbackRate : 1)
        : 0;

      const payload = JSON.stringify({
        title,
        artist,
        album,
        artworkURL,
        duration,
        elapsedTime,
        playbackRate,
        playing
      });

      return (playing ? 'PLAYING:' : 'PAUSED:') + payload;
    })()
    """

    private nonisolated static let jsTogglePlayPause = """
    (() => {
      const btn = document.querySelector('ytmusic-player-bar #play-pause-button');
      if (btn) { btn.click(); return 'OK'; }
      const v = document.querySelector('video');
      if (v) { if (v.paused) { v.play(); } else { v.pause(); } return 'OK'; }
      return '';
    })()
    """

    private nonisolated static let jsNextTrack = """
    (() => {
      const btn = document.querySelector('ytmusic-player-bar .next-button');
      if (btn) { btn.click(); return 'OK'; }
      return '';
    })()
    """

    private nonisolated static let jsPreviousTrack = """
    (() => {
      const btn = document.querySelector('ytmusic-player-bar .previous-button');
      if (btn) { btn.click(); return 'OK'; }
      return '';
    })()
    """

    private nonisolated static func runOsaScript(_ script: String, arguments: [String]) -> ScriptResult {
        let process = Process()
        let outPipe = Pipe()
        let errPipe = Pipe()

        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script] + arguments
        process.standardOutput = outPipe
        process.standardError = errPipe

        do {
            try process.run()
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return ScriptResult(
                exitCode: process.terminationStatus,
                stdout: String(data: outData, encoding: .utf8) ?? "",
                stderr: String(data: errData, encoding: .utf8) ?? ""
            )
        } catch {
            return ScriptResult(exitCode: -1, stdout: "", stderr: error.localizedDescription)
        }
    }
}
