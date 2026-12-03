import AppKit
import Foundation

/// Cached, `Sendable` raw artwork payload fetched from YouTube Music thumbnails.
struct ArtworkPayload: Sendable {
    let url: String
    let imageData: Data
}

/// Async album artwork fetcher with in-memory caching and vibrant accent extraction
/// for OLED Touch Bar tinting.
actor ArtworkService {
    private let session: URLSession
    private var cache: [String: Data] = [:]

    init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 8
            config.timeoutIntervalForResource = 12
            self.session = URLSession(configuration: config)
        }
    }

    func fetchArtworkData(for urlString: String) async -> Data? {
        if let cached = cache[urlString] {
            return cached
        }
        guard let url = URL(string: urlString) else { return nil }

        var request = URLRequest(url: url)
        request.setValue("TouchLyrics/1.0.0", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  !data.isEmpty
            else {
                return nil
            }
            cache[urlString] = data
            return data
        } catch {
            return nil
        }
    }

    /// Extracts a luminous, high-contrast accent color from album art so the Touch Bar
    /// beat wave harmonizes with the cover while remaining crisp against pure OLED black.
    @MainActor
    static func vibrantAccentColor(from image: NSImage) -> NSColor {
        let sampleSize = 8
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: sampleSize,
            pixelsHigh: sampleSize,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return NSColor(calibratedRed: 0.45, green: 0.85, blue: 1.0, alpha: 1.0)
        }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(
            in: NSRect(x: 0, y: 0, width: sampleSize, height: sampleSize),
            from: .zero,
            operation: .copy,
            fraction: 1.0
        )
        NSGraphicsContext.restoreGraphicsState()

        var bestColor: NSColor?
        var bestScore: CGFloat = -1

        for y in 0..<sampleSize {
            for x in 0..<sampleSize {
                guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                var h: CGFloat = 0
                var s: CGFloat = 0
                var b: CGFloat = 0
                var a: CGFloat = 0
                color.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
                guard a > 0.5 else { continue }

                // Favor saturated, moderately bright colors over dark shadows or washed highlights.
                let score = (s * 1.4) + (b * 0.6)
                if score > bestScore && b > 0.18 {
                    bestScore = score
                    bestColor = NSColor(
                        calibratedHue: h,
                        saturation: min(max(s, 0.35), 0.90),
                        brightness: max(b, 0.88),
                        alpha: 1.0
                    )
                }
            }
        }

        return bestColor ?? NSColor(calibratedWhite: 0.94, alpha: 1.0)
    }
}
