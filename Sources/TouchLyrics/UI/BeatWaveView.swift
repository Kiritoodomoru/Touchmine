import AppKit
import QuartzCore

/// Real-time bottom-up Bass → Mid → Treble audio spectrum waveform rendered on the right side
/// of the Touch Bar lyric view. Supports Normal mode and automatic 2.5× wider DJ Mode with
/// subtle cover-matched Bass/Mid/Treble color gradation and a juggling multi-light stage rig
/// where Bass, Beat (Mid/Snare), and Treble hits fire distinct alternating lights.
@MainActor
final class BeatWaveView: NSView {
    struct SpectrumPalette: Sendable {
        let bass: NSColor
        let mid: NSColor
        let treble: NSColor
    }

    /// Snapshot of independent juggling light intensities in `[0, 1]` for strip-level fixtures.
    struct JugglingLightState: Sendable {
        let bassLeft: CGFloat      // Fires on odd bass hits (left/cover side)
        let bassCenter: CGFloat    // Fires on even bass hits (left-center)
        let beatLeft: CGFloat      // Fires on odd beat/snare hits (center-left)
        let beatRight: CGFloat     // Fires on even beat/snare hits (center-right)
        let trebleSpark: CGFloat   // Fires on sharp treble/hi-hat hits (right edge)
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

    // 6 distinct juggling radial fixtures behind the DJ wave (zero bottom line):
    // Bass A/B juggle on sub-bass hits, Beat A/B juggle on mid/snare hits, Treble A/B juggle on hi-hats.
    private let bassLightA = CAGradientLayer()
    private let bassLightB = CAGradientLayer()
    private let beatLightA = CAGradientLayer()
    private let beatLightB = CAGradientLayer()
    private let trebleLightA = CAGradientLayer()
    private let trebleLightB = CAGradientLayer()

    private var phase: Double = 0
    private var animationTimer: Timer?
    private var isPlaying: Bool = false
    private(set) var isDJMode: Bool = false
    private var accentColor: NSColor = NSColor(calibratedWhite: 0.95, alpha: 1.0)
    private var palette: SpectrumPalette

    // Moving baselines for clean transient separation (Bass vs Beat vs Treble)
    private var avgSubBass: CGFloat = 0.22
    private var avgBeatMid: CGFloat = 0.22
    private var avgTreble: CGFloat = 0.18
    private var prevSubBass: CGFloat = 0
    private var prevBeatMid: CGFloat = 0
    private var prevTreble: CGFloat = 0

    // Independent alternating channel envelopes + refractory cooldowns so lights visibly juggle
    private var bassEnvA: CGFloat = 0
    private var bassEnvB: CGFloat = 0
    private var beatEnvA: CGFloat = 0
    private var beatEnvB: CGFloat = 0
    private var trebleEnvA: CGFloat = 0
    private var trebleEnvB: CGFloat = 0

    private var bassToggle: Bool = false
    private var beatToggle: Bool = false
    private var trebleToggle: Bool = false

    private var bassCooldown: Int = 0
    private var beatCooldown: Int = 0
    private var trebleCooldown: Int = 0

    /// Emits independent juggling light states at 60fps for the strip-level fixtures.
    var onJugglingLightUpdate: ((JugglingLightState) -> Void)?

    private var barCount: Int {
        isDJMode ? djBarCount : normalBarCount
    }

    private var allLightingLayers: [CAGradientLayer] {
        [bassLightA, bassLightB, beatLightA, beatLightB, trebleLightA, trebleLightB]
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
            onJugglingLightUpdate?(JugglingLightState(bassLeft: 0, bassCenter: 0, beatLeft: 0, beatRight: 0, trebleSpark: 0))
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
            onJugglingLightUpdate?(JugglingLightState(bassLeft: 0, bassCenter: 0, beatLeft: 0, beatRight: 0, trebleSpark: 0))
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

    /// Derives a cover-faithful 3-stop palette where Bass, Mid (Beat), and Treble have distinct
    /// harmonic tints derived from the album artwork so both the wave gradation and juggling lights pop.
    nonisolated static func spectrumPalette(from accent: NSColor) -> SpectrumPalette {
        let srgb = accent.usingColorSpace(.sRGB) ?? accent
        var h: CGFloat = 0
        var s: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        srgb.getHue(&h, saturation: &s, brightness: &b, alpha: &a)

        if s < 0.12 {
            return SpectrumPalette(
                bass: NSColor(calibratedHue: 0.64, saturation: 0.48, brightness: 0.94, alpha: 1.0),
                mid: NSColor(calibratedHue: 0.56, saturation: 0.14, brightness: 1.0, alpha: 1.0),
                treble: NSColor(calibratedHue: 0.48, saturation: 0.46, brightness: 1.0, alpha: 1.0)
            )
        }

        let bassHue = (h - 0.065 + 1.0).truncatingRemainder(dividingBy: 1.0)
        let trebleHue = (h + 0.095).truncatingRemainder(dividingBy: 1.0)

        let bass = NSColor(
            calibratedHue: bassHue,
            saturation: min(1.0, s + 0.16),
            brightness: max(0.90, b * 0.96),
            alpha: 1.0
        )
        let mid = NSColor(
            calibratedHue: h,
            saturation: min(0.95, max(0.42, s)),
            brightness: max(0.96, b),
            alpha: 1.0
        )
        let treble = NSColor(
            calibratedHue: trebleHue,
            saturation: max(0.28, s * 0.72),
            brightness: 1.0,
            alpha: 1.0
        )
        return SpectrumPalette(bass: bass, mid: mid, treble: treble)
    }

    /// Derives contrasting stage-lighting colors for Bass vs Beat vs Treble from the cover accent
    /// so juggling Bass hits and Beat hits never look like the same color or light.
    nonisolated static func stageLightColors(from accent: NSColor) -> (bass: NSColor, beat: NSColor, treble: NSColor) {
        let srgb = accent.usingColorSpace(.sRGB) ?? accent
        var h: CGFloat = 0
        var s: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        srgb.getHue(&h, saturation: &s, brightness: &b, alpha: &a)

        if s < 0.12 {
            return (
                bass: NSColor(calibratedHue: 0.68, saturation: 0.78, brightness: 1.0, alpha: 1.0),
                beat: NSColor(calibratedHue: 0.52, saturation: 0.72, brightness: 1.0, alpha: 1.0),
                treble: NSColor(calibratedHue: 0.12, saturation: 0.55, brightness: 1.0, alpha: 1.0)
            )
        }

        let bassHue = (h - 0.07 + 1.0).truncatingRemainder(dividingBy: 1.0)
        let beatHue = (h + 0.14).truncatingRemainder(dividingBy: 1.0)
        let trebleHue = (h + 0.28).truncatingRemainder(dividingBy: 1.0)

        return (
            bass: NSColor(calibratedHue: bassHue, saturation: min(1.0, s + 0.20), brightness: 1.0, alpha: 1.0),
            beat: NSColor(calibratedHue: beatHue, saturation: min(1.0, max(0.55, s)), brightness: 1.0, alpha: 1.0),
            treble: NSColor(calibratedHue: trebleHue, saturation: min(0.95, max(0.45, s * 0.85)), brightness: 1.0, alpha: 1.0)
        )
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
        avgSubBass = 0.22
        avgBeatMid = 0.22
        avgTreble = 0.18
        prevSubBass = 0
        prevBeatMid = 0
        prevTreble = 0
        bassEnvA = 0
        bassEnvB = 0
        beatEnvA = 0
        beatEnvB = 0
        trebleEnvA = 0
        trebleEnvB = 0
        bassCooldown = 0
        beatCooldown = 0
        trebleCooldown = 0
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
            light.startPoint = CGPoint(x: 0.5, y: 0.18)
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
        let stage = Self.stageLightColors(from: accentColor)
        let hotBass = Self.brightened(stage.bass, towardWhite: 0.34)
        let hotBeat = Self.brightened(stage.beat, towardWhite: 0.42)
        let hotTreble = Self.brightened(stage.treble, towardWhite: 0.48)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        for bassLight in [bassLightA, bassLightB] {
            bassLight.colors = [
                hotBass.withAlphaComponent(1.0).cgColor,
                stage.bass.withAlphaComponent(0.60).cgColor,
                NSColor.clear.cgColor,
            ]
            bassLight.locations = [0.0, 0.46, 1.0]
        }

        for beatLight in [beatLightA, beatLightB] {
            beatLight.colors = [
                hotBeat.withAlphaComponent(1.0).cgColor,
                stage.beat.withAlphaComponent(0.56).cgColor,
                NSColor.clear.cgColor,
            ]
            beatLight.locations = [0.0, 0.45, 1.0]
        }

        for trebleLight in [trebleLightA, trebleLightB] {
            trebleLight.colors = [
                hotTreble.withAlphaComponent(0.98).cgColor,
                stage.treble.withAlphaComponent(0.50).cgColor,
                NSColor.clear.cgColor,
            ]
            trebleLight.locations = [0.0, 0.44, 1.0]
        }

        CATransaction.commit()
    }

    private func updateLightingFrames() {
        let totalWidth = max(1, CGFloat(barCount) * barWidth + CGFloat(max(0, barCount - 1)) * barSpacing)
        let height: CGFloat = bounds.height > 0 ? bounds.height : 30.0
        let spotW = totalWidth * 0.28

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Staggered positions so Bass A/B, Beat A/B, and Treble A/B visibly juggle across the wave:
        bassLightA.frame = CGRect(x: -spotW * 0.10, y: 0, width: spotW, height: height)
        bassLightB.frame = CGRect(x: totalWidth * 0.22, y: 0, width: spotW, height: height)

        beatLightA.frame = CGRect(x: totalWidth * 0.12, y: 0, width: spotW, height: height)
        beatLightB.frame = CGRect(x: totalWidth * 0.50, y: 0, width: spotW, height: height)

        trebleLightA.frame = CGRect(x: totalWidth * 0.62, y: 0, width: spotW, height: height)
        trebleLightB.frame = CGRect(x: totalWidth * 0.76, y: 0, width: spotW, height: height)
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
        var beatMidSum: CGFloat = 0
        var beatMidN: Int = 0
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
                    // Alternating synthetic groove (Kick on downbeat, Snare on off-beat, Hi-Hat on 8ths)
                    let rawEnergy: Double
                    if u < 0.25 {
                        let kick = pow(0.5 + 0.5 * sin(phase * 6.4 - u * 1.8), 4.0)
                        rawEnergy = 0.12 + 0.88 * kick
                    } else if u < 0.68 {
                        let snare = pow(0.5 + 0.5 * sin(phase * 6.4 + .pi), 4.0)
                        let groove = 0.5 + 0.5 * sin(phase * 8.1 + u * 8.0)
                        rawEnergy = 0.10 + 0.85 * (0.72 * snare + 0.28 * groove)
                    } else {
                        let hat = pow(0.5 + 0.5 * sin(phase * 12.8 + .pi * 0.5), 3.0)
                        let sparkle = 0.5 + 0.5 * cos(phase * 19.2 - u * 14.0)
                        rawEnergy = 0.08 + 0.78 * (0.65 * hat + 0.35 * sparkle)
                    }
                    energy = CGFloat(min(1.0, max(0.0, rawEnergy)))
                }
            } else {
                energy = 0
            }

            energies[i] = energy

            if u < 0.18 {
                subBassSum += energy
                subBassN += 1
            } else if u >= 0.32 && u < 0.68 {
                beatMidSum += energy
                beatMidN += 1
            } else if u >= 0.70 {
                trebleSum += energy
                trebleN += 1
            }

            let targetHeight = minBarHeight + span * energy
            let smoothing: CGFloat = targetHeight > currentHeights[i] ? 0.64 : 0.26
            let next = currentHeights[i] + (targetHeight - currentHeights[i]) * smoothing
            maxDelta = max(maxDelta, abs(next - currentHeights[i]))
            currentHeights[i] = next
        }

        let subBass = subBassN > 0 ? (subBassSum / CGFloat(subBassN)) : 0
        let beatMid = beatMidN > 0 ? (beatMidSum / CGFloat(beatMidN)) : 0
        let treble = trebleN > 0 ? (trebleSum / CGFloat(trebleN)) : 0

        if isPlaying {
            avgSubBass = avgSubBass * 0.90 + subBass * 0.10
            avgBeatMid = avgBeatMid * 0.90 + beatMid * 0.10
            avgTreble = avgTreble * 0.90 + treble * 0.10

            // Fast snap-down decay so inactive lights go dark between hits (high contrast juggling!)
            bassEnvA *= 0.80
            bassEnvB *= 0.80
            beatEnvA *= 0.80
            beatEnvB *= 0.80
            trebleEnvA *= 0.76
            trebleEnvB *= 0.76

            if bassCooldown > 0 { bassCooldown -= 1 }
            if beatCooldown > 0 { beatCooldown -= 1 }
            if trebleCooldown > 0 { trebleCooldown -= 1 }

            // 1. BASS HIT (strictly sub-bass transient rising sharply above baseline)
            let bassRise = subBass - prevSubBass
            let bassOverAvg = subBass - avgSubBass
            let isBassHit = bassCooldown == 0 && ((bassOverAvg > 0.08 && bassRise > 0.025) || (subBass > 0.74 && bassRise > 0.01))
            if isBassHit {
                let strength = min(1.0, max(0.72, subBass * 1.15))
                bassToggle.toggle()
                if bassToggle {
                    bassEnvA = strength
                    bassEnvB *= 0.25
                } else {
                    bassEnvB = strength
                    bassEnvA *= 0.25
                }
                // Duck beat lights slightly on pure bass hit so bass and beat visibly alternate
                beatEnvA *= 0.45
                beatEnvB *= 0.45
                bassCooldown = 9 // ~150ms refractory period so each bass hit toggles cleanly
            }

            // 2. BEAT / SNARE HIT (mid/snare transient decoupled from bass hits)
            let beatRise = beatMid - prevBeatMid
            let beatOverAvg = beatMid - avgBeatMid
            let isBeatHit = !isBassHit && beatCooldown == 0 && ((beatOverAvg > 0.07 && beatRise > 0.02) || (beatMid > 0.66 && beatRise > 0.015))
            if isBeatHit {
                let strength = min(1.0, max(0.70, beatMid * 1.15))
                beatToggle.toggle()
                if beatToggle {
                    beatEnvA = strength
                    beatEnvB *= 0.25
                } else {
                    beatEnvB = strength
                    beatEnvA *= 0.25
                }
                // Duck bass lights slightly on snare/beat hit for crisp juggling contrast
                bassEnvA *= 0.50
                bassEnvB *= 0.50
                beatCooldown = 8
            }

            // 3. TREBLE / HI-HAT HIT (crisp high-frequency sparkle alternating right-side spots)
            let trebleRise = treble - prevTreble
            let trebleOverAvg = treble - avgTreble
            let isTrebleHit = trebleCooldown == 0 && ((trebleOverAvg > 0.065 && trebleRise > 0.02) || (treble > 0.62 && trebleRise > 0.015))
            if isTrebleHit {
                let strength = min(1.0, max(0.68, treble * 1.15))
                trebleToggle.toggle()
                if trebleToggle {
                    trebleEnvA = strength
                    trebleEnvB *= 0.25
                } else {
                    trebleEnvB = strength
                    trebleEnvA *= 0.25
                }
                trebleCooldown = 6
            }

            prevSubBass = subBass
            prevBeatMid = beatMid
            prevTreble = treble
        } else {
            bassEnvA *= 0.78
            bassEnvB *= 0.78
            beatEnvA *= 0.78
            beatEnvB *= 0.78
            trebleEnvA *= 0.75
            trebleEnvB *= 0.75
        }

        let lightState = JugglingLightState(
            bassLeft: bassEnvA,
            bassCenter: bassEnvB,
            beatLeft: beatEnvA,
            beatRight: beatEnvB,
            trebleSpark: max(trebleEnvA, trebleEnvB)
        )

        if isDJMode {
            let maxBass = max(bassEnvA, bassEnvB)
            let maxBeat = max(beatEnvA, beatEnvB)
            let maxTreble = max(trebleEnvA, trebleEnvB)

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if isPlaying {
                bassLightA.opacity = Float(bassEnvA)
                bassLightB.opacity = Float(bassEnvB)
                beatLightA.opacity = Float(beatEnvA)
                beatLightB.opacity = Float(beatEnvB)
                trebleLightA.opacity = Float(trebleEnvA)
                trebleLightB.opacity = Float(trebleEnvB)

                // Brighten active wave bars selectively in whichever zone (Bass / Beat / Treble) just hit!
                for (i, bar) in barLayers.enumerated() where i < baseBarColors.count && i < energies.count {
                    let u = CGFloat(i) / CGFloat(max(1, count - 1))
                    let zoneBoost: CGFloat
                    if u < 0.30 {
                        zoneBoost = maxBass * 0.42
                    } else if u < 0.68 {
                        zoneBoost = maxBeat * 0.40
                    } else {
                        zoneBoost = maxTreble * 0.45
                    }
                    let peakBoost = max(0, (energies[i] - 0.55) * 0.55)
                    let flashAmount = min(0.62, zoneBoost + peakBoost)
                    let dynamicColor = flashAmount > 0.03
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

        onJugglingLightUpdate?(lightState)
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
