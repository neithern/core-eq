import CoreAudio
import Foundation
import os

/// Keeps the output device at the sample rate of the track Apple Music is playing.
///
/// It is deliberately not part of `AudioEngine`. The engine job is the audio path;
/// this is a system-output policy that runs alongside it, and the engine already
/// treats a device rate change as an external event it has to rebuild around. That
/// keeps the realtime path untouched and makes the feature fail into "no change"
/// rather than into silence.
///
/// ## How the track rate is discovered
///
/// `MusicTrackMonitor` pairs `com.apple.Music.playerInfo` track-change notifications
/// with CoreMedia's `fpfs_ReportAudioPlaybackThroughFigLog` log stream (falling back
/// to `subaq_performStartupSync` for local music files). Neither Automation permission
/// nor playback control commands are used: CoreEQ never pauses, resumes, or scripts Music.
@MainActor
final class RateSyncEngine {
    private let settings: SettingsStore
    private let trackMonitor = MusicTrackMonitor()
    private let logger = Logger(
        subsystem: "com.andreypudov.coreeq", category: "RateSync")

    private var isStarted = false
    private var isSyncEnabled = false
    private var settingsObserver: (any NSObjectProtocol)?

    /// The device everything is written to. The UID is kept too, so a repeat report
    /// of the same device does not re-trigger matching unnecessarily.
    private var outputDeviceID = AudioObjectID(kAudioObjectUnknown)
    private var outputDeviceUID: String?

    init(settings: SettingsStore) {
        self.settings = settings
    }

    // MARK: - Lifecycle

    func start() {
        guard !isStarted else { return }
        isStarted = true
        observeSettings()

        isSyncEnabled = settings.syncsOutputSampleRate
        if isSyncEnabled {
            startTracking()
        }
    }

    func stop() {
        guard isStarted else { return }
        isStarted = false
        stopTracking()
        removeSettingsObserver()
        outputDeviceID = AudioObjectID(kAudioObjectUnknown)
        outputDeviceUID = nil
    }

    /// Called by the app delegate with the device the system is actually using.
    ///
    /// The value is the one `OutputDeviceFollower` emitted, never re-read from the
    /// device list: a subscriber that reaches back sees the device being replaced.
    func setOutputDeviceUID(_ uid: String?) {
        guard uid != outputDeviceUID else { return }
        outputDeviceUID = uid

        guard let uid, let deviceID = AudioDevices.deviceID(forPersistentID: uid) else {
            outputDeviceID = AudioObjectID(kAudioObjectUnknown)
            return
        }

        outputDeviceID = deviceID

        // If a track's format is already known, match the newly selected device
        // immediately rather than waiting for the next track change.
        if isSyncEnabled, let stream = trackMonitor.currentStreamFormat {
            apply(rate: stream.sampleRate, bitDepth: stream.bitDepth)
        }
    }

    // MARK: - Settings

    private func observeSettings() {
        guard settingsObserver == nil else { return }
        settingsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.settingsChanged() }
        }
    }

    private func removeSettingsObserver() {
        if let settingsObserver {
            NotificationCenter.default.removeObserver(settingsObserver)
        }
        settingsObserver = nil
    }

    private func settingsChanged() {
        guard isStarted else { return }
        let isEnabled = settings.syncsOutputSampleRate
        guard isEnabled != isSyncEnabled else { return }

        isSyncEnabled = isEnabled
        logger.notice("Sample rate following \(isEnabled ? "on" : "off", privacy: .public)")
        if isEnabled {
            startTracking()
        } else {
            stopTracking()
        }
    }

    // MARK: - Tracking

    private func startTracking() {
        trackMonitor.onFormatResolved = { [weak self] resolved in
            self?.formatResolved(resolved)
        }
        trackMonitor.start()
    }

    private func stopTracking() {
        trackMonitor.onFormatResolved = nil
        trackMonitor.stop()
    }

    private func formatResolved(_ resolved: MusicTrackFormat.ResolvedTrackFormat) {
        guard isSyncEnabled else { return }
        apply(rate: resolved.stream.sampleRate, bitDepth: resolved.stream.bitDepth)
    }

    // MARK: - Writing the device

    /// Runs the judgement through the policy and writes what it says.
    private func apply(rate: Int, bitDepth: Int) {
        let device = deviceState()

        switch RateSyncPolicy.decide(sourceRate: rate, sourceBitDepth: bitDepth, device: device) {
        case .write(let targetRate, let targetBitDepth):
            write(rate: targetRate, bitDepth: targetBitDepth)
        // No rebuild here, deliberately.
        //
        // The engine rebuilds from its own rate listener, and measurement showed
        // that is the rebuild audio actually returns from: the eager one landed in
        // the same millisecond as the write, while the device was still
        // renegotiating, and audio did not start again until the listener rebuilt
        // about two seconds later. Rebuilding here only tore down a path that was
        // about to be torn down again.

        case .nothing(let reason):
            logger.notice(
                "Left the rate alone: \(String(describing: reason), privacy: .public)")
        }
    }

    /// The device as it is now.
    private func deviceState() -> RateSyncPolicy.DeviceState {
        let formats = AudioDevices.outputFormats(of: outputDeviceID)
        let bitDepthsByRate = Dictionary(
            uniqueKeysWithValues: formats.groups.map { ($0.sampleRate, $0.bitDepths) }
        )
        return RateSyncPolicy.DeviceState(
            rate: AudioDevices.nominalSampleRate(of: outputDeviceID),
            bitDepth: formats.current?.bitDepth,
            supportedRates: AudioDevices.availableNominalSampleRates(of: outputDeviceID),
            supportedBitDepthsByRate: bitDepthsByRate,
            isAggregate: AudioDevices.isAggregate(outputDeviceID))
    }

    /// Writes the rate (and upgraded bit depth, if any) to the active output device.
    private func write(rate: Int, bitDepth: OutputFormat.BitDepth?) {
        if let bitDepth {
            _ = AudioDevices.setOutputFormat(
                OutputFormat(sampleRate: rate, bitDepth: bitDepth),
                on: outputDeviceID
            )
        } else if AudioDevices.nominalSampleRate(of: outputDeviceID) != rate {
            _ = AudioDevices.setNominalSampleRate(rate, on: outputDeviceID)
        }

        let name = AudioDevices.name(of: outputDeviceID) ?? "the output device"
        if let bitDepth {
            logger.notice(
                "Set \(name, privacy: .public) to \(rate, privacy: .public) Hz / \(bitDepth.compactLabel, privacy: .public) for the playing track"
            )
        } else {
            logger.notice(
                "Set \(name, privacy: .public) to \(rate, privacy: .public) Hz for the playing track"
            )
        }
    }

    isolated deinit {
        stop()
    }
}
