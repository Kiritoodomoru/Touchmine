import AppKit
import Foundation

private var passedCount = 0
private var failedCount = 0

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
    if condition() {
        passedCount += 1
    } else {
        failedCount += 1
        fputs("FAIL (line \(line)): \(message)\n", stderr)
    }
}

private func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String, line: Int = #line) {
    if actual == expected {
        passedCount += 1
    } else {
        failedCount += 1
        fputs("FAIL (line \(line)): \(message) — expected \(expected), got \(actual)\n", stderr)
    }
}

// MARK: - 1. LRC Parsing Tests

func testLRCParserBasicAndMultiTimestamp() {
    let raw = """
    [ti:Sample Track]
    [ar:Sample Artist]
    [00:12.50] First lyric line
    [01:02.05][00:05.00] Repeated chorus line
    [00:25.125] Third line with milliseconds
    [00:30] Exact second mark
    """

    let parsed = LRCParser.parseSyncedLyrics(raw)
    expectEqual(parsed.count, 5, "Should parse all 5 timestamped entries")
    expectEqual(parsed[0].text, "Repeated chorus line", "Sorted first line should be at 00:05.00")
    expect(abs(parsed[0].time - 5.0) < 0.001, "First timestamp should be 5.0s")
    expectEqual(parsed[1].text, "First lyric line", "Second line should be at 00:12.50")
    expect(abs(parsed[1].time - 12.50) < 0.001, "Second timestamp should be 12.5s")
    expect(abs(parsed[2].time - 25.125) < 0.001, "Millisecond timestamp should be 25.125s")
    expect(abs(parsed[3].time - 30.0) < 0.001, "Integer second timestamp should be 30.0s")
    expect(abs(parsed[4].time - 62.05) < 0.001, "Repeated chorus second occurrence should be 62.05s")
}

func testLRCParserOffsetTag() {
    let raw = """
    [offset:500]
    [00:10.00] Shifted earlier by 0.5s
    """
    let parsed = LRCParser.parseSyncedLyrics(raw)
    expectEqual(parsed.count, 1, "Should parse one line with offset")
    expect(abs(parsed[0].time - 9.5) < 0.001, "Positive 500ms offset should shift 10.0s to 9.5s")
}

// MARK: - 2. Interpolation & Active Line Lookup Tests

func testInterpolationAndActiveLineLookup() {
    let anchor = Date(timeIntervalSince1970: 1_700_000_000)
    let track = NowPlayingTrack(
        title: "Midnight City",
        artist: "M83",
        album: "Hurry Up, We're Dreaming",
        duration: 243,
        elapsedTime: 10.0,
        playbackRate: 1.0,
        timestamp: anchor,
        source: .mediaControl
    )

    let posAtPlus3 = track.interpolatedPosition(at: anchor.addingTimeInterval(3.5))
    expect(abs(posAtPlus3 - 13.5) < 0.001, "Playing track should interpolate elapsed + delta * rate")

    let pausedTrack = NowPlayingTrack(
        title: "Midnight City",
        artist: "M83",
        album: "Hurry Up, We're Dreaming",
        duration: 243,
        elapsedTime: 10.0,
        playbackRate: 0.0,
        timestamp: anchor,
        source: .mediaControl
    )
    let pausedPos = pausedTrack.interpolatedPosition(at: anchor.addingTimeInterval(20.0))
    expect(abs(pausedPos - 10.0) < 0.001, "Paused track should hold elapsed position")

    let lyrics = TrackLyrics.synced([
        LyricLine(time: 5.0, text: "Waiting in a car"),
        LyricLine(time: 12.0, text: "Waiting for a ride in the dark"),
        LyricLine(time: 20.0, text: "The night city grows"),
    ])

    expectEqual(
        lyrics.displayLine(at: 2.0, track: track),
        "♪ Midnight City — M83",
        "Before first lyric should display track fallback"
    )
    expectEqual(
        lyrics.displayLine(at: 5.0, track: track),
        "Waiting in a car",
        "Exact timestamp match should display line"
    )
    expectEqual(
        lyrics.displayLine(at: 13.5, track: track),
        "Waiting for a ride in the dark",
        "Mid-line position should display active line"
    )
    expectEqual(
        TrackLyrics.instrumental.displayLine(at: 15.0, track: track),
        "♪ Midnight City — M83",
        "Instrumental track should fall back to title — artist"
    )
}

// MARK: - 3. media-control Stream Parser Tests

func testMediaControlStreamFullAndDiff() {
    var parser = MediaControlStreamParser()
    let t0 = Date(timeIntervalSince1970: 1_743_500_000)

    let snapshotLine = #"{"type":"data","diff":false,"payload":{"playing":true,"title":"Starlight","artist":"Muse","album":"Black Holes and Revelations","duration":240.0,"elapsedTime":15.5,"playbackRate":1.0,"timestamp":"2025-04-01T12:00:00Z"}}"#

    guard let firstResult = parser.consume(line: snapshotLine, receivedAt: t0),
          let firstTrack = firstResult else {
        expect(false, "Should decode full media-control snapshot")
        return
    }

    expectEqual(firstTrack.title, "Starlight", "Title parsed from snapshot")
    expectEqual(firstTrack.artist, "Muse", "Artist parsed from snapshot")
    expectEqual(firstTrack.duration, 240.0, "Duration parsed from snapshot")
    expectEqual(firstTrack.elapsedTime, 15.5, "Elapsed time parsed from snapshot")
    expectEqual(firstTrack.playbackRate, 1.0, "Playback rate parsed from snapshot")

    // Incremental diff pausing playback without repeating title/artist
    let diffLine = #"{"type":"data","diff":true,"payload":{"playing":false,"playbackRate":0.0,"elapsedTime":28.2}}"#
    guard let secondResult = parser.consume(line: diffLine, receivedAt: t0.addingTimeInterval(13)),
          let secondTrack = secondResult else {
        expect(false, "Should merge incremental diff into existing track")
        return
    }

    expectEqual(secondTrack.title, "Starlight", "Diff should retain existing title")
    expectEqual(secondTrack.artist, "Muse", "Diff should retain existing artist")
    expectEqual(secondTrack.playbackRate, 0.0, "Diff should update playbackRate to 0")
    expect(abs(secondTrack.elapsedTime - 28.2) < 0.001, "Diff should update elapsedTime")

    // Cleared payload
    let clearLine = #"{"type":"data","diff":false,"payload":{}}"#
    let clearResult = parser.consume(line: clearLine, receivedAt: t0.addingTimeInterval(20))
    expect(clearResult != nil && clearResult! == nil, "Empty non-diff payload should clear current track")
}

// MARK: - 4. Safari YouTube Music Parser & Metadata Cleanup Tests

func testSafariYouTubeMusicParser() {
    let t0 = Date(timeIntervalSince1970: 1_743_500_000)

    let playingRaw = #"PLAYING:{"title":"Blinding Lights (Official Audio)","artist":"The Weeknd - Topic","album":"After Hours","artworkURL":"https://lh3.googleusercontent.com/sample-cover=w120-h120","duration":200.5,"elapsedTime":42.25,"playbackRate":1,"playing":true}"#
    guard let playingTrack = SafariYouTubeMusicParser.parse(rawOutput: playingRaw, receivedAt: t0) else {
        expect(false, "Should parse PLAYING Safari YouTube Music payload")
        return
    }
    expectEqual(playingTrack.source, .safariYouTubeMusic, "Source should be Safari YouTube Music")
    expectEqual(playingTrack.title, "Blinding Lights (Official Audio)", "Title parsed")
    expectEqual(playingTrack.artist, "The Weeknd - Topic", "Artist parsed")
    expectEqual(playingTrack.album, "After Hours", "Album parsed")
    expectEqual(
        playingTrack.artworkURL,
        "https://lh3.googleusercontent.com/sample-cover=w120-h120",
        "Artwork URL parsed"
    )
    expect(playingTrack.isPlaying, "Track should be playing")
    expect(abs(playingTrack.elapsedTime - 42.25) < 0.001, "Elapsed time parsed")

    let pausedRaw = #"PAUSED:{"title":"Starboy","artist":"The Weeknd","album":"Starboy","duration":230,"elapsedTime":12.5,"playbackRate":0,"playing":false}"#
    guard let pausedTrack = SafariYouTubeMusicParser.parse(rawOutput: pausedRaw, receivedAt: t0) else {
        expect(false, "Should parse PAUSED Safari YouTube Music payload")
        return
    }
    expect(!pausedTrack.isPlaying, "Paused track should have isPlaying == false")
    expectEqual(pausedTrack.playbackRate, 0.0, "Paused track should have playbackRate == 0")

    expect(SafariYouTubeMusicParser.parse(rawOutput: "NO_YTM_TAB") == nil, "NO_YTM_TAB should return nil")

    expectEqual(
        LRCLIBService.cleanYouTubeArtist("The Weeknd - Topic"),
        "The Weeknd",
        "Should strip YouTube ' - Topic' suffix"
    )
    expectEqual(
        LRCLIBService.cleanYouTubeTitle("Blinding Lights (Official Music Video)"),
        "Blinding Lights",
        "Should strip '(Official Music Video)' from title"
    )
    expectEqual(
        LRCLIBService.cleanYouTubeTitle("Save Your Tears [Lyrics]"),
        "Save Your Tears",
        "Should strip '[Lyrics]' from title"
    )
}

func testManualOffsetShifting() {
    let anchor = Date(timeIntervalSince1970: 1_743_500_000)
    let track = NowPlayingTrack(
        title: "Test Track",
        artist: "Test Artist",
        album: "",
        duration: 180,
        elapsedTime: 10.0,
        playbackRate: 0.0,
        timestamp: anchor,
        source: .safariYouTubeMusic
    )
    let lyrics = TrackLyrics.synced([
        LyricLine(time: 9.8, text: "Line A"),
        LyricLine(time: 10.2, text: "Line B"),
    ])

    // Base position is 10.0s -> Line A
    expectEqual(lyrics.displayLine(at: 10.0, track: track), "Line A", "Base 10.0s should show Line A")
    // Advancing lyrics by +0.3s (+0.1 x 3) -> effective position 10.3s -> Line B appears earlier
    expectEqual(lyrics.displayLine(at: max(0, 10.0 + 0.3), track: track), "Line B", "+0.3s offset should advance to Line B")
    // Delaying lyrics by -0.3s -> effective position 9.7s -> before Line A (fallback)
    expectEqual(
        lyrics.displayLine(at: max(0, 10.0 - 0.3), track: track),
        "♪ Test Track — Test Artist",
        "-0.3s offset should delay Line A"
    )
}

func testSpectrumBassMidTrebleOrdering() {
    let sampleRate = 48_000.0
    let n = AudioSpectrumAnalyzer.fftSize

    func sineFrame(freq: Double) -> [Float] {
        (0..<n).map { i in
            Float(sin(2.0 * Double.pi * freq * Double(i) / sampleRate))
        }
    }

    let bassBands = AudioSpectrumAnalyzer.computeSpectrumBands(samples: sineFrame(freq: 80.0), sampleRate: sampleRate, bandCount: 30)
    let midBands = AudioSpectrumAnalyzer.computeSpectrumBands(samples: sineFrame(freq: 1_000.0), sampleRate: sampleRate, bandCount: 30)
    let trebleBands = AudioSpectrumAnalyzer.computeSpectrumBands(samples: sineFrame(freq: 7_500.0), sampleRate: sampleRate, bandCount: 30)

    let bassPeak = bassBands.enumerated().max(by: { $0.element < $1.element })?.offset ?? -1
    let midPeak = midBands.enumerated().max(by: { $0.element < $1.element })?.offset ?? -1
    let treblePeak = trebleBands.enumerated().max(by: { $0.element < $1.element })?.offset ?? -1

    expect(bassPeak >= 0 && bassPeak < 10, "80 Hz bass should peak in left third (got \(bassPeak))")
    expect(midPeak >= 10 && midPeak < 22, "1000 Hz mid should peak in middle third (got \(midPeak))")
    expect(treblePeak >= 22 && treblePeak < 30, "7500 Hz treble should peak in right third (got \(treblePeak))")
    expect(bassPeak < midPeak && midPeak < treblePeak, "Spectrum order should be strictly Bass < Mid < Treble")
}

func testSpotifyAppleScriptParserAndDefaultMode() {
    expectEqual(PlaybackSourceMode.allCases.first, .safariYouTubeMusic, "Default source mode should be Safari YouTube Music (Locked)")

    let raw = "playing|||Do I Wanna Know?|||Arctic Monkeys|||AM|||https://i.scdn.co/image/ab67616d0000b273|||272394|||45.5"
    guard let track = NowPlayingMonitor.parseAppleScriptOutput(
        raw,
        source: .spotify,
        durationInMilliseconds: true,
        capturedAt: Date(timeIntervalSince1970: 1_743_500_000)
    ) else {
        expect(false, "Should parse Spotify AppleScript output")
        return
    }

    expectEqual(track.source, .spotify, "Source should be Spotify")
    expectEqual(track.title, "Do I Wanna Know?", "Spotify title parsed")
    expectEqual(track.artist, "Arctic Monkeys", "Spotify artist parsed")
    expectEqual(track.album, "AM", "Spotify album parsed")
    expectEqual(track.artworkURL, "https://i.scdn.co/image/ab67616d0000b273", "Spotify artwork URL parsed")
    expect(abs(track.duration - 272.394) < 0.001, "Spotify duration converted from ms to seconds")
    expect(abs(track.elapsedTime - 45.5) < 0.001, "Spotify elapsedTime parsed")
    expect(track.isPlaying, "Spotify state should be playing")
}

func testDJModeDetectionAndSpectrumGradation() {
    let now = Date(timeIntervalSince1970: 1_743_500_000)

    func makeTrack(title: String) -> NowPlayingTrack {
        NowPlayingTrack(
            title: title,
            artist: "Sample DJ",
            album: "",
            duration: 210,
            elapsedTime: 10,
            playbackRate: 1.0,
            timestamp: now,
            source: .safariYouTubeMusic
        )
    }

    let djTrack = makeTrack(title: "DJ Snake - Turn Down Set")
    expect(djTrack.shouldActivateDJMode(lyrics: .unavailable), "DJ title with no lyrics should enter DJ Mode")
    expect(djTrack.shouldActivateDJMode(lyrics: .instrumental), "DJ title marked instrumental should enter DJ Mode")
    expect(
        djTrack.shouldActivateDJMode(lyrics: .synced([LyricLine(time: 1.0, text: "Hello")])),
        "DJ title should automatically enter DJ Mode"
    )

    let remixTrack = makeTrack(title: "Midnight City (Club Remix)")
    expect(remixTrack.shouldActivateDJMode(lyrics: .unavailable), "Remix title should enter DJ Mode")

    let rmxTrack = makeTrack(title: "Starlight (Festival RMX)")
    expect(rmxTrack.isDJOrRemixTitle, "RMX title should match DJ/Remix trigger")
    expect(
        rmxTrack.shouldActivateDJMode(lyrics: .synced([LyricLine(time: 1.0, text: "Line")])),
        "RMX title should automatically enter DJ Mode"
    )

    let dropTrack = makeTrack(title: "Heavy Bass Drop")
    expect(dropTrack.isDJOrRemixTitle, "Drop title should match DJ/Remix trigger")
    expect(
        dropTrack.shouldActivateDJMode(lyrics: .plain(["Some lyric line"])),
        "Drop title should automatically enter DJ Mode"
    )

    let regularTrack = makeTrack(title: "Adjust Your Crown")
    expect(!regularTrack.isDJOrRemixTitle, "Substrings like 'Adjust' must not match DJ/Remix title regex")
    expect(
        regularTrack.shouldActivateDJMode(lyrics: .unavailable),
        "Any track with no lyrics should automatically enter DJ Mode without title verification"
    )
    expect(
        !regularTrack.shouldActivateDJMode(lyrics: .synced([LyricLine(time: 1.0, text: "Hello")])),
        "Regular track WITH lyrics should stay in normal lyrics mode"
    )

    let coverAccent = NSColor(calibratedHue: 0.55, saturation: 0.80, brightness: 0.92, alpha: 1.0)
    let palette = BeatWaveView.spectrumPalette(from: coverAccent)
    let bassHue = palette.bass.usingColorSpace(.sRGB)?.hueComponent ?? -1
    let midHue = palette.mid.usingColorSpace(.sRGB)?.hueComponent ?? -1
    let trebleHue = palette.treble.usingColorSpace(.sRGB)?.hueComponent ?? -1
    expect(abs(bassHue - midHue) > 0.02, "Bass hue should subtly shift from Mid cover hue")
    expect(abs(trebleHue - midHue) > 0.02, "Treble hue should subtly shift from Mid cover hue")

    let stage = BeatWaveView.stageLightColors(from: coverAccent)
    let stageBassHue = stage.bass.usingColorSpace(.sRGB)?.hueComponent ?? -1
    let stageBeatHue = stage.beat.usingColorSpace(.sRGB)?.hueComponent ?? -1
    let stageTrebleHue = stage.treble.usingColorSpace(.sRGB)?.hueComponent ?? -1
    expect(abs(stageBassHue - stageBeatHue) > 0.10, "Bass and Beat juggling lights should have distinct hues")
    expect(abs(stageBeatHue - stageTrebleHue) > 0.08, "Beat and Treble juggling lights should have distinct hues")
    expect(abs(stageBassHue - stageTrebleHue) > 0.18, "Bass and Treble juggling lights should have distinct hues")
}

func testUpdateServiceVersionAndAssetSelection() {
    expect(UpdateService.isNewerVersion("v1.6.0", than: "1.5.0"), "v1.6.0 should be newer than 1.5.0")
    expect(UpdateService.isNewerVersion("1.10.0", than: "1.9.0"), "1.10.0 should be newer than 1.9.0")
    expect(!UpdateService.isNewerVersion("1.5.0", than: "1.5"), "1.5.0 should equal 1.5")
    expect(!UpdateService.isNewerVersion("1.4.9", than: "1.5.0"), "1.4.9 should not be newer than 1.5.0")

    let assets = [
        AppUpdateRelease.Asset(
            name: "Touchmine-v1.6.0-arm64.dmg",
            browserDownloadURL: URL(string: "https://example.com/arm64.dmg")!
        ),
        AppUpdateRelease.Asset(
            name: "Touchmine-v1.6.0-universal.dmg",
            browserDownloadURL: URL(string: "https://example.com/universal.dmg")!
        ),
        AppUpdateRelease.Asset(
            name: "Touchmine-v1.6.0-universal.zip",
            browserDownloadURL: URL(string: "https://example.com/universal.zip")!
        ),
    ]

    let selected = UpdateService.selectBestAsset(from: assets, hostArch: "x86_64")
    expectEqual(selected?.name, "Touchmine-v1.6.0-universal.zip", "Updater should prefer universal .zip for fast atomic swap")

    let dmgOnly = assets.filter { !$0.name.hasSuffix(".zip") }
    let selectedDMG = UpdateService.selectBestAsset(from: dmgOnly, hostArch: "x86_64")
    expectEqual(selectedDMG?.name, "Touchmine-v1.6.0-universal.dmg", "Updater should fall back to universal .dmg when no .zip exists")
}

@main
struct TouchLyricsTestRunner {
    static func main() {
        testLRCParserBasicAndMultiTimestamp()
        testLRCParserOffsetTag()
        testInterpolationAndActiveLineLookup()
        testMediaControlStreamFullAndDiff()
        testSafariYouTubeMusicParser()
        testManualOffsetShifting()
        testSpectrumBassMidTrebleOrdering()
        testSpotifyAppleScriptParserAndDefaultMode()
        testDJModeDetectionAndSpectrumGradation()
        testUpdateServiceVersionAndAssetSelection()

        print("TouchLyricsTests: \(passedCount) passed, \(failedCount) failed")
        if failedCount > 0 {
            exit(1)
        }
    }
}
