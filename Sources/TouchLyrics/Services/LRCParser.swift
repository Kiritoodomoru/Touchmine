import Foundation

/// Parses LRC time-synced lyrics (`[mm:ss.xx] line`) and plain lyrics.
enum LRCParser {
    private static let timestampRegex: NSRegularExpression = {
        // Matches [mm:ss], [mm:ss.xx], [mm:ss.xxx], [mm:ss:xx]
        let pattern = #"\[(\d{1,3}):(\d{2})(?:[\.:](\d{1,3}))?\]"#
        return try! NSRegularExpression(pattern: pattern, options: [])
    }()

    private static let offsetRegex: NSRegularExpression = {
        let pattern = #"^\[offset:\s*([+-]?\d+)\s*\]$"#
        return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    /// Parses a synced LRC string into a time-sorted array of `LyricLine`.
    static func parseSyncedLyrics(_ raw: String) -> [LyricLine] {
        var offsetSeconds: TimeInterval = 0
        var parsed: [(index: Int, line: LyricLine)] = []
        var insertionCounter = 0

        let rawLines = raw.components(separatedBy: .newlines)

        for rawLine in rawLines {
            let trimmedLine = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedLine.isEmpty else { continue }

            let fullRange = NSRange(trimmedLine.startIndex..<trimmedLine.endIndex, in: trimmedLine)

            // Check for optional [offset:±ms] metadata tag.
            if let offsetMatch = offsetRegex.firstMatch(in: trimmedLine, options: [], range: fullRange),
               let valueRange = Range(offsetMatch.range(at: 1), in: trimmedLine),
               let offsetMs = Double(trimmedLine[valueRange]) {
                offsetSeconds = offsetMs / 1000.0
                continue
            }

            let matches = timestampRegex.matches(in: trimmedLine, options: [], range: fullRange)
            guard !matches.isEmpty else { continue }

            // Extract text after removing all leading/inline timestamp tags.
            let textWithoutTags = timestampRegex.stringByReplacingMatches(
                in: trimmedLine,
                options: [],
                range: fullRange,
                withTemplate: ""
            ).trimmingCharacters(in: .whitespaces)

            for match in matches {
                guard
                    let minRange = Range(match.range(at: 1), in: trimmedLine),
                    let secRange = Range(match.range(at: 2), in: trimmedLine),
                    let minutes = Double(trimmedLine[minRange]),
                    let seconds = Double(trimmedLine[secRange])
                else { continue }

                var fractionalSeconds: Double = 0
                if match.range(at: 3).location != NSNotFound,
                   let fracRange = Range(match.range(at: 3), in: trimmedLine) {
                    let fracString = String(trimmedLine[fracRange])
                    if let fracValue = Double(fracString) {
                        switch fracString.count {
                        case 1: fractionalSeconds = fracValue / 10.0
                        case 2: fractionalSeconds = fracValue / 100.0
                        default: fractionalSeconds = fracValue / 1000.0
                        }
                    }
                }

                // In LRC, a positive offset shifts timestamps earlier.
                let adjustedTime = max(0, (minutes * 60.0) + seconds + fractionalSeconds - offsetSeconds)
                parsed.append((insertionCounter, LyricLine(time: adjustedTime, text: textWithoutTags)))
                insertionCounter += 1
            }
        }

        return parsed
            .sorted { lhs, rhs in
                if lhs.line.time == rhs.line.time {
                    return lhs.index < rhs.index
                }
                return lhs.line.time < rhs.line.time
            }
            .map(\.line)
    }

    /// Splits unsynced plain lyrics into clean non-empty lines.
    static func parsePlainLyrics(_ raw: String) -> [String] {
        raw.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}
