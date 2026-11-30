import Foundation
import Testing

/// Whether the device is written, and to what.
///
/// What is being guarded is the hardware: a write reconfigures whatever else holds
/// the device, so each rule either prevents a pointless one or prevents one the
/// device cannot honour.
struct RateSyncPolicyTests {

    private let studioDisplay: [ClosedRange<Int>] = [
        44100...44100, 48000...48000, 88200...88200, 96000...96000,
    ]

    private let bit16 = OutputFormat.BitDepth(bits: 16, isFloat: false)
    private let bit24 = OutputFormat.BitDepth(bits: 24, isFloat: false)
    private let bit32 = OutputFormat.BitDepth(bits: 32, isFloat: false)

    private func device(
        rate: Int? = 48000,
        bitDepth: OutputFormat.BitDepth? = nil,
        supported: [ClosedRange<Int>]? = nil,
        bitDepthsByRate: [Int: [OutputFormat.BitDepth]] = [:],
        isAggregate: Bool = false
    ) -> RateSyncPolicy.DeviceState {
        RateSyncPolicy.DeviceState(
            rate: rate,
            bitDepth: bitDepth,
            supportedRates: supported ?? studioDisplay,
            supportedBitDepthsByRate: bitDepthsByRate,
            isAggregate: isAggregate)
    }

    @Test func anAggregateOutputIsNeverRetuned() {
        let decision = RateSyncPolicy.decide(
            sourceRate: 44100, device: device(isAggregate: true))
        #expect(decision == .nothing(.aggregateOutput))
    }

    @Test func aDeviceWithNoKnownRatesIsLeftAlone() {
        let state = RateSyncPolicy.DeviceState(
            rate: 48000, supportedRates: [], isAggregate: false)
        #expect(
            RateSyncPolicy.decide(sourceRate: 44100, device: state) == .nothing(.noSupportedRates))
    }

    @Test func aDifferentRateIsWritten() {
        #expect(
            RateSyncPolicy.decide(sourceRate: 44100, device: device(rate: 48000))
                == .write(rate: 44100, bitDepth: nil))
    }

    /// 176400 is above everything the device offers, so it takes the highest.
    @Test func aRateTheDeviceLacksSnapsUpward() {
        #expect(
            RateSyncPolicy.decide(sourceRate: 176400, device: device(rate: 44100))
                == .write(rate: 96000, bitDepth: nil))
    }

    /// A device that already runs faster than the material is left alone when it
    /// is the cheapest rate that still covers it — no write, no reconfiguration.
    @Test func aDeviceAlreadyAtTheRightRateIsNotRewritten() {
        #expect(
            RateSyncPolicy.decide(sourceRate: 45000, device: device(rate: 48000))
                == .nothing(.alreadyMatches))
    }

    /// The case the rule exists for: a Bluetooth device offering 16 kHz and
    /// 44.1 kHz, playing 22.05 kHz material. Down to 16 would lose half the band.
    @Test func bluetoothGoesUpForMaterialAboveItsLowestRate() {
        let headphones: [ClosedRange<Int>] = [16000...16000, 44100...44100]
        #expect(
            RateSyncPolicy.decide(
                sourceRate: 22050, device: device(rate: 16000, supported: headphones))
                == .write(rate: 44100, bitDepth: nil))
    }

    @Test func anUnknownDeviceRateIsWritten() {
        #expect(
            RateSyncPolicy.decide(sourceRate: 44100, device: device(rate: nil))
                == .write(rate: 44100, bitDepth: nil))
    }

    @Test func aMatchingRateIsNotRewritten() {
        #expect(
            RateSyncPolicy.decide(sourceRate: 48000, device: device(rate: 48000))
                == .nothing(.alreadyMatches))
    }

    // MARK: - Upgrade-only bit depth

    @Test func upgradesBitDepthWhenSourceExceedsDeviceBitDepth() {
        let state = device(
            rate: 44100,
            bitDepth: bit16,
            bitDepthsByRate: [44100: [bit16, bit24, bit32]]
        )

        #expect(
            RateSyncPolicy.decide(sourceRate: 44100, sourceBitDepth: 24, device: state)
                == .write(rate: 44100, bitDepth: bit24))
    }

    @Test func neverDowngradesBitDepthForLowerOrZeroSource() {
        let state = device(
            rate: 48000,
            bitDepth: bit24,
            bitDepthsByRate: [44100: [bit16, bit24], 48000: [bit16, bit24]]
        )

        // Same rate, lower bit depth -> no write.
        #expect(
            RateSyncPolicy.decide(sourceRate: 48000, sourceBitDepth: 16, device: state)
                == .nothing(.alreadyMatches))

        // Same rate, 0-bit lossy AAC -> no write.
        #expect(
            RateSyncPolicy.decide(sourceRate: 48000, sourceBitDepth: 0, device: state)
                == .nothing(.alreadyMatches))

        // Different rate, lower bit depth -> switch rate only, keep 24-bit.
        #expect(
            RateSyncPolicy.decide(sourceRate: 44100, sourceBitDepth: 16, device: state)
                == .write(rate: 44100, bitDepth: nil))
    }

    @Test func doesNotWriteWhenDeviceIsAlreadyAtMaxSupportedBitDepth() {
        let state = device(
            rate: 44100,
            bitDepth: bit16,
            bitDepthsByRate: [44100: [bit16]]
        )

        #expect(
            RateSyncPolicy.decide(sourceRate: 44100, sourceBitDepth: 24, device: state)
                == .nothing(.alreadyMatches))
    }
}
