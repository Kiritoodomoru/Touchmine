import AppKit
import QuartzCore

/// Non-activating native macOS floating HUD displayed briefly on the main screen
/// whenever the user taps the invisible `-` or `+` lyric sync zones on the Touch Bar.
@MainActor
final class SyncOffsetHUD {
    private let panel: NSPanel
    private let badgeView: NSView
    private let badgeLabel: NSTextField
    private let offsetLabel: NSTextField
    private let subtitleLabel: NSTextField

    private var hideTimer: Timer?
    private let panelSize = NSSize(width: 214, height: 64)

    init() {
        let contentRect = NSRect(origin: .zero, size: panelSize)
        self.panel = NSPanel(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.badgeView = NSView(frame: NSRect(x: 0, y: 0, width: 34, height: 34))
        self.badgeLabel = NSTextField(labelWithString: "+")
        self.offsetLabel = NSTextField(labelWithString: "0.0s")
        self.subtitleLabel = NSTextField(labelWithString: "Lyric Sync")

        configurePanel()
        configureContent()
    }

    /// Shows the HUD on the main display indicating the applied step (`+0.1` / `-0.1` / `0`)
    /// and the current total lyric offset in seconds.
    func show(delta: TimeInterval, totalOffset: TimeInterval, accentColor: NSColor? = nil) {
        let roundedTotal = (totalOffset * 10.0).rounded() / 10.0
        let normalizedTotal = abs(roundedTotal) < 0.001 ? 0.0 : roundedTotal

        let badgeText: String
        let badgeTint: NSColor
        if delta > 0.001 {
            badgeText = "+"
            badgeTint = accentColor ?? NSColor(calibratedRed: 0.35, green: 0.85, blue: 0.65, alpha: 1.0)
        } else if delta < -0.001 {
            badgeText = "−"
            badgeTint = accentColor ?? NSColor(calibratedRed: 0.98, green: 0.68, blue: 0.32, alpha: 1.0)
        } else {
            badgeText = "0"
            badgeTint = NSColor(calibratedWhite: 0.82, alpha: 1.0)
        }

        badgeLabel.stringValue = badgeText
        badgeLabel.textColor = badgeTint
        badgeView.layer?.backgroundColor = badgeTint.withAlphaComponent(0.18).cgColor
        badgeView.layer?.borderColor = badgeTint.withAlphaComponent(0.45).cgColor

        let signPrefix = normalizedTotal > 0 ? "+" : ""
        offsetLabel.stringValue = String(format: "%@%.1fs", signPrefix, normalizedTotal)

        if abs(normalizedTotal) < 0.001 {
            subtitleLabel.stringValue = "Lyrics Synced"
        } else if normalizedTotal > 0 {
            subtitleLabel.stringValue = "Lyrics Earlier (+)"
        } else {
            subtitleLabel.stringValue = "Lyrics Later (−)"
        }

        positionOnMainScreen()

        hideTimer?.invalidate()
        hideTimer = nil

        if !panel.isVisible || panel.alphaValue < 0.99 {
            panel.alphaValue = panel.isVisible ? panel.alphaValue : 0.0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.12
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1.0
            }
        }

        let timer = Timer(timeInterval: 1.25, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.fadeOut()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        hideTimer = timer
    }

    func hideImmediately() {
        hideTimer?.invalidate()
        hideTimer = nil
        panel.orderOut(nil)
    }

    // MARK: - Private Setup

    private func configurePanel() {
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .ignoresCycle,
            .transient,
        ]
    }

    private func configureContent() {
        let visualEffect = NSVisualEffectView(frame: NSRect(origin: .zero, size: panelSize))
        visualEffect.material = .hudWindow
        visualEffect.blendingMode = .behindWindow
        visualEffect.state = .active
        visualEffect.appearance = NSAppearance(named: .darkAqua)
        visualEffect.wantsLayer = true
        visualEffect.layer?.cornerRadius = 18
        visualEffect.layer?.masksToBounds = true
        visualEffect.layer?.borderWidth = 0.75
        visualEffect.layer?.borderColor = NSColor(calibratedWhite: 1.0, alpha: 0.16).cgColor

        badgeView.wantsLayer = true
        badgeView.translatesAutoresizingMaskIntoConstraints = false
        badgeView.layer?.cornerRadius = 17
        badgeView.layer?.borderWidth = 1.0

        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        badgeLabel.font = NSFont.systemFont(ofSize: 21, weight: .bold)
        badgeLabel.alignment = .center
        badgeView.addSubview(badgeLabel)

        offsetLabel.translatesAutoresizingMaskIntoConstraints = false
        offsetLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 18, weight: .semibold)
        offsetLabel.textColor = .white
        offsetLabel.alignment = .left

        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        subtitleLabel.textColor = NSColor(calibratedWhite: 0.72, alpha: 1.0)
        subtitleLabel.alignment = .left

        visualEffect.addSubview(badgeView)
        visualEffect.addSubview(offsetLabel)
        visualEffect.addSubview(subtitleLabel)

        NSLayoutConstraint.activate([
            badgeView.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor, constant: 15),
            badgeView.centerYAnchor.constraint(equalTo: visualEffect.centerYAnchor),
            badgeView.widthAnchor.constraint(equalToConstant: 34),
            badgeView.heightAnchor.constraint(equalToConstant: 34),

            badgeLabel.centerXAnchor.constraint(equalTo: badgeView.centerXAnchor),
            badgeLabel.centerYAnchor.constraint(equalTo: badgeView.centerYAnchor, constant: -1),

            offsetLabel.leadingAnchor.constraint(equalTo: badgeView.trailingAnchor, constant: 13),
            offsetLabel.trailingAnchor.constraint(lessThanOrEqualTo: visualEffect.trailingAnchor, constant: -14),
            offsetLabel.topAnchor.constraint(equalTo: visualEffect.topAnchor, constant: 12),

            subtitleLabel.leadingAnchor.constraint(equalTo: offsetLabel.leadingAnchor),
            subtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: visualEffect.trailingAnchor, constant: -14),
            subtitleLabel.topAnchor.constraint(equalTo: offsetLabel.bottomAnchor, constant: 1),
        ])

        panel.contentView = visualEffect
    }

    private func positionOnMainScreen() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let visible = screen.visibleFrame
        let x = visible.midX - (panelSize.width / 2.0)
        let y = visible.minY + 76.0
        panel.setFrameOrigin(NSPoint(x: round(x), y: round(y)))
    }

    private func fadeOut() {
        hideTimer?.invalidate()
        hideTimer = nil
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.24
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            panel.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.panel.alphaValue < 0.05 else { return }
                self.panel.orderOut(nil)
            }
        })
    }
}
