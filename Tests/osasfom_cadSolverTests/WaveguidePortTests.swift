import XCTest
import osasfom_cadCore
@testable import osasfom_cadSolver

/// The waveguide port: a TE_m0 mode imposed over a user-drawn rectangle.
///
/// The model layer always carried `kind == .waveguide`, a `region` and a
/// `modeIndex`, and the viewport drew the box — but the solver looped over
/// `where port.kind == .lumped` and silently ignored them, so a waveguide port
/// simulated as nothing at all.
///
/// The geometry here is WR-90 (22.86 × 10.16 mm, TE₁₀ cutoff 6.557 GHz) built
/// the minimal way: the *domain walls* are the guide walls. Electric boundaries
/// on the two transverse faces, PML on the propagation axis, nothing else in
/// the model. That makes the expected answer exact rather than approximate —
/// a mode launched into a matched guide must come back as almost nothing.
final class WaveguidePortTests: XCTestCase {

    private let a = 22.86, b = 10.16, guideLength = 60.0
    /// c / 2a for WR-90.
    private let cutoffGHz = 6.5570

    private func makeState(
        modeIndex: Int = 1,
        minimumHertz: Double = 8.0e9,
        maximumHertz: Double = 12.0e9
    ) -> CADModelState {
        var state = CADModelState(name: "WR-90", lengthUnit: .millimeter)
        state.bodies = []

        state.simulation.domain = DomainSettings(
            mode: .manual,
            manualBounds: BoundsExpression(
                xMin: Expression(0), xMax: Expression(a),
                yMin: Expression(0), yMax: Expression(b),
                zMin: Expression(0), zMax: Expression(guideLength)
            )
        )
        // The transverse walls are the waveguide; only the ends absorb.
        state.simulation.boundaries = BoundarySettings(
            xMin: .electric, xMax: .electric,
            yMin: .electric, yMax: .electric,
            zMin: .pml, zMax: .pml,
            pmlCellCount: 8
        )
        state.simulation.frequency = FrequencyRange(minimumHertz: minimumHertz, maximumHertz: maximumHertz)
        state.simulation.mesh = MeshSettings(cellsPerWavelength: 20)
        state.simulation.solver.maximumTimeSteps = 20_000
        state.simulation.solver.energyDecayDecibels = -40
        state.simulation.ports = [
            SimulationPort(
                name: "WG",
                kind: .waveguide,
                begin: .zero,
                end: .zero,
                region: BoundsExpression(
                    xMin: Expression(0), xMax: Expression(a),
                    yMin: Expression(0), yMax: Expression(b),
                    // A box a third of the way in, clear of the PML. The
                    // resolver requires a span along the propagation axis;
                    // the mode is launched from the face it starts at.
                    zMin: Expression(guideLength / 3), zMax: Expression(guideLength / 3 + 4)
                ),
                direction: .z,
                modeIndex: modeIndex
            )
        ]
        return state
    }

    private func plan(_ state: CADModelState) throws -> WaveguidePortExtension.Plan {
        let resolved = ModelResolver.resolve(state)
        XCTAssertEqual(resolved.errorCount, 0, "\(resolved.diagnostics.errors)")
        let lines = try XCTUnwrap(
            GridMesher.makeDiscLines(resolved: resolved, setup: state.simulation, unit: state.lengthUnit)
        )
        let op = Operator()
        op.setupGrid(discLines: lines.metersLines, gridDeltaUnit: 1.0)
        let provider = CADMaterialProvider(
            bodies: resolved.bodies, materials: state.materials, unit: state.lengthUnit
        )
        op.materialProvider = provider
        op.calcECOperator()

        let port = try XCTUnwrap(resolved.simulation.ports.first)
        return try XCTUnwrap(
            WaveguidePortExtension.plan(
                for: port, unit: state.lengthUnit, lines: lines, op: op, materialProvider: provider
            )
        )
    }

    // MARK: - Mode geometry

    /// The whole design rests on picking the broad wall correctly: get it
    /// backwards and the cutoff more than doubles, putting the entire X band
    /// below it. It is taken from the rectangle rather than asked for, so a
    /// port drawn either way up still excites the fundamental.
    func testBroadWallAndCutoffComeFromTheRectangle() throws {
        let plan = try plan(makeState())
        XCTAssertEqual(plan.broadWidthMeters, a / 1000, accuracy: 1e-6, "broad wall is the 22.86 mm one")
        XCTAssertEqual(plan.cutoffHertz / 1e9, cutoffGHz, accuracy: 0.01)
        // TE10: E across the narrow wall (Y), transverse H along the broad (X).
        XCTAssertEqual(plan.eIndex, 1)
        XCTAssertEqual(plan.hIndex, 0)
    }

    func testHigherModeHasProportionallyHigherCutoff() throws {
        let te10 = try plan(makeState(modeIndex: 1))
        let te20 = try plan(makeState(modeIndex: 2, minimumHertz: 14e9, maximumHertz: 18e9))
        XCTAssertEqual(te20.cutoffHertz / te10.cutoffHertz, 2, accuracy: 1e-9, "f_c scales with m")
    }

    /// The profile must vanish at both walls — tangential E on a perfect
    /// conductor is zero — and peak in the middle. A sampled edge with a
    /// non-zero weight against a wall would be driving a field the boundary
    /// condition then annihilates.
    func testModeProfileVanishesAtTheWalls() throws {
        let plan = try plan(makeState())
        let weights = plan.probe.map(\.weight)
        XCTAssertFalse(weights.isEmpty)
        XCTAssertTrue(weights.allSatisfy { $0 > 0 }, "TE10 is single-signed across the guide")
        XCTAssertEqual(try XCTUnwrap(weights.max()), 1.0, accuracy: 0.02, "peaks at the centre")
    }

    // MARK: - Modal impedance

    /// A waveguide's wave impedance is dispersive, which is the reason
    /// `PortRecorder` asks for it per frequency instead of storing one number
    /// the way a lumped port does.
    func testModalImpedanceIsDispersiveAndUndefinedBelowCutoff() throws {
        let plan = try plan(makeState())
        let port = WaveguidePortExtension(
            name: "t", handle: EngineHandle(),
            eIndex: plan.eIndex, hIndex: plan.hIndex, drive: plan.drive, probe: plan.probe,
            cutoffHertz: plan.cutoffHertz, mediumImpedance: plan.mediumImpedance,
            isReversed: false, excitation: Excitation(waveform: .gaussianPulse),
            frequency: FrequencyRange(minimumHertz: 8e9, maximumHertz: 12e9),
            isExcited: true, amplitude: 1, dT: { 1e-12 }
        )

        XCTAssertNil(port.referenceImpedance(atHertz: 5e9), "below cutoff there is no propagating mode")
        XCTAssertNil(port.referenceImpedance(atHertz: plan.cutoffHertz), "at cutoff it diverges")

        let low = try XCTUnwrap(port.referenceImpedance(atHertz: 7.5e9))
        let high = try XCTUnwrap(port.referenceImpedance(atHertz: 12e9))
        XCTAssertGreaterThan(low, high, "Z_TE falls toward η as frequency rises")
        XCTAssertGreaterThan(high, 376.7, "and stays above the free-space value")

        // Z_TE = eta / sqrt(1 - (fc/f)^2), checked against the closed form.
        let ratio = plan.cutoffHertz / 10e9
        let expected = 376.730313668 / (1 - ratio * ratio).squareRoot()
        XCTAssertEqual(try XCTUnwrap(port.referenceImpedance(atHertz: 10e9)), expected, accuracy: 1e-6)
    }

    // MARK: - Power

    /// The port records field amplitudes, so its power needs the area the mode
    /// fills: a·b/2 for TE10. Without it a horn's gain read 27 dB low.
    func testPowerAreaIsHalfTheCrossSection() throws {
        let plan = try plan(makeState())
        let port = WaveguidePortExtension(
            name: "t", handle: EngineHandle(),
            eIndex: plan.eIndex, hIndex: plan.hIndex, drive: plan.drive, probe: plan.probe,
            cutoffHertz: plan.cutoffHertz, mediumImpedance: plan.mediumImpedance,
            isReversed: false, excitation: Excitation(waveform: .gaussianPulse),
            frequency: FrequencyRange(minimumHertz: 8e9, maximumHertz: 12e9),
            isExcited: true, amplitude: 1, dT: { 1e-12 }
        )
        let expected = a * b / 2 * 1e-6
        XCTAssertEqual(port.powerArea, expected, accuracy: expected * 0.01)
    }

    /// A lossless guide open to free space radiates exactly what its port says
    /// it accepted. The two numbers share nothing: one is the port's V and I,
    /// the other the fields on a box around the whole model.
    @MainActor
    func testOpenEndedGuideRadiatesThePowerItsPortAccepts() async throws {
        let wall = 2.0, length = 40.0
        let x = a / 2, y = b / 2
        func plate(_ name: String, _ lower: Vec3, _ upper: Vec3) -> CADBody {
            CADBody(
                name: name,
                primitive: .box(BoxSpec(
                    beginX: Expression(lower.x), endX: Expression(upper.x),
                    beginY: Expression(lower.y), endY: Expression(upper.y),
                    beginZ: Expression(lower.z), endZ: Expression(upper.z)
                )),
                materialID: MaterialLibrary.pecID
            )
        }
        var state = CADModelState(name: "Open WR-90", lengthUnit: .millimeter)
        state.bodies = [
            plate("Short", Vec3(x: -x - wall, y: -y - wall, z: -wall), Vec3(x: x + wall, y: y + wall, z: 0)),
            plate("+X", Vec3(x: x, y: -y - wall, z: 0), Vec3(x: x + wall, y: y + wall, z: length)),
            plate("-X", Vec3(x: -x - wall, y: -y - wall, z: 0), Vec3(x: -x, y: y + wall, z: length)),
            plate("+Y", Vec3(x: -x, y: y, z: 0), Vec3(x: x, y: y + wall, z: length)),
            plate("-Y", Vec3(x: -x, y: -y - wall, z: 0), Vec3(x: x, y: -y, z: length))
        ]
        state.simulation.frequency = FrequencyRange(minimumHertz: 8e9, maximumHertz: 12e9)
        state.simulation.mesh = MeshSettings(cellsPerWavelength: 15)
        state.simulation.farField = FarFieldSettings(isEnabled: true, frequenciesHertz: [9e9, 10e9, 11e9])
        state.simulation.ports = [
            SimulationPort(
                name: "WG", kind: .waveguide, begin: .zero, end: .zero,
                region: BoundsExpression(
                    xMin: Expression(-x), xMax: Expression(x),
                    yMin: Expression(-y), yMax: Expression(y),
                    zMin: Expression(10), zMax: Expression(24)
                ),
                direction: .z
            )
        ]
        let store = RunHistoryStore(
            directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("osasfom-guide-\(UUID().uuidString)")
        )
        defer { store.clear(project: nil) }
        let runner = SimulationRunner(historyStore: store)
        await (try runner.run(document: CADDocument(state: state))).value

        XCTAssertEqual(runner.farFieldPatterns.count, 3)
        for pattern in runner.farFieldPatterns {
            let efficiency = try XCTUnwrap(pattern.radiationEfficiency)
            XCTAssertEqual(efficiency, 1, accuracy: 0.05, "\(pattern.hertz / 1e9) GHz")
        }
    }

    // MARK: - Rejections

    @MainActor
    func testBandEntirelyBelowCutoffIsRejectedWithTheNumber() throws {
        // WR-90 cuts off at 6.56 GHz; sweep 2-4 GHz and nothing can propagate.
        let state = makeState(minimumHertz: 2e9, maximumHertz: 4e9)
        let runner = SimulationRunner()
        XCTAssertThrowsError(try runner.run(document: CADDocument(state: state))) { error in
            guard case SimulationRunner.RunnerError.waveguidePortBelowCutoff(let name, let cutoff) = error else {
                return XCTFail("expected .waveguidePortBelowCutoff, got \(error)")
            }
            XCTAssertEqual(name, "WG")
            XCTAssertEqual(cutoff / 1e9, cutoffGHz, accuracy: 0.01)
        }
        XCTAssertFalse(runner.isRunning)
    }

    // MARK: - Orientation

    /// WR-90 with the propagation axis and the broad wall on any two axes.
    private func makeState(direction: Axis, broad: Axis, reversed: Bool) -> CADModelState {
        let narrow = Axis.allCases.first { $0 != direction && $0 != broad }!
        var guide = Vec3.zero
        guide[broad] = a; guide[narrow] = b; guide[direction] = guideLength
        var portLower = Vec3.zero, portUpper = guide
        portLower[direction] = guideLength / 3
        portUpper[direction] = guideLength / 3 + 4

        func bounds(_ lower: Vec3, _ upper: Vec3) -> BoundsExpression {
            BoundsExpression(
                xMin: Expression(lower.x), xMax: Expression(upper.x),
                yMin: Expression(lower.y), yMax: Expression(upper.y),
                zMin: Expression(lower.z), zMax: Expression(upper.z)
            )
        }
        func wall(_ axis: Axis) -> BoundaryCondition { axis == direction ? .pml : .electric }

        var state = makeState()
        state.simulation.domain = DomainSettings(mode: .manual, manualBounds: bounds(.zero, guide))
        state.simulation.boundaries = BoundarySettings(
            xMin: wall(.x), xMax: wall(.x),
            yMin: wall(.y), yMax: wall(.y),
            zMin: wall(.z), zMax: wall(.z),
            pmlCellCount: 8
        )
        state.simulation.ports[0].region = bounds(portLower, portUpper)
        state.simulation.ports[0].direction = direction
        state.simulation.ports[0].isReversed = reversed
        // Compared with each other, not with an exact answer, so the last of
        // the ringing at cutoff need not be waited for.
        state.simulation.solver.maximumTimeSteps = 1_500
        return state
    }

    /// Turning the whole guide in space cannot change its return loss.
    ///
    /// The sign of H in a forward mode depends on which way up the
    /// cross-section is, and the port used to assume one of the two. Drawn the
    /// other way up, a guide reported 1/|S11|: more power back than went in.
    @MainActor
    func testReturnLossDoesNotDependOnHowTheGuideIsTurned() async throws {
        for reversed in [false, true] {
            var reference: [Double]?
            for direction in Axis.allCases {
                for broad in Axis.allCases where broad != direction {
                    let label = "along \(direction), broad wall on \(broad), reversed \(reversed)"
                    let store = RunHistoryStore(
                        directory: FileManager.default.temporaryDirectory
                            .appendingPathComponent("osasfom-guide-\(UUID().uuidString)")
                    )
                    defer { store.clear(project: nil) }
                    let runner = SimulationRunner(historyStore: store)
                    runner.spectrumPointCount = 5
                    let state = makeState(direction: direction, broad: broad, reversed: reversed)
                    await (try runner.run(document: CADDocument(state: state))).value

                    let decibels = runner.s11Spectrum.map(\.decibels)
                    XCTAssertEqual(decibels.count, 5, label)
                    XCTAssertLessThan(try XCTUnwrap(decibels.max()), 0, "passive, \(label)")
                    guard let expected = reference else { reference = decibels; continue }
                    for (value, other) in zip(decibels, expected) {
                        XCTAssertEqual(value, other, accuracy: 1e-6, label)
                    }
                }
            }
        }
    }

    /// H is stored half a cell either side of the plane E is read on, so it is
    /// interpolated onto it by distance.
    func testMagneticFieldIsInterpolatedOntoTheProbePlane() throws {
        let shares = try plan(makeState()).probe.map(\.upperHShare)
        XCTAssertFalse(shares.isEmpty)
        XCTAssertTrue(shares.allSatisfy { $0 > 0 && $0 < 1 }, "an interior plane uses both sides")
    }

    // MARK: - End to end

    /// The load-bearing test: the two terminations whose answers are known.
    ///
    /// **Matched.** A uniform guide that ends in the absorbing layer reflects
    /// next to nothing. Any error in how the port pairs V with I — sign, half a
    /// timestep, half a cell — shows up as a reflection of its own, so this
    /// checks the port and the boundary against each other.
    ///
    /// **Shorted.** With an electric wall at the far end everything comes back:
    /// |S11| is 0 dB. That needs the mode to have really travelled there and
    /// returned, which a disturbance stuck at the source plane would not.
    ///
    /// Ring-down time used to stand in for the second half, on the grounds that
    /// a guide with an open end empties sooner. It does not: right at cutoff the
    /// mode stands still, and an endless guide rings there longer than a shorted
    /// one. The lossy boundary of the time damped that away.
    @MainActor
    func testMatchedGuideReflectsNothingAndAShortReflectsEverything() async throws {
        func returnLoss(farEnd: BoundaryCondition) async throws -> [S11Point] {
            var state = makeState()
            state.simulation.boundaries = BoundarySettings(
                xMin: .electric, xMax: .electric,
                yMin: .electric, yMax: .electric,
                zMin: .pml, zMax: farEnd,
                pmlCellCount: 8
            )
            let store = RunHistoryStore(
                directory: FileManager.default.temporaryDirectory
                    .appendingPathComponent("osasfom-guide-\(UUID().uuidString)")
            )
            defer { store.clear(project: nil) }
            let runner = SimulationRunner(historyStore: store)
            runner.spectrumPointCount = 21
            await (try runner.run(document: CADDocument(state: state))).value
            guard case .energyDecay? = runner.completionReason else {
                XCTFail("expected the run to converge on energy decay")
                return []
            }
            XCTAssertEqual(runner.s11Spectrum.count, 21, "the whole band is above cutoff")
            return runner.s11Spectrum
        }

        for point in try await returnLoss(farEnd: .pml) {
            XCTAssertLessThan(point.decibels, -40, "matched, \(point.hertz / 1e9) GHz")
        }
        for point in try await returnLoss(farEnd: .electric) {
            XCTAssertEqual(point.decibels, 0, accuracy: 0.1, "shorted, \(point.hertz / 1e9) GHz")
        }
    }
}
