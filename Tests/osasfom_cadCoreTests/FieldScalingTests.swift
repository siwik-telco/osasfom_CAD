import XCTest
@testable import osasfom_cadCore

/// The scaling maths every surface-field display, legend and readout goes
/// through. Pinned here because the mistakes it can make are all silent: a
/// factor of √2 between peak and RMS, a factor of 10 between a field and a
/// power dB, or an absolute-looking V/m that was never referred to a power.
final class FieldScalingTests: XCTestCase {

    private func mapping(
        _ scaling: FieldScaling,
        peak: Double,
        acceptedPowerWatts: Double? = nil
    ) -> FieldMapping {
        scaling.mapping(peakMagnitude: peak, acceptedPowerWatts: acceptedPowerWatts, unitLabel: "V/m")
    }

    // MARK: - dB

    func testDecibelsUseTheFieldConventionNotThePowerOne() {
        let map = mapping(
            FieldScaling(scale: .decibel, normalizesToPeak: false),
            peak: 100
        )
        // A field quantity: ten times the field is 20 dB, not 10.
        XCTAssertEqual(map.displayValue(magnitude: 10), 20, accuracy: 1e-9)
        XCTAssertEqual(map.displayValue(magnitude: 1), 0, accuracy: 1e-9)
        XCTAssertEqual(map.displayValue(magnitude: 0.1), -20, accuracy: 1e-9)
    }

    func testNormalizedDecibelsPutZeroAtThePeak() {
        let map = mapping(FieldScaling(scale: .decibel, normalizesToPeak: true), peak: 37.5)
        XCTAssertEqual(map.displayValue(magnitude: 37.5), 0, accuracy: 1e-9)
        XCTAssertEqual(map.displayValue(magnitude: 3.75), -20, accuracy: 1e-9)
    }

    /// Tangential E on a perfect conductor is exactly zero, so this is an
    /// ordinary value in real data rather than an edge case — and log(0) must
    /// not escape into the colour map as a NaN.
    func testZeroMagnitudeLandsAtTheBottomOfTheWindowRatherThanNaN() {
        let map = mapping(FieldScaling(scale: .decibel), peak: 10)
        XCTAssertEqual(map.displayValue(magnitude: 0), -.infinity)
        let level = map.level(magnitude: 0)
        XCTAssertFalse(level.isNaN)
        XCTAssertEqual(level, 0)
    }

    // MARK: - Amplitude convention

    func testRMSIsTheAmplitudeOverRootTwo() {
        let peakMap = mapping(FieldScaling(scale: .linear, amplitude: .peak, normalizesToPeak: false), peak: 1)
        let rmsMap = mapping(FieldScaling(scale: .linear, amplitude: .rms, normalizesToPeak: false), peak: 1)
        XCTAssertEqual(peakMap.displayValue(magnitude: 100), 100, accuracy: 1e-9)
        XCTAssertEqual(rmsMap.displayValue(magnitude: 100), 100 / 2.0.squareRoot(), accuracy: 1e-9)
    }

    /// Normalizing divides by a peak that carries the same convention, so the
    /// shape of the map must not depend on which one is chosen.
    func testAmplitudeConventionCancelsOutOfANormalizedMap() {
        let peakMap = mapping(FieldScaling(scale: .decibel, amplitude: .peak), peak: 8)
        let rmsMap = mapping(FieldScaling(scale: .decibel, amplitude: .rms), peak: 8)
        XCTAssertEqual(peakMap.displayValue(magnitude: 2), rmsMap.displayValue(magnitude: 2), accuracy: 1e-9)
    }

    // MARK: - Power scaling

    func testFieldsScaleAsTheSquareRootOfPower() {
        let scaling = FieldScaling(
            scale: .linear,
            powerScaling: .acceptedPower(watts: 4),
            normalizesToPeak: false
        )
        // Recorded at 1 W, restated at 4 W: twice the field.
        let map = mapping(scaling, peak: 50, acceptedPowerWatts: 1)
        XCTAssertEqual(map.displayValue(magnitude: 50), 100, accuracy: 1e-9)
        XCTAssertTrue(map.isPowerScaled)
        XCTAssertFalse(map.wasPowerScalingDropped)
    }

    func testPowerScalingIsDroppedAndReportedWhenTheRunHasNoPortPower() {
        let scaling = FieldScaling(
            scale: .linear,
            powerScaling: .acceptedPower(watts: 10),
            normalizesToPeak: false
        )
        let map = mapping(scaling, peak: 50, acceptedPowerWatts: nil)
        // Arbitrary units, unchanged — not silently relabelled as V/m.
        XCTAssertEqual(map.displayValue(magnitude: 50), 50, accuracy: 1e-9)
        XCTAssertFalse(map.isPowerScaled)
        XCTAssertTrue(map.wasPowerScalingDropped)
    }

    func testMultiplierAppliesOnTopOfEverythingElse() {
        let scaling = FieldScaling(
            scale: .linear,
            amplitude: .rms,
            powerScaling: .acceptedPower(watts: 4),
            normalizesToPeak: false,
            multiplier: 3
        )
        let factor = try? XCTUnwrap(scaling.magnitudeFactor(acceptedPowerWatts: 1))
        XCTAssertEqual(factor ?? 0, (1 / 2.0.squareRoot()) * 2 * 3, accuracy: 1e-12)
    }

    // MARK: - Windows and levels

    func testAutomaticWindowSpansTheDynamicRangeBelowThePeak() {
        let map = mapping(
            FieldScaling(scale: .decibel, normalizesToPeak: true, range: .automatic(dynamicRangeDb: 30)),
            peak: 5
        )
        XCTAssertEqual(map.window.maximum, 0, accuracy: 1e-9)
        XCTAssertEqual(map.window.minimum, -30, accuracy: 1e-9)
        XCTAssertEqual(map.level(magnitude: 5), 1, accuracy: 1e-9)
        // Half way down the window in dB is half way up the colour ramp.
        XCTAssertEqual(map.level(magnitude: 5 * pow(10, -15.0 / 20)), 0.5, accuracy: 1e-9)
    }

    /// A linear map runs from zero to the peak. Carrying the dB window over
    /// would put the bottom decade of a 40 dB range in the bottom one percent
    /// of the bar, where nothing can be read.
    func testLinearAutomaticWindowRunsFromZeroToThePeak() {
        let peak = 12.0
        let map = mapping(
            FieldScaling(scale: .linear, normalizesToPeak: false, range: .automatic(dynamicRangeDb: 40)),
            peak: peak
        )
        XCTAssertEqual(map.window.maximum, peak, accuracy: 1e-9)
        XCTAssertEqual(map.window.minimum, 0, accuracy: 1e-9)
        XCTAssertEqual(map.level(magnitude: peak / 2), 0.5, accuracy: 1e-9)
    }

    /// The point of a manual range: two maps drawn on the same limits can be
    /// compared by colour, so a hotter one has to saturate rather than
    /// quietly rescale itself.
    func testManualRangeClampsInsteadOfRescaling() {
        let map = mapping(
            FieldScaling(scale: .linear, normalizesToPeak: false, range: .manual(minimum: 0, maximum: 100)),
            peak: 400
        )
        XCTAssertEqual(map.level(magnitude: 400), 1, accuracy: 1e-9)
        XCTAssertEqual(map.level(magnitude: 100), 1, accuracy: 1e-9)
        XCTAssertEqual(map.level(magnitude: 50), 0.5, accuracy: 1e-9)
        XCTAssertEqual(map.level(magnitude: -10), 0, accuracy: 1e-9)
    }

    func testCollapsedManualRangeIsWidenedRatherThanDividingByZero() {
        let map = mapping(
            FieldScaling(scale: .linear, normalizesToPeak: false, range: .manual(minimum: 5, maximum: 5)),
            peak: 10
        )
        XCTAssertGreaterThan(map.window.maximum, map.window.minimum)
        XCTAssertFalse(map.level(magnitude: 7).isNaN)
    }

    func testAnEmptyMapDoesNotProduceAnUnusableMapping() {
        let map = mapping(FieldScaling(), peak: 0)
        XCTAssertFalse(map.level(magnitude: 0).isNaN)
        XCTAssertGreaterThan(map.window.maximum, map.window.minimum)
    }
}
