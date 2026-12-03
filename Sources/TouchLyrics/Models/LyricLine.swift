import Foundation

/// A single timestamped lyric line parsed from LRC (`[mm:ss.xx] text`).
struct LyricLine: Sendable, Equatable {
    let time: TimeInterval
    let text: String
}

/// Resolved lyrics payload for a specific track.
enum TrackLyrics: Sendable, Equatable {
    case synced([LyricLine])
    case plain([String])
    case instrumental
    case unavailable

    /// Returns true when synced or plain lyrics are available for display.
    var hasLyrics: Bool {
        switch self {
        case .synced(let lines):
            return !lines.isEmpty
        case .plain(let lines):
            return !lines.isEmpty
        case .instrumental, .unavailable:
            return false
        }
    }

    /// Returns the lyric string to render for the given track and interpolated playback time.
    func displayLine(at position: TimeInterval, track: NowPlayingTrack) -> String {
        switch self {
        case .synced(let lines):
            guard !lines.isEmpty else { return track.fallbackDisplayText }
            // Binary search for the last line with line.time <= position.
            var low = 0
            var high = lines.count - 1
            var matchIndex: Int? = nil

            while low <= high {
                let mid = (low + high) / 2
                if lines[mid].time <= position {
                    matchIndex = mid
                    low = mid + 1
                } else {
                    high = mid - 1
                }
            }

            guard let index = matchIndex else {
                // Before the first lyric line (intro).
                return track.fallbackDisplayText
            }

            let lineText = lines[index].text.trimmingCharacters(in: .whitespacesAndNewlines)
            return lineText.isEmpty ? "♪ …" : lineText

        case .plain(let lines):
            guard !lines.isEmpty else { return track.fallbackDisplayText }
            if track.duration > 0, lines.count > 1 {
                let progress = min(max(position / track.duration, 0), 0.9999)
                let idx = min(Int(progress * Double(lines.count)), lines.count - 1)
                return lines[idx]
            }
            return lines[0]

        case .instrumental, .unavailable:
            return track.fallbackDisplayText
        }
    }
}
