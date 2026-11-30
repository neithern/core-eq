import Foundation

/// Parses Apple Music's CoreMedia playback format logs and correlates them with
/// `com.apple.Music.playerInfo` notifications without requiring Automation permission.
///
/// ## Why both signals are needed
/// - `com.apple.Music.playerInfo` announces track switches with `PersistentID` and title,
///   but carries neither sample rate nor codec.
/// - `FigStreamPlayer`'s `fpfs_ReportAudioPlaybackThroughFigLog` log line carries the
///   exact `SampleRate`, `BitDepth`, `AudioFormat`, `Rendition`, and a monotonic
///   per-item identifier (`I/XX.NN`), but is only emitted for streaming playback.
/// - `FigAudioQueue`'s `subaq_performStartupSync` log line carries the render-pipeline
///   identifier (`RP/XX.NN`) and `faq->srcASBD->mSampleRate` for **all** playback,
///   including local library files where `FigStreamPlayer` never logs.
///
/// The two signals can arrive in either order (within ~65–600 ms of each other), and
/// adaptive bitrate streaming can upgrade the same `itemID` mid-song (e.g. `qaac` to
/// `qlac` Lossless or higher sample rate) without posting a new `playerInfo` event.
enum MusicTrackFormat {
    /// Which CoreMedia log line produced a `StreamFormat`.
    enum Source: Equatable, Sendable {
        /// Full stream metadata from `FigStreamPlayer`'s
        /// `fpfs_ReportAudioPlaybackThroughFigLog`.
        case streamPlayer
        /// Sample-rate-only fallback from `FigAudioQueue`'s `subaq_performStartupSync`,
        /// used when no `fpfs_ReportAudioPlaybackThroughFigLog` entry is emitted (such as
        /// local music files).
        case audioQueue
    }

    /// Structured audio format extracted from a CoreMedia log line.
    struct StreamFormat: Equatable, Sendable {
        /// Monotonic CoreMedia item or render-pipeline identifier, e.g. `"I/RA.33"` or
        /// `"RP/TM.01"`.
        let itemID: String
        /// Sample rate in whole hertz, e.g. `44100`, `48000`, `96000`, `192000`.
        let sampleRate: Int
        /// Bit depth reported by the decoder (`0` for lossy formats or `audioQueue` fallback).
        let bitDepth: Int
        /// Codec identifier, e.g. `"qlac"`, `"qaac"`, `"ec-3"` (empty for `audioQueue` fallback).
        let audioFormat: String
        /// Channel count, e.g. `2` (`0` for `audioQueue` fallback).
        let channels: Int
        /// Rendition label, e.g. `"Lossless"`, `"Binaural"`, `"Stereo"` (empty for `audioQueue`
        /// fallback).
        let rendition: String
        /// Log source that produced this format.
        let source: Source

        init(
            itemID: String,
            sampleRate: Int,
            bitDepth: Int = 0,
            audioFormat: String = "",
            channels: Int = 0,
            rendition: String = "",
            source: Source = .streamPlayer
        ) {
            self.itemID = itemID
            self.sampleRate = sampleRate
            self.bitDepth = bitDepth
            self.audioFormat = audioFormat
            self.channels = channels
            self.rendition = rendition
            self.source = source
        }

        /// Whether another log entry reports the same audible format parameters.
        func hasSameAudioFormat(as other: StreamFormat) -> Bool {
            sampleRate == other.sampleRate
                && bitDepth == other.bitDepth
                && audioFormat == other.audioFormat
                && rendition == other.rendition
        }
    }

    /// A track correlated with its active CoreMedia audio stream format.
    struct ResolvedTrackFormat: Equatable, Sendable {
        let playback: MusicPlayback
        let stream: StreamFormat
    }

    // MARK: - CoreMedia log parser

    /// Extracts a `StreamFormat` from either a `fpfs_ReportAudioPlaybackThroughFigLog` line
    /// or a `subaq_performStartupSync` line using direct substring scanning (zero regex overhead).
    static func parseCoreMediaLine(_ line: String) -> StreamFormat? {
        if line.contains("fpfs_ReportAudioPlaybackThroughFigLog") {
            return parseStreamPlayerLine(line)
        }
        if line.contains("subaq_performStartupSync") {
            return parseStartupSyncLine(line)
        }
        return nil
    }

    private static func parseStreamPlayerLine(_ line: String) -> StreamFormat? {
        guard
            let itemID = extractItemID(in: line),
            let audioFormatRaw = extractBracketValue(prefix: "[AudioFormat ", in: line),
            let audioFormat = audioFormatRaw.split(whereSeparator: \.isWhitespace).first,
            let rateRaw = extractBracketValue(prefix: "[SampleRate ", in: line),
            let sampleRate = Int(rateRaw),
            sampleRate > 0
        else { return nil }

        let channels =
            extractBracketValue(prefix: "[AudioChannels ", in: line).flatMap { Int($0) } ?? 0
        let rendition =
            extractBracketValue(prefix: "[Rendition ", in: line)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        let bitDepth = extractBracketValue(prefix: "[BitDepth ", in: line).flatMap { Int($0) } ?? 0

        return StreamFormat(
            itemID: String(itemID),
            sampleRate: sampleRate,
            bitDepth: bitDepth,
            audioFormat: String(audioFormat),
            channels: channels,
            rendition: rendition,
            source: .streamPlayer
        )
    }

    private static func parseStartupSyncLine(_ line: String) -> StreamFormat? {
        guard let syncRange = line.range(of: "subaq_performStartupSync:") else { return nil }
        guard
            let itemID = extractStartupSyncItemID(in: line, from: syncRange.upperBound),
            let rateStart = line.range(
                of: "faq->srcASBD->mSampleRate ",
                range: syncRange.upperBound..<line.endIndex
            )?.upperBound
        else { return nil }

        let rateEnd =
            line[rateStart...].firstIndex(where: { $0 == "," || $0 == "}" || $0.isWhitespace })
            ?? line.endIndex
        let rateToken = line[rateStart..<rateEnd]
        guard
            let sampleRate = Int(rateToken) ?? Double(rateToken).map({ Int($0.rounded()) }),
            sampleRate > 0
        else { return nil }

        return StreamFormat(
            itemID: String(itemID),
            sampleRate: sampleRate,
            source: .audioQueue
        )
    }

    private static func extractItemID(in line: String) -> Substring? {
        guard let marker = line.range(of: "|I/") else { return nil }
        let idStart = line.index(after: marker.lowerBound)
        guard let closing = line[idStart...].firstIndex(of: ">"), closing > idStart else {
            return nil
        }
        return line[idStart..<closing]
    }

    private static func extractStartupSyncItemID(
        in line: String,
        from start: String.Index
    ) -> Substring? {
        guard let bracketEnd = line.range(of: "] ", range: start..<line.endIndex)?.upperBound else {
            return nil
        }
        let trimmed = line[bracketEnd...].drop(while: \.isWhitespace)
        guard !trimmed.isEmpty else { return nil }
        let idEnd = trimmed.firstIndex(where: \.isWhitespace) ?? trimmed.endIndex
        let token = trimmed[..<idEnd]
        return token.isEmpty ? nil : token
    }

    private static func extractBracketValue(prefix: String, in line: String) -> Substring? {
        guard let start = line.range(of: prefix)?.upperBound else { return nil }
        guard let end = line[start...].firstIndex(of: "]"), end > start else { return nil }
        return line[start..<end]
    }

    // MARK: - Dual-stream correlator

    /// Stateful correlator that pairs `MusicPlayback` notifications with `StreamFormat`
    /// log entries regardless of arrival order, prefers `fpfs_ReportAudioPlaybackThroughFigLog`
    /// when available, falls back to `subaq_performStartupSync` for local files, deduplicates
    /// repeats, and emits mid-song ABR format upgrades for the active item.
    struct Correlator: Sendable {
        /// Maximum time gap allowed when a `CoreMedia` event arrives *before* its
        /// `playerInfo` track switch, preventing a stale log from binding to a much
        /// later song.
        let correlationWindow: TimeInterval

        private(set) var currentTrack: MusicPlayback?
        private(set) var boundItemID: String?
        private(set) var boundSource: Source?
        private(set) var lastEmittedStream: StreamFormat?

        private var lastPrimaryReceivedAt: Date?
        private var boundFallbackAt: Date?
        private var boundFallbackItemID: String?
        private var pendingPrimary: (stream: StreamFormat, receivedAt: Date)?
        private var pendingFallback: (stream: StreamFormat, receivedAt: Date)?

        init(correlationWindow: TimeInterval = 1.5) {
            self.correlationWindow = correlationWindow
        }

        mutating func reset() {
            currentTrack = nil
            boundItemID = nil
            boundSource = nil
            lastEmittedStream = nil
            lastPrimaryReceivedAt = nil
            boundFallbackAt = nil
            boundFallbackItemID = nil
            pendingPrimary = nil
            pendingFallback = nil
        }

        /// Processes a `com.apple.Music.playerInfo` notification.
        ///
        /// Returns a resolved format immediately if a matching `CoreMedia` log arrived
        /// just ahead of this track switch within `correlationWindow`, preferring a
        /// `streamPlayer` entry over an `audioQueue` fallback.
        mutating func handlePlayback(
            _ playback: MusicPlayback,
            at now: Date = Date()
        ) -> ResolvedTrackFormat? {
            guard playback.isPlaying else { return nil }

            if let currentTrack, currentTrack.isSameTrack(as: playback) {
                return nil
            }

            currentTrack = playback
            boundItemID = nil
            boundSource = nil
            lastEmittedStream = nil
            lastPrimaryReceivedAt = nil
            boundFallbackAt = nil
            boundFallbackItemID = nil

            if let pending = pendingPrimary,
                abs(now.timeIntervalSince(pending.receivedAt)) <= correlationWindow
            {
                boundItemID = pending.stream.itemID
                boundSource = .streamPlayer
                lastEmittedStream = pending.stream
                lastPrimaryReceivedAt = pending.receivedAt
                if let fallback = pendingFallback,
                    abs(now.timeIntervalSince(fallback.receivedAt)) <= correlationWindow,
                    fallback.stream.sampleRate == pending.stream.sampleRate
                {
                    boundFallbackItemID = fallback.stream.itemID
                }
                pendingPrimary = nil
                pendingFallback = nil
                return ResolvedTrackFormat(playback: playback, stream: pending.stream)
            }

            if let pending = pendingFallback,
                abs(now.timeIntervalSince(pending.receivedAt)) <= correlationWindow
            {
                boundItemID = pending.stream.itemID
                boundSource = .audioQueue
                lastEmittedStream = pending.stream
                boundFallbackAt = pending.receivedAt
                pendingPrimary = nil
                pendingFallback = nil
                return ResolvedTrackFormat(playback: playback, stream: pending.stream)
            }

            pendingPrimary = nil
            pendingFallback = nil
            return nil
        }

        /// Processes a parsed `StreamFormat` from CoreMedia logs.
        ///
        /// - `streamPlayer` (`fpfs_ReportAudioPlaybackThroughFigLog`) is authoritative:
        ///   it binds immediately to an unbound track, upgrades a freshly bound `audioQueue`
        ///   fallback with the same sample rate, deduplicates identical repeats, and emits
        ///   mid-song ABR format upgrades.
        /// - `audioQueue` (`subaq_performStartupSync`) acts as fallback when no `streamPlayer`
        ///   log is present (e.g. local library files), while absorbing paired startup-sync
        ///   lines for an active `streamPlayer` track so they never pollute pending state.
        mutating func handleCoreMedia(
            _ stream: StreamFormat,
            at now: Date = Date()
        ) -> ResolvedTrackFormat? {
            switch stream.source {
            case .streamPlayer:
                return handleStreamPlayer(stream, at: now)
            case .audioQueue:
                return handleAudioQueue(stream, at: now)
            }
        }

        private mutating func handleStreamPlayer(
            _ stream: StreamFormat,
            at now: Date
        ) -> ResolvedTrackFormat? {
            if boundSource == .streamPlayer, boundItemID == stream.itemID {
                lastPrimaryReceivedAt = now
                boundFallbackItemID = nil
                if let lastEmittedStream, lastEmittedStream.hasSameAudioFormat(as: stream) {
                    return nil
                }
                lastEmittedStream = stream
                guard let currentTrack else { return nil }
                return ResolvedTrackFormat(playback: currentTrack, stream: stream)
            }

            if let currentTrack, boundItemID == nil {
                boundItemID = stream.itemID
                boundSource = .streamPlayer
                lastEmittedStream = stream
                lastPrimaryReceivedAt = now
                boundFallbackAt = nil
                boundFallbackItemID = nil
                pendingPrimary = nil
                pendingFallback = nil
                return ResolvedTrackFormat(playback: currentTrack, stream: stream)
            }

            if let currentTrack,
                boundSource == .audioQueue,
                let boundFallbackAt,
                abs(now.timeIntervalSince(boundFallbackAt)) <= correlationWindow,
                lastEmittedStream?.sampleRate == stream.sampleRate
            {
                boundFallbackItemID = boundItemID
                boundItemID = stream.itemID
                boundSource = .streamPlayer
                lastPrimaryReceivedAt = now
                self.boundFallbackAt = nil
                pendingPrimary = nil
                pendingFallback = nil
                if let lastEmittedStream, lastEmittedStream.hasSameAudioFormat(as: stream) {
                    return nil
                }
                lastEmittedStream = stream
                return ResolvedTrackFormat(playback: currentTrack, stream: stream)
            }

            pendingPrimary = (stream, now)
            return nil
        }

        private mutating func handleAudioQueue(
            _ stream: StreamFormat,
            at now: Date
        ) -> ResolvedTrackFormat? {
            if boundSource == .streamPlayer {
                if stream.itemID == boundFallbackItemID {
                    return nil
                }
                if boundFallbackItemID == nil,
                    let lastPrimaryReceivedAt,
                    abs(now.timeIntervalSince(lastPrimaryReceivedAt)) <= correlationWindow,
                    lastEmittedStream?.sampleRate == stream.sampleRate
                {
                    boundFallbackItemID = stream.itemID
                    return nil
                }
                pendingFallback = (stream, now)
                return nil
            }

            if boundSource == .audioQueue, boundItemID == stream.itemID {
                if let lastEmittedStream, lastEmittedStream.hasSameAudioFormat(as: stream) {
                    return nil
                }
                lastEmittedStream = stream
                guard let currentTrack else { return nil }
                return ResolvedTrackFormat(playback: currentTrack, stream: stream)
            }

            if let currentTrack, boundItemID == nil {
                boundItemID = stream.itemID
                boundSource = .audioQueue
                lastEmittedStream = stream
                boundFallbackAt = now
                pendingFallback = nil
                return ResolvedTrackFormat(playback: currentTrack, stream: stream)
            }

            pendingFallback = (stream, now)
            return nil
        }
    }
}
