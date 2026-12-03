import AppKit
import QuartzCore

/// Borderless OLED Touch Bar lyric view with:
/// - Left: full-height 60x60px (30x30pt @2x) square album cover art
/// - Middle (left-aligned): large, crisp standout lyric text with invisible Play/Pause tap zone
/// - Right: double-width bottom-up Bass → Mid → Treble spectrum wave with invisible `-0.1s` (left half)
///   and `+0.1s` (right half) lyric timing tap zones inside the wave
@MainActor
final class TouchBarPillView: NSView {
    private let coverContainer: NSView
    private let coverImageLayer: CALayer
    private let fallbackSymbolView: NSImageView
    private let textField: NSTextField
    private let beatWaveView: BeatWaveView

    private let coverSize: CGFloat
    private let maxWidth: CGFloat
    private let minWidth: CGFloat
    private let fillAvailableWidth: Bool

    private var currentText: String = ""
    private var isCurrentlyPlaying: Bool = false
    private var lyricTapCount: Int = 0
    private var lyricTapTimer: Timer?
    private let multiTapWindow: TimeInterval = 0.30

    /// Called when the user taps the album cover art (used in Control Strip to expand full-width).
    var onCoverTap: (() -> Void)?
    /// Called when the user single-taps the lyric text area (invisible Play/Pause).
    var onLyricTap: (() -> Void)?
    /// Called when the user double-taps the lyric text area (invisible Skip / Next Track).
    var onLyricDoubleTap: (() -> Void)?
    /// Called when the user triple-taps the lyric text area (invisible Previous Track).
    var onLyricTripleTap: (() -> Void)?
    /// Called when the user taps the left half of the beat wave (`-0.1s` delay).
    var onOffsetDecrease: (() -> Void)?
    /// Called when the user taps the right half of the beat wave (`+0.1s` advance).
    var onOffsetIncrease: (() -> Void)?

    init(
        initialText: String = "♪ TouchLyrics",
        minWidth: CGFloat = 240,
        maxWidth: CGFloat = 430,
        fontSize: CGFloat = 16.0,
        coverSize: CGFloat = 30.0,
        waveBarCount: Int = 28,
        fillAvailableWidth: Bool = false,
        spectrumAnalyzer: AudioSpectrumAnalyzer? = nil
    ) {
        self.minWidth = minWidth
        self.maxWidth = maxWidth
        self.coverSize = coverSize
        self.fillAvailableWidth = fillAvailableWidth

        self.coverContainer = NSView(frame: NSRect(x: 0, y: 0, width: coverSize, height: coverSize))
        self.coverImageLayer = CALayer()
        self.fallbackSymbolView = NSImageView()
        self.textField = NSTextField(labelWithString: initialText)
        self.beatWaveView = BeatWaveView(barCount: waveBarCount, spectrumAnalyzer: spectrumAnalyzer)
        self.currentText = initialText

        let initialWidth = fillAvailableWidth ? maxWidth : min(max(minWidth, 280), maxWidth)
        super.init(frame: NSRect(x: 0, y: 0, width: initialWidth, height: 30))

        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        layer?.backgroundColor = NSColor.clear.cgColor

        configureCoverArt()
        configureTextField(fontSize: fontSize)
        configureWaveView()
        configureConstraints()
        configureGestures()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var intrinsicContentSize: NSSize {
        if fillAvailableWidth {
            return NSSize(width: maxWidth, height: 30)
        }
        let waveWidth = beatWaveView.intrinsicContentSize.width
        let textWidth = ceil(textField.fittingSize.width)
        let total = coverSize + 10 + textWidth + 12 + waveWidth + 2
        let clamped = min(max(total, minWidth), maxWidth)
        return NSSize(width: clamped, height: 30)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        coverImageLayer.frame = coverContainer.bounds
        CATransaction.commit()
    }

    func setSpectrumAnalyzer(_ analyzer: AudioSpectrumAnalyzer?) {
        beatWaveView.setSpectrumAnalyzer(analyzer)
    }

    /// Updates the lyric line and playing state with a smooth fade transition.
    func update(text: String, isPlaying: Bool, animated: Bool = true) {
        let textChanged = (text != currentText)
        let stateChanged = (isPlaying != isCurrentlyPlaying)
        guard textChanged || stateChanged else { return }

        currentText = text
        isCurrentlyPlaying = isPlaying

        if animated && textChanged {
            let transition = CATransition()
            transition.type = .fade
            transition.duration = 0.22
            transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            textField.layer?.add(transition, forKey: "lyricFadeTransition")
        }

        textField.stringValue = text
        textField.textColor = isPlaying
            ? NSColor.white
            : NSColor(calibratedWhite: 0.62, alpha: 1.0)

        beatWaveView.setPlaying(isPlaying)

        if textChanged && !fillAvailableWidth {
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
    }

    /// Updates the song cover artwork and tints the beat wave to harmonize with the cover.
    func updateArtwork(_ image: NSImage?, accentColor: NSColor? = nil) {
        let transition = CATransition()
        transition.type = .fade
        transition.duration = 0.25
        coverContainer.layer?.add(transition, forKey: "coverFade")

        if let image {
            var proposedRect = NSRect(origin: .zero, size: image.size)
            let cgImage = image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil)
            coverImageLayer.contents = cgImage ?? image
            coverImageLayer.isHidden = false
            fallbackSymbolView.isHidden = true
            coverContainer.layer?.backgroundColor = NSColor.clear.cgColor
        } else {
            coverImageLayer.contents = nil
            coverImageLayer.isHidden = true
            fallbackSymbolView.isHidden = false
            coverContainer.layer?.backgroundColor = NSColor(calibratedWhite: 0.14, alpha: 0.9).cgColor
        }

        let resolvedAccent = accentColor ?? NSColor(calibratedWhite: 0.95, alpha: 1.0)
        beatWaveView.setAccentColor(resolvedAccent)
    }

    func stopAnimations() {
        lyricTapTimer?.invalidate()
        lyricTapTimer = nil
        lyricTapCount = 0
        beatWaveView.stop()
    }

    // MARK: - Private Setup

    private func configureCoverArt() {
        coverContainer.wantsLayer = true
        coverContainer.translatesAutoresizingMaskIntoConstraints = false
        // Full 30x30pt (60x60px Retina) edge-to-edge Touch Bar height with subtle 4pt rounding.
        coverContainer.layer?.cornerRadius = 4.0
        coverContainer.layer?.masksToBounds = true
        coverContainer.layer?.backgroundColor = NSColor(calibratedWhite: 0.14, alpha: 0.9).cgColor

        coverImageLayer.contentsGravity = .resizeAspectFill
        coverImageLayer.masksToBounds = true
        coverImageLayer.isHidden = true
        coverContainer.layer?.addSublayer(coverImageLayer)

        fallbackSymbolView.translatesAutoresizingMaskIntoConstraints = false
        fallbackSymbolView.imageScaling = .scaleProportionallyDown
        if let symbol = NSImage(systemSymbolName: "music.note", accessibilityDescription: "Album Cover") {
            let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
            fallbackSymbolView.image = symbol.withSymbolConfiguration(config)
            fallbackSymbolView.contentTintColor = NSColor(calibratedWhite: 0.72, alpha: 1.0)
        }
        coverContainer.addSubview(fallbackSymbolView)

        NSLayoutConstraint.activate([
            fallbackSymbolView.centerXAnchor.constraint(equalTo: coverContainer.centerXAnchor),
            fallbackSymbolView.centerYAnchor.constraint(equalTo: coverContainer.centerYAnchor),
            fallbackSymbolView.widthAnchor.constraint(equalToConstant: 16),
            fallbackSymbolView.heightAnchor.constraint(equalToConstant: 16),
        ])

        addSubview(coverContainer)
    }

    private func configureTextField(fontSize: CGFloat) {
        textField.wantsLayer = true
        textField.translatesAutoresizingMaskIntoConstraints = false
        textField.font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        textField.textColor = NSColor.white
        textField.alignment = .left
        textField.maximumNumberOfLines = 1
        textField.usesSingleLineMode = true
        textField.lineBreakMode = .byTruncatingTail
        textField.cell?.truncatesLastVisibleLine = true
        textField.isBezeled = false
        textField.drawsBackground = false
        textField.backgroundColor = .clear
        textField.isEditable = false
        textField.isSelectable = false
        textField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        textField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        addSubview(textField)
    }

    private func configureWaveView() {
        beatWaveView.setContentHuggingPriority(.required, for: .horizontal)
        beatWaveView.setContentCompressionResistancePriority(.required, for: .horizontal)
        addSubview(beatWaveView)
    }

    private func configureConstraints() {
        let maxWidthConstraint = widthAnchor.constraint(lessThanOrEqualToConstant: maxWidth)
        maxWidthConstraint.priority = .required

        let minWidthConstraint = widthAnchor.constraint(greaterThanOrEqualToConstant: minWidth)
        minWidthConstraint.priority = .defaultHigh

        var constraints: [NSLayoutConstraint] = [
            heightAnchor.constraint(equalToConstant: 30),
            maxWidthConstraint,
            minWidthConstraint,

            coverContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            coverContainer.centerYAnchor.constraint(equalTo: centerYAnchor),
            coverContainer.widthAnchor.constraint(equalToConstant: coverSize),
            coverContainer.heightAnchor.constraint(equalToConstant: coverSize),

            textField.leadingAnchor.constraint(equalTo: coverContainer.trailingAnchor, constant: 10),
            textField.centerYAnchor.constraint(equalTo: centerYAnchor),

            beatWaveView.leadingAnchor.constraint(equalTo: textField.trailingAnchor, constant: 12),
            beatWaveView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            beatWaveView.centerYAnchor.constraint(equalTo: centerYAnchor),
            beatWaveView.heightAnchor.constraint(equalToConstant: 30),
        ]

        if fillAvailableWidth {
            let preferredWidth = widthAnchor.constraint(equalToConstant: maxWidth)
            preferredWidth.priority = .defaultHigh
            constraints.append(preferredWidth)
        }

        NSLayoutConstraint.activate(constraints)
    }

    private func configureGestures() {
        let click = NSClickGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        addGestureRecognizer(click)
    }

    @objc private func handleTap(_ recognizer: NSClickGestureRecognizer) {
        guard recognizer.state == .ended else { return }

        let tapPoint = recognizer.location(in: self)
        let waveFrame = beatWaveView.frame
        let coverFrame = coverContainer.frame

        // 1. Inside the beat wave -> invisible lyric timing editor:
        //    Left half of wave = -0.1s (delay lyrics), Right half of wave = +0.1s (advance lyrics).
        if tapPoint.x >= waveFrame.minX {
            cancelPendingLyricTap()
            let waveMidX = waveFrame.midX
            if tapPoint.x < waveMidX {
                onOffsetDecrease?()
            } else {
                onOffsetIncrease?()
            }
            return
        }

        // 2. Inside the album cover -> optional cover action (expand full-width in Control Strip).
        if tapPoint.x <= coverFrame.maxX {
            cancelPendingLyricTap()
            onCoverTap?()
            return
        }

        // 3. Inside the lyric area ONLY -> invisible multi-tap playback control:
        //    1 tap = Play/Pause, 2 taps = Skip (Next), 3 taps = Previous.
        registerLyricTap()
    }

    private func registerLyricTap() {
        lyricTapTimer?.invalidate()
        lyricTapTimer = nil
        lyricTapCount += 1

        if lyricTapCount >= 3 {
            lyricTapCount = 0
            onLyricTripleTap?()
            return
        }

        let timer = Timer(timeInterval: multiTapWindow, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.flushPendingLyricTap()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        lyricTapTimer = timer
    }

    private func flushPendingLyricTap() {
        lyricTapTimer?.invalidate()
        lyricTapTimer = nil
        let count = lyricTapCount
        lyricTapCount = 0

        switch count {
        case 1:
            onLyricTap?()
        case 2:
            onLyricDoubleTap?()
        case 3...:
            onLyricTripleTap?()
        default:
            break
        }
    }

    private func cancelPendingLyricTap() {
        lyricTapTimer?.invalidate()
        lyricTapTimer = nil
        lyricTapCount = 0
    }
}
