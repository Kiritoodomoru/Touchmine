import AppKit
import QuartzCore

/// Real-time bottom-up Bass → Mid → Treble audio spectrum waveform rendered on the right side
/// of the Touch Bar lyric view. Supports Normal mode and automatic 2.5× wider DJ Mode with
/// subtle cover-matched Bass/Mid/Treble color gradation and reactive beat/bass lighting.
@MainActor
final class BeatWaveView: NSView {
    struct SpectrumPalette: Sendable {
        let bass: NSColor
        let mid: NSColor
        let treble: NSColor
    }

    private let normalBarCount: Int
    private let djBarCount: Int
    private let barWidth: CGFloat = 2.4
    private let barSpacing: CGFloat = 2.1
    private let bottomInset: CGFloat = 2.0
    private let maxBarHeight: CGFloat = 26.0
    private let minBarHeight: CGFloat = 2.5

    private weak var spectrumAnalyzer: AudioSpectrumAnalyzer?
    private var barLayers: [CALayer] = []
    private var currentHeights: [CGFloat] = []

    // DJ Mode beat-reactive ambient lighting layers behind the bars
    private let bassGlowLayer = CAGradientLayer()
    private let midGlowLayer = CAGradientLayer()
    private let trebleGlowLayer = CAGradientLayer()
    private let djBaselineLayer = CAGradientLayer()

    private var phase: Double = 0
    private var animationTimer: Timer?
    private var isPlaying: Bool = false
    private(set) var isDJMode: Bool = false
    private var accentColor: NSColor = NSColor(calibratedWhite: 0.95, alpha: 1.0)
    private var palette: SpectrumPalette
    private var avgBassEnergy: CGFloat = 0.25

    var onBeatEnergyUpdate: ((_ bass: CGFloat, _ mid: CGFloat, _ treble: CGFloat, _ kick: CGFloat) -> Void)?

    private var barCount: Int {
        isDJMode ? djBarCount : normalBarCount
    }

    init(
        barCount: Int = 28,
        djBarCount: Int? = nil,
        spectrumAnalyzer: AudioSpectrumAnalyzer? = nil
    ) {
        let resolvedNormal = max(12, barCount)
        let resolvedDJ = max(resolvedNormal, djBarCount ?? Int((Double(resolvedNormal) * 2.5).rounded()))
        self.normalBarCount = resolvedNormal
        self.djBarCount = resolvedDJ
        self.spectrumAnalyzer = spectrumAnalyzer
        self.currentHeights = Array(repeating: 2.5, count: resolvedNormal)
        self.palette = Self.spectrumPalette(from: NSColor(calibratedWhite: 0.95, alpha: 1.0))

        let totalWidth = CGFloat(resolvedNormal) * barWidth + CGFloat(resolvedNormal - 1) * barSpacing
        super.init(frame: NSRect(x: 0, y: 0, width: totalWidth, height: 30))

        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        layer?.backgroundColor = NSColor.clear.cgColor

        setupLightingLayers()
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
        updateLightingFrames()
        updateBarFrames()
    }

    func setSpectrumAnalyzer(_ analyzer: AudioSpectrumAnalyzer?) {
        self.spectrumAnalyzer = analyzer
    }

    func setPlaying(_ playing: Bool) {
        guard isPlaying != playing else { return }
        isPlaying = playing
        if !playing {
            clearLightingOpacity()
            onBeatEnergyUpdate?(0, 0, 0, 0)
        }
        ensureAnimationTimerRunning()
    }

    func setAccentColor(_ color: NSColor) {
        accentColor = color
        palette = Self.spectrumPalette(from: color)
        applyBarColors()
        applyLightingColors()
    }

    func setDJMode(_ enabled: Bool) {
        guard isDJMode != enabled else { return }
        isDJMode = enabled
        currentHeights = Array(repeating: minBarHeight, count: barCount)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bassGlowLayer.isHidden = !enabled
        midGlowLayer.isHidden = !enabled
        trebleGlowLayer.isHidden = !enabled
        djBaselineLayer.isHidden = !enabled
        if !enabled {
            bassGlowLayer.opacity = 0
            midGlowLayer.opacity = 0
            trebleGlowLayer.opacity = 0
            djBaselineLayer.opacity = 0
            onBeatEnergyUpdate?(0, 0, 0, 0)
        }
        CATransaction.commit()

        setupBars()
        updateLightingFrames()
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    func stop() {
        animationTimer?.invalidate()
        animationTimer = nil
    }

    // MARK: - Cover-Matched Bass → Mid → Treble Gradation

    /// Derives a subtle, cover-faithful Bass (warm/deep left) → Mid (cover hue center) → Treble (crisp/bright right)
    /// gradient palette from the album artwork's vibrant accent color.
    nonisolated static func spectrumPalette(from accent: NSColor) -> SpectrumPalette {
        let srgb = accent.usingColorSpace(.sRGB) ?? accent
        var h: CGFloat = 0
        var s: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        srgb.getHue(&h, saturation: &s, brightness: &b, alpha: &a)

        if s < 0.12 {
            return SpectrumPalette(
                bass: NSColor(calibratedHue: 0.62, saturation: 0.32, brightness: 0.85, alpha: 1.0),
                mid: NSColor(calibratedHue: 0.56, saturation: 0.08, brightness: 0.98, alpha: 1.0),
                treble: NSColor(calibratedHue: 0.52, saturation: 0.34, brightness: 1.0, alpha: 1.0)
            )
        }

        let bassHue = (h - 0.055 + 1.0).truncatingRemainder(dividingBy: 1.0)
        let trebleHue = (h + 0.075).truncatingRemainder(dividingBy: 1.0)

        let bass = NSColor(
            calibratedHue: bassHue,
            saturation: min(1.0, s + 0.14),
            brightness: max(0.84, b * 0.94),
            alpha: 1.0
        )
        let mid = NSColor(
            calibratedHue: h,
            saturation: min(0.95, max(0.38, s)),
            brightness: max(0.92, b),
            alpha: 1.0
        )
        let treble = NSColor(
            calibratedHue: trebleHue,
            saturation: max(0.22, s * 0.68),
            brightness: 1.0,
            alpha: 1.0
        )
        return SpectrumPalette(bass: bass, mid: mid, treble: treble)
    }

    private nonisolated static func interpolateColor(from c1: NSColor, to c2: NSColor, t: CGFloat) -> NSColor {
        let clamped = min(max(t, 0), 1)
        let s1 = c1.usingColorSpace(.sRGB) ?? c1
        let s2 = c2.usingColorSpace(.sRGB) ?? c2
        let r = s1.redComponent + (s2.redComponent - s1.redComponent) * clamped
        let g = s1.greenComponent + (s2.greenComponent - s1.greenComponent) * clamped
        let b = s1.blueComponent + (s2.blueComponent - s1.blueComponent) * clamped
        let a = s1.alphaComponent + (s2.alphaComponent - s1.alphaComponent) * clamped
        return NSColor(srgbRed: r, green: g, blue: b, alpha: a)
    }

    private func colorForNormalizedPosition(_ u: CGFloat) -> NSColor {
        if u <= 0.5 {
            return Self.interpolateColor(from: palette.bass, to: palette.mid, t: u / 0.5)
        }
        return Self.interpolateColor(from: palette.mid, to: palette.treble, t: (u - 0.5) / 0.5)
    }

    // MARK: - Private Setup & Animation

    private func setupLightingLayers() {
        guard let rootLayer = self.layer else { return }

        let zeroActions: [String: CAAction] = [
            "bounds": NSNull(),
            "position": NSNull(),
            "frame": NSNull(),
            "opacity": NSNull(),
            "colors": NSNull(),
        ]

        for glow in [bassGlowLayer, midGlowLayer, trebleGlowLayer] {
            glow.startPoint = CGPoint(x: 0.5, y: 0.0)
            glow.endPoint = CGPoint(x: 0.5, y: 1.0)
            glow.opacity = 0
            glow.isHidden = !isDJMode
            glow.actions = zeroActions
            rootLayer.addSublayer(glow)
        }

        djBaselineLayer.startPoint = CGPoint(x: 0.0, y: 0.5)
        djBaselineLayer.endPoint = CGPoint(x: 1.0, y: 0.5)
        djBaselineLayer.cornerRadius = 0.75
        djBaselineLayer.opacity = 0
        djBaselineLayer.isHidden = !isDJMode
        djBaselineLayer.actions = zeroActions
        rootLayer.addSublayer(djBaselineLayer)

        applyLightingColors()
        updateLightingFrames()
    }

    private func applyLightingColors() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        bassGlowLayer.colors = [
            palette.bass.withAlphaComponent(0.70).cgColor,
            palette.bass.withAlphaComponent(0.22).cgColor,
            NSColor.clear.cgColor,
        ]
        bassGlowLayer.locations = [0.0, 0.55, 1.0]

        midGlowLayer.colors = [
            palette.mid.withAlphaComponent(0.62).cgColor,
            palette.mid.withAlphaComponent(0.18).cgColor,
            NSColor.clear.cgColor,
        ]
        midGlowLayer.locations = [0.0, 0.55, 1.0]

        trebleGlowLayer.colors = [
            palette.treble.withAlphaComponent(0.66).cgColor,
            palette.treble.withAlphaComponent(0.20).cgColor,
            NSColor.clear.cgColor,
        ]
        trebleGlowLayer.locations = [0.0, 0.55, 1.0]

        djBaselineLayer.colors = [
            palette.bass.cgColor,
            palette.mid.cgColor,
            palette.treble.cgColor,
        ]
        djBaselineLayer.locations = [0.0, 0.5, 1.0]

        CATransaction.commit()
    }

    private func updateLightingFrames() {
        let totalWidth = max(1, CGFloat(barCount) * barWidth + CGFloat(max(0, barCount - 1)) * barSpacing)
        let height: CGFloat = bounds.height > 0 ? bounds.height : 30.0

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bassGlowLayer.frame = CGRect(x: 0, y: 0, width: totalWidth * 0.34, height: height)
        midGlowLayer.frame = CGRect(x: totalWidth * 0.28, y: 0, width: totalWidth * 0.44, height: height)
        trebleGlowLayer.frame = CGRect(x: totalWidth * 0.64, y: 0, width: totalWidth * 0.36, height: height)
        djBaselineLayer.frame = CGRect(x: 0, y: 0, width: totalWidth, height: 1.5)
        CATransaction.commit()
    }

    private func clearLightingOpacity() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bassGlowLayer.opacity = 0
        midGlowLayer.opacity = 0
        trebleGlowLayer.opacity = 0
        djBaselineLayer.opacity = 0
        CATransaction.commit()
    }

    private func setupBars() {
        guard let rootLayer = self.layer else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for existing in barLayers {
            existing.removeFromSuperlayer()
        }
        barLayers.removeAll()

        let count = barCount
        for i in 0..<count {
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
            if i < currentHeights.count {
                currentHeights[i] = minBarHeight
            }
        }
        CATransaction.commit()

        applyBarColors()
        updateBarFrames()
    }

    private func applyBarColors() {
        let stateAlpha: CGFloat = isPlaying ? 0.98 : 0.36
        let count = barLayers.count
        for (i, bar) in barLayers.enumerated() {
            let u = CGFloat(i) / CGFloat(max(1, count - 1))
            let bandColor = colorForNormalizedPosition(u)
            let subtleEdgeLift = 0.86 + 0.14 * sin(u * .pi)
            bar.backgroundColor = bandColor.withAlphaComponent(subtleEdgeLift * stateAlpha).cgColor
        }
    }

    private func ensureAnimationTimerRunning() {
        applyBarColors()
        guard animationTimer == nil else { return }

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

        let count = barCount
        let snapshot = isPlaying ? spectrumAnalyzer?.latestSnapshot(barCount: count) : nil
        let useLiveSpectrum = (snapshot?.hasLiveAudio == true) && (snapshot?.bands.count == count)

        var maxDelta: CGFloat = 0
        let span = maxBarHeight - minBarHeight

        var bassSum: CGFloat = 0
        var bassN: Int = 0
        var midSum: CGFloat = 0
        var midN: Int = 0
        var trebleSum: CGFloat = 0
        var trebleN: Int = 0

        for i in 0..<count {
            let u = Double(i) / Double(max(1, count - 1))
            let energy: CGFloat

            if isPlaying {
                if useLiveSpectrum, let liveBands = snapshot?.bands {
                    energy = CGFloat(min(1.0, max(0.0, liveBands[i])))
                } else {
                    let rawEnergy: Double
                    if u < 0.33 {
                        let kick = pow(0.5 + 0.5 * sin(phase * 6.4 - u * 2.4), 3.0)
                        let sub = 0.5 + 0.5 * sin(phase * 3.2 + u * 5.0)
                        rawEnergy = 0.18 + 0.82 * (0.72 * kick + 0.28 * sub)
                    } else if u < 0.68 {
                        let vocal = 0.5 + 0.5 * sin(phase * 8.1 + u * 9.5)
                        let snare = pow(0.5 + 0.5 * sin(phase * 6.4 + .pi), 2.5)
                        rawEnergy = 0.14 + 0.72 * (0.62 * vocal + 0.38 * snare)
                    } else {
                        let hat = 0.5 + 0.5 * sin(phase * 15.2 + u * 21.0)
                        let sparkle = 0.5 + 0.5 * cos(phase * 19.8 - u * 16.0)
                        rawEnergy = 0.10 + 0.62 * (0.55 * hat + 0.45 * sparkle)
                    }
                    energy = CGFloat(min(1.0, max(0.0, rawEnergy)))
                }
            } else {
                energy = 0
            }

            if u < 0.28 {
                bassSum += energy
                bassN += 1
            } else if u < 0.68 {
                midSum += energy
                midN += 1
            } else {
                trebleSum += energy
                trebleN += 1
            }

            let targetHeight = minBarHeight + span * energy
            let smoothing: CGFloat = targetHeight > currentHeights[i] ? 0.58 : 0.26
            let next = currentHeights[i] + (targetHeight - currentHeights[i]) * smoothing
            maxDelta = max(maxDelta, abs(next - currentHeights[i]))
            currentHeights[i] = next
        }

        let bassEnergy = bassN > 0 ? (bassSum / CGFloat(bassN)) : 0
        let midEnergy = midN > 0 ? (midSum / CGFloat(midN)) : 0
        let trebleEnergy = trebleN > 0 ? (trebleSum / CGFloat(trebleN)) : 0

        if isPlaying {
            avgBassEnergy = avgBassEnergy * 0.90 + bassEnergy * 0.10
        } else {
            avgBassEnergy = 0.25
        }
        let kickPulse = isPlaying ? min(1.0, max(0.0, (bassEnergy - avgBassEnergy) * 3.0)) : 0

        if isDJMode {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if isPlaying {
                bassGlowLayer.opacity = Float(min(0.95, 0.20 + bassEnergy * 0.55 + kickPulse * 0.35))
                midGlowLayer.opacity = Float(min(0.85, 0.14 + midEnergy * 0.55))
                trebleGlowLayer.opacity = Float(min(0.85, 0.14 + trebleEnergy * 0.58))
                djBaselineLayer.opacity = Float(min(1.0, 0.35 + max(bassEnergy, kickPulse) * 0.65))
            } else {
                bassGlowLayer.opacity = 0
                midGlowLayer.opacity = 0
                trebleGlowLayer.opacity = 0
                djBaselineLayer.opacity = 0
            }
            CATransaction.commit()
        }

        onBeatEnergyUpdate?(bassEnergy, midEnergy, trebleEnergy, kickPulse)
        updateBarFrames()

        if !isPlaying && maxDelta < 0.05 {
            for i in 0..<count {
                currentHeights[i] = minBarHeight
            }
            updateBarFrames()
            stop()
        }
    }

    private func updateBarFrames() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, bar) in barLayers.enumerated() where i < currentHeights.count {
            let h = currentHeights[i]
            let x = CGFloat(i) * (barWidth + barSpacing)
            bar.frame = CGRect(x: x, y: bottomInset, width: barWidth, height: h)
        }
        CATransaction.commit()
    }
}
