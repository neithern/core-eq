import Foundation

/// The rule that decides whether the output device may be reconfigured, and to
/// what.
///
/// Pure, so it can be exercised without a device or a player. Both sample rate and
/// bit depth follow a never-downgrade policy: sample rate uses
/// `OutputSampleRate.atOrAbove`, and bit depth only ever upgrades above the device's
/// current precision (a missing or `0` source bit depth never changes the device's
/// bit depth).
enum RateSyncPolicy {
    /// The device as it is now.
    struct DeviceState: Equatable, Sendable {
        let rate: Int?
        let bitDepth: OutputFormat.BitDepth?
        let supportedRates: [ClosedRange<Int>]
        let supportedBitDepthsByRate: [Int: [OutputFormat.BitDepth]]
        let isAggregate: Bool

        init(
            rate: Int?,
            bitDepth: OutputFormat.BitDepth? = nil,
            supportedRates: [ClosedRange<Int>],
            supportedBitDepthsByRate: [Int: [OutputFormat.BitDepth]] = [:],
            isAggregate: Bool
        ) {
            self.rate = rate
            self.bitDepth = bitDepth
            self.supportedRates = supportedRates
            self.supportedBitDepthsByRate = supportedBitDepthsByRate
            self.isAggregate = isAggregate
        }
    }

    enum Decision: Equatable {
        /// Reconfigure the output device to `rate`, and when `bitDepth` is non-nil,
        /// also upgrade its physical bit depth.
        case write(rate: Int, bitDepth: OutputFormat.BitDepth?)
        case nothing(Reason)
    }

    enum Reason: Equatable {
        case aggregateOutput
        case noSupportedRates
        case alreadyMatches
    }

    static func decide(
        sourceRate: Int,
        sourceBitDepth: Int? = nil,
        device: DeviceState
    ) -> Decision {
        guard !device.isAggregate else { return .nothing(.aggregateOutput) }

        guard let targetRate = OutputSampleRate.atOrAbove(sourceRate, among: device.supportedRates)
        else { return .nothing(.noSupportedRates) }

        let targetBitDepth = upgradedBitDepth(
            sourceBitDepth: sourceBitDepth,
            targetRate: targetRate,
            device: device
        )

        let rateChanged = device.rate != targetRate
        if !rateChanged && targetBitDepth == nil {
            return .nothing(.alreadyMatches)
        }

        return .write(rate: targetRate, bitDepth: targetBitDepth)
    }

    /// Returns a higher bit depth when `sourceBitDepth` exceeds the device's current
    /// precision and the device offers a strictly higher bit depth at `targetRate`.
    /// Never downgrades; `nil` or `<= 0` source bit depths return `nil`.
    private static func upgradedBitDepth(
        sourceBitDepth: Int?,
        targetRate: Int,
        device: DeviceState
    ) -> OutputFormat.BitDepth? {
        guard let sourceBits = sourceBitDepth, sourceBits > 0 else { return nil }

        let currentBits = device.bitDepth?.bits ?? 0
        guard sourceBits > currentBits else { return nil }

        let candidates = (device.supportedBitDepthsByRate[targetRate] ?? []).sorted()
        guard !candidates.isEmpty else { return nil }

        let chosen = candidates.first(where: { $0.bits >= sourceBits }) ?? candidates.last
        guard let chosen, chosen.bits > currentBits else { return nil }
        return chosen
    }
}
