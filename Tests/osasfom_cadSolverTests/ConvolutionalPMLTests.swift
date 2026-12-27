import XCTest
import osasfom_cadCore
@testable import osasfom_cadSolver

/// The absorbing boundary on its own, driven straight through the engine.
///
/// Every reflection here is measured the direct way: the same source is run
/// once in the domain under test and once where nothing can come back in time,
/// and whatever differs at the probe is what the boundary returned.
final class ConvolutionalPMLTests: XCTestCase {

    private let everyFace = [Bool](repeating: true, count: 6)

    /// A uniform filling.
    private final class Filling: MaterialProvider {
        let epsilonR: Double
        init(epsilonR: Double) { self.epsilonR = epsilonR }
        var backgroundEpsR: Double { epsilonR }
        var backgroundMueR: Double { 1 }
        var backgroundKappa: Double { 0 }
        var backgroundSigma: Double { 0 }
        var backgroundDensity: Double { 0 }
        func material(direction ny: Int, coords: (Double, Double, Double), matType: Int) -> Double {
            matType == 0 ? epsilonR : (matType == 2 ? 1 : 0)
        }
    }

    private struct Tap {
        let component: Int
        let pos: (Int, Int, Int)
        var weight = 1.0
    }

    /// Adds a pulse to some edges and records the weighted sum of others.
    private final class Bench: EngineExtension {
        let priority = 100
        let extensionName = "bench"
        weak var engine: Engine?
        private(set) var samples: [Double] = []
        private let drive: [Tap], probe: [Tap]
        private let pulse: (UInt) -> Double

        init(drive: [Tap], probe: [Tap], pulse: @escaping (UInt) -> Double) {
            self.drive = drive
            self.probe = probe
            self.pulse = pulse
        }

        func doPreVoltageUpdates() {}
        func doPostVoltageUpdates() {}
        func doPreCurrentUpdates() {}
        func doPostCurrentUpdates() {}
        func apply2Current() {}
        func apply2Voltages() {
            guard let engine else { return }
            let level = pulse(engine.numTS)
            for tap in drive {
                let (x, y, z) = tap.pos
                engine.setVolt(tap.component, x, y, z, engine.getVolt(tap.component, x, y, z) + level * tap.weight)
            }
            samples.append(probe.reduce(0) {
                $0 + $1.weight * engine.getVolt($1.component, $1.pos.0, $1.pos.1, $1.pos.2)
            })
        }
    }

    private struct Recording {
        let samples: [Double]
        let dT: Double

        func amplitude(atHertz hertz: Double) -> Double {
            let time = samples.indices.map { Double($0) * dT }
            let value = PortSpectrum.dft(time: time, values: samples, atHertz: hertz)
            return (value.real * value.real + value.imag * value.imag).squareRoot()
        }

        /// What this run adds to `reference`, relative to it, in dB.
        func difference(from reference: Recording, atHertz hertz: Double) -> Double {
            let excess = Recording(samples: zip(samples, reference.samples).map { $0 - $1 }, dT: dT)
            return 20 * log10(excess.amplitude(atHertz: hertz) / reference.amplitude(atHertz: hertz))
        }
    }

    private func record(
        lines: [[Double]],
        absorbing: AbsorbingBoundarySettings?,
        magnetic: [Bool] = [Bool](repeating: false, count: 6),
        epsilonR: Double = 1,
        band: ClosedRange<Double>,
        drive: [Tap],
        probe: [Tap],
        steps: UInt
    ) -> Recording {
        let op = Operator()
        op.setupGrid(discLines: lines, gridDeltaUnit: 1)
        if epsilonR != 1 { op.materialProvider = Filling(epsilonR: epsilonR) }
        op.absorbingBoundary = absorbing
        op.calcECOperator()
        op.applyElectricBC(magnetic.map { !$0 })
        op.applyMagneticBC(magnetic)

        let excitation = Excitation(waveform: .gaussianPulse)
        let frequency = FrequencyRange(minimumHertz: band.lowerBound, maximumHertz: band.upperBound)
        let dT = op.dT
        let bench = Bench(drive: drive, probe: probe) { step in
            ExcitationWaveformSampler.value(
                excitation: excitation, frequency: frequency, timeSeconds: Double(step) * dT
            )
        }
        op.extensionFactories = [{ bench }]
        let engine = Engine.make(op: op)
        bench.engine = engine
        engine.iterateTS(steps)
        return Recording(samples: bench.samples, dT: dT)
    }

    // MARK: - Guided wave

    /// A TE₁₀ mode in WR-90 (scaled down when filled), sent into a layer on one
    /// end. `absorbs` false puts both ends out of reach instead.
    private func guide(absorbs: Bool, atUpperEnd: Bool, epsilonR: Double) -> Recording {
        let across = 23, cell = 22.86e-3 / 22 / epsilonR.squareRoot(), cells = 8
        let near = absorbs ? 20 + cells : 300, far = 300
        func axis(_ count: Int) -> [Double] { (0..<count).map { Double($0) * cell } }

        let source = atUpperEnd ? far : near
        func mode(onPlane plane: Int) -> [Tap] {
            (1..<(across - 1)).flatMap { i in
                (0..<3).map { j in
                    Tap(component: 1, pos: (i, j, plane), weight: sin(.pi * Double(i) / Double(across - 1)))
                }
            }
        }
        return record(
            lines: [axis(across), axis(4), axis(near + far + 1)],
            absorbing: absorbs
                ? AbsorbingBoundarySettings(
                    absorbingFaces: [false, false, false, false, !atUpperEnd, atUpperEnd], cellCount: cells
                )
                : nil,
            epsilonR: epsilonR,
            band: 8e9...12e9,
            drive: mode(onPlane: source),
            probe: mode(onPlane: atUpperEnd ? source + 5 : source - 5),
            steps: 1100
        )
    }

    /// The mode is two plane waves at 55° to the axis at 8 GHz and 33° at 12,
    /// so this is oblique incidence with an exact incident field. The lossy
    /// layer this replaced gave −9 to −13 dB on the upper face and, because it
    /// sampled E and H loss at the same place, something else on the lower.
    func testGuidedModeIsAbsorbedAlikeOnBothFaces() {
        let clear = guide(absorbs: false, atUpperEnd: true, epsilonR: 1)
        let upper = guide(absorbs: true, atUpperEnd: true, epsilonR: 1)
        let lower = guide(absorbs: true, atUpperEnd: false, epsilonR: 1)

        for hertz in [8e9, 10e9, 12e9] {
            XCTAssertLessThan(upper.difference(from: clear, atHertz: hertz), -55, "\(hertz / 1e9) GHz")
        }
        let peak = upper.samples.map(abs).max() ?? 0
        XCTAssertGreaterThan(peak, 0)
        for (a, b) in zip(upper.samples, lower.samples) {
            XCTAssertEqual(a, b, accuracy: 1e-9 * peak, "the two faces are mirror images")
        }
    }

    /// The layer never asks what fills it: a substrate that runs through it to
    /// the edge of the domain is absorbed like air.
    func testDielectricFillingIsAbsorbedToo() {
        let clear = guide(absorbs: false, atUpperEnd: true, epsilonR: 4.4)
        let filled = guide(absorbs: true, atUpperEnd: true, epsilonR: 4.4)
        for hertz in [8e9, 10e9, 12e9] {
            XCTAssertLessThan(filled.difference(from: clear, atHertz: hertz), -55, "\(hertz / 1e9) GHz")
        }
    }

    // MARK: - Open space

    /// A current element 8 cells from the layer, probed beside it.
    private func element(room: Int, cells: Int, cell: Double, band: ClosedRange<Double>, steps: UInt) -> Recording {
        let half = room + cells
        let axis = (-half...half).map { Double($0) * cell }
        return record(
            lines: [axis, axis, axis],
            absorbing: AbsorbingBoundarySettings(absorbingFaces: everyFace, cellCount: cells),
            band: band,
            drive: [Tap(component: 2, pos: (half, half, half))],
            probe: [Tap(component: 2, pos: (half + 7, half, half))],
            steps: steps
        )
    }

    /// The hard case for a PML: the whole box is λ/30 across at the bottom of
    /// the band, so what reaches the layer is reactive near field rather than a
    /// wave. Without the complex-frequency shift the error here is −30 dB.
    func testNearFieldInAnElectricallySmallDomainIsNotReflected() {
        let band = 0.3e9...1e9
        let reference = element(room: 16, cells: 12, cell: 2e-3, band: band, steps: 2400)
        let tight = element(room: 8, cells: 8, cell: 2e-3, band: band, steps: 2400)
        for hertz in [0.3e9, 0.65e9, 1e9] {
            XCTAssertLessThan(tight.difference(from: reference, atHertz: hertz), -55, "\(hertz / 1e9) GHz")
        }
    }

    // MARK: - Working with the walls

    /// Half a model closed by a magnetic wall reproduces the whole one exactly,
    /// layer included. The wall copies H across itself after every update, so
    /// it has to see H as the layer leaves it: correct H afterwards instead and
    /// this drifts apart wherever the wall runs through the layer.
    func testMagneticWallIsStillAnExactSymmetryPlane() {
        let cell = 2e-3, middle = 14, cells = 6
        let whole = (0...(2 * middle)).map { Double($0) * cell }
        let half = Array(whole[0...middle])
        func run(x: [Double], isHalf: Bool) -> Recording {
            record(
                lines: [x, whole, whole],
                absorbing: AbsorbingBoundarySettings(
                    absorbingFaces: [true, !isHalf, true, true, true, true], cellCount: cells
                ),
                magnetic: [false, isHalf, false, false, false, false],
                band: 2e9...6e9,
                drive: [Tap(component: 2, pos: (middle, middle, middle))],
                // On the wall and well inside the z layer.
                probe: [Tap(component: 2, pos: (middle, middle + 2, 2)), Tap(component: 2, pos: (middle - 3, middle, middle))],
                steps: 600
            )
        }
        let full = run(x: whole, isHalf: false), mirrored = run(x: half, isHalf: true)
        let peak = full.samples.map(abs).max() ?? 0
        XCTAssertGreaterThan(peak, 0)
        for (step, pair) in zip(full.samples, mirrored.samples).enumerated() {
            XCTAssertEqual(pair.0, pair.1, accuracy: 1e-9 * peak, "step \(step)")
        }
    }

    // MARK: - Stability

    /// A layer that feeds energy back shows it over tens of thousands of steps,
    /// long after a pulse has gone. Noise excites everything the grid can hold,
    /// including the static charge a PML without the frequency shift slowly
    /// amplifies.
    func testNoiseNeverGrows() {
        let lines = (0...20).map { Double($0) * 2e-3 }
        let op = Operator()
        op.setupGrid(discLines: [lines, lines, lines], gridDeltaUnit: 1)
        op.absorbingBoundary = AbsorbingBoundarySettings(absorbingFaces: everyFace, cellCount: 8)
        op.calcECOperator()
        op.applyElectricBC(everyFace)
        let engine = Engine.make(op: op)

        var state: UInt64 = 0x9E37_79B9_7F4A_7C15 // fixed, so a failure repeats
        for x in 1..<20 { for y in 1..<20 { for z in 1..<20 { for n in 0..<3 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            engine.setVolt(n, x, y, z, Double(state >> 11) / Double(1 << 53) - 0.5)
        } } } }

        let start = engine.calcEnergy()
        engine.iterateTS(4_000)
        let early = engine.calcEnergy()
        engine.iterateTS(16_000)
        let late = engine.calcEnergy()
        XCTAssertLessThan(early, start)
        XCTAssertLessThanOrEqual(late, early * 1.001)
    }

    func testNoAbsorbingFaceMeansNoLayer() {
        let lines = (0...10).map { Double($0) * 1e-3 }
        let op = Operator()
        op.setupGrid(discLines: [lines, lines, lines], gridDeltaUnit: 1)
        op.calcECOperator()
        XCTAssertNil(ConvolutionalPML(op: op))
        op.absorbingBoundary = AbsorbingBoundarySettings(absorbingFaces: everyFace, cellCount: 0)
        XCTAssertNil(ConvolutionalPML(op: op))
        op.absorbingBoundary = AbsorbingBoundarySettings(
            absorbingFaces: [Bool](repeating: false, count: 6), cellCount: 8
        )
        XCTAssertNil(ConvolutionalPML(op: op))
    }

    /// Two layers thicker than half the domain meet in the middle.
    func testLayersThickerThanTheDomainDoNotOverlap() {
        let lines = (0...10).map { Double($0) * 1e-3 }
        let op = Operator()
        op.setupGrid(discLines: [lines, lines, lines], gridDeltaUnit: 1)
        op.absorbingBoundary = AbsorbingBoundarySettings(absorbingFaces: everyFace, cellCount: 40)
        op.calcECOperator()
        op.applyElectricBC(everyFace)
        let engine = Engine.make(op: op)
        engine.setVolt(2, 5, 5, 5, 1)
        let start = engine.calcEnergy()
        engine.iterateTS(2_000)
        XCTAssertLessThan(engine.calcEnergy(), start)
    }
}
