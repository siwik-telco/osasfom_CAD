import Foundation

// MARK: - Scale

/// Linear or logarithmic presentation of a field magnitude.
///
/// Both are needed and neither is a default that suits everything. A linear
/// map answers "how many volts per metre is it here", which is the question an
/// exposure limit is written in; a dB map compresses the two or three decades
/// between a feed gap and the far edge of a ground plane into something the
/// eye can read at once. A single map cannot do both.
public enum FieldScale: String, Codable, CaseIterable, Identifiable, Sendable {
    case linear
    case decibel

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .linear: return "Linear"
        case .decibel: return "dB"
        }
    }
}

// MARK: - Amplitude convention

/// Whether a magnitude is reported as the phasor's amplitude or its RMS value.
///
/// The DFT of a steady sinusoid yields the amplitude Ê. Exposure standards —
/// ICNIRP, IEEE C95.1 — and every field meter are written in RMS, which for a
/// sinusoid is Ê/√2. The factor is trivial and the confusion is not: a result
/// quoted in the wrong one is off by 3 dB, so the convention is carried
/// explicitly rather than assumed.
public enum FieldAmplitude: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Peak amplitude of the phasor, Ê.
    case peak
    /// Root-mean-square, Ê/√2 — the convention exposure limits are written in.
    case rms

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .peak: return "Peak"
        case .rms: return "RMS"
        }
    }

    /// What an amplitude is multiplied by to reach this convention.
    public var factor: Double {
        switch self {
        case .peak: return 1
        case .rms: return 1 / 2.0.squareRoot()
        }
    }
}

// MARK: - Power scaling

/// What excitation level the displayed fields are referred to.
///
/// An FDTD run is linear in its source, and the source amplitude is an
/// arbitrary number — a Gaussian pulse of unit amplitude means nothing in
/// volts. Fields taken straight from the grid are therefore in arbitrary
/// units, fine for reading a distribution and useless for reading a level.
///
/// Because the problem is linear, one multiplication fixes it: fields scale
/// as √P, so recording the power the port actually delivered lets any result
/// be restated at any drive level. That restatement is what turns a pretty
/// picture into an exposure figure, so it is a first-class setting rather
/// than something done afterwards on a calculator.
public enum FieldPowerScaling: Codable, Hashable, Sendable {
    /// Leave the fields as the run produced them — arbitrary units, shape
    /// only. Honest for looking at a distribution.
    case asSimulated
    /// Restate the fields for this much power accepted by the antenna, W.
    case acceptedPower(watts: Double)

    public var wattsValue: Double? {
        switch self {
        case .asSimulated: return nil
        case .acceptedPower(let watts): return watts
        }
    }

    /// The factor field magnitudes are multiplied by.
    ///
    /// `nil` for `acceptedPower` when the run recorded no usable port power:
    /// there is nothing to scale *from*, and inventing a factor of 1 would
    /// label arbitrary units as volts per metre. The caller is expected to
    /// fall back to `asSimulated` and say so.
    public func factor(acceptedPowerWatts: Double?) -> Double? {
        switch self {
        case .asSimulated:
            return 1
        case .acceptedPower(let target):
            guard target > 0, let recorded = acceptedPowerWatts, recorded > 0 else { return nil }
            return (target / recorded).squareRoot()
        }
    }
}

// MARK: - Range

/// The span of values the colour map covers.
public enum FieldRange: Codable, Hashable, Sendable {
    /// Top of the map at the peak of the data, bottom `dynamicRangeDb` below
    /// it. Always produces a readable map, whatever the absolute level.
    case automatic(dynamicRangeDb: Double)
    /// Fixed limits in display units — the only way two frequencies, two
    /// runs or two designs can be compared by colour, since an automatic
    /// range silently rescales itself to each one's own peak.
    case manual(minimum: Double, maximum: Double)

    public var dynamicRangeDbValue: Double? {
        switch self {
        case .automatic(let range): return range
        case .manual: return nil
        }
    }
}

// MARK: - Scaling

/// How a recorded field magnitude becomes a number on screen and a colour on
/// the model.
///
/// Deliberately a value type of pure functions: the same settings drive the
/// 3D surface, the legend beside it and the CSV export, and a legend that
/// disagrees with the surface it explains is worse than no legend at all.
public struct FieldScaling: Codable, Hashable, Sendable {
    public var scale: FieldScale
    public var amplitude: FieldAmplitude
    public var powerScaling: FieldPowerScaling
    /// Divide through by the map's own peak, so the top of the scale is 0 dB
    /// (or 1.0 linear) whatever the absolute level. Shape without level.
    public var normalizesToPeak: Bool
    public var range: FieldRange
    /// A free multiplier applied last, for anything the model does not know
    /// about — a feed network's loss, an array factor, a measured drive.
    public var multiplier: Double

    public init(
        scale: FieldScale = .decibel,
        amplitude: FieldAmplitude = .peak,
        powerScaling: FieldPowerScaling = .asSimulated,
        normalizesToPeak: Bool = true,
        range: FieldRange = .automatic(dynamicRangeDb: 40),
        multiplier: Double = 1
    ) {
        self.scale = scale
        self.amplitude = amplitude
        self.powerScaling = powerScaling
        self.normalizesToPeak = normalizesToPeak
        self.range = range
        self.multiplier = multiplier
    }

    /// Everything applied to a raw magnitude before it is looked at: the
    /// amplitude convention, the power restatement and the free multiplier.
    ///
    /// `nil` when `powerScaling` asked for a restatement the run cannot
    /// support — see `FieldPowerScaling.factor(acceptedPowerWatts:)`.
    public func magnitudeFactor(acceptedPowerWatts: Double?) -> Double? {
        guard let power = powerScaling.factor(acceptedPowerWatts: acceptedPowerWatts) else { return nil }
        guard multiplier.isFinite, multiplier > 0 else { return nil }
        return amplitude.factor * power * multiplier
    }

    /// Resolves the settings against one map's data into a concrete mapping.
    ///
    /// `peakMagnitude` is the largest raw magnitude in the map, in SI units
    /// as simulated. It decides the top of an automatic range and the
    /// reference a normalized map divides by, so it has to come from the same
    /// data the mapping will be applied to.
    ///
    /// Falls back to `asSimulated` — reporting it in `isPowerScaled` — rather
    /// than failing, so a run without port data still shows its field
    /// distribution instead of an empty viewport.
    public func mapping(
        peakMagnitude: Double,
        acceptedPowerWatts: Double?,
        unitLabel: String
    ) -> FieldMapping {
        let requested = magnitudeFactor(acceptedPowerWatts: acceptedPowerWatts)
        let factor = requested ?? (amplitude.factor * (multiplier.isFinite && multiplier > 0 ? multiplier : 1))
        let isPowerScaled = requested != nil && powerScaling.wattsValue != nil

        let peak = peakMagnitude.isFinite && peakMagnitude > 0 ? peakMagnitude * factor : 0
        let reference = normalizesToPeak ? peak : 1

        return FieldMapping(
            scale: scale,
            factor: factor,
            reference: reference > 0 ? reference : 1,
            peakDisplayValue: FieldMapping.display(
                magnitude: peak,
                scale: scale,
                reference: reference > 0 ? reference : 1
            ),
            range: range,
            unitLabel: normalizesToPeak && scale == .linear ? "" : unitLabel,
            isNormalized: normalizesToPeak,
            isPowerScaled: isPowerScaled,
            wasPowerScalingDropped: requested == nil && powerScaling.wattsValue != nil
        )
    }
}

// MARK: - Mapping

/// A `FieldScaling` resolved against one map's peak: the concrete conversion
/// from a raw magnitude to a display value, a colour level and a label.
public struct FieldMapping: Hashable, Sendable {
    public let scale: FieldScale
    /// Applied to every raw magnitude before anything else.
    public let factor: Double
    /// What a dB value is referred to, and what a normalized linear value is
    /// divided by. 1 for an absolute map.
    public let reference: Double
    /// The display value of the map's peak — the top of an automatic range.
    public let peakDisplayValue: Double
    public let range: FieldRange
    /// Unit of the display value, empty for a normalized linear map.
    public let unitLabel: String
    public let isNormalized: Bool
    /// True when the values are restated at a requested drive power, which is
    /// what makes them absolute rather than arbitrary.
    public let isPowerScaled: Bool
    /// True when a requested power restatement could not be applied because
    /// the run recorded no usable port power. The values are then in
    /// arbitrary units and must not be quoted as field strengths.
    public let wasPowerScalingDropped: Bool

    // MARK: Conversion

    /// The number shown for a raw magnitude: V/m (or A/m) on a linear scale,
    /// dB relative to `reference` on a logarithmic one.
    public func displayValue(magnitude: Double) -> Double {
        Self.display(magnitude: magnitude * factor, scale: scale, reference: reference)
    }

    static func display(magnitude: Double, scale: FieldScale, reference: Double) -> Double {
        switch scale {
        case .linear:
            return reference > 0 ? magnitude / reference : magnitude
        case .decibel:
            // A field quantity, so 20·log₁₀ — not the 10·log₁₀ a power
            // quantity takes. Zero is a real value here (tangential E on a
            // perfect conductor is exactly zero), and its logarithm is not,
            // so it is floored to the bottom of the window rather than
            // allowed to become −∞ and poison the colour map.
            guard magnitude > 0, reference > 0 else { return -Double.infinity }
            return 20 * log10(magnitude / reference)
        }
    }

    /// The window the colour ramp spans, in display units.
    public var window: (minimum: Double, maximum: Double) {
        switch range {
        case .manual(let minimum, let maximum):
            // An inverted or collapsed window would divide by zero in
            // `level`; widening it is better than drawing a uniform surface.
            guard maximum > minimum else { return (minimum, minimum + 1) }
            return (minimum, maximum)
        case .automatic(let dynamicRangeDb):
            let span = max(dynamicRangeDb, 1)
            let top = peakDisplayValue.isFinite ? peakDisplayValue : 0
            switch scale {
            case .decibel:
                return (top - span, top)
            case .linear:
                // Zero to the peak. A dynamic range is a logarithmic idea —
                // the bottom decade of a 40 dB window is one percent of the
                // scale and invisible on a linear bar — so a linear map is
                // given the span a linear map is read with instead, and the
                // dynamic-range control is hidden while it is showing.
                return (0, max(top, .leastNormalMagnitude))
            }
        }
    }

    /// 0 at the bottom of the window, 1 at the top — what the colour ramp
    /// reads. Values outside are clamped, which is what makes a manual range
    /// usable for comparison: a hotter map saturates rather than rescaling.
    public func level(magnitude: Double) -> Double {
        let value = displayValue(magnitude: magnitude)
        let window = self.window
        let span = window.maximum - window.minimum
        // A magnitude of zero takes a dB value of −∞, which is the bottom of
        // any window; anything else non-finite is a defect upstream and the
        // bottom is the safest place to put it.
        guard span > 0, value.isFinite else { return 0 }
        return min(max((value - window.minimum) / span, 0), 1)
    }

    /// A display value formatted for a legend tick or a readout.
    public func format(_ value: Double) -> String {
        guard value.isFinite else { return "—" }
        switch scale {
        case .decibel:
            return String(format: "%.1f", value)
        case .linear:
            let magnitude = abs(value)
            if magnitude != 0, magnitude < 1e-2 || magnitude >= 1e4 {
                return String(format: "%.2e", value)
            }
            return String(format: magnitude < 10 ? "%.3f" : "%.1f", value)
        }
    }

    /// What the numbers on the legend mean, e.g. "dB (rel. peak)" or "V/m".
    public var axisLabel: String {
        switch scale {
        case .decibel:
            return isNormalized ? "dB (rel. peak)" : "dB\(unitLabel.isEmpty ? "" : " (rel. 1 \(unitLabel))")"
        case .linear:
            return isNormalized ? "rel. peak" : unitLabel
        }
    }
}
