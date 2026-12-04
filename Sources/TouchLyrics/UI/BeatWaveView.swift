import AppKit
import QuartzCore

/// Real-time bottom-up Bass → Mid → Treble audio spectrum waveform rendered on the right side
/// of the Touch Bar lyric view. Supports Normal mode and automatic 2.5× wider DJ Mode with
/// subtle cover-matched Bass/Mid/Treble color gradation and a multi-light dynamic beat & bass rig.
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
    private var baseBarColors: [NSColor] = []
    private var currentHeights: [CGFloat] = []

    // Multi-light DJ Mode stage rig behind the wave bars (no bottom line)
    private let subBassSpotLayer = CAGradientLayer()
    private let kickBeamLayer = CAGradientLayer()
    private let midSpotLayer = CAGradientLayer()
    private let trebleSpotLayer = CAGradientLayer()
    private let sweepBeamLayer = CAGradientLayer()

    private var phase: Double = 0
    private var sweepPosition: CGFloat = 0.25
    private var animationTimer: Timer?
    private var isPlaying: Bool = false
    private(set) var isDJMode: Bool = false
    private var accentColor: NSColor = NSColor(calibratedWhite: 0.95, alpha: 1.0)
    private var palette: SpectrumPalette

    // Moving baselines & punchy transient hit envelopes for multi-light flashes
    private var avgSubBass: CGFloat = 0.20
    private var avgBass: CGFloat = 0.22
    private var avgMid: CGFloat = 0.22
    private var avgTreble: CGFloat = 0.18

    private var bassHitEnvelope: CGFloat = 0
    private var kickHitEnvelope: CGFloat = 0
    private var midHitEnvelope: CGFloat = 0
    private var trebleHitEnvelope: CGFloat = 0

    /// Emits live punchy hit envelopes `(bassHit, kickHit, midHit, trebleHit)` in `[0, 1]` at 60fps.
    var onBeatEnergyUpdate: ((_ bassHit: CGFloat, _ kickHit: CGFloat, _ midHit: CGFloat, _ trebleHit: CGFloat) -> Void)?

    private var barCount: Int {
        isDJMode ? djBarCount : normalBarCount
    }

    private var allLightingLayers: [CAGradientLayer] {
        [subBassSpotLayer, kickBeamLayer, midSpotLayer, trebleSpotLayer, sweepBeamLayer]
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
            resetHitEnvelopes()
            clearLightingOpacity()
            applyBarColors()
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
        for light in allLightingLayers {
            light.isHidden = !enabled
            if !enabled {
                light.opacity = 0
            }
        }
        if !enabled {
            resetHitEnvelopes()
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
                bass: NSColor(calibratedHue: 0.62, saturation: 0.34, brightness: 0.90, alpha: 1.0),
                mid: NSColor(calibratedHue: 0.56, saturation: 0.08, brightness: 1.0, alpha: 1.0),
                treble: NSColor(calibratedHue: 0.52, saturation: 0.36, brightness: 1.0, alpha: 1.0)
            )
        }

        let bassHue = (h - 0.055 + 1.0).truncatingRemainder(dividingBy: 1.0)
        let trebleHue = (h + 0.075).truncatingRemainder(dividingBy: 1.0)

        let bass = NSColor(
            calibratedHue: bassHue,
            saturation: min(1.0, s + 0.14),
            brightness: max(0.88, b * 0.96),
            alpha: 1.0
        )
        let mid = NSColor(
            calibratedHue: h,
            saturation: min(0.95, max(0.38, s)),
            brightness: max(0.95, b),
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

    private nonisolated static func brightened(_ color: NSColor, towardWhite amount: CGFloat) -> NSColor {
        interpolateColor(from: color, to: .white, t: amount)
    }

    private func colorForNormalizedPosition(_ u: CGFloat) -> NSColor {
        if u <= 0.5 {
            return Self.interpolateColor(from: palette.bass, to: palette.mid, t: u / 0.5)
        }
        return Self.interpolateColor(from: palette.mid, to: palette.treble, t: (u - 0.5) / 0.5)
    }

    // MARK: - Private Setup & Animation

    private func resetHitEnvelopes() {
        avgSubBass = 0.20
        avgBass = 0.22
        avgMid = 0.22
        avgTreble = 0.18
        bassHitEnvelope = 0
        kickHitEnvelope = 0
        midHitEnvelope = 0
        trebleHitEnvelope = 0
    }

    private func setupLightingLayers() {
        guard let rootLayer = self.layer else { return }

        let zeroActions: [String: CAAction] = [
            "bounds": NSNull(),
            "position": NSNull(),
            "frame": NSNull(),
            "opacity": NSNull(),
            "colors": NSNull(),
        ]

        for light in allLightingLayers {
            light.type = .radial
            light.startPoint = CGPoint(x: 0.5, y: 0.15)
            light.endPoint = CGPoint(x: 1.0, y: 1.0)
            light.opacity = 0
            light.isHidden = !isDJMode
            light.actions = zeroActions
            rootLayer.addSublayer(light)
        }

        applyLightingColors()
        updateLightingFrames()
    }

    private func applyLightingColors() {
        let hotBass = Self.brightened(palette.bass, towardWhite: 0.34)
        let hotKick = Self.brightened(Self.interpolateColor(from: palette.bass, to: palette.mid, t: 0.4), towardWhite: 0.38)
        let hotMid = Self.brightened(palette.mid, towardWhite: 0.32)
        let hotTreble = Self.brightened(palette.treble, towardWhite: 0.42)
        let hotSweep = Self.brightened(palette.mid, towardWhite: 0.55)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        subBassSpotLayer.colors = [
            hotBass.withAlphaComponent(0.96).cgColor,
            palette.bass.withAlphaComponent(0.58).cgColor,
            NSColor.clear.cgColor,
        ]
        subBassSpotLayer.locations = [0.0, 0.48, 1.0]

        kickBeamLayer.colors = [
            hotKick.withAlphaComponent(0.92).cgColor,
            palette.mid.withAlphaComponent(0.48).cgColor,
            NSColor.clear.cgColor,
        ]
        kickBeamLayer.locations = [0.0, 0.48, 1.0]

        midSpotLayer.colors = [
            hotMid.withAlphaComponent(0.88).cgColor,
            palette.mid.withAlphaComponent(0.45).cgColor,
            NSColor.clear.cgColor,
        ]
        midSpotLayer.locations = [0.0, 0.50, 1.0]

        trebleSpotLayer.colors = [
            hotTreble.withAlphaComponent(0.92).cgColor,
            palette.treble.withAlphaComponent(0.48).cgColor,
            NSColor.clear.cgColor,
        ]
        trebleSpotLayer.locations = [0.0, 0.48, 1.0]

        sweepBeamLayer.colors = [
            hotSweep.withAlphaComponent(0.95).cgColor,
            palette.treble.withAlphaComponent(0.44).cgColor,
            NSColor.clear.cgColor,
        ]
        sweepBeamLayer.locations = [0.0, 0.45, 1.0]

        CATransaction.commit()
    }

    private func updateLightingFrames() {
        let totalWidth = max(1, CGFloat(barCount) * barWidth + CGFloat(max(0, barCount - 1)) * barSpacing)
        let height: CGFloat = bounds.height > 0 ? bounds.height : 30.0

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        subBassSpotLayer.frame = CGRect(x: -totalWidth * 0.04, y: 0, width: totalWidth * 0.42, height: height)
        kickBeamLayer.frame = CGRect(x: totalWidth * 0.16, y: 0, width: totalWidth * 0.40, height: height)
        midSpotLayer.frame = CGRect(x: totalWidth * 0.34, y: 0, width: totalWidth * 0.40, height: height)
        trebleSpotLayer.frame = CGRect(x: totalWidth * 0.60, y: 0, width: totalWidth * 0.44, height: height)

        let sweepW = totalWidth * 0.34
        let sweepX = (totalWidth - sweepW) * sweepPosition
        sweepBeamLayer.frame = CGRect(x: sweepX, y: 0, width: sweepW, height: height)
        CATransaction.commit()
    }

    private func clearLightingOpacity() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for light in allLightingLayers {
            light.opacity = 0
        }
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
        baseBarColors = (0..<count).map { i in
            let u = CGFloat(i) / CGFloat(max(1, count - 1))
            return colorForNormalizedPosition(u)
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, bar) in barLayers.enumerated() {
            let u = CGFloat(i) / CGFloat(max(1, count - 1))
            let subtleEdgeLift = 0.88 + 0.12 * sin(u * .pi)
            bar.backgroundColor = baseBarColors[i].withAlphaComponent(subtleEdgeLift * stateAlpha).cgColor
        }
        CATransaction.commit()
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

        var subBassSum: CGFloat = 0
        var subBassN: Int = 0
        var bassSum: CGFloat = 0
        var bassN: Int = 0
        var midSum: CGFloat = 0
        var midN: Int = 0
        var trebleSum: CGFloat = 0
        var trebleN: Int = 0
        var energies = [CGFloat](repeating: 0, count: count)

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

            energies[i] = energy

            if u < 0.14 {
                subBassSum += energy
                subBassN += 1
            }
            if u < 0.30 {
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
            let smoothing: CGFloat = targetHeight > currentHeights[i] ? 0.62 : 0.26
            let next = currentHeights[i] + (targetHeight - currentHeights[i]) * smoothing
            maxDelta = max(maxDelta, abs(next - currentHeights[i]))
            currentHeights[i] = next
        }

        let subBassEnergy = subBassN > 0 ? (subBassSum / CGFloat(subBassN)) : 0
        let bassEnergy = bassN > 0 ? (bassSum / CGFloat(bassN)) : 0
        let midEnergy = midN > 0 ? (midSum / CGFloat(midN)) : 0
        let trebleEnergy = trebleN > 0 ? (trebleSum / CGFloat(trebleN)) : 0

        if isPlaying {
            avgSubBass = avgSubBass * 0.88 + subBassEnergy * 0.12
            avgBass = avgBass * 0.89 + bassEnergy * 0.11
            avgMid = avgMid * 0.90 + midEnergy * 0.10
            avgTreble = avgTreble * 0.90 + trebleEnergy * 0.10

            let subTransient = max(0, (subBassEnergy - avgSubBass) * 3.8)
            let bassInstant = min(1.0, max(subTransient, subBassEnergy > 0.55 ? (subBassEnergy - 0.30) * 1.45 : subBassEnergy * 0.65))
            bassHitEnvelope = max(bassHitEnvelope * 0.83, bassInstant)

            let kickTransient = max(0, (bassEnergy - avgBass) * 3.5)
            let kickInstant = min(1.0, max(kickTransient, bassEnergy * 0.78))
            kickHitEnvelope = max(kickHitEnvelope * 0.85, kickInstant)

            let midTransient = max(0, (midEnergy - avgMid) * 3.4)
            let midInstant = min(1.0, max(midTransient, midEnergy * 0.74))
            midHitEnvelope = max(midHitEnvelope * 0.86, midInstant)

            let trebleTransient = max(0, (trebleEnergy - avgTreble) * 3.8)
            let trebleInstant = min(1.0, max(trebleTransient, trebleEnergy * 0.72))
            trebleHitEnvelope = max(trebleHitEnvelope * 0.82, trebleInstant)

            // Sweep beam glides faster when bass/kick hits for lively club motion.
            let sweepSpeed = 1.65 + Double(bassHitEnvelope * 1.4)
            sweepPosition = CGFloat(0.5 + 0.5 * sin(phase * sweepSpeed))
        } else {
            bassHitEnvelope *= 0.80
            kickHitEnvelope *= 0.80
            midHitEnvelope *= 0.80
            trebleHitEnvelope *= 0.80
        }

        if isDJMode {
            let totalWidth = max(1, CGFloat(count) * barWidth + CGFloat(max(0, count - 1)) * barSpacing)
            let height: CGFloat = bounds.height > 0 ? bounds.height : 30.0
            let sweepW = totalWidth * 0.34
            let sweepX = (totalWidth - sweepW) * sweepPosition

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if isPlaying {
                subBassSpotLayer.opacity = Float(min(1.0, 0.22 + bassHitEnvelope * 0.78))
                kickBeamLayer.opacity = Float(min(1.0, 0.16 + kickHitEnvelope * 0.82))
                midSpotLayer.opacity = Float(min(0.95, 0.14 + midHitEnvelope * 0.78))
                trebleSpotLayer.opacity = Float(min(0.98, 0.14 + trebleHitEnvelope * 0.84))

                let sweepFlash = max(bassHitEnvelope * 0.85, max(kickHitEnvelope * 0.75, trebleHitEnvelope * 0.70))
                sweepBeamLayer.frame = CGRect(x: sweepX, y: 0, width: sweepW, height: height)
                sweepBeamLayer.opacity = Float(min(1.0, 0.18 + sweepFlash * 0.82))

                // Brighten active peaks toward luminous white-tinted cover color on bass/beat hits.
                for (i, bar) in barLayers.enumerated() where i < baseBarColors.count && i < energies.count {
                    let e = energies[i]
                    let flashAmount = min(0.52, max(0, (e - 0.52) * 0.72) + bassHitEnvelope * 0.18)
                    let dynamicColor = flashAmount > 0.02
                        ? Self.brightened(baseBarColors[i], towardWhite: flashAmount)
                        : baseBarColors[i]
                    bar.backgroundColor = dynamicColor.withAlphaComponent(1.0).cgColor
                }
            } else {
                for light in allLightingLayers {
                    light.opacity = 0
                }
            }
            CATransaction.commit()
        }

        onBeatEnergyUpdate?(bassHitEnvelope, kickHitEnvelope, midHitEnvelope, trebleHitEnvelope)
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
