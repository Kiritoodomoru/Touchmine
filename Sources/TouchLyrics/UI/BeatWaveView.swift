import AppKit
import QuartzCore

/// Real-time bottom-up Bass → Mid → Treble audio spectrum waveform rendered on the right side
/// of the Touch Bar lyric view. Driven at 60fps by `AudioSpectrumAnalyzer` (CoreAudio Process Tap
/// + `vDSP` FFT) with a musical Bass→Mid→Treble fallback if audio capture permission isn't granted yet.
@MainActor
final class BeatWaveView: NSView {
    private let barCount: Int
    private let barWidth: CGFloat = 2.4
    private let barSpacing: CGFloat = 2.1
    private let bottomInset: CGFloat = 2.0
    private let maxBarHeight: CGFloat = 26.0
    private let minBarHeight: CGFloat = 2.5

    private weak var spectrumAnalyzer: AudioSpectrumAnalyzer?
    private var barLayers: [CALayer] = []
    private var currentHeights: [CGFloat] = []
    private var phase: Double = 0
    private var animationTimer: Timer?
    private var isPlaying: Bool = false
    private var accentColor: NSColor = NSColor(calibratedWhite: 0.95, alpha: 1.0)

    init(barCount: Int = 28, spectrumAnalyzer: AudioSpectrumAnalyzer? = nil) {
        self.barCount = max(12, barCount)
        self.spectrumAnalyzer = spectrumAnalyzer
        self.currentHeights = Array(repeating: 2.5, count: max(12, barCount))

        let totalWidth = CGFloat(self.barCount) * barWidth + CGFloat(self.barCount - 1) * barSpacing
        super.init(frame: NSRect(x: 0, y: 0, width: totalWidth, height: 30))

        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        layer?.backgroundColor = NSColor.clear.cgColor

        setupBars()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var intrinsicContentSize: NSSize {
        let totalWidth = CGFloat(barCount) * barWidth + CGFloat(barCount - 1) * barSpacing
        return NSSize(width: ceil(totalWidth), height: 30)
    }

    override func layout() {
        super.layout()
        updateBarFrames()
    }

    func setSpectrumAnalyzer(_ analyzer: AudioSpectrumAnalyzer?) {
        self.spectrumAnalyzer = analyzer
    }

    func setPlaying(_ playing: Bool) {
        guard isPlaying != playing else { return }
        isPlaying = playing
        ensureAnimationTimerRunning()
    }

    func setAccentColor(_ color: NSColor) {
        accentColor = color
        applyBarColors()
    }

    func stop() {
        animationTimer?.invalidate()
        animationTimer = nil
    }

    // MARK: - Private Setup & Animation

    private func setupBars() {
        guard let rootLayer = self.layer else { return }
        barLayers.removeAll()

        for i in 0..<barCount {
            let bar = CALayer()
            bar.cornerRadius = barWidth / 2.0
            bar.maskedCorners = [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
            bar.actions = [
                "bounds": NSNull(),
                "position": NSNull(),
                "frame": NSNull(),
                "backgroundColor": NSNull(),
            ]
            rootLayer.addSublayer(bar)
            barLayers.append(bar)
            currentHeights[i] = minBarHeight
        }

        applyBarColors()
        updateBarFrames()
    }

    private func applyBarColors() {
        let stateAlpha: CGFloat = isPlaying ? 0.96 : 0.36
        for (i, bar) in barLayers.enumerated() {
            // Keep the album-art accent color vivid across Bass (left), Mid (center), and Treble (right).
            let u = CGFloat(i) / CGFloat(max(1, barCount - 1))
            let subtleEdgeLift = 0.82 + 0.18 * sin(u * .pi)
            bar.backgroundColor = accentColor.withAlphaComponent(subtleEdgeLift * stateAlpha).cgColor
        }
    }

    private func ensureAnimationTimerRunning() {
        applyBarColors()
        guard animationTimer == nil else { return }

        // 60fps refresh so live FFT Bass/Mid/Treble transients lock tightly to the beat.
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.stepAnimation()
            }
        }
        timer.tolerance = 0.004
        RunLoop.main.add(timer, forMode: .common)
        animationTimer = timer
    }

    private func stepAnimation() {
        phase += 1.0 / 60.0

        let snapshot = isPlaying ? spectrumAnalyzer?.latestSnapshot(barCount: barCount) : nil
        let useLiveSpectrum = (snapshot?.hasLiveAudio == true) && (snapshot?.bands.count == barCount)

        var maxDelta: CGFloat = 0
        let span = maxBarHeight - minBarHeight

        for i in 0..<barCount {
            let targetHeight: CGFloat
            if isPlaying {
                if useLiveSpectrum, let liveBands = snapshot?.bands {
                    // Real FFT energy: Bass (left) -> Mid (center) -> Treble (right).
                    let energy = CGFloat(min(1.0, max(0.0, liveBands[i])))
                    targetHeight = minBarHeight + span * energy
                } else {
                    // Fallback Bass (left) -> Mid (center) -> Treble (right) rhythmic motion
                    // before macOS Audio Capture permission is granted.
                    let u = Double(i) / Double(max(1, barCount - 1))
                    let energy: Double
                    if u < 0.33 {
                        // Bass: heavy kick-drum pulse
                        let kick = pow(0.5 + 0.5 * sin(phase * 6.4 - u * 2.4), 3.0)
                        let sub = 0.5 + 0.5 * sin(phase * 3.2 + u * 5.0)
                        energy = 0.18 + 0.82 * (0.72 * kick + 0.28 * sub)
                    } else if u < 0.68 {
                        // Mid: vocal / snare groove
                        let vocal = 0.5 + 0.5 * sin(phase * 8.1 + u * 9.5)
                        let snare = pow(0.5 + 0.5 * sin(phase * 6.4 + .pi), 2.5)
                        energy = 0.14 + 0.72 * (0.62 * vocal + 0.38 * snare)
                    } else {
                        // Treble: fast hi-hat / cymbal shimmer
                        let hat = 0.5 + 0.5 * sin(phase * 15.2 + u * 21.0)
                        let sparkle = 0.5 + 0.5 * cos(phase * 19.8 - u * 16.0)
                        energy = 0.10 + 0.62 * (0.55 * hat + 0.45 * sparkle)
                    }
                    targetHeight = minBarHeight + span * CGFloat(min(1.0, max(0.0, energy)))
                }
            } else {
                targetHeight = minBarHeight
            }

            let smoothing: CGFloat = targetHeight > currentHeights[i] ? 0.58 : 0.26
            let next = currentHeights[i] + (targetHeight - currentHeights[i]) * smoothing
            maxDelta = max(maxDelta, abs(next - currentHeights[i]))
            currentHeights[i] = next
        }

        updateBarFrames()

        if !isPlaying && maxDelta < 0.05 {
            for i in 0..<barCount {
                currentHeights[i] = minBarHeight
            }
            updateBarFrames()
            stop()
        }
    }

    private func updateBarFrames() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, bar) in barLayers.enumerated() {
            let h = currentHeights[i]
            let x = CGFloat(i) * (barWidth + barSpacing)
            bar.frame = CGRect(x: x, y: bottomInset, width: barWidth, height: h)
        }
        CATransaction.commit()
    }
}
