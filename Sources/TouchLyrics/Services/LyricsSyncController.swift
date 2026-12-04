import AppKit
import Foundation

/// Persists manual per-track lyric sync offsets (in 0.1s steps) in `UserDefaults`.
struct LyricSyncOffsetStore {
    private static let defaultsKey = "com.touchlyrics.perTrackSyncOffsets"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func offset(for trackKey: String) -> TimeInterval {
        guard let map = defaults.dictionary(forKey: Self.defaultsKey) as? [String: Double],
              let stored = map[trackKey]
        else {
            return 0.0
        }
        return Self.quantize(stored)
    }

    func setOffset(_ offset: TimeInterval, for trackKey: String) {
        var map = (defaults.dictionary(forKey: Self.defaultsKey) as? [String: Double]) ?? [:]
        let quantized = Self.quantize(offset)
        if abs(quantized) < 0.001 {
            map.removeValue(forKey: trackKey)
        } else {
            map[trackKey] = quantized
        }
        defaults.set(map, forKey: Self.defaultsKey)
    }

    static func quantize(_ value: TimeInterval) -> TimeInterval {
        let clamped = min(max(value, -30.0), 30.0)
        let rounded = (clamped * 10.0).rounded() / 10.0
        return abs(rounded) < 0.001 ? 0.0 : rounded
    }
}

/// Coordinates Safari YouTube Music Now Playing updates, LRCLIB lyric fetching,
/// album artwork loading, manual per-track sync offsets, and a local 100ms interpolation timer.
@MainActor
final class LyricsSyncController {
    static let offsetStep: TimeInterval = 0.1

    private static let sourceModeDefaultsKey = "com.touchlyrics.playbackSourceMode"

    private let monitor: NowPlayingMonitor
    private let lrclib: LRCLIBService
    private let artworkService: ArtworkService
    private let touchBar: TouchBarManager
    private let offsetHUD: SyncOffsetHUD
    private let offsetStore: LyricSyncOffsetStore

    private var currentTrack: NowPlayingTrack?
    private var currentLyrics: TrackLyrics = .unavailable
    private var isLyricsResolved: Bool = false
    private(set) var isDJMode: Bool = false
    private var currentDiagnostic: MonitorDiagnostic
    private var currentArtworkURL: String?
    private var currentAccentColor: NSColor?
    private(set) var currentSyncOffset: TimeInterval = 0.0
    private var lastDisplayedLine: String = "♪ TouchLyrics"
    private var lastDisplayedPlayingState: Bool = false

    private var interpolationTimer: Timer?
    private var activeFetchTask: Task<Void, Never>?
    private var activeArtworkTask: Task<Void, Never>?

    var onStatusChange: ((NowPlayingTrack?, TrackLyrics, MonitorDiagnostic, TimeInterval, Bool) -> Void)?

    var currentSourceMode: PlaybackSourceMode {
        monitor.sourceMode
    }

    init(
        monitor: NowPlayingMonitor,
        lrclib: LRCLIBService,
        artworkService: ArtworkService,
        touchBar: TouchBarManager,
        offsetHUD: SyncOffsetHUD? = nil,
        offsetStore: LyricSyncOffsetStore = LyricSyncOffsetStore()
    ) {
        self.monitor = monitor
        self.lrclib = lrclib
        self.artworkService = artworkService
        self.touchBar = touchBar
        self.offsetHUD = offsetHUD ?? SyncOffsetHUD()
        self.offsetStore = offsetStore

        let savedRaw = UserDefaults.standard.string(forKey: Self.sourceModeDefaultsKey)
        let initialMode = savedRaw.flatMap(PlaybackSourceMode.init(rawValue:)) ?? .safariYouTubeMusic
        self.currentDiagnostic = .ready(mode: initialMode, activeSource: .none)
        monitor.setSourceMode(initialMode)

        wireCallbacks()
    }

    func setSourceMode(_ mode: PlaybackSourceMode) {
        UserDefaults.standard.set(mode.rawValue, forKey: Self.sourceModeDefaultsKey)
        currentDiagnostic = .ready(mode: mode, activeSource: .none)
        currentTrack = nil
        currentLyrics = .unavailable
        isLyricsResolved = false
        updateDJMode(false)
        currentArtworkURL = nil
        currentAccentColor = nil
        currentSyncOffset = 0.0
        touchBar.updateArtwork(nil, accentColor: nil)
        monitor.setSourceMode(mode)
        notifyStatusChange()
        render(text: currentDiagnostic.touchBarMessage, isPlaying: false, animated: true)
    }

    func start() {
        monitor.start()
        startInterpolationTimer()
    }

    func stop() {
        activeFetchTask?.cancel()
        activeFetchTask = nil
        activeArtworkTask?.cancel()
        activeArtworkTask = nil
        interpolationTimer?.invalidate()
        interpolationTimer = nil
        offsetHUD.hideImmediately()
        monitor.stop()
        touchBar.teardown()
    }

    /// Adjusts lyric timing by `delta` seconds (`+0.1` advances lyrics earlier, `-0.1` delays lyrics later),
    /// saves the offset for the current track, updates the Touch Bar immediately, and flashes the main-display HUD.
    func adjustSyncOffset(by delta: TimeInterval) {
        let nextOffset = LyricSyncOffsetStore.quantize(currentSyncOffset + delta)
        currentSyncOffset = nextOffset

        if let track = currentTrack {
            offsetStore.setOffset(nextOffset, for: track.cacheKey)
        }

        offsetHUD.show(delta: delta, totalOffset: nextOffset, accentColor: currentAccentColor)
        notifyStatusChange()
        tickInterpolation(forceUpdate: true)
    }

    /// Resets the current track's manual sync offset back to `0.0s`.
    func resetSyncOffset() {
        currentSyncOffset = 0.0
        if let track = currentTrack {
            offsetStore.setOffset(0.0, for: track.cacheKey)
        }
        offsetHUD.show(delta: 0.0, totalOffset: 0.0, accentColor: currentAccentColor)
        notifyStatusChange()
        tickInterpolation(forceUpdate: true)
    }

    /// Forces an immediate re-poll of Safari YouTube Music and a fresh LRCLIB fetch for the active track.
    func refreshCurrentLyrics() {
        monitor.pollNow()

        guard let track = currentTrack else {
            render(text: currentDiagnostic.touchBarMessage, isPlaying: false, animated: true)
            return
        }

        activeFetchTask?.cancel()
        let targetKey = track.cacheKey

        activeFetchTask = Task { [weak self] in
            guard let self else { return }
            await self.lrclib.invalidateCache(for: track)
            let fetched = await self.lrclib.fetchLyrics(for: track, forceRefresh: true)
            guard !Task.isCancelled, self.currentTrack?.cacheKey == targetKey else { return }
            self.currentLyrics = fetched
            self.isLyricsResolved = true
            self.updateDJMode(track.shouldActivateDJMode(lyrics: fetched))
            self.notifyStatusChange()
            self.tickInterpolation(forceUpdate: true)
        }
    }

    // MARK: - Private Wiring

    private func wireCallbacks() {
        monitor.onDiagnosticChange = { [weak self] diagnostic in
            guard let self else { return }
            self.currentDiagnostic = diagnostic
            self.notifyStatusChange()
            if self.currentTrack == nil {
                self.render(text: diagnostic.touchBarMessage, isPlaying: false, animated: true)
            }
        }

        monitor.onTrackUpdate = { [weak self] track in
            self?.handleTrackUpdate(track)
        }

        touchBar.onPlayPause = { [weak self] in
            self?.monitor.sendCommand(.togglePlayPause)
        }

        touchBar.onNextTrack = { [weak self] in
            self?.monitor.sendCommand(.nextTrack)
        }

        touchBar.onPreviousTrack = { [weak self] in
            self?.monitor.sendCommand(.previousTrack)
        }

        touchBar.onOffsetDecrease = { [weak self] in
            self?.adjustSyncOffset(by: -Self.offsetStep)
        }

        touchBar.onOffsetIncrease = { [weak self] in
            self?.adjustSyncOffset(by: Self.offsetStep)
        }
    }

    private func updateDJMode(_ enabled: Bool) {
        guard isDJMode != enabled else { return }
        isDJMode = enabled
        touchBar.setDJMode(enabled)
    }

    private func notifyStatusChange() {
        onStatusChange?(currentTrack, currentLyrics, currentDiagnostic, currentSyncOffset, isDJMode)
    }

    private func handleTrackUpdate(_ newTrack: NowPlayingTrack?) {
        let previousKey = currentTrack?.cacheKey
        currentTrack = newTrack

        guard let track = newTrack else {
            activeFetchTask?.cancel()
            activeFetchTask = nil
            activeArtworkTask?.cancel()
            activeArtworkTask = nil
            currentArtworkURL = nil
            currentAccentColor = nil
            currentLyrics = .unavailable
            isLyricsResolved = false
            updateDJMode(false)
            currentSyncOffset = 0.0
            touchBar.updateArtwork(nil, accentColor: nil)
            notifyStatusChange()
            render(text: currentDiagnostic.touchBarMessage, isPlaying: false, animated: true)
            return
        }

        if track.artworkURL != currentArtworkURL {
            loadArtwork(urlString: track.artworkURL, expectedTrackKey: track.cacheKey)
        }

        let trackChanged = (previousKey != track.cacheKey)
        if trackChanged {
            currentLyrics = .unavailable
            isLyricsResolved = false
            updateDJMode(track.isDJOrRemixTitle)
            currentSyncOffset = offsetStore.offset(for: track.cacheKey)
            notifyStatusChange()
            render(text: track.fallbackDisplayText, isPlaying: track.isPlaying, animated: true)
            fetchLyrics(for: track)
        } else {
            if isLyricsResolved {
                updateDJMode(track.shouldActivateDJMode(lyrics: currentLyrics))
            }
            notifyStatusChange()
            tickInterpolation(forceUpdate: false)
        }
    }

    private func loadArtwork(urlString: String?, expectedTrackKey: String) {
        activeArtworkTask?.cancel()
        currentArtworkURL = urlString

        guard let urlString, !urlString.isEmpty else {
            currentAccentColor = nil
            touchBar.updateArtwork(nil, accentColor: nil)
            return
        }

        activeArtworkTask = Task { [weak self] in
            guard let self else { return }
            let data = await self.artworkService.fetchArtworkData(for: urlString)
            guard !Task.isCancelled, self.currentTrack?.cacheKey == expectedTrackKey else { return }

            if let data, let image = NSImage(data: data) {
                let accent = ArtworkService.vibrantAccentColor(from: image)
                self.currentAccentColor = accent
                self.touchBar.updateArtwork(image, accentColor: accent)
            } else {
                self.currentAccentColor = nil
                self.touchBar.updateArtwork(nil, accentColor: nil)
            }
        }
    }

    private func fetchLyrics(for track: NowPlayingTrack) {
        activeFetchTask?.cancel()
        let targetKey = track.cacheKey

        activeFetchTask = Task { [weak self] in
            guard let self else { return }
            let fetched = await self.lrclib.fetchLyrics(for: track, forceRefresh: false)
            guard !Task.isCancelled, self.currentTrack?.cacheKey == targetKey else { return }
            self.currentLyrics = fetched
            self.isLyricsResolved = true
            self.updateDJMode(track.shouldActivateDJMode(lyrics: fetched))
            self.notifyStatusChange()
            self.tickInterpolation(forceUpdate: true)
        }
    }

    private func startInterpolationTimer() {
        guard interpolationTimer == nil else { return }

        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tickInterpolation(forceUpdate: false)
            }
        }
        timer.tolerance = 0.015
        RunLoop.main.add(timer, forMode: .common)
        interpolationTimer = timer
    }

    private func tickInterpolation(forceUpdate: Bool) {
        guard let track = currentTrack else { return }

        let basePosition = track.interpolatedPosition(at: Date())
        let adjustedPosition = max(0, basePosition + currentSyncOffset)
        let line = currentLyrics.displayLine(at: adjustedPosition, track: track)

        if forceUpdate || line != lastDisplayedLine || track.isPlaying != lastDisplayedPlayingState {
            render(text: line, isPlaying: track.isPlaying, animated: true)
        }
    }

    private func render(text: String, isPlaying: Bool, animated: Bool) {
        lastDisplayedLine = text
        lastDisplayedPlayingState = isPlaying
        touchBar.updateLyrics(text: text, isPlaying: isPlaying, animated: animated)
    }
}
