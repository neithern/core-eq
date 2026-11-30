import Testing

@testable import CoreEQ

struct OutputFormatTests {
    @Test func formatsSampleRatesCleanly() {
        #expect(OutputFormat.formatSampleRate(44_100) == "44.1 kHz")
        #expect(OutputFormat.formatSampleRate(48_000) == "48 kHz")
        #expect(OutputFormat.formatSampleRate(88_200) == "88.2 kHz")
        #expect(OutputFormat.formatSampleRate(96_000) == "96 kHz")
        #expect(OutputFormat.formatSampleRate(176_400) == "176.4 kHz")
        #expect(OutputFormat.formatSampleRate(192_000) == "192 kHz")
        #expect(OutputFormat.formatSampleRate(500) == "500 Hz")
    }

    @Test func formatsCompactMenuBarLabels() {
        #expect(OutputFormat(sampleRate: 44_100, bitDepth: nil).compactRateLabel == "44.1k")
        #expect(OutputFormat(sampleRate: 48_000, bitDepth: nil).compactRateLabel == "48k")
        #expect(OutputFormat(sampleRate: 96_000, bitDepth: nil).compactRateLabel == "96k")
        #expect(OutputFormat(sampleRate: 192_000, bitDepth: nil).compactRateLabel == "192k")
        #expect(OutputFormat.BitDepth(bits: 24, isFloat: false).compactLabel == "24bit")
        #expect(OutputFormat.BitDepth(bits: 32, isFloat: true).compactLabel == "32bit F")
    }

    @Test func mapsSampleRateTiersToDialSymbols() {
        #expect(OutputFormat(sampleRate: 44_100, bitDepth: nil).symbolName == "dial.low")
        #expect(OutputFormat(sampleRate: 48_000, bitDepth: nil).symbolName == "dial.low")
        #expect(OutputFormat(sampleRate: 88_200, bitDepth: nil).symbolName == "dial.medium")
        #expect(OutputFormat(sampleRate: 96_000, bitDepth: nil).symbolName == "dial.medium")
        #expect(OutputFormat(sampleRate: 176_400, bitDepth: nil).symbolName == "dial.high")
        #expect(OutputFormat(sampleRate: 192_000, bitDepth: nil).symbolName == "dial.high")
    }

    @Test func sortsBitDepthsByWidthThenFloat() {
        let depths: [OutputFormat.BitDepth] = [
            .init(bits: 32, isFloat: true),
            .init(bits: 24, isFloat: false),
            .init(bits: 32, isFloat: false),
            .init(bits: 16, isFloat: false),
        ]
        #expect(
            depths.sorted() == [
                .init(bits: 16, isFloat: false),
                .init(bits: 24, isFloat: false),
                .init(bits: 32, isFloat: false),
                .init(bits: 32, isFloat: true),
            ]
        )
    }

    @Test func groupsSingleAndMultipleBitDepthsByRate() {
        let descriptors: [OutputFormat.Descriptor] = [
            .init(
                minRate: 96_000, maxRate: 96_000, bitDepth: .init(bits: 32, isFloat: true),
                channels: 2, isPCM: true),
            .init(
                minRate: 48_000, maxRate: 48_000, bitDepth: .init(bits: 24, isFloat: false),
                channels: 2, isPCM: true),
            .init(
                minRate: 48_000, maxRate: 48_000, bitDepth: .init(bits: 16, isFloat: false),
                channels: 2, isPCM: true),
            .init(
                minRate: 48_000, maxRate: 48_000, bitDepth: .init(bits: 32, isFloat: true),
                channels: 2, isPCM: true),
            .init(
                minRate: 44_100, maxRate: 44_100, bitDepth: .init(bits: 24, isFloat: false),
                channels: 2, isPCM: true),
            // Duplicate should be collapsed.
            .init(
                minRate: 48_000, maxRate: 48_000, bitDepth: .init(bits: 24, isFloat: false),
                channels: 2, isPCM: true),
        ]

        let groups = OutputFormat.rateGroups(
            from: descriptors,
            nominalRates: [44_100...44_100, 48_000...48_000, 96_000...96_000],
            preferredChannels: 2,
            currentRate: 48_000
        )

        #expect(groups.count == 3)
        #expect(groups[0].sampleRate == 44_100)
        #expect(!groups[0].hasMultipleBitDepths)
        #expect(
            groups[0].singleFormat
                == OutputFormat(sampleRate: 44_100, bitDepth: .init(bits: 24, isFloat: false)))

        #expect(groups[1].sampleRate == 48_000)
        #expect(groups[1].hasMultipleBitDepths)
        #expect(
            groups[1].bitDepths == [
                .init(bits: 16, isFloat: false),
                .init(bits: 24, isFloat: false),
                .init(bits: 32, isFloat: true),
            ]
        )

        #expect(groups[2].sampleRate == 96_000)
        #expect(!groups[2].hasMultipleBitDepths)
        #expect(
            groups[2].singleFormat
                == OutputFormat(sampleRate: 96_000, bitDepth: .init(bits: 32, isFloat: true)))
    }

    @Test func expandsContinuousRateRangesAgainstNominalRates() {
        let descriptors: [OutputFormat.Descriptor] = [
            .init(
                minRate: 44_100, maxRate: 96_000, bitDepth: .init(bits: 32, isFloat: true),
                channels: 2, isPCM: true)
        ]

        let groups = OutputFormat.rateGroups(
            from: descriptors,
            nominalRates: [44_100...44_100, 48_000...48_000, 96_000...96_000],
            preferredChannels: 2,
            currentRate: 48_000
        )

        #expect(groups.map(\.sampleRate) == [44_100, 48_000, 96_000])
        #expect(groups.allSatisfy { $0.bitDepths == [.init(bits: 32, isFloat: true)] })
    }

    @Test func prefersDescriptorsMatchingActiveChannelCount() {
        let descriptors: [OutputFormat.Descriptor] = [
            .init(
                minRate: 48_000, maxRate: 48_000, bitDepth: .init(bits: 24, isFloat: false),
                channels: 2, isPCM: true),
            .init(
                minRate: 48_000, maxRate: 48_000, bitDepth: .init(bits: 16, isFloat: false),
                channels: 8, isPCM: true),
            // Non-PCM descriptor should be ignored.
            .init(
                minRate: 48_000, maxRate: 48_000, bitDepth: .init(bits: 16, isFloat: false),
                channels: 2, isPCM: false),
        ]

        let groups = OutputFormat.rateGroups(
            from: descriptors,
            nominalRates: [48_000...48_000],
            preferredChannels: 2,
            currentRate: 48_000
        )

        #expect(groups.count == 1)
        #expect(groups[0].bitDepths == [.init(bits: 24, isFloat: false)])
    }

    @Test func fallsBackToNominalRatesWithoutPhysicalFormats() {
        let groups = OutputFormat.rateGroups(
            from: [],
            nominalRates: [44_100...44_100, 48_000...48_000],
            preferredChannels: nil,
            currentRate: 48_000
        )

        #expect(groups.map(\.sampleRate) == [44_100, 48_000])
        #expect(groups.allSatisfy { $0.bitDepths.isEmpty })
        #expect(groups[0].singleFormat == OutputFormat(sampleRate: 44_100, bitDepth: nil))
    }

    @Test func hasChoiceReflectsTotalSelectableFormats() {
        let single = OutputFormat.DeviceFormats(
            current: OutputFormat(sampleRate: 48_000, bitDepth: .init(bits: 32, isFloat: true)),
            groups: [
                .init(sampleRate: 48_000, bitDepths: [.init(bits: 32, isFloat: true)])
            ]
        )
        #expect(!single.hasChoice)

        let multiDepthSameRate = OutputFormat.DeviceFormats(
            current: OutputFormat(sampleRate: 48_000, bitDepth: .init(bits: 24, isFloat: false)),
            groups: [
                .init(
                    sampleRate: 48_000,
                    bitDepths: [.init(bits: 16, isFloat: false), .init(bits: 24, isFloat: false)])
            ]
        )
        #expect(multiDepthSameRate.hasChoice)

        let multiRateSingleDepth = OutputFormat.DeviceFormats(
            current: OutputFormat(sampleRate: 48_000, bitDepth: .init(bits: 24, isFloat: false)),
            groups: [
                .init(sampleRate: 44_100, bitDepths: [.init(bits: 24, isFloat: false)]),
                .init(sampleRate: 48_000, bitDepths: [.init(bits: 24, isFloat: false)]),
            ]
        )
        #expect(multiRateSingleDepth.hasChoice)
    }
}
