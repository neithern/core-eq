import CoreAudio
import Foundation
import os

/// Reading and applying an output device's sample rate and physical bit depth.
///
/// Mirrors `setDefaultOutputDevice(_:)` in spirit: CoreEQ only configures the
/// underlying hardware device, and `AudioEngine`'s rate listener rebuilds the
/// tap/aggregate path around the new rate automatically.
extension AudioDevices {
    private static let formatLogger = Logger(
        subsystem: "com.andreypudov.coreeq", category: "AudioDevices")

    /// Active format and all supported (sample rate, bit depth) options for an
    /// output device.
    static func outputFormats(of deviceID: AudioDeviceID) -> OutputFormat.DeviceFormats {
        let currentRate = nominalSampleRate(of: deviceID)
        let nominalRates = availableNominalSampleRates(of: deviceID)

        let primaryStream = primaryOutputStream(of: deviceID)
        let currentStreamFormat = primaryStream.flatMap { currentFormat(of: $0) }

        let resolvedRate =
            currentRate
            ?? currentStreamFormat.flatMap {
                $0.mSampleRate > 0 ? Int($0.mSampleRate.rounded()) : nil
            }
        let currentBitDepth = currentStreamFormat.flatMap(bitDepth(of:))

        let current: OutputFormat? = resolvedRate.map {
            OutputFormat(sampleRate: $0, bitDepth: currentBitDepth)
        }

        let rangedDescriptions = primaryStream.map(availablePhysicalFormats(of:)) ?? []
        let descriptors = rangedDescriptions.compactMap(makeDescriptor(from:))
        let preferredChannels = currentStreamFormat.flatMap {
            $0.mChannelsPerFrame > 0 ? Int($0.mChannelsPerFrame) : nil
        }

        let groups = OutputFormat.rateGroups(
            from: descriptors,
            nominalRates: nominalRates,
            preferredChannels: preferredChannels,
            currentRate: resolvedRate
        )

        return OutputFormat.DeviceFormats(current: current, groups: groups)
    }

    /// Applies the requested sample rate and bit depth to an output device.
    ///
    /// Returns `true` if Core Audio accepted the configuration change.
    @discardableResult
    static func setOutputFormat(_ format: OutputFormat, on deviceID: AudioDeviceID) -> Bool {
        let currentRate = nominalSampleRate(of: deviceID)
        let rateChanged = currentRate != format.sampleRate
        let streams = outputStreams(of: deviceID)

        guard let targetBitDepth = format.bitDepth, !streams.isEmpty else {
            return setNominalSampleRate(format.sampleRate, on: deviceID)
        }

        var appliedPhysical = false
        for stream in streams {
            let currentStream = currentFormat(of: stream)
            let preferredChannels = currentStream.flatMap {
                $0.mChannelsPerFrame > 0 ? Int($0.mChannelsPerFrame) : nil
            }
            guard
                let targetASBD = matchingPhysicalFormat(
                    for: format.sampleRate,
                    bitDepth: targetBitDepth,
                    preferredChannels: preferredChannels,
                    currentFlags: currentStream?.mFormatFlags,
                    on: stream
                )
            else { continue }

            if setPhysicalFormat(targetASBD, on: stream) {
                appliedPhysical = true
            } else if rateChanged {
                // Some devices reject a physical-format write until the device's
                // nominal sample rate has been switched first.
                _ = setNominalSampleRate(format.sampleRate, on: deviceID)
                if setPhysicalFormat(targetASBD, on: stream) {
                    appliedPhysical = true
                }
            }
        }

        if !appliedPhysical && rateChanged {
            return setNominalSampleRate(format.sampleRate, on: deviceID)
        }

        return appliedPhysical
    }

    // MARK: - Core Audio helpers

    private static func globalAddress(
        _ selector: AudioObjectPropertySelector
    )
        -> AudioObjectPropertyAddress
    {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
    }

    static func nominalSampleRate(of deviceID: AudioDeviceID) -> Int? {
        var addr = globalAddress(kAudioDevicePropertyNominalSampleRate)
        var rate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &rate) == noErr,
            rate > 0
        else { return nil }
        return Int(rate.rounded())
    }

    @discardableResult
    static func setNominalSampleRate(_ rate: Int, on deviceID: AudioDeviceID) -> Bool {
        var addr = globalAddress(kAudioDevicePropertyNominalSampleRate)
        var value = Float64(rate)
        let status = AudioObjectSetPropertyData(
            deviceID, &addr, 0, nil, UInt32(MemoryLayout<Float64>.size), &value)
        if status != noErr {
            formatLogger.error(
                "Failed to set nominal sample rate \(rate) Hz on device \(deviceID): \(status)")
        }
        return status == noErr
    }

    static func availableNominalSampleRates(
        of deviceID: AudioDeviceID
    ) -> [ClosedRange<
        Int
    >] {
        var addr = globalAddress(kAudioDevicePropertyAvailableNominalSampleRates)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr, size > 0
        else { return [] }

        let count = Int(size) / MemoryLayout<AudioValueRange>.size
        var ranges = [AudioValueRange](repeating: AudioValueRange(), count: count)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &ranges) == noErr else {
            return []
        }

        return ranges.compactMap { range in
            let low = Int(range.mMinimum.rounded())
            let high = Int(range.mMaximum.rounded())
            guard low > 0, high >= low else { return nil }
            return low...high
        }
    }

    /// Primary output stream carrying physical formats for an output device.
    static func primaryOutputStream(of deviceID: AudioDeviceID) -> AudioStreamID? {
        let streams = outputStreams(of: deviceID)
        return streams.first { !availablePhysicalFormats(of: $0).isEmpty } ?? streams.first
    }

    private static func outputStreams(of deviceID: AudioDeviceID) -> [AudioStreamID] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr, size > 0
        else { return [] }

        let count = Int(size) / MemoryLayout<AudioStreamID>.size
        var streams = [AudioStreamID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &streams) == noErr else {
            return []
        }
        return streams
    }

    private static func currentFormat(of stream: AudioStreamID) -> AudioStreamBasicDescription? {
        if let physical = streamFormat(of: stream, selector: kAudioStreamPropertyPhysicalFormat),
            physical.mBitsPerChannel > 0
        {
            return physical
        }
        return streamFormat(of: stream, selector: kAudioStreamPropertyVirtualFormat)
    }

    private static func streamFormat(
        of stream: AudioStreamID, selector: AudioObjectPropertySelector
    ) -> AudioStreamBasicDescription? {
        var addr = globalAddress(selector)
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioObjectGetPropertyData(stream, &addr, 0, nil, &size, &format) == noErr else {
            return nil
        }
        return format
    }

    private static func availablePhysicalFormats(
        of stream: AudioStreamID
    )
        -> [AudioStreamRangedDescription]
    {
        var addr = globalAddress(kAudioStreamPropertyAvailablePhysicalFormats)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(stream, &addr, 0, nil, &size) == noErr, size > 0
        else { return [] }

        let count = Int(size) / MemoryLayout<AudioStreamRangedDescription>.size
        var descriptions = [AudioStreamRangedDescription](
            repeating: AudioStreamRangedDescription(), count: count)
        guard AudioObjectGetPropertyData(stream, &addr, 0, nil, &size, &descriptions) == noErr
        else { return [] }
        return descriptions
    }

    @discardableResult
    private static func setPhysicalFormat(
        _ format: AudioStreamBasicDescription, on stream: AudioStreamID
    ) -> Bool {
        var addr = globalAddress(kAudioStreamPropertyPhysicalFormat)
        var value = format
        let status = AudioObjectSetPropertyData(
            stream, &addr, 0, nil, UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &value)
        if status != noErr {
            formatLogger.error(
                "Failed to set physical format (\(Int(format.mSampleRate)) Hz, \(format.mBitsPerChannel)-bit) on stream \(stream): \(status)"
            )
        }
        return status == noErr
    }

    private static func bitDepth(of format: AudioStreamBasicDescription) -> OutputFormat.BitDepth? {
        guard format.mFormatID == kAudioFormatLinearPCM, format.mBitsPerChannel > 0 else {
            return nil
        }
        let isFloat = (format.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        return OutputFormat.BitDepth(bits: Int(format.mBitsPerChannel), isFloat: isFloat)
    }

    private static func makeDescriptor(
        from ranged: AudioStreamRangedDescription
    )
        -> OutputFormat.Descriptor?
    {
        guard let depth = bitDepth(of: ranged.mFormat) else { return nil }
        let minRate: Int
        let maxRate: Int
        if ranged.mSampleRateRange.mMinimum > 0, ranged.mSampleRateRange.mMaximum > 0 {
            minRate = Int(ranged.mSampleRateRange.mMinimum.rounded())
            maxRate = Int(ranged.mSampleRateRange.mMaximum.rounded())
        } else if ranged.mFormat.mSampleRate > 0 {
            let exact = Int(ranged.mFormat.mSampleRate.rounded())
            minRate = exact
            maxRate = exact
        } else {
            return nil
        }

        return OutputFormat.Descriptor(
            minRate: minRate,
            maxRate: maxRate,
            bitDepth: depth,
            channels: Int(ranged.mFormat.mChannelsPerFrame),
            isPCM: ranged.mFormat.mFormatID == kAudioFormatLinearPCM
        )
    }

    /// Finds the best matching physical `AudioStreamBasicDescription` on a
    /// stream for the requested sample rate and bit depth.
    private static func matchingPhysicalFormat(
        for sampleRate: Int,
        bitDepth targetDepth: OutputFormat.BitDepth,
        preferredChannels: Int?,
        currentFlags: AudioFormatFlags?,
        on stream: AudioStreamID
    ) -> AudioStreamBasicDescription? {
        let candidates = availablePhysicalFormats(of: stream).filter { ranged in
            guard let depth = bitDepth(of: ranged.mFormat), depth == targetDepth else {
                return false
            }
            if ranged.mSampleRateRange.mMinimum > 0, ranged.mSampleRateRange.mMaximum > 0 {
                let low = Int(ranged.mSampleRateRange.mMinimum.rounded())
                let high = Int(ranged.mSampleRateRange.mMaximum.rounded())
                return sampleRate >= low && sampleRate <= high
            }
            if ranged.mFormat.mSampleRate > 0 {
                return Int(ranged.mFormat.mSampleRate.rounded()) == sampleRate
            }
            return true
        }

        guard !candidates.isEmpty else { return nil }

        let channelMatched: [AudioStreamRangedDescription]
        if let preferredChannels {
            let exact = candidates.filter { Int($0.mFormat.mChannelsPerFrame) == preferredChannels }
            channelMatched = exact.isEmpty ? candidates : exact
        } else {
            channelMatched = candidates
        }

        // Prefer a format whose flags match the active stream (e.g. packed vs
        // aligned), then one with an exact mSampleRate.
        let chosen =
            channelMatched.first {
                currentFlags != nil && $0.mFormat.mFormatFlags == currentFlags
                    && Int($0.mFormat.mSampleRate.rounded()) == sampleRate
            }
            ?? channelMatched.first {
                currentFlags != nil && $0.mFormat.mFormatFlags == currentFlags
            }
            ?? channelMatched.first {
                Int($0.mFormat.mSampleRate.rounded()) == sampleRate
            }
            ?? channelMatched[0]

        var result = chosen.mFormat
        result.mSampleRate = Float64(sampleRate)
        return result
    }
}
