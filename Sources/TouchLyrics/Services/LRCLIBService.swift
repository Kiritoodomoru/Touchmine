import Foundation

/// Async LRCLIB HTTP client with in-memory caching, YouTube Music metadata cleanup,
/// and `/api/search` fallback.
actor LRCLIBService {
    private struct LRCLIBRecord: Decodable, Sendable {
        let id: Int?
        let trackName: String?
        let artistName: String?
        let albumName: String?
        let duration: Double?
        let instrumental: Bool?
        let plainLyrics: String?
        let syncedLyrics: String?
    }

    private let session: URLSession
    private let userAgent = "TouchLyrics/1.0.0 (https://github.com/touchlyrics/TouchLyrics)"
    private var cache: [String: TrackLyrics] = [:]

    init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 10
            config.timeoutIntervalForResource = 15
            config.waitsForConnectivity = false
            self.session = URLSession(configuration: config)
        }
    }

    /// Strips YouTube-specific channel suffixes such as `" - Topic"`.
    nonisolated static func cleanYouTubeArtist(_ raw: String) -> String {
        var result = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let regex = try? NSRegularExpression(pattern: #"\s*-\s*Topic$"#, options: [.caseInsensitive]) {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: "")
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Strips common YouTube video tags like `(Official Video)`, `[Official Audio]`, `(Lyrics)`, etc.
    nonisolated static func cleanYouTubeTitle(_ raw: String) -> String {
        var result = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let patterns = [
            #"\s*[\(\[]\s*(official\s*(music\s*|lyric\s*|visualizer\s*)?(video|audio|mv)|lyrics?|lyric\s*video|audio|hd|4k|visualizer)\s*[\)\]]"#,
            #"\s*[\(\[]\s*(feat\.?|ft\.?)\s+[^\)\]]+[\)\]]"#,
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let range = NSRange(result.startIndex..<result.endIndex, in: result)
                result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: "")
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Clears a single track from the in-memory cache so the next fetch hits LRCLIB.
    func invalidateCache(for track: NowPlayingTrack) {
        cache.removeValue(forKey: track.cacheKey)
    }

    /// Clears the entire in-memory lyrics cache.
    func clearCache() {
        cache.removeAll()
    }

    /// Fetches synced (or fallback plain) lyrics from LRCLIB for `track`.
    func fetchLyrics(for track: NowPlayingTrack, forceRefresh: Bool = false) async -> TrackLyrics {
        let key = track.cacheKey
        if !forceRefresh, let cached = cache[key] {
            return cached
        }

        let cleanTitle = Self.cleanYouTubeTitle(track.title)
        let cleanArtist = Self.cleanYouTubeArtist(track.artist)
        guard !cleanTitle.isEmpty else {
            return .unavailable
        }

        // 1. Primary exact lookup via /api/get?artist_name=...&track_name=...&duration=...
        if let record = await fetchExact(artist: cleanArtist, title: cleanTitle, duration: track.duration) {
            let lyrics = mapRecord(record)
            cache[key] = lyrics
            return lyrics
        }

        // 2. Fallback search via /api/search using cleaned artist + title.
        if let record = await fetchSearchFallback(artist: cleanArtist, title: cleanTitle, duration: track.duration) {
            let lyrics = mapRecord(record)
            cache[key] = lyrics
            return lyrics
        }

        // 3. If YouTube Music listed multiple artists ("A, B & C"), retry search with the primary artist.
        let primaryArtist = cleanArtist
            .components(separatedBy: CharacterSet(charactersIn: ",&"))
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !primaryArtist.isEmpty, primaryArtist != cleanArtist,
           let record = await fetchSearchFallback(artist: primaryArtist, title: cleanTitle, duration: track.duration) {
            let lyrics = mapRecord(record)
            cache[key] = lyrics
            return lyrics
        }

        cache[key] = .unavailable
        return .unavailable
    }

    // MARK: - Private Networking

    private func fetchExact(artist: String, title: String, duration: TimeInterval) async -> LRCLIBRecord? {
        var components = URLComponents(string: "https://lrclib.net/api/get")
        var queryItems = [
            URLQueryItem(name: "artist_name", value: artist),
            URLQueryItem(name: "track_name", value: title),
        ]
        if duration > 0 {
            queryItems.append(URLQueryItem(name: "duration", value: String(Int(duration.rounded()))))
        }
        components?.queryItems = queryItems

        guard let url = components?.url else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return nil
            }
            return try JSONDecoder().decode(LRCLIBRecord.self, from: data)
        } catch {
            return nil
        }
    }

    private func fetchSearchFallback(artist: String, title: String, duration: TimeInterval) async -> LRCLIBRecord? {
        var components = URLComponents(string: "https://lrclib.net/api/search")
        var queryItems = [URLQueryItem(name: "track_name", value: title)]
        if !artist.isEmpty {
            queryItems.append(URLQueryItem(name: "artist_name", value: artist))
        }
        components?.queryItems = queryItems

        guard let url = components?.url else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return nil
            }
            let records = try JSONDecoder().decode([LRCLIBRecord].self, from: data)
            return selectBestRecord(from: records, targetDuration: duration)
        } catch {
            return nil
        }
    }

    private func selectBestRecord(from records: [LRCLIBRecord], targetDuration: TimeInterval) -> LRCLIBRecord? {
        guard !records.isEmpty else { return nil }

        let ranked = records.sorted { lhs, rhs in
            let lhsHasSynced = !(lhs.syncedLyrics?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            let rhsHasSynced = !(rhs.syncedLyrics?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            if lhsHasSynced != rhsHasSynced {
                return lhsHasSynced && !rhsHasSynced
            }

            if targetDuration > 0 {
                let lhsDiff = abs((lhs.duration ?? targetDuration) - targetDuration)
                let rhsDiff = abs((rhs.duration ?? targetDuration) - targetDuration)
                if lhsDiff != rhsDiff {
                    return lhsDiff < rhsDiff
                }
            }

            let lhsHasPlain = !(lhs.plainLyrics?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            let rhsHasPlain = !(rhs.plainLyrics?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            return lhsHasPlain && !rhsHasPlain
        }

        return ranked.first
    }

    private func mapRecord(_ record: LRCLIBRecord) -> TrackLyrics {
        if record.instrumental == true {
            return .instrumental
        }

        if let syncedRaw = record.syncedLyrics, !syncedRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let parsed = LRCParser.parseSyncedLyrics(syncedRaw)
            if !parsed.isEmpty {
                return .synced(parsed)
            }
        }

        if let plainRaw = record.plainLyrics, !plainRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let lines = LRCParser.parsePlainLyrics(plainRaw)
            if !lines.isEmpty {
                return .plain(lines)
            }
        }

        return .unavailable
    }
}
