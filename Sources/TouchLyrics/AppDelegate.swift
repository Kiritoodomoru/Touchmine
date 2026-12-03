import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var lockStatusMenuItem: NSMenuItem?
    private var nowPlayingMenuItem: NSMenuItem?
    private var syncOffsetStatusMenuItem: NSMenuItem?
    private var toggleLyricsMenuItem: NSMenuItem?
    private var sourceModeMenuItems: [PlaybackSourceMode: NSMenuItem] = [:]

    private let spectrumAnalyzer = AudioSpectrumAnalyzer()
    private lazy var touchBarManager = TouchBarManager(spectrumAnalyzer: spectrumAnalyzer)
    private let nowPlayingMonitor = NowPlayingMonitor()
    private let lrclibService = LRCLIBService()
    private let artworkService = ArtworkService()
    private lazy var syncController = LyricsSyncController(
        monitor: nowPlayingMonitor,
        lrclib: lrclibService,
        artworkService: artworkService,
        touchBar: touchBarManager
    )

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        setupStatusBarMenu()

        syncController.onStatusChange = { [weak self] track, lyrics, diagnostic, offset, isDJMode in
            self?.updateMenuStatus(
                track: track,
                lyrics: lyrics,
                diagnostic: diagnostic,
                offset: offset,
                isDJMode: isDJMode
            )
        }

        spectrumAnalyzer.start()
        touchBarManager.setVisible(true)
        updateToggleMenuState()
        updateSourceModeMenuState()

        syncController.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        syncController.stop()
        spectrumAnalyzer.stop()
    }

    // MARK: - Menu Bar Setup

    private func setupStatusBarMenu() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            if let symbol = NSImage(systemSymbolName: "music.note", accessibilityDescription: "TouchLyrics") {
                symbol.isTemplate = true
                button.image = symbol
            } else {
                button.title = "♪"
            }
            button.toolTip = "TouchLyrics — Live Touch Bar Lyrics"
        }

        let menu = NSMenu()
        menu.autoenablesItems = false

        let lockHeader = NSMenuItem(title: "Locked: YouTube Music (Safari)", action: nil, keyEquivalent: "")
        lockHeader.isEnabled = false
        menu.addItem(lockHeader)
        self.lockStatusMenuItem = lockHeader

        let statusHeader = NSMenuItem(title: "Waiting for Playback…", action: nil, keyEquivalent: "")
        statusHeader.isEnabled = false
        menu.addItem(statusHeader)
        self.nowPlayingMenuItem = statusHeader

        menu.addItem(.separator())

        let sourceMenu = NSMenu(title: "Playback Source")
        sourceModeMenuItems.removeAll()
        for mode in PlaybackSourceMode.allCases {
            let modeItem = NSMenuItem(
                title: mode.menuTitle,
                action: #selector(handleSelectSourceMode(_:)),
                keyEquivalent: ""
            )
            modeItem.target = self
            modeItem.representedObject = mode.rawValue
            sourceMenu.addItem(modeItem)
            sourceModeMenuItems[mode] = modeItem
        }
        let sourceRoot = NSMenuItem(title: "Playback Source", action: nil, keyEquivalent: "")
        sourceRoot.submenu = sourceMenu
        menu.addItem(sourceRoot)

        menu.addItem(.separator())

        let toggleItem = NSMenuItem(
            title: "Toggle Touch Bar Lyrics",
            action: #selector(handleToggleTouchBarLyrics),
            keyEquivalent: "t"
        )
        toggleItem.target = self
        menu.addItem(toggleItem)
        self.toggleLyricsMenuItem = toggleItem

        let expandItem = NSMenuItem(
            title: "Expand Full-Width Touch Bar",
            action: #selector(handleExpandFullWidth),
            keyEquivalent: "e"
        )
        expandItem.target = self
        menu.addItem(expandItem)

        let refreshItem = NSMenuItem(
            title: "Refresh Lyrics",
            action: #selector(handleRefreshLyrics),
            keyEquivalent: "r"
        )
        refreshItem.target = self
        menu.addItem(refreshItem)

        menu.addItem(.separator())

        let syncMenu = NSMenu(title: "Lyric Sync Offset")
        let offsetStatus = NSMenuItem(title: "Current Offset: 0.0s", action: nil, keyEquivalent: "")
        offsetStatus.isEnabled = false
        syncMenu.addItem(offsetStatus)
        self.syncOffsetStatusMenuItem = offsetStatus

        syncMenu.addItem(.separator())

        let earlierItem = NSMenuItem(
            title: "Advance Lyrics (+0.1s)  [Wave Right]",
            action: #selector(handleAdvanceLyrics),
            keyEquivalent: "+"
        )
        earlierItem.target = self
        syncMenu.addItem(earlierItem)

        let laterItem = NSMenuItem(
            title: "Delay Lyrics (−0.1s)  [Wave Left]",
            action: #selector(handleDelayLyrics),
            keyEquivalent: "-"
        )
        laterItem.target = self
        syncMenu.addItem(laterItem)

        let resetOffsetItem = NSMenuItem(
            title: "Reset Sync Offset (0.0s)",
            action: #selector(handleResetSyncOffset),
            keyEquivalent: "0"
        )
        resetOffsetItem.target = self
        syncMenu.addItem(resetOffsetItem)

        let syncRoot = NSMenuItem(title: "Lyric Sync Offset (0.0s)", action: nil, keyEquivalent: "")
        syncRoot.submenu = syncMenu
        menu.addItem(syncRoot)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "Quit",
            action: #selector(handleQuit),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
        self.statusItem = item
    }

    private func updateToggleMenuState() {
        toggleLyricsMenuItem?.state = touchBarManager.isVisible ? .on : .off
    }

    private func updateSourceModeMenuState() {
        let active = syncController.currentSourceMode
        for (mode, menuItem) in sourceModeMenuItems {
            menuItem.state = (mode == active) ? .on : .off
        }
    }

    private func updateMenuStatus(
        track: NowPlayingTrack?,
        lyrics: TrackLyrics,
        diagnostic: MonitorDiagnostic,
        offset: TimeInterval,
        isDJMode: Bool
    ) {
        lockStatusMenuItem?.title = diagnostic.menuBarMessage
        updateSourceModeMenuState()

        let normalized = abs(offset) < 0.001 ? 0.0 : offset
        let sign = normalized > 0 ? "+" : ""
        let formattedOffset = String(format: "%@%.1fs", sign, normalized)
        syncOffsetStatusMenuItem?.title = "Current Offset: \(formattedOffset)"
        syncOffsetStatusMenuItem?.menu?.supermenu?.items
            .first(where: { $0.submenu === syncOffsetStatusMenuItem?.menu })?
            .title = "Lyric Sync Offset (\(formattedOffset))"

        guard let track else {
            switch syncController.currentSourceMode {
            case .safariYouTubeMusic:
                nowPlayingMenuItem?.title = "No Track in YouTube Music"
            case .spotify:
                nowPlayingMenuItem?.title = "No Track in Spotify"
            case .auto:
                nowPlayingMenuItem?.title = "No Active Track"
            }
            return
        }

        let badge: String
        if isDJMode {
            badge = "DJ Mode"
        } else {
            switch lyrics {
            case .synced: badge = "Synced"
            case .plain: badge = "Plain"
            case .instrumental: badge = "Instrumental"
            case .unavailable: badge = "No Lyrics"
            }
        }

        let statePrefix = track.isPlaying ? "▶" : "❚❚"
        let displayTitle = track.artist.isEmpty ? track.title : "\(track.title) — \(track.artist)"
        let truncated = displayTitle.count > 44 ? String(displayTitle.prefix(43)) + "…" : displayTitle
        nowPlayingMenuItem?.title = "\(statePrefix) \(truncated) [\(badge)]"
    }

    // MARK: - Actions

    @objc private func handleSelectSourceMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = PlaybackSourceMode(rawValue: raw)
        else { return }
        syncController.setSourceMode(mode)
        updateSourceModeMenuState()
    }

    @objc private func handleToggleTouchBarLyrics() {
        touchBarManager.toggleVisibility()
        updateToggleMenuState()
    }

    @objc private func handleExpandFullWidth() {
        touchBarManager.presentFullWidthLyrics()
    }

    @objc private func handleRefreshLyrics() {
        syncController.refreshCurrentLyrics()
    }

    @objc private func handleAdvanceLyrics() {
        syncController.adjustSyncOffset(by: LyricsSyncController.offsetStep)
    }

    @objc private func handleDelayLyrics() {
        syncController.adjustSyncOffset(by: -LyricsSyncController.offsetStep)
    }

    @objc private func handleResetSyncOffset() {
        syncController.resetSyncOffset()
    }

    @objc private func handleQuit() {
        NSApp.terminate(nil)
    }
}
