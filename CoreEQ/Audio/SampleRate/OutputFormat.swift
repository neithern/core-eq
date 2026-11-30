import Foundation

/// A device's output sample rate and physical bit depth, plus the pure grouping
/// and formatting rules used by the menu bar's Format chooser.
///
/// Kept free of Core Audio calls so the grouping, range expansion, channel
/// filtering, and display formatting can be tested without audio hardware.
struct OutputFormat: Hashable, Sendable {
    /// Physical sample precision of a linear PCM stream.
    struct BitDepth: Hashable, Comparable, Sendable {
        let bits: Int
        let isFloat: Bool

        static func < (lhs: BitDepth, rhs: BitDepth) -> Bool {
            if lhs.bits != rhs.bits {
                return lhs.bits < rhs.bits
            }
            // Integer formats precede floating-point formats of the same width.
            return !lhs.isFloat && rhs.isFloat
        }

        /// Localized short label, e.g. "24-bit" or "32-bit Float".
        var label: String {
            if isFloat {
                return String(
                    localized: "\(bits)-bit Float",
                    comment: "Audio stream bit depth, floating point, e.g. 32-bit Float")
            }
            return String(
                localized: "\(bits)-bit",
                comment: "Audio stream bit depth, integer, e.g. 24-bit")
        }

        /// Compact label for the two-line menu bar status icon, e.g. "24bit" or "32bit F".
        var compactLabel: String {
            isFloat ? "\(bits)bit F" : "\(bits)bit"
        }
    }

    /// One sample rate and every distinct bit depth the device offers at it.
    struct RateGroup: Equatable, Sendable {
        let sampleRate: Int
        let bitDepths: [BitDepth]

        /// True when the user needs a nested submenu to pick a bit depth.
        var hasMultipleBitDepths: Bool { bitDepths.count > 1 }

        /// Format chosen directly when this rate has zero or one bit depth.
        var singleFormat: OutputFormat {
            OutputFormat(sampleRate: sampleRate, bitDepth: bitDepths.first)
        }
    }

    /// Snapshot of a device's active format and all selectable combinations.
    struct DeviceFormats: Equatable, Sendable {
        let current: OutputFormat?
        let groups: [RateGroup]

        /// True when the device offers more than one selectable format.
        var hasChoice: Bool {
            groups.reduce(0) { $0 + max($1.bitDepths.count, 1) } > 1
        }
    }

    /// Core Audio physical stream description stripped down to plain values.
    struct Descriptor: Equatable, Sendable {
        let minRate: Int
        let maxRate: Int
        let bitDepth: BitDepth
        let channels: Int
        let isPCM: Bool
    }

    let sampleRate: Int
    let bitDepth: BitDepth?

    /// Standard audio sample rates used when expanding continuous ranges.
    static let standardSampleRates: [Int] = [
        8_000, 11_025, 16_000, 22_050, 32_000,
        44_100, 48_000, 88_200, 96_000,
        176_400, 192_000, 352_800, 384_000,
        705_600, 768_000,
    ]

    /// Formats a whole-hertz rate as kilohertz, dropping `.0` on whole numbers
    /// (e.g. `44100` → `"44.1 kHz"`, `48000` → `"48 kHz"`).
    static func formatSampleRate(_ rate: Int) -> String {
        guard rate >= 1_000 else { return "\(rate) Hz" }
        let kilohertz = Double(rate) / 1_000
        if kilohertz == kilohertz.rounded() {
            return "\(Int(kilohertz)) kHz"
        }
        return String(format: "%.1f kHz", kilohertz)
    }

    /// Combined label shown on the Format row and on single-depth submenu items.
    var label: String {
        let rateText = Self.formatSampleRate(sampleRate)
        guard let bitDepth else { return rateText }
        return "\(rateText) · \(bitDepth.label)"
    }

    /// Compact rate text for the top line of the menu bar status icon, e.g. "44.1k" or "96k".
    var compactRateLabel: String {
        guard sampleRate >= 1_000 else { return "\(sampleRate)" }
        let kilohertz = Double(sampleRate) / 1_000
        if kilohertz == kilohertz.rounded() {
            return "\(Int(kilohertz))k"
        }
        return String(format: "%.1fk", kilohertz)
    }

    /// SF Symbol representing the sample rate tier (`dial.low` for ≤ 48 kHz,
    /// `dial.medium` for ≤ 96 kHz, `dial.high` for > 96 kHz).
    var symbolName: String {
        switch sampleRate {
        case ...48_000: return "dial.low"
        case ...96_000: return "dial.medium"
        default: return "dial.high"
        }
    }

    /// Groups supported stream formats by ascending sample rate and bit depth.
    ///
    /// When `preferredChannels` matches at least one PCM descriptor, only
    /// descriptors with that channel count are used so switching rate or bit
    /// depth never unexpectedly changes the device's channel layout.
    static func rateGroups(
        from descriptors: [Descriptor],
        nominalRates: [ClosedRange<Int>],
        preferredChannels: Int? = nil,
        currentRate: Int? = nil
    ) -> [RateGroup] {
        let pcmDescriptors = descriptors.filter {
            $0.isPCM && $0.bitDepth.bits > 0 && $0.minRate > 0 && $0.maxRate >= $0.minRate
        }

        let activeDescriptors: [Descriptor]
        if let preferredChannels {
            let matching = pcmDescriptors.filter { $0.channels == preferredChannels }
            activeDescriptors = matching.isEmpty ? pcmDescriptors : matching
        } else {
            activeDescriptors = pcmDescriptors
        }

        let candidateRates = discreteCandidateRates(
            from: nominalRates, currentRate: currentRate)

        var depthsByRate: [Int: Set<BitDepth>] = [:]

        for descriptor in activeDescriptors {
            let rates: [Int]
            if descriptor.minRate == descriptor.maxRate {
                rates = [descriptor.minRate]
            } else {
                let range = descriptor.minRate...descriptor.maxRate
                let expanded = candidateRates.filter { range.contains($0) }
                if expanded.isEmpty {
                    rates = [descriptor.minRate, descriptor.maxRate]
                } else {
                    rates = expanded
                }
            }

            for rate in rates {
                depthsByRate[rate, default: []].insert(descriptor.bitDepth)
            }
        }

        // If the device reported nominal sample rates, prefer rates it actually
        // advertises as nominal — unless filtering would drop everything.
        if !nominalRates.isEmpty && !depthsByRate.isEmpty {
            let filtered = depthsByRate.filter { rate, _ in
                nominalRates.contains { $0.contains(rate) }
            }
            if !filtered.isEmpty {
                depthsByRate = filtered
            }
        }

        // Fallback for devices that advertise nominal rates without physical
        // stream formats.
        if depthsByRate.isEmpty {
            let fallbackRates = candidateRates.filter { rate in
                nominalRates.contains { $0.contains(rate) }
            }
            return fallbackRates.sorted().map { RateGroup(sampleRate: $0, bitDepths: []) }
        }

        return depthsByRate.keys.sorted().map { rate in
            RateGroup(
                sampleRate: rate,
                bitDepths: (depthsByRate[rate] ?? []).sorted()
            )
        }
    }

    private static func discreteCandidateRates(
        from nominalRates: [ClosedRange<Int>],
        currentRate: Int?
    ) -> [Int] {
        var rates: Set<Int> = []
        for range in nominalRates {
            if range.lowerBound == range.upperBound, range.lowerBound > 0 {
                rates.insert(range.lowerBound)
            } else {
                for standard in standardSampleRates where range.contains(standard) {
                    rates.insert(standard)
                }
            }
        }
        if rates.isEmpty {
            rates.formUnion(standardSampleRates)
        }
        if let currentRate, currentRate > 0 {
            rates.insert(currentRate)
        }
        return rates.sorted()
    }
}
