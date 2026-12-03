import Foundation

/// Represents the current playback source feeding TouchLyrics.
enum PlaybackSource: String, Sendable, Equatable {
    case safariYouTubeMusic = "YouTube Music (Safari)"
    case mediaControl = "media-control"
    case spotify = "Spotify"
    case appleMusic = "Music"
    case none = "Idle"
}

/// Snapshot of the currently playing (or paused) media track and its timing anchor.
struct NowPlayingTrack: Sendable, Equatable {
    let title: String
    let artist: String
    let album: String
    let artworkURL: String?
    let duration: TimeInterval
    let elapsedTime: TimeInterval
    let playbackRate: Double
    let timestamp: Date
    let source: PlaybackSource

    init(
        title: String,
        artist: String,
        album: String,
        artworkURL: String? = nil,
        duration: TimeInterval,
        elapsedTime: TimeInterval,
        playbackRate: Double,
        timestamp: Date,
        source: PlaybackSource
    ) {
        self.title = title
        self.artist = artist
        self.album = album
        self.artworkURL = artworkURL
        self.duration = duration
        self.elapsedTime = elapsedTime
        self.playbackRate = playbackRate
        self.timestamp = timestamp
        self.source = source
    }

    var isPlaying: Bool {
        playbackRate > 0.001
    }

    /// Stable normalized identifier for detecting track changes and caching lyrics.
    var cacheKey: String {
        let normTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normAlbum = album.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "\(normArtist)||\(normTitle)||\(normAlbum)"
    }

    /// Human-readable fallback string when lyrics are unavailable or instrumental.
    var fallbackDisplayText: String {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanArtist.isEmpty {
            return "♪ \(cleanTitle)"
        }
        return "♪ \(cleanTitle) — \(cleanArtist)"
    }

    /// Interpolates the current playback position at `date` without polling overhead.
    func interpolatedPosition(at date: Date = Date()) -> TimeInterval {
        let raw: TimeInterval
        if isPlaying {
            let delta = max(0, date.timeIntervalSince(timestamp))
            raw = elapsedTime + delta * playbackRate
        } else {
            raw = elapsedTime
        }
        if duration > 0 {
            return min(max(0, raw), duration)
        }
        return max(0, raw)
    }
}
