import AppKit
import Combine
import CoreAudio
import Foundation

/// Owns the NSStatusItem and its menu. The menu is a real `NSMenu` assigned to
/// the status item, so it behaves exactly like the system Wi‑Fi / Sound menus:
/// no popover arrow, system menu font, and automatic dismissal when another menu
/// bar menu opens. Interactive pieces the menu can't express natively — the
/// header on/off switch, the live response graph, and the tone sliders — are
/// custom views (`MenuHeaderView`, `QuickEQBodyView`) embedded via
/// `NSMenuItem.view`.
///
/// Output device and preset selection both use standard `NSMenuItem` rows with
/// leading icons and native submenus.
///
/// The menu is rebuilt each time it opens (`menuNeedsUpdate`), so it always
/// reflects the current state without any change-observation plumbing.
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let profileManager: ProfileManager
    private let audioEngine: AudioEngine
    /// The same device list the window's picker reads, rather than a second
    /// enumeration of Core Audio. Two lists could disagree — and the one built
    /// on menu open cost a full walk of every device's name, transport, data
    /// source, and stream configuration, twice, every time the menu was opened.
    private let outputs: AudioDeviceList
    private let settings: SettingsStore
    private let openMainWindow: () -> Void

    /// Installed here because opening the Settings scene needs a SwiftUI view
    /// inside a live window, and the status item's button is the one that exists
    /// for the app's whole life. Everything else — the window's gear, the
    /// sidebar's app mark — reaches the same shared opener. See `SettingsOpener`.
    private let settingsOpener = SettingsOpener.shared

    /// Kept between rebuilds so tone-slider changes can redraw the graph in
    /// place while the menu stays open.
    private weak var quickEQBody: QuickEQBodyView?
    private var cancellables: Set<AnyCancellable> = []

    /// Payload carried by each Format submenu item so the action knows which
    /// device and target format the user chose.
    private struct FormatSelection {
        let deviceID: AudioDeviceID
        let format: OutputFormat
        let isCurrent: Bool
    }

    /// Held while the menu is open so tone-slider edits can update the active
    /// preset's title marker and curve icon in place.
    private var presetMenuItem: NSMenuItem?

    /// Live observation for the two-line format status icon shown while Follow
    /// Music is enabled.
    private var lastEngineState: EngineState?
    private var optimisticFormat: OutputFormat?
    private var observedFormatDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private var deviceRateListener: AudioObjectPropertyListenerBlock?
    private var observedFormatStreamID = AudioStreamID(kAudioObjectUnknown)
    private var streamFormatListener: AudioObjectPropertyListenerBlock?
    private var settingsObserver: (any NSObjectProtocol)?

    isolated deinit {
        removeFormatListeners()
        if let settingsObserver {
            NotificationCenter.default.removeObserver(settingsObserver)
        }
    }

    init(
        profileManager: ProfileManager,
        audioEngine: AudioEngine,
        outputs: AudioDeviceList,
        settings: SettingsStore,
        openMainWindow: @escaping () -> Void
    ) {
        self.profileManager = profileManager
        self.audioEngine = audioEngine
        self.outputs = outputs
        self.settings = settings
        self.openMainWindow = openMainWindow
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()

        if let button = statusItem.button {
            button.toolTip = String(
                localized: "CoreEQ", comment: "Menu bar extra tooltip: the app name")
            settingsOpener.install(in: button)
        }
        updateStatusItemIcon()
        followEngineState()

        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
    }

    /// Keeps the icon in step with the engine.
    ///
    /// The menu itself is rebuilt on open and needs no subscription, but the
    /// icon is the one thing that has to change while nobody is looking — that
    /// is the whole reason it carries the state.
    private func followEngineState() {
        // Delivered synchronously, and from the values Combine hands over.
        //
        // Two reasons, both of which showed up as the icon lagging. `@Published`
        // emits in `willSet`, so a sink that reads the engine back sees the
        // value being replaced and the icon trails a click behind. And hopping
        // through `RunLoop.main` delivers only in the default run loop mode,
        // while an open menu runs a nested loop in event tracking mode — so
        // clicking the switch in the menu left the icon unchanged until the menu
        // closed, which is precisely when nobody is looking at it.
        audioEngine.$isEnabled
            .combineLatest(
                audioEngine.$status, audioEngine.$isPausedForRecording, audioEngine.$exclusiveHold
            )
            .sink { [weak self] isEnabled, status, isPausedForRecording, exclusiveHold in
                let state = EngineState(
                    status: status, isEnabled: isEnabled,
                    isPausedForRecording: isPausedForRecording,
                    exclusiveHold: exclusiveHold)
                self?.lastEngineState = state
                self?.applyStatusIcon(for: state)
            }
            .store(in: &cancellables)

        outputs.$defaultDeviceID
            .sink { [weak self] deviceID in
                guard let self else { return }
                self.optimisticFormat = nil
                self.observeOutputFormat(on: deviceID)
                self.refreshStatusItemIcon()
            }
            .store(in: &cancellables)

        audioEngine.$sampleRate
            .dropFirst()
            .sink { [weak self] _ in
                guard let self else { return }
                self.optimisticFormat = nil
                self.refreshStatusItemIcon()
            }
            .store(in: &cancellables)

        settingsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshStatusItemIcon()
            }
        }
    }

    private func observeOutputFormat(on deviceID: AudioDeviceID?) {
        removeFormatListeners()
        guard let deviceID, deviceID != kAudioObjectUnknown else { return }

        var rateAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let rateBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.observedFormatDeviceID == deviceID else { return }
                self.optimisticFormat = nil
                self.refreshStatusItemIcon()
            }
        }
        if AudioObjectAddPropertyListenerBlock(deviceID, &rateAddr, .main, rateBlock) == noErr {
            observedFormatDeviceID = deviceID
            deviceRateListener = rateBlock
        }

        if let streamID = AudioDevices.primaryOutputStream(of: deviceID) {
            var formatAddr = AudioObjectPropertyAddress(
                mSelector: kAudioStreamPropertyPhysicalFormat,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            let formatBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                Task { @MainActor in
                    guard let self, self.observedFormatStreamID == streamID else { return }
                    self.optimisticFormat = nil
                    self.refreshStatusItemIcon()
                }
            }
            if AudioObjectAddPropertyListenerBlock(streamID, &formatAddr, .main, formatBlock)
                == noErr
            {
                observedFormatStreamID = streamID
                streamFormatListener = formatBlock
            }
        }
    }

    private func removeFormatListeners() {
        if let deviceRateListener, observedFormatDeviceID != kAudioObjectUnknown {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyNominalSampleRate,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(
                observedFormatDeviceID, &addr, .main, deviceRateListener)
        }
        deviceRateListener = nil
        observedFormatDeviceID = AudioDeviceID(kAudioObjectUnknown)

        if let streamFormatListener, observedFormatStreamID != kAudioObjectUnknown {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioStreamPropertyPhysicalFormat,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(
                observedFormatStreamID, &addr, .main, streamFormatListener)
        }
        streamFormatListener = nil
        observedFormatStreamID = AudioStreamID(kAudioObjectUnknown)
    }

    private func refreshStatusItemIcon() {
        if let lastEngineState {
            applyStatusIcon(for: lastEngineState)
        } else {
            updateStatusItemIcon()
        }
    }

    // MARK: - Menu construction

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        presetMenuItem = nil

        menu.addItem(headerItem())
        if let failure = engineFailureItem() {
            menu.addItem(failure)
        } else if let pause = recordingPauseItem() {
            menu.addItem(pause)
        }
        menu.addItem(.separator())

        // Where the sound is going comes first, right under the switch that
        // decides whether it is being shaped at all. Both are questions about
        // the audio path; everything below them is about how it sounds.
        menu.addItem(
            .sectionHeader(
                title: String(localized: "Output", comment: "Menu bar extra section: output device")
            ))
        menu.addItem(outputItem())

        if let formatMenuItem = formatItem() {
            menu.addItem(formatMenuItem)
        }
        menu.addItem(.separator())

        menu.addItem(
            .sectionHeader(
                title: String(localized: "Preset", comment: "Menu bar extra section: active preset")
            ))
        menu.addItem(presetItem())
        menu.addItem(.separator())

        menu.addItem(
            .sectionHeader(
                title: String(
                    localized: "Quick EQ",
                    comment: "Menu bar extra section: bass, mid, and treble controls")))
        menu.addItem(quickEQItem())
        menu.addItem(.separator())

        let openItem = NSMenuItem(
            title: String(localized: "Open Equalizer", comment: "Menu item: shows the main window"),
            action: #selector(openWindow(_:)), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)

        menu.addItem(.separator())

        // The tail every menu bar item in the system carries. CoreEQ has an App
        // menu only while its window is open, and most of the time it isn't, so
        // Settings and Quit are here as well. Wi-Fi ends in "Wi-Fi Settings…"
        // for the same reason.
        //
        // About is not here. It is a tab of the Settings window, reached by the
        // gear in the main window or by clicking the app mark in its sidebar —
        // this row stays because the window is optional and the setting most
        // worth having, "Open at login", matters most to whoever never opens it.
        //
        // No key equivalents: a status menu's shortcuts only fire while the menu
        // is open, so ⌘, here would be a promise the app cannot keep.
        let settingsItem = NSMenuItem(
            title: String(
                localized: "Settings…", comment: "Menu item: opens CoreEQ’s Settings window"),
            action: #selector(openSettingsItem(_:)), keyEquivalent: ""
        )
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: String(localized: "Quit CoreEQ", comment: "Menu item"),
            action: #selector(quit(_:)), keyEquivalent: "")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    func menuDidClose(_ menu: NSMenu) {
        presetMenuItem = nil
    }

    // MARK: - Items

    /// States an engine failure at the top of the menu, or nothing when the
    /// engine is fine.
    ///
    /// The menu is where a menu bar app's users actually are — many never open
    /// the main window at all — so a failure reported only there is, for most
    /// people, not reported.
    ///
    /// Shows the failure's short summary, not its message. A menu is as wide as
    /// its widest item and `NSMenuItem` titles do not wrap, so a sentence here
    /// drags the whole menu out to its length. The message has to say what to
    /// change, which makes it a sentence and the menu the wrong place for it:
    /// this names the fault, the tooltip carries the sentence, and the click
    /// opens the full report.
    /// What the menu bar icon says about the engine.
    ///
    /// The one signal visible without clicking anything, which for an accessory
    /// app with no window is the only way to say that something needs
    /// attention.
    private enum StatusIcon {
        case shaping
        case off
        /// Stepped aside for a recording. Drawn as off, because the sound is
        /// not being shaped, but named apart so the tooltip says why.
        case paused
        case unavailable

        /// Two images for four states.
        ///
        /// "Is my audio being shaped" is the only question an icon this size can
        /// answer, and switched-off and cannot-run give it the same answer; why
        /// is a click away. An earlier attempt drew switched-off as flat bars,
        /// on the reasoning that the icon is a frequency response — but the
        /// curve is what makes it recognisable as CoreEQ, and levelling it read
        /// as a barcode.
        var resourceName: String {
            switch self {
            case .shaping: return "MenuBarIconTemplate"
            case .off, .paused, .unavailable: return "MenuBarIconSlashTemplate"
            }
        }

        /// Spoken by VoiceOver, and the icon's tooltip. Three labels where there
        /// are only two images: the tooltip has room to say which of the two
        /// reasons applies, and the icon does not.
        var label: String {
            switch self {
            case .shaping:
                return String(
                    localized: "CoreEQ", comment: "Menu bar icon, for VoiceOver: equalizing")
            case .off:
                return String(
                    localized: "CoreEQ, equalizer off",
                    comment: "Menu bar icon, for VoiceOver: the equalizer is turned off")
            case .paused:
                return String(
                    localized: "CoreEQ, paused while recording",
                    comment: "Menu bar icon, for VoiceOver: stepped aside for a screen recording")
            case .unavailable:
                return String(
                    localized: "CoreEQ, not equalizing",
                    comment: "Menu bar icon, for VoiceOver: audio isn’t reaching CoreEQ")
            }
        }
    }

    /// Everything the icon depends on, in one value that can be passed around
    /// rather than read back off the engine mid-change.
    private struct EngineState {
        let status: AudioEngine.Status
        let isEnabled: Bool
        let isPausedForRecording: Bool
        let exclusiveHold: ExclusiveAccess.Hold?

        var icon: StatusIcon {
            guard AudioEngine.canProcess(status: status) else { return .unavailable }
            guard isEnabled else { return .off }
            // Only for the device CoreEQ was on. A hold on some other device
            // leaves what the user is listening to equalized.
            return isPausedForRecording || exclusiveHold?.wasOutput == true ? .paused : .shaping
        }
    }

    private func updateStatusItemIcon() {
        applyStatusIcon(
            for: .init(
                status: audioEngine.status, isEnabled: audioEngine.isEnabled,
                isPausedForRecording: audioEngine.isPausedForRecording,
                exclusiveHold: audioEngine.exclusiveHold))
    }

    private func applyStatusIcon(for state: EngineState) {
        guard let button = statusItem.button else { return }
        let icon = state.icon

        if settings.syncsOutputSampleRate, let format = activeOutputFormat() {
            let image = Self.formatStatusIcon(for: format, active: icon == .shaping)
            image.isTemplate = true
            image.accessibilityDescription = "\(icon.label), \(format.label)"
            statusItem.length = NSStatusItem.variableLength
            button.image = image
            button.toolTip = "\(icon.label) — \(format.label)"
            return
        }

        let image =
            NSImage(named: icon.resourceName)
            ?? NSImage(named: "MenuBarIconTemplate")
            ?? NSImage(systemSymbolName: "slider.vertical.3", accessibilityDescription: nil)
        image?.isTemplate = true
        image?.accessibilityDescription = icon.label
        statusItem.length = NSStatusItem.squareLength
        button.image = image
        button.toolTip = icon.label
    }

    private func activeOutputFormat() -> OutputFormat? {
        if let optimisticFormat {
            return optimisticFormat
        }
        guard let deviceID = outputs.defaultDeviceID else { return nil }
        return AudioDevices.outputFormats(of: deviceID).current
    }

    /// Renders a two-line template status bar icon showing sample rate on the
    /// top line (larger) and bit depth on the bottom line.
    private static func formatStatusIcon(for format: OutputFormat, active: Bool) -> NSImage {
        let rateText = format.compactRateLabel
        let depthText = format.bitDepth?.compactLabel

        let color = NSColor.black.withAlphaComponent(active ? 1.0 : 0.45)
        let rateAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold),
            .foregroundColor: color,
        ]
        let depthAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 7.5, weight: .medium),
            .foregroundColor: color,
        ]

        let rateString = NSAttributedString(string: rateText, attributes: rateAttributes)
        let depthString = depthText.map {
            NSAttributedString(string: $0, attributes: depthAttributes)
        }

        let rateSize = rateString.size()
        let depthSize = depthString?.size() ?? .zero
        let width = max(ceil(max(rateSize.width, depthSize.width)) + 4, 22)
        let height: CGFloat = 20

        return NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in
            if let depthString {
                // Keep the two lines tight inside the 20 pt menu bar icon height.
                let rateOrigin = NSPoint(
                    x: (rect.width - rateSize.width) / 2,
                    y: rect.height - rateSize.height + 2.0)
                let depthOrigin = NSPoint(
                    x: (rect.width - depthSize.width) / 2,
                    y: 0)
                rateString.draw(at: rateOrigin)
                depthString.draw(at: depthOrigin)
            } else {
                let rateOrigin = NSPoint(
                    x: (rect.width - rateSize.width) / 2,
                    y: (rect.height - rateSize.height) / 2)
                rateString.draw(at: rateOrigin)
            }
            return true
        }
    }

    /// Opacity for the EQ controls: the engine's own answer, not a rule of the
    /// menu's own. Off and failed both mean nothing is being shaped.
    private var eqControlsAlpha: CGFloat {
        audioEngine.isProcessing ? 1.0 : 0.45
    }

    private func engineFailureItem() -> NSMenuItem? {
        let permission = PermissionPrompt(
            access: audioEngine.tapAccess, canAskMacOS: AudioCapturePermission.isAvailable)
        let hold = audioEngine.exclusiveHold
        guard let title = permission?.menuTitle ?? audioEngine.status.summary ?? hold?.summary
        else { return nil }
        let isPermission = permission != nil

        // Always General, whichever kind of warning this is. Someone clicking a
        // warning wants to know what is wrong and what to do; Diagnostics is a
        // report to paste into an issue, which is a different errand and reads
        // as a wall of text when it is not the one you are on. General states
        // the problem and offers Diagnostics as the next step.
        let item = NSMenuItem(
            title: title,
            action: #selector(openPermission), keyEquivalent: "")
        item.target = self
        item.image = NSImage(
            systemSymbolName:
                isPermission
                ? "exclamationmark.circle.fill" : "exclamationmark.triangle.fill",
            accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .regular))
        item.toolTip =
            audioEngine.status.summary == nil
            ? hold?.message ?? audioEngine.status.description : audioEngine.status.description
        return item
    }

    /// The pause for a recording, in the four words a menu row can hold. The
    /// full sentence is its tooltip and the main window's card; the row leads
    /// to the setting that controls it.
    private func recordingPauseItem() -> NSMenuItem? {
        guard audioEngine.isPausedForRecording else { return nil }
        let item = NSMenuItem(
            title: Theme.recordingPauseTitle, action: #selector(openPermission), keyEquivalent: "")
        item.target = self
        item.image = NSImage(systemSymbolName: "record.circle", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .regular))
        item.toolTip = Theme.recordingPauseExplanation
        return item
    }

    /// Whatever the warning was about is explained in Settings, not here: this
    /// row can hold about four words before the whole menu grows to its width.
    @objc private func openPermission() {
        MenuPresentation.afterMenuCloses { SettingsOpener.shared.open(tab: .general) }
    }

    private func headerItem() -> NSMenuItem {
        let item = NSMenuItem()
        item.view = MenuHeaderView(
            isOn: audioEngine.isEnabled, isEnabled: audioEngine.canProcess
        ) { [weak self] isOn in
            self?.audioEngine.isEnabled = isOn
            self?.quickEQBody?.alphaValue = self?.eqControlsAlpha ?? 1.0
        }
        return item
    }

    /// The active preset, rendered as a standard menu item with its response
    /// curve as a leading template icon. When more than one preset exists,
    /// hovering or clicking opens a standard submenu to switch.
    ///
    /// Its icon is drawn from the working chain rather than from the preset as
    /// saved, so the curve reflects any live Quick EQ edits, which the dot
    /// after the name also reports.
    private func presetItem() -> NSMenuItem {
        let item = NSMenuItem(title: activePresetTitle, action: nil, keyEquivalent: "")
        Self.applyIcon(presetIcon(for: profileManager.currentFilters), to: item)
        if profileManager.profiles.count > 1 {
            item.submenu = presetSubmenu()
        } else {
            item.isEnabled = false
        }
        presetMenuItem = item
        return item
    }

    private var activePresetTitle: String {
        let name = profileManager.activeProfile.displayName
        return profileManager.isModified ? "\(name) •" : name
    }

    /// Standard submenu listing all presets, with each preset's response curve
    /// icon and a checkmark on the active one.
    private func presetSubmenu() -> NSMenu {
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        let active = profileManager.activeProfileName
        for profile in profileManager.profiles {
            // With its unsaved edits, because that is what choosing it plays.
            let working = profileManager.workingProfile(named: profile.name) ?? profile
            let title =
                profileManager.hasUnsavedEdits(profile.name)
                ? "\(profile.displayName) •" : profile.displayName
            let item = NSMenuItem(
                title: title,
                action: #selector(selectPreset(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = profile.name
            Self.applyIcon(presetIcon(for: working.filters), to: item)
            item.state = profile.name == active ? .on : .off
            // Built-ins only: a preset the user made is described by its name.
            if profile.isBuiltIn { item.toolTip = BuiltInProfiles.descriptions[profile.name] }
            submenu.addItem(item)
        }
        return submenu
    }

    private func quickEQItem() -> NSMenuItem {
        let body = QuickEQBodyView(
            filters: profileManager.currentFilters,
            tone: profileManager.tone,
            sampleRate: audioEngine.sampleRate
        ) { [weak self] axis, value in
            self?.applyTone(axis: axis, value: value)
        }
        body.alphaValue = eqControlsAlpha
        quickEQBody = body

        let item = NSMenuItem()
        item.view = body
        return item
    }

    /// The device the sound is going to, rendered as a standard menu item with
    /// the device's SF Symbol as its leading icon. When more than one output is
    /// available, hovering or clicking opens a standard submenu to switch.
    private func outputItem() -> NSMenuItem {
        let current = outputs.devices.first { $0.id == outputs.defaultDeviceID }

        guard let current else {
            // No usable output at all: no name to state, and nothing to open.
            let item = NSMenuItem(
                title: String(
                    localized: "No Output Devices",
                    comment: "Menu bar extra row: the Mac has no output device"),
                action: nil, keyEquivalent: "")
            item.isEnabled = false
            return item
        }

        let item = NSMenuItem(title: current.name, action: nil, keyEquivalent: "")
        Self.applyIcon(
            NSImage(systemSymbolName: current.symbolName, accessibilityDescription: nil),
            to: item
        )
        if outputs.hasChoice {
            item.submenu = outputSubmenu()
        } else {
            item.isEnabled = false
        }
        return item
    }

    /// The active output device's sample rate and bit depth. Opens a submenu
    /// with the Follow Music toggle and every supported (sample rate, bit depth)
    /// combination listed flat.
    private func formatItem() -> NSMenuItem? {
        guard let deviceID = outputs.defaultDeviceID else { return nil }
        let deviceFormats = AudioDevices.outputFormats(of: deviceID)
        guard deviceFormats.current != nil || !deviceFormats.groups.isEmpty else { return nil }

        let title =
            deviceFormats.current?.label
            ?? String(
                localized: "Unavailable",
                comment: "Menu bar extra row: output format unavailable")

        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        Self.applyIcon(
            NSImage(
                systemSymbolName: deviceFormats.current?.symbolName ?? "dial.medium",
                accessibilityDescription: nil),
            to: item
        )
        item.isEnabled = true
        item.submenu = formatSubmenu(for: deviceID, formats: deviceFormats)
        return item
    }

    /// Toggles automatic sample-rate sync with the track playing in Apple Music.
    private func rateSyncItem() -> NSMenuItem {
        let item = NSMenuItem(
            title: String(
                localized: "Follow Music",
                comment: "Format submenu item: toggles automatic sample rate sync with Apple Music"
            ),
            action: #selector(toggleRateSync(_:)),
            keyEquivalent: ""
        )
        item.target = self
        item.isEnabled = true
        item.state = settings.syncsOutputSampleRate ? .on : .off
        item.toolTip = String(
            localized: "Sets the output to the song's rate when a track starts. Apple Music only.",
            comment: "Menu bar extra tooltip: explains automatic sample rate sync")
        return item
    }

    private func formatSubmenu(
        for deviceID: AudioDeviceID, formats: OutputFormat.DeviceFormats
    ) -> NSMenu {
        let submenu = NSMenu()
        submenu.autoenablesItems = false

        submenu.addItem(rateSyncItem())
        if formats.hasChoice {
            submenu.addItem(.separator())
        } else {
            return submenu
        }

        for group in formats.groups {
            let options: [OutputFormat]
            if group.bitDepths.isEmpty {
                options = [OutputFormat(sampleRate: group.sampleRate, bitDepth: nil)]
            } else {
                options = group.bitDepths.map {
                    OutputFormat(sampleRate: group.sampleRate, bitDepth: $0)
                }
            }

            for format in options {
                let isCurrent: Bool
                if format.bitDepth != nil {
                    isCurrent = formats.current == format
                } else {
                    isCurrent = formats.current?.sampleRate == format.sampleRate
                }

                let item = NSMenuItem(
                    title: format.label,
                    action: #selector(selectOutputFormat(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.isEnabled = true
                item.representedObject = FormatSelection(
                    deviceID: deviceID, format: format, isCurrent: isCurrent)
                if isCurrent {
                    item.state = .on
                }
                submenu.addItem(item)
            }
        }

        return submenu
    }

    /// Standard submenu listing all available output devices, with their SF
    /// Symbols and a checkmark on the active one.
    private func outputSubmenu() -> NSMenu {
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        for device in outputs.devices {
            let item = NSMenuItem(
                title: device.name,
                action: #selector(selectOutputDevice(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = device.id
            Self.applyIcon(
                NSImage(systemSymbolName: device.symbolName, accessibilityDescription: nil),
                to: item
            )
            item.state = device.id == outputs.defaultDeviceID ? .on : .off
            submenu.addItem(item)
        }
        return submenu
    }

    /// Attaches a leading icon to a standard menu item and opts in to
    /// displaying it on macOS 27+, where AppKit hides menu item images by
    /// default unless `preferredImageVisibility` is `.visible`.
    private static func applyIcon(_ image: NSImage?, to item: NSMenuItem) {
        item.image = image
        // Set dynamically so the project still compiles with the macOS 26 SDK
        // while opting into `.visible` (rawValue 1) when running on macOS 27+.
        if #available(macOS 27, *),
            item.responds(to: NSSelectorFromString("setPreferredImageVisibility:"))
        {
            item.setValue(1, forKey: "preferredImageVisibility")
        }
    }

    /// A preset's own response curve drawn as a standard menu-sized template
    /// icon (no circular background), so AppKit tints it to match Light/Dark
    /// mode, hover highlight, and disabled states automatically.
    ///
    /// The magnitudes are computed here, outside the drawing handler, so the
    /// handler captures numbers rather than the filter chain and the engine.
    private func presetIcon(for filters: [EQFilter]) -> NSImage {
        let sampleRate = audioEngine.sampleRate
        let biquads = filters.map { Biquad(filter: $0, sampleRate: sampleRate) }

        // A couple of dozen points across the span the ear does its listening
        // in — enough for the shape, cheap enough to redraw for every preset
        // each time the menu opens.
        let steps = 24
        let low = log(32.0)
        let span = log(16_000.0) - low
        let curve: [Double] = (0..<steps).map { step in
            let frequency = exp(low + span * Double(step) / Double(steps - 1))
            return biquads.reduce(0.0) {
                $0 + $1.magnitudeDB(at: frequency, sampleRate: sampleRate)
            }
        }

        let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
            // The full slider range fills the box, so a preset that uses all of
            // it reaches the edges and a flat one is a line through the middle.
            let box = rect.insetBy(dx: 1, dy: 3)
            let limit = BuiltInProfiles.gainRange.upperBound
            let path = NSBezierPath()
            for (step, dB) in curve.enumerated() {
                let x = box.minX + box.width * CGFloat(step) / CGFloat(steps - 1)
                let y = box.midY + box.height / 2 * CGFloat(dB.clamped(to: -limit...limit) / limit)
                if step == 0 {
                    path.move(to: NSPoint(x: x, y: y))
                } else {
                    path.line(to: NSPoint(x: x, y: y))
                }
            }
            path.lineWidth = 1.5
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            NSColor.black.setStroke()
            path.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }

    // MARK: - Actions

    @objc private func selectOutputDevice(_ sender: NSMenuItem) {
        guard let deviceID = sender.representedObject as? AudioDeviceID else { return }
        // Through the list, so the menu and the window's picker take the same
        // route to a device change — including the optimistic update that keeps
        // the selection from flicking back.
        outputs.select(deviceID)
    }

    @objc private func selectPreset(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        profileManager.setActiveProfile(name: name)
    }

    private func applyTone(axis: QuickEQBodyView.Axis, value: Double) {
        switch axis {
        case .bass: profileManager.setTone(bass: value)
        case .mid: profileManager.setTone(mid: value)
        case .treble: profileManager.setTone(treble: value)
        }
        quickEQBody?.refreshGraph(filters: profileManager.currentFilters)
        refreshPresetRow()
    }

    /// Brings the preset row up to date without rebuilding the menu.
    ///
    /// The tone sliders edit the chain from inside the open menu, so the row
    /// above them goes stale the moment they are touched: its title and curve
    /// icon both follow the sliders.
    private func refreshPresetRow() {
        guard let item = presetMenuItem else { return }
        item.title = activePresetTitle
        Self.applyIcon(presetIcon(for: profileManager.currentFilters), to: item)
    }

    /// See `MenuPresentation` for why this is not called directly.
    @objc private func openWindow(_ sender: NSMenuItem) {
        MenuPresentation.afterMenuCloses { [weak self] in self?.openMainWindow() }
    }

    @objc private func selectOutputFormat(_ sender: NSMenuItem) {
        guard let selection = sender.representedObject as? FormatSelection, !selection.isCurrent
        else { return }
        if AudioDevices.setOutputFormat(selection.format, on: selection.deviceID) {
            optimisticFormat = selection.format
            refreshStatusItemIcon()
        }
    }

    @objc private func toggleRateSync(_ sender: NSMenuItem) {
        settings.syncsOutputSampleRate.toggle()
        refreshStatusItemIcon()
    }

    @objc private func openSettingsItem(_ sender: NSMenuItem) {
        MenuPresentation.afterMenuCloses { [weak self] in self?.settingsOpener.open() }
    }

    @objc private func quit(_ sender: NSMenuItem) {
        NSApp.terminate(nil)
    }
}
