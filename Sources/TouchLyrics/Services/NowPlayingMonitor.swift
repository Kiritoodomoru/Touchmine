import AppKit
import Foundation

/// Diagnostics describing why Safari YouTube Music playback may currently be unavailable.
enum MonitorDiagnostic: Sendable, Equatable {
    case ready
    case safariNotRunning
    case noYouTubeMusicTab
    case javascriptFromAppleEventsDisabled
    case automationPermissionDenied

    var touchBarMessage: String {
        switch self {
        case .ready:
            return "♪ YouTube Music (Safari)"
        case .safariNotRunning:
            return "♪ Open YouTube Music in Safari"
        case .noYouTubeMusicTab:
            return "♪ Open music.youtube.com in Safari"
        case .javascriptFromAppleEventsDisabled:
            return "♪ Enable Safari: Allow JS from Apple Events"
        case .automationPermissionDenied:
            return "♪ Allow Safari Automation in Privacy"
        }
    }

    var menuBarMessage: String {
        switch self {
        case .ready:
            return "Locked: YouTube Music (Safari)"
        case .safariNotRunning:
            return "Safari Not Running (Locked to YT Music)"
        case .noYouTubeMusicTab:
            return "No music.youtube.com Tab in Safari"
        case .javascriptFromAppleEventsDisabled:
            return "Enable Safari → Develop → Allow JS from Apple Events"
        case .automationPermissionDenied:
            return "Grant Safari Automation Permission in System Settings"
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

/// Stateful parser for NDJSON lines emitted by `media-control stream` (kept for optional use / testing).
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

/// Strictly locked Now Playing monitor for YouTube Music (`music.youtube.com`) tabs in Safari.
/// Ignores all other applications and non-YouTube Music browser tabs even when other audio is playing.
@MainActor
final class NowPlayingMonitor {
    enum PlaybackCommand: String, Sendable {
        case togglePlayPause
        case nextTrack
        case previousTrack
    }

    var onTrackUpdate: ((NowPlayingTrack?) -> Void)?
    var onDiagnosticChange: ((MonitorDiagnostic) -> Void)?

    private var pollTimer: Timer?
    private var isPolling = false
    private var isRunning = false
    private var lastDiagnostic: MonitorDiagnostic = .ready

    func start() {
        guard !isRunning else { return }
        isRunning = true

        pollSafariYouTubeMusicOnce()

        // Poll Safari's music.youtube.com tab every 1.0s while the 100ms local timer
        // smoothly interpolates lyrics between ticks.
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pollSafariYouTubeMusicOnce()
            }
        }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    func stop() {
        isRunning = false
        pollTimer?.invalidate()
        pollTimer = nil
    }

    /// Forces an immediate poll of YouTube Music in Safari.
    func pollNow() {
        pollSafariYouTubeMusicOnce()
    }

    /// Sends Play/Pause, Next, or Previous directly to the YouTube Music tab in Safari,
    /// leaving all other audio sources untouched.
    func sendCommand(_ command: PlaybackCommand) {
        guard isSafariRunning() else { return }

        let jsAction: String
        switch command {
        case .togglePlayPause:
            jsAction = Self.jsTogglePlayPause
        case .nextTrack:
            jsAction = Self.jsNextTrack
        case .previousTrack:
            jsAction = Self.jsPreviousTrack
        }

        Task.detached(priority: .userInitiated) {
            _ = Self.runOsaScript(Self.appleScriptCommandYouTubeMusic, arguments: [jsAction])
            try? await Task.sleep(for: .milliseconds(220))
            await MainActor.run { [weak self] in
                self?.pollSafariYouTubeMusicOnce()
            }
        }
    }

    // MARK: - Safari YouTube Music Polling

    private func isSafariRunning() -> Bool {
        NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier == "com.apple.Safari"
        }
    }

    private func emitDiagnostic(_ diagnostic: MonitorDiagnostic) {
        guard diagnostic != lastDiagnostic else { return }
        lastDiagnostic = diagnostic
        onDiagnosticChange?(diagnostic)
    }

    private func pollSafariYouTubeMusicOnce() {
        guard isRunning, !isPolling else { return }

        guard isSafariRunning() else {
            emitDiagnostic(.safariNotRunning)
            onTrackUpdate?(nil)
            return
        }

        isPolling = true

        Task.detached(priority: .utility) { [weak self] in
            let result = Self.runOsaScript(
                Self.appleScriptQueryYouTubeMusic,
                arguments: [Self.jsInspectYouTubeMusic]
            )
            let capturedAt = Date()

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isPolling = false
                guard self.isRunning else { return }

                if result.exitCode != 0 {
                    let errLower = result.stderr.lowercased()
                    if errLower.contains("allow javascript from apple events") {
                        self.emitDiagnostic(.javascriptFromAppleEventsDisabled)
                    } else if errLower.contains("not authorized") || errLower.contains("-1743") {
                        self.emitDiagnostic(.automationPermissionDenied)
                    }
                    self.onTrackUpdate?(nil)
                    return
                }

                let trimmed = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed == "NO_YTM_TAB" {
                    self.emitDiagnostic(.noYouTubeMusicTab)
                    self.onTrackUpdate?(nil)
                    return
                }

                self.emitDiagnostic(.ready)
                let track = SafariYouTubeMusicParser.parse(rawOutput: trimmed, receivedAt: capturedAt)
                self.onTrackUpdate?(track)
            }
        }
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
