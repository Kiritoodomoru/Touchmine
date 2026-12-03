import AppKit

/// Controls the persistent Touch Bar Control Strip lyric view and the expanded
/// full-width system modal Touch Bar:
/// - Left: full 60x60px (30x30pt) song cover art (tapping cover in Control Strip expands full-width)
/// - Center: large borderless lyric text (tapping lyric toggles Play/Pause invisibly)
/// - Right: double-width bottom-up Bass→Mid→Treble spectrum wave (tapping left/right half adjusts sync -0.1s/+0.1s)
@MainActor
final class TouchBarManager: NSObject, NSTouchBarDelegate {
    private enum Identifier {
        static let controlStripItem = NSTouchBarItem.Identifier("com.touchlyrics.controlStrip.lyrics")
        static let modalLyrics = NSTouchBarItem.Identifier("com.touchlyrics.modal.lyrics")
    }

    private let spectrumAnalyzer: AudioSpectrumAnalyzer
    private let controlStripItem: NSCustomTouchBarItem
    private let controlStripView: TouchBarPillView

    private lazy var modalTouchBar: NSTouchBar = {
        let bar = NSTouchBar()
        bar.delegate = self
        bar.defaultItemIdentifiers = [Identifier.modalLyrics]
        return bar
    }()

    private var modalLyricsView: TouchBarPillView?

    private(set) var isVisible: Bool = false
    private var isRegisteredInSystemTray: Bool = false
    private var isModalPresented: Bool = false

    private var latestText: String = "♪ TouchLyrics"
    private var latestIsPlaying: Bool = false
    private var latestIsDJMode: Bool = false
    private var latestArtwork: NSImage?
    private var latestAccentColor: NSColor?

    var onPlayPause: (() -> Void)?
    var onNextTrack: (() -> Void)?
    var onPreviousTrack: (() -> Void)?
    var onOffsetDecrease: (() -> Void)?
    var onOffsetIncrease: (() -> Void)?

    init(spectrumAnalyzer: AudioSpectrumAnalyzer) {
        self.spectrumAnalyzer = spectrumAnalyzer
        self.controlStripView = TouchBarPillView(
            initialText: "♪ TouchLyrics",
            minWidth: 240,
            maxWidth: 430,
            djMaxWidth: 460,
            fontSize: 16.0,
            coverSize: 30.0,
            waveBarCount: 28,
            djWaveBarCount: 70,
            fillAvailableWidth: false,
            spectrumAnalyzer: spectrumAnalyzer
        )
        self.controlStripItem = NSCustomTouchBarItem(identifier: Identifier.controlStripItem)
        self.controlStripItem.view = self.controlStripView

        super.init()

        self.controlStripView.onCoverTap = { [weak self] in
            self?.presentFullWidthLyrics()
        }
        self.controlStripView.onLyricTap = { [weak self] in
            self?.onPlayPause?()
        }
        self.controlStripView.onLyricDoubleTap = { [weak self] in
            self?.onNextTrack?()
        }
        self.controlStripView.onLyricTripleTap = { [weak self] in
            self?.onPreviousTrack?()
        }
        self.controlStripView.onOffsetDecrease = { [weak self] in
            self?.onOffsetDecrease?()
        }
        self.controlStripView.onOffsetIncrease = { [weak self] in
            self?.onOffsetIncrease?()
        }
    }

    /// Shows or hides the persistent Touch Bar Control Strip lyrics view.
    func setVisible(_ visible: Bool) {
        if visible {
            showControlStripItem()
        } else {
            hideControlStripItem()
        }
    }

    /// Toggles Control Strip presence and returns the new visibility state.
    @discardableResult
    func toggleVisibility() -> Bool {
        setVisible(!isVisible)
        return isVisible
    }

    /// Updates the displayed lyric string and playback animation state.
    func updateLyrics(text: String, isPlaying: Bool, animated: Bool = true) {
        latestText = text
        latestIsPlaying = isPlaying

        controlStripView.update(text: text, isPlaying: isPlaying, animated: animated)
        modalLyricsView?.update(text: text, isPlaying: isPlaying, animated: animated)
    }

    /// Updates the album cover art and beat wave accent color across Control Strip and modal views.
    func updateArtwork(_ image: NSImage?, accentColor: NSColor?) {
        latestArtwork = image
        latestAccentColor = accentColor

        controlStripView.updateArtwork(image, accentColor: accentColor)
        modalLyricsView?.updateArtwork(image, accentColor: accentColor)
    }

    /// Toggles DJ Mode (2.5× wider wave + beat/bass lighting) across Control Strip and modal views.
    func setDJMode(_ enabled: Bool) {
        latestIsDJMode = enabled
        controlStripView.setDJMode(enabled)
        modalLyricsView?.setDJMode(enabled)
    }

    /// Presents the expanded full-width borderless lyrics Touch Bar.
    func presentFullWidthLyrics() {
        guard isVisible else { return }
        DFRSystemModalShowsCloseBoxWhenFrontMost(true)
        NSTouchBar.presentSystemModalTouchBar(
            modalTouchBar,
            systemTrayItemIdentifier: Identifier.controlStripItem.rawValue
        )
        isModalPresented = true
    }

    /// Dismisses the expanded system modal Touch Bar if currently presented.
    func dismissFullWidthLyrics() {
        guard isModalPresented else { return }
        NSTouchBar.dismissSystemModalTouchBar(modalTouchBar)
        isModalPresented = false
    }

    /// Cleans up Touch Bar Control Strip registration and animations on termination.
    func teardown() {
        controlStripView.stopAnimations()
        modalLyricsView?.stopAnimations()
        hideControlStripItem()
    }

    // MARK: - Private Helpers

    private func showControlStripItem() {
        guard !isVisible else { return }
        DFRSystemModalShowsCloseBoxWhenFrontMost(true)
        if !isRegisteredInSystemTray {
            NSTouchBarItem.addSystemTrayItem(controlStripItem)
            isRegisteredInSystemTray = true
        }
        DFRElementSetControlStripPresenceForIdentifier(Identifier.controlStripItem.rawValue, true)
        isVisible = true
    }

    private func hideControlStripItem() {
        dismissFullWidthLyrics()
        DFRElementSetControlStripPresenceForIdentifier(Identifier.controlStripItem.rawValue, false)
        if isRegisteredInSystemTray {
            NSTouchBarItem.removeSystemTrayItem(controlStripItem)
            isRegisteredInSystemTray = false
        }
        isVisible = false
    }

    // MARK: - NSTouchBarDelegate

    func touchBar(
        _ touchBar: NSTouchBar,
        makeItemForIdentifier identifier: NSTouchBarItem.Identifier
    ) -> NSTouchBarItem? {
        guard identifier == Identifier.modalLyrics else { return nil }

        let item = NSCustomTouchBarItem(identifier: identifier)
        let fullWidthView = TouchBarPillView(
            initialText: latestText,
            minWidth: 420,
            maxWidth: 680,
            djMaxWidth: 680,
            fontSize: 17.0,
            coverSize: 30.0,
            waveBarCount: 40,
            djWaveBarCount: 100,
            fillAvailableWidth: true,
            spectrumAnalyzer: spectrumAnalyzer
        )
        fullWidthView.setDJMode(latestIsDJMode)
        fullWidthView.update(text: latestText, isPlaying: latestIsPlaying, animated: false)
        fullWidthView.updateArtwork(latestArtwork, accentColor: latestAccentColor)
        fullWidthView.onCoverTap = nil
        fullWidthView.onLyricTap = { [weak self] in
            self?.onPlayPause?()
        }
        fullWidthView.onLyricDoubleTap = { [weak self] in
            self?.onNextTrack?()
        }
        fullWidthView.onLyricTripleTap = { [weak self] in
            self?.onPreviousTrack?()
        }
        fullWidthView.onOffsetDecrease = { [weak self] in
            self?.onOffsetDecrease?()
        }
        fullWidthView.onOffsetIncrease = { [weak self] in
            self?.onOffsetIncrease?()
        }
        modalLyricsView = fullWidthView
        item.view = fullWidthView
        return item
    }
}
