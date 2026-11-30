import AppKit
import Foundation
import os

/// Monitors Apple Music track switches and active stream sample rates by correlating
/// `com.apple.Music.playerInfo` notifications with CoreMedia's
/// `fpfs_ReportAudioPlaybackThroughFigLog` log stream, falling back to
/// `subaq_performStartupSync` for local music files.
///
/// Requires neither Automation permission nor playback control commands.
///
/// ## Performance design
/// - The `/usr/bin/log stream` helper runs **only** while `com.apple.Music` is running
///   and is terminated immediately when Music quits.
/// - Filtering is pushed as far down into `logd` as possible via `--process <pid>`,
///   `--level default`, `--type log`, and an exact subsystem/category predicate.
/// - Both the child process and line parser run at `.utility` QoS so they stay on
///   efficiency cores and never contend with audio or UI threads.
@MainActor
final class MusicTrackMonitor {
    /// Called when a track's active audio format is resolved or changes mid-song
    /// (for example, an adaptive bitrate upgrade to Lossless or Hi-Res Lossless).
    var onFormatResolved: ((MusicTrackFormat.ResolvedTrackFormat) -> Void)?

    /// The most recently resolved stream format for the active track, if known.
    var currentStreamFormat: MusicTrackFormat.StreamFormat? {
        correlator.lastEmittedStream
    }

    private let logger = Logger(
        subsystem: "com.andreypudov.coreeq", category: "RateSync")
    private var correlator = MusicTrackFormat.Correlator()
    private var isStarted = false

    private var notificationObserver: (any NSObjectProtocol)?
    private var launchObserver: (any NSObjectProtocol)?
    private var terminateObserver: (any NSObjectProtocol)?

    private var logProcess: Process?
    private var monitoredMusicPID: pid_t?
    private var stdoutPipe: Pipe?
    private let logLineQueue = DispatchQueue(
        label: "com.andreypudov.coreeq.ratesync.log",
        qos: .utility
    )

    private nonisolated static let musicBundleID = "com.apple.Music"
    private static let logPredicate =
        #"subsystem == "com.apple.coremedia" AND ((category == "player" AND eventMessage CONTAINS "fpfs_ReportAudioPlaybackThroughFigLog") OR (eventMessage CONTAINS "subaq_performStartupSync" AND eventMessage CONTAINS "AudioQueueGetCurrentTime"))"#

    func start() {
        guard !isStarted else { return }
        isStarted = true
        correlator.reset()
        startNotificationObserver()
        startWorkspaceObservers()
        syncLogStreamWithRunningMusic()
    }

    func stop() {
        guard isStarted else { return }
        isStarted = false
        removeNotificationObserver()
        removeWorkspaceObservers()
        stopLogStream()
        correlator.reset()
    }

    // MARK: - Distributed notification

    private func startNotificationObserver() {
        notificationObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.Music.playerInfo"),
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let playback = MusicPlayback(userInfo: notification.userInfo) else { return }
            MainActor.assumeIsolated { self?.receivedPlayback(playback) }
        }
    }

    private func removeNotificationObserver() {
        if let notificationObserver {
            DistributedNotificationCenter.default().removeObserver(notificationObserver)
        }
        notificationObserver = nil
    }

    private func receivedPlayback(_ playback: MusicPlayback) {
        syncLogStreamWithRunningMusic()
        if let resolved = correlator.handlePlayback(playback) {
            emit(resolved)
        }
    }

    // MARK: - Music.app lifecycle gating

    private func startWorkspaceObservers() {
        let center = NSWorkspace.shared.notificationCenter
        launchObserver = center.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard
                let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                    as? NSRunningApplication,
                app.bundleIdentifier == Self.musicBundleID
            else { return }
            let pid = app.processIdentifier
            MainActor.assumeIsolated { self?.musicDidLaunch(pid: pid) }
        }

        terminateObserver = center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard
                let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                    as? NSRunningApplication,
                app.bundleIdentifier == Self.musicBundleID
            else { return }
            let pid = app.processIdentifier
            MainActor.assumeIsolated { self?.musicDidTerminate(pid: pid) }
        }
    }

    private func removeWorkspaceObservers() {
        let center = NSWorkspace.shared.notificationCenter
        if let launchObserver { center.removeObserver(launchObserver) }
        if let terminateObserver { center.removeObserver(terminateObserver) }
        launchObserver = nil
        terminateObserver = nil
    }

    private func syncLogStreamWithRunningMusic() {
        let activePID = NSRunningApplication.runningApplications(
            withBundleIdentifier: Self.musicBundleID
        )
        .filter { !$0.isTerminated }
        .map(\.processIdentifier)
        .max()

        if let pid = activePID {
            startLogStream(forPID: pid)
        } else {
            stopLogStream()
        }
    }

    private func musicDidLaunch(pid: pid_t) {
        guard isStarted else { return }
        logger.notice("Music launched (pid \(pid, privacy: .public))")
        startLogStream(forPID: pid)
    }

    private func musicDidTerminate(pid: pid_t) {
        logger.notice("Music terminated (pid \(pid, privacy: .public))")
        guard monitoredMusicPID == pid || monitoredMusicPID == nil else { return }
        stopLogStream()
        correlator.reset()
        syncLogStreamWithRunningMusic()
    }

    // MARK: - CoreMedia log stream

    private func startLogStream(forPID pid: pid_t) {
        if monitoredMusicPID == pid, let process = logProcess, process.isRunning {
            return
        }
        stopLogStream()

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        process.qualityOfService = .utility
        process.arguments = [
            "stream",
            "--level", "default",
            "--type", "log",
            "--process", String(pid),
            "--style", "compact",
            "--color", "none",
            "--predicate", Self.logPredicate,
        ]

        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice

        let lineBuffer = LogLineBuffer()
        let queue = logLineQueue

        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            queue.async {
                let lines = lineBuffer.append(data)
                for line in lines {
                    guard let stream = MusicTrackFormat.parseCoreMediaLine(line) else { continue }
                    Task { @MainActor [weak self] in
                        self?.receivedStreamFormat(stream)
                    }
                }
            }
        }

        process.terminationHandler = { [weak self] terminated in
            let status = terminated.terminationStatus
            let reason = terminated.terminationReason.rawValue
            Task { @MainActor [weak self] in
                guard let self, self.logProcess === terminated else { return }
                self.logger.notice(
                    "CoreMedia log stream ended (pid \(pid, privacy: .public), status \(status, privacy: .public), reason \(reason, privacy: .public))"
                )
                self.stdoutPipe?.fileHandleForReading.readabilityHandler = nil
                self.stdoutPipe = nil
                self.logProcess = nil
                self.monitoredMusicPID = nil
            }
        }

        do {
            try process.run()
            self.logProcess = process
            self.monitoredMusicPID = pid
            self.stdoutPipe = stdout
            logger.notice("Started CoreMedia log stream for Music PID \(pid, privacy: .public)")
        } catch {
            stdout.fileHandleForReading.readabilityHandler = nil
            logger.error("Failed to start CoreMedia log stream: \(error, privacy: .public)")
        }
    }

    private func stopLogStream() {
        stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        stdoutPipe = nil
        monitoredMusicPID = nil

        if let process = logProcess {
            if process.isRunning {
                process.terminate()
            }
            logProcess = nil
        }
    }

    private func receivedStreamFormat(_ stream: MusicTrackFormat.StreamFormat) {
        if let resolved = correlator.handleCoreMedia(stream) {
            emit(resolved)
        }
    }

    private func emit(_ resolved: MusicTrackFormat.ResolvedTrackFormat) {
        switch resolved.stream.source {
        case .streamPlayer:
            logger.notice(
                "Resolved Music format: \(resolved.stream.sampleRate, privacy: .public) Hz (\(resolved.stream.audioFormat, privacy: .public), \(resolved.stream.rendition, privacy: .public), \(resolved.stream.bitDepth, privacy: .public)-bit, \(resolved.stream.itemID, privacy: .public)) for \"\(resolved.playback.title, privacy: .public)\""
            )
        case .audioQueue:
            logger.notice(
                "Resolved Music format: \(resolved.stream.sampleRate, privacy: .public) Hz (startupSync, \(resolved.stream.itemID, privacy: .public)) for \"\(resolved.playback.title, privacy: .public)\""
            )
        }
        onFormatResolved?(resolved)
    }

    isolated deinit {
        stop()
    }
}

/// Accumulates raw bytes from a pipe and yields complete UTF-8 lines with a single
/// compaction per chunk to avoid quadratic buffer shifting.
private final class LogLineBuffer: @unchecked Sendable {
    private var buffer = Data()
    private static let newline: UInt8 = 0x0A

    func append(_ data: Data) -> [String] {
        buffer.append(data)
        var lines: [String] = []
        var cursor = buffer.startIndex

        while let nlIndex = buffer[cursor...].firstIndex(of: Self.newline) {
            if nlIndex > cursor,
                let line = String(data: buffer[cursor..<nlIndex], encoding: .utf8),
                !line.isEmpty
            {
                lines.append(line)
            }
            cursor = buffer.index(after: nlIndex)
        }

        if cursor > buffer.startIndex {
            buffer.removeSubrange(buffer.startIndex..<cursor)
        }
        return lines
    }
}
