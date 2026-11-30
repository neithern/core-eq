import Foundation
import Testing

/// Parsing CoreMedia `fpfs_ReportAudioPlaybackThroughFigLog` and `subaq_performStartupSync`
/// lines and correlating them with `com.apple.Music.playerInfo` notifications.
struct MusicTrackFormatTests {

    // MARK: - CoreMedia log parsing

    @Test func parsesLosslessCoreMediaLine() {
        let line =
            "2026-11-29 21:20:00.417 Df Music[42713:95872] [com.apple.coremedia:player] <<<< FigStreamPlayer >>>> fpfs_ReportAudioPlaybackThroughFigLog: [QE Critical][0x7fb7a71b9ff0|]: <0x7fb7a7f28800|I/YW.27>: [AudioFormat qlac is  decodable] [AudioChannels 2] [Spatialization Eligible yes] [Client permits multi: yes, stereo: no] [Spatialization no] [StereoSpatialization no] [Rendition Lossless] [SampleRate 44100] [BitDepth 24]"

        let parsed = MusicTrackFormat.parseCoreMediaLine(line)

        #expect(
            parsed
                == MusicTrackFormat.StreamFormat(
                    itemID: "I/YW.27",
                    sampleRate: 44100,
                    bitDepth: 24,
                    audioFormat: "qlac",
                    channels: 2,
                    rendition: "Lossless"
                ))
    }

    @Test func parsesBinauralAACCoreMediaLine() {
        let line =
            "2026-11-29 21:20:05.561 Df Music[42713:95ca9] [com.apple.coremedia:player] <<<< FigStreamPlayer >>>> fpfs_ReportAudioPlaybackThroughFigLog: [QE Critical][0x7fb7a71b9ff0|]: <0x7fb7a6eb2c00|I/PL.28>: [AudioFormat qaac is  decodable] [AudioChannels 2] [Spatialization Eligible yes] [Client permits multi: yes, stereo: no] [Spatialization no] [StereoSpatialization no] [Rendition Binaural] [SampleRate 48000] [BitDepth 0]"

        let parsed = MusicTrackFormat.parseCoreMediaLine(line)

        #expect(
            parsed
                == MusicTrackFormat.StreamFormat(
                    itemID: "I/PL.28",
                    sampleRate: 48000,
                    bitDepth: 0,
                    audioFormat: "qaac",
                    channels: 2,
                    rendition: "Binaural"
                ))
    }

    @Test func parsesStartupSyncCoreMediaLine() {
        let line =
            "2026-11-30 21:45:32.019 Df Music[34901:8bd92] [com.apple.coremedia:] <<<< FAQ >>>> subaq_performStartupSync: [0x7cd4adf400:0x7cdb7de680] RP/TM.01 AudioQueueGetCurrentTime -> timeStamp { mFlags 0x7, mSampleTime -165 (-0.004 seconds), faq->srcASBD->mSampleRate 96000, mHostTime 841022274772 (35042.595 seconds) }"

        let parsed = MusicTrackFormat.parseCoreMediaLine(line)

        #expect(
            parsed
                == MusicTrackFormat.StreamFormat(
                    itemID: "RP/TM.01",
                    sampleRate: 96000,
                    source: .audioQueue
                ))
    }

    @Test func ignoresStartupSyncLinesWithoutSampleRate() {
        let line =
            "2026-11-30 21:45:32.021 Df Music[34901:8bd92] [com.apple.coremedia:] <<<< FAQ >>>> subaq_performStartupSync: [0x7cd4adf400:0x7cdb7de680] RP/TM.01 calling startedCallback with (AQ time -0.004) media time -0.063 / host time 35042.595"
        #expect(MusicTrackFormat.parseCoreMediaLine(line) == nil)
    }

    @Test func ignoresUnrelatedLogLines() {
        #expect(MusicTrackFormat.parseCoreMediaLine("Timestamp Ty Process[PID:TID]") == nil)
        #expect(
            MusicTrackFormat.parseCoreMediaLine("Filtering the log data using ...") == nil)
    }

    // MARK: - Dual-stream correlation

    @Test func correlatesWhenCoreMediaArrivesBeforePlayerInfo() {
        var correlator = MusicTrackFormat.Correlator(correlationWindow: 1.5)
        let t0 = Date(timeIntervalSince1970: 1_000)

        let stream = MusicTrackFormat.StreamFormat(
            itemID: "I/PL.28", sampleRate: 48000, bitDepth: 0,
            audioFormat: "qaac", channels: 2, rendition: "Binaural")
        let track = MusicPlayback(
            title: "Sun/Son (piano)", artist: "Jhené Aiko", album: "Sun/Son",
            isPlaying: true, persistentID: 1_809_650_595_146_752_637)

        #expect(correlator.handleCoreMedia(stream, at: t0) == nil)

        let resolved = correlator.handlePlayback(track, at: t0.addingTimeInterval(0.11))
        #expect(resolved?.playback == track)
        #expect(resolved?.stream == stream)
    }

    @Test func correlatesWhenPlayerInfoArrivesBeforeCoreMedia() {
        var correlator = MusicTrackFormat.Correlator(correlationWindow: 1.5)
        let t0 = Date(timeIntervalSince1970: 1_000)

        let track = MusicPlayback(
            title: "Too Weak", artist: "Jerro", album: "Coming Home",
            isPlaying: true, persistentID: -7_905_611_015_475_071_654)
        let stream = MusicTrackFormat.StreamFormat(
            itemID: "I/YW.27", sampleRate: 44100, bitDepth: 24,
            audioFormat: "qlac", channels: 2, rendition: "Lossless")

        #expect(correlator.handlePlayback(track, at: t0) == nil)
        // Duplicate playerInfo burst before CoreMedia arrives should not reset the window.
        #expect(correlator.handlePlayback(track, at: t0.addingTimeInterval(0.12)) == nil)

        let resolved = correlator.handleCoreMedia(stream, at: t0.addingTimeInterval(0.57))
        #expect(resolved?.playback == track)
        #expect(resolved?.stream == stream)
    }

    @Test func emitsMidSongAdaptiveBitrateUpgradeAndDeduplicatesRepeats() {
        var correlator = MusicTrackFormat.Correlator(correlationWindow: 1.5)
        let t0 = Date(timeIntervalSince1970: 1_000)

        let track = MusicPlayback(
            title: "一生所爱", artist: "卢冠廷", album: "齐天大圣之西游双记",
            isPlaying: true, persistentID: -6_766_796_440_081_989_074)
        let initialStream = MusicTrackFormat.StreamFormat(
            itemID: "I/RA.33", sampleRate: 44100, bitDepth: 0,
            audioFormat: "qaac", channels: 2, rendition: "Stereo")
        let upgradedStream = MusicTrackFormat.StreamFormat(
            itemID: "I/RA.33", sampleRate: 96000, bitDepth: 24,
            audioFormat: "qlac", channels: 2, rendition: "Lossless")

        _ = correlator.handlePlayback(track, at: t0)
        let first = correlator.handleCoreMedia(initialStream, at: t0.addingTimeInterval(0.1))
        #expect(first?.stream == initialStream)

        // Identical repeat log for the same item is dropped.
        #expect(correlator.handleCoreMedia(initialStream, at: t0.addingTimeInterval(0.4)) == nil)

        // Mid-song ABR upgrade 3.5 seconds later without a new playerInfo emits immediately.
        let upgraded = correlator.handleCoreMedia(
            upgradedStream, at: t0.addingTimeInterval(3.5))
        #expect(upgraded?.playback == track)
        #expect(upgraded?.stream == upgradedStream)
    }

    @Test func bindsSlowColdStartCoreMediaStreamAfterPlayerInfo() {
        var correlator = MusicTrackFormat.Correlator(correlationWindow: 1.5)
        let t0 = Date(timeIntervalSince1970: 1_000)

        let track = MusicPlayback(
            title: "First Cold Track", artist: "Artist", album: "Album",
            isPlaying: true, persistentID: 42)
        let initial = MusicTrackFormat.StreamFormat(
            itemID: "I/PT.01", sampleRate: 44100, bitDepth: 0,
            audioFormat: "qaac", channels: 2, rendition: "Stereo")
        let upgraded = MusicTrackFormat.StreamFormat(
            itemID: "I/PT.01", sampleRate: 44100, bitDepth: 16,
            audioFormat: "qlac", channels: 2, rendition: "Lossless")

        #expect(correlator.handlePlayback(track, at: t0) == nil)

        // Even 4 seconds later after cold launch / FairPlay buffering, it still binds.
        let first = correlator.handleCoreMedia(initial, at: t0.addingTimeInterval(4.0))
        #expect(first?.playback == track)
        #expect(first?.stream == initial)

        // Subsequent ABR upgrade on the same item also emits.
        let second = correlator.handleCoreMedia(upgraded, at: t0.addingTimeInterval(7.6))
        #expect(second?.playback == track)
        #expect(second?.stream == upgraded)
    }

    @Test func ignoresStalePendingStreamOutsideCorrelationWindow() {
        var correlator = MusicTrackFormat.Correlator(correlationWindow: 1.5)
        let t0 = Date(timeIntervalSince1970: 1_000)

        let oldStream = MusicTrackFormat.StreamFormat(
            itemID: "I/AA.01", sampleRate: 48000, bitDepth: 0,
            audioFormat: "qaac", channels: 2, rendition: "Binaural")
        let newTrack = MusicPlayback(
            title: "We Are One", artist: "Kelly Sweet", album: "We Are One",
            isPlaying: true, persistentID: 902_930_064_101_514_557)

        #expect(correlator.handleCoreMedia(oldStream, at: t0) == nil)
        #expect(correlator.handlePlayback(newTrack, at: t0.addingTimeInterval(5.0)) == nil)
    }

    // MARK: - Local track fallback (subaq_performStartupSync)

    @Test func fallsBackToStartupSyncForLocalTrackAndDeduplicatesDeviceReconfig() {
        var correlator = MusicTrackFormat.Correlator(correlationWindow: 1.5)
        let t0 = Date(timeIntervalSince1970: 2_000)

        let localTrack = MusicPlayback(
            title: "Local FLAC", artist: "Artist", album: "Local Album",
            isPlaying: true, persistentID: 101)
        let startupSync = MusicTrackFormat.StreamFormat(
            itemID: "RP/TM.01", sampleRate: 96000, source: .audioQueue)

        #expect(correlator.handlePlayback(localTrack, at: t0) == nil)

        let resolved = correlator.handleCoreMedia(startupSync, at: t0.addingTimeInterval(0.08))
        #expect(resolved?.playback == localTrack)
        #expect(resolved?.stream == startupSync)

        // CoreAudio rate switch causes AudioQueue to re-sync with the same RP ID; ignore it.
        #expect(correlator.handleCoreMedia(startupSync, at: t0.addingTimeInterval(0.82)) == nil)
    }

    @Test func correlatesStartupSyncArrivingBeforePlayerInfoForLocalTrack() {
        var correlator = MusicTrackFormat.Correlator(correlationWindow: 1.5)
        let t0 = Date(timeIntervalSince1970: 2_000)

        let startupSync = MusicTrackFormat.StreamFormat(
            itemID: "RP/TM.02", sampleRate: 48000, source: .audioQueue)
        let localTrack = MusicPlayback(
            title: "Local 48k", artist: "Artist", album: "Album",
            isPlaying: true, persistentID: 102)

        #expect(correlator.handleCoreMedia(startupSync, at: t0) == nil)

        let resolved = correlator.handlePlayback(localTrack, at: t0.addingTimeInterval(0.12))
        #expect(resolved?.playback == localTrack)
        #expect(resolved?.stream == startupSync)
    }

    @Test func prefersStreamPlayerOverPairedStartupSyncBeforePlayerInfo() {
        var correlator = MusicTrackFormat.Correlator(correlationWindow: 1.5)
        let t0 = Date(timeIntervalSince1970: 2_000)

        let primary = MusicTrackFormat.StreamFormat(
            itemID: "I/XDQ.01", sampleRate: 48000, bitDepth: 24,
            audioFormat: "qlac", channels: 2, rendition: "Lossless", source: .streamPlayer)
        let fallback = MusicTrackFormat.StreamFormat(
            itemID: "RP/DL.76", sampleRate: 48000, source: .audioQueue)
        let streamingTrack = MusicPlayback(
            title: "Stream Lossless", artist: "Artist", album: "Album",
            isPlaying: true, persistentID: 201)

        // Streaming emits fpfs followed 5 ms later by subaq, then playerInfo arrives.
        #expect(correlator.handleCoreMedia(primary, at: t0) == nil)
        #expect(correlator.handleCoreMedia(fallback, at: t0.addingTimeInterval(0.005)) == nil)

        let resolved = correlator.handlePlayback(streamingTrack, at: t0.addingTimeInterval(0.09))
        #expect(resolved?.playback == streamingTrack)
        #expect(resolved?.stream == primary)

        // Subsequent device-rate re-sync on the paired RP ID is ignored.
        #expect(correlator.handleCoreMedia(fallback, at: t0.addingTimeInterval(0.8)) == nil)
    }

    @Test func pairedStartupSyncAfterStreamPlayerDoesNotPolluteNextLocalTrack() {
        var correlator = MusicTrackFormat.Correlator(correlationWindow: 1.5)
        let t0 = Date(timeIntervalSince1970: 2_000)

        let streamTrack = MusicPlayback(
            title: "Stream 48k", artist: "A", album: "A",
            isPlaying: true, persistentID: 301)
        let primary = MusicTrackFormat.StreamFormat(
            itemID: "I/XDQ.01", sampleRate: 48000, bitDepth: 24,
            audioFormat: "qlac", channels: 2, rendition: "Lossless", source: .streamPlayer)
        let pairedFallback = MusicTrackFormat.StreamFormat(
            itemID: "RP/DL.76", sampleRate: 48000, source: .audioQueue)

        let localTrack = MusicPlayback(
            title: "Local 44.1k", artist: "B", album: "B",
            isPlaying: true, persistentID: 302)
        let localFallback = MusicTrackFormat.StreamFormat(
            itemID: "RP/DL.77", sampleRate: 44100, source: .audioQueue)

        _ = correlator.handlePlayback(streamTrack, at: t0)
        #expect(
            correlator.handleCoreMedia(primary, at: t0.addingTimeInterval(0.05))?.stream
                == primary)
        // Paired subaq arrives 5 ms after fpfs and must be absorbed, not cached as pending.
        #expect(correlator.handleCoreMedia(pairedFallback, at: t0.addingTimeInterval(0.055)) == nil)

        // User quickly skips to a local track 0.6s later; playerInfo must not reuse Stream's subaq.
        #expect(correlator.handlePlayback(localTrack, at: t0.addingTimeInterval(0.65)) == nil)
        let resolved = correlator.handleCoreMedia(localFallback, at: t0.addingTimeInterval(0.72))
        #expect(resolved?.playback == localTrack)
        #expect(resolved?.stream == localFallback)
    }

    @Test func upgradesFallbackToStreamPlayerWhenStreamPlayerArrivesSlightlyLate() {
        var correlator = MusicTrackFormat.Correlator(correlationWindow: 1.5)
        let t0 = Date(timeIntervalSince1970: 2_000)

        let track = MusicPlayback(
            title: "Stream Track", artist: "A", album: "A",
            isPlaying: true, persistentID: 401)
        let fallback = MusicTrackFormat.StreamFormat(
            itemID: "RP/DL.80", sampleRate: 48000, source: .audioQueue)
        let primary = MusicTrackFormat.StreamFormat(
            itemID: "I/GEX.01", sampleRate: 48000, bitDepth: 24,
            audioFormat: "qlac", channels: 2, rendition: "Lossless", source: .streamPlayer)

        _ = correlator.handlePlayback(track, at: t0)
        let first = correlator.handleCoreMedia(fallback, at: t0.addingTimeInterval(0.05))
        #expect(first?.stream == fallback)

        let upgraded = correlator.handleCoreMedia(primary, at: t0.addingTimeInterval(0.08))
        #expect(upgraded?.playback == track)
        #expect(upgraded?.stream == primary)
    }

    @Test func fastSwitchFromLocalTrackToStreamingTrackDoesNotHijackLocalTrack() {
        var correlator = MusicTrackFormat.Correlator(correlationWindow: 1.5)
        let t0 = Date(timeIntervalSince1970: 2_000)

        let localTrack = MusicPlayback(
            title: "Local 44.1k", artist: "A", album: "A",
            isPlaying: true, persistentID: 501)
        let localFallback = MusicTrackFormat.StreamFormat(
            itemID: "RP/TM.01", sampleRate: 44100, source: .audioQueue)

        let streamTrack = MusicPlayback(
            title: "Stream 96k", artist: "B", album: "B",
            isPlaying: true, persistentID: 502)
        let streamPrimary = MusicTrackFormat.StreamFormat(
            itemID: "I/ABC.01", sampleRate: 96000, bitDepth: 24,
            audioFormat: "qlac", channels: 2, rendition: "Lossless", source: .streamPlayer)

        _ = correlator.handlePlayback(localTrack, at: t0)
        #expect(
            correlator.handleCoreMedia(localFallback, at: t0.addingTimeInterval(0.05))?.stream
                == localFallback)

        // 0.5s later, user skips to a 96 kHz streaming track whose fpfs arrives before playerInfo.
        #expect(correlator.handleCoreMedia(streamPrimary, at: t0.addingTimeInterval(0.5)) == nil)
        let resolved = correlator.handlePlayback(streamTrack, at: t0.addingTimeInterval(0.58))
        #expect(resolved?.playback == streamTrack)
        #expect(resolved?.stream == streamPrimary)
    }
}
