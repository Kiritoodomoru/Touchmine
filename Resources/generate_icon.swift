import AppKit
import CoreGraphics
import Foundation

// Generates a 1024x1024 macOS app icon PNG for Touchmine (OLED dark squircle with
// glowing cover-inspired Bass→Mid→Treble waveform bars and music accent).
let outputPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon-1024.png"
let size = 1024
let rect = CGRect(x: 0, y: 0, width: size, height: size)

guard let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: size,
    pixelsHigh: size,
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
) else {
    fputs("Failed to allocate bitmap\n", stderr)
    exit(1)
}

NSGraphicsContext.saveGraphicsState()
guard let nsCtx = NSGraphicsContext(bitmapImageRep: rep) else {
    exit(1)
}
NSGraphicsContext.current = nsCtx
let ctx = nsCtx.cgContext
ctx.setAllowsAntialiasing(true)
ctx.setShouldAntialias(true)

// Clear transparent canvas
ctx.clear(rect)

// macOS Big Sur / Sonoma / Sequoia icon safe inset (~100px padding around 824x824 squircle)
let inset: CGFloat = 96
let iconRect = rect.insetBy(dx: inset, dy: inset)
let cornerRadius: CGFloat = 186
let roundedPath = CGPath(roundedRect: iconRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

// Outer subtle drop shadow
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 36, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.45))
ctx.addPath(roundedPath)
ctx.setFillColor(CGColor(red: 0.06, green: 0.06, blue: 0.09, alpha: 1.0))
ctx.fillPath()
ctx.restoreGState()

// Clip inside the squircle for internal gradients & lighting
ctx.saveGState()
ctx.addPath(roundedPath)
ctx.clip()

let colorSpace = CGColorSpaceCreateDeviceRGB()

// 1. Deep OLED dark background gradient
let bgColors = [
    CGColor(red: 0.05, green: 0.05, blue: 0.08, alpha: 1.0),
    CGColor(red: 0.09, green: 0.08, blue: 0.15, alpha: 1.0),
    CGColor(red: 0.04, green: 0.04, blue: 0.06, alpha: 1.0),
] as CFArray
if let bgGrad = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 0.55, 1.0]) {
    ctx.drawLinearGradient(
        bgGrad,
        start: CGPoint(x: iconRect.minX, y: iconRect.maxY),
        end: CGPoint(x: iconRect.maxX, y: iconRect.minY),
        options: []
    )
}

// 2. Ambient juggling Bass (magenta-violet left) + Beat (cyan center) + Treble (ice-mint right) stage glow
func drawGlow(center: CGPoint, radius: CGFloat, color: (CGFloat, CGFloat, CGFloat), alpha: CGFloat) {
    let colors = [
        CGColor(red: color.0, green: color.1, blue: color.2, alpha: alpha),
        CGColor(red: color.0, green: color.1, blue: color.2, alpha: alpha * 0.30),
        CGColor(red: color.0, green: color.1, blue: color.2, alpha: 0.0),
    ] as CFArray
    if let grad = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0.0, 0.45, 1.0]) {
        ctx.drawRadialGradient(grad, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
    }
}

drawGlow(center: CGPoint(x: iconRect.minX + 210, y: iconRect.minY + 230), radius: 340, color: (0.95, 0.25, 0.65), alpha: 0.55)
drawGlow(center: CGPoint(x: iconRect.midX, y: iconRect.minY + 260), radius: 360, color: (0.35, 0.55, 1.0), alpha: 0.45)
drawGlow(center: CGPoint(x: iconRect.maxX - 190, y: iconRect.minY + 250), radius: 340, color: (0.20, 0.92, 0.88), alpha: 0.52)

// 3. Top lyric lines hint (minimal translucent pill bars evoking Touch Bar synced lyrics)
func drawRoundedRect(_ r: CGRect, radius: CGFloat, color: CGColor) {
    let p = CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
    ctx.addPath(p)
    ctx.setFillColor(color)
    ctx.fillPath()
}

drawRoundedRect(
    CGRect(x: iconRect.minX + 124, y: iconRect.maxY - 198, width: 350, height: 34),
    radius: 17,
    color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.92)
)
drawRoundedRect(
    CGRect(x: iconRect.minX + 124, y: iconRect.maxY - 262, width: 220, height: 24),
    radius: 12,
    color: CGColor(red: 1, green: 1, blue: 1, alpha: 0.34)
)

// 4. Crisp bottom-up 9-bar Bass → Mid → Treble spectrum wave
let barHeights: [CGFloat] = [140, 290, 210, 355, 250, 390, 280, 330, 175]
let barCount = barHeights.count
let barWidth: CGFloat = 44
let barSpacing: CGFloat = 24
let totalWaveW = CGFloat(barCount) * barWidth + CGFloat(barCount - 1) * barSpacing
let startX = iconRect.midX - totalWaveW / 2.0
let baseY = iconRect.minY + 120

func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * t }

for (i, h) in barHeights.enumerated() {
    let u = CGFloat(i) / CGFloat(barCount - 1)
    let (r, g, b): (CGFloat, CGFloat, CGFloat)
    if u < 0.5 {
        let t = u / 0.5
        r = lerp(0.98, 0.45, t)
        g = lerp(0.28, 0.62, t)
        b = lerp(0.68, 1.00, t)
    } else {
        let t = (u - 0.5) / 0.5
        r = lerp(0.45, 0.22, t)
        g = lerp(0.62, 0.96, t)
        b = lerp(1.00, 0.88, t)
    }

    let x = startX + CGFloat(i) * (barWidth + barSpacing)
    let barRect = CGRect(x: x, y: baseY, width: barWidth, height: h)
    let barPath = CGPath(roundedRect: barRect, cornerWidth: barWidth / 2.0, cornerHeight: barWidth / 2.0, transform: nil)

    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 24, color: CGColor(red: r, green: g, blue: b, alpha: 0.72))
    ctx.addPath(barPath)
    ctx.clip()

    let gradColors = [
        CGColor(red: r, green: g, blue: b, alpha: 0.88),
        CGColor(red: min(1, r + 0.22), green: min(1, g + 0.22), blue: min(1, b + 0.22), alpha: 1.0),
    ] as CFArray
    if let barGrad = CGGradient(colorsSpace: colorSpace, colors: gradColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            barGrad,
            start: CGPoint(x: barRect.midX, y: barRect.minY),
            end: CGPoint(x: barRect.midX, y: barRect.maxY),
            options: []
        )
    }
    ctx.restoreGState()
}

// 5. Crisp hairline glass rim inside squircle
ctx.addPath(roundedPath)
ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.16))
ctx.setLineWidth(4)
ctx.strokePath()

ctx.restoreGState()
NSGraphicsContext.restoreGraphicsState()

guard let pngData = rep.representation(using: .png, properties: [:]) else {
    fputs("Failed to encode PNG\n", stderr)
    exit(1)
}
try pngData.write(to: URL(fileURLWithPath: outputPath))
print("Generated icon PNG at \(outputPath)")
