import XCTest
import osasfom_cadCore
@testable import osasfom_cadSolver

/// The absorbing layer against the model it surrounds.
///
/// The layer is the outermost cells of the domain, not space added around it,
/// so padding thinner than the layer puts the model inside a lossy medium.
/// Nothing used to check. The dipole the end-to-end solver tests were built on
/// had 62 mm of padding on a 15 mm mesh: every grid index across it lay within
/// eight cells of a face, and the run still reported a return-loss dip.
final class AbsorbingBoundaryClearanceTests: XCTestCase {

    // MARK: - Fixtures

    /// The dipole the end-to-end tests use: two PEC arms of radius 3 mm either
    /// side of a 6 mm feed, swept 0.8–2 GHz on a 10-cells-per-λ mesh.
    private func dipole(domain: DomainSettings) -> CADModelState {
        var state = CADModelState(name: "Dipole", lengthUnit: .millimeter)
        let armLength = 56.0, gap = 6.0, radius = 3.0
        state.bodies = [
            CADBody(
                name: "Arm+Y",
                primitive: .cylinder(CylinderSpec(
                    radius: Expression(radius), begin: Expression(gap / 2), end: Expression(gap / 2 + armLength), axis: .y
                )),
                materialID: MaterialLibrary.pecID
            ),
            CADBody(
                name: "Arm-Y",
                primitive: .cylinder(CylinderSpec(
                    radius: Expression(radius), begin: Expression(-(gap / 2 + armLength)), end: Expression(-gap / 2), axis: .y
                )),
                materialID: MaterialLibrary.pecID
            )
        ]
        state.simulation.domain = domain
        state.simulation.frequency = FrequencyRange(minimumHertz: 0.8e9, maximumHertz: 2.0e9)
        state.simulation.mesh = MeshSettings(cellsPerWavelength: 10)
        state.simulation.ports = [
            SimulationPort(
                name: "Feed",
                begin: Vector3Expression(x: Expression(0), y: Expression(-gap / 2), z: Expression(0)),
                end: Vector3Expression(x: Expression(0), y: Expression(gap / 2), z: Expression(0)),
                direction: .y,
                impedanceOhm: 50
            )
        ]
        // Only the synchronous pre-flight matters here; keep the background
        // run that follows a successful one as cheap as possible.
        state.simulation.solver.maximumTimeSteps = 1
        return state
    }

    private func padded(_ millimetres: Double) -> DomainSettings {
        DomainSettings(mode: .automatic, padding: Vector3Expression(Vec3(repeating: millimetres)))
    }

    /// A 20 mm PEC cube in air, swept 1–2 GHz at 10 cells per λ: 15 mm cells
    /// out in the padding, and λ/8 = 37.5 mm at the bottom of the band.
    private func cube(padding: Double) -> CADModelState {
        var state = CADModelState(name: "Cube", lengthUnit: .millimeter)
        state.bodies = [
            CADBody(
                name: "Cube",
                primitive: .box(BoxSpec(
                    beginX: Expression(-10), endX: Expression(10),
                    beginY: Expression(-10), endY: Expression(10),
                    beginZ: Expression(-10), endZ: Expression(10)
                )),
                materialID: MaterialLibrary.pecID
            )
        ]
        state.simulation.domain = padded(padding)
        state.simulation.frequency = FrequencyRange(minimumHertz: 1e9, maximumHertz: 2e9)
        state.simulation.mesh = MeshSettings(cellsPerWavelength: 10)
        return state
    }

    /// The report the runner would act on, and the grid it was measured on.
    private func clearance(_ state: CADModelState) throws -> (AbsorbingBoundaryClearance, GridMesher.Lines) {
        let resolved = ModelResolver.resolve(state)
        XCTAssertEqual(resolved.errorCount, 0, "\(resolved.diagnostics.errors)")
        let lines = try XCTUnwrap(
            GridMesher.makeDiscLines(resolved: resolved, setup: state.simulation, unit: state.lengthUnit)
        )
        let report = AbsorbingBoundaryClearance(
            bodies: resolved.bodies,
            materials: state.materials,
            domain: try XCTUnwrap(resolved.simulation.domain),
            boundaries: state.simulation.boundaries,
            frequency: state.simulation.frequency,
            unit: state.lengthUnit,
            lines: lines
        )
        return (report, lines)
    }

    private let everyFace = Set(Axis.allCases.flatMap { axis in
        [false, true].map { AbsorbingBoundaryClearance.Face(axis: axis, isUpper: $0) }
    })

    // MARK: - Refusal

    /// The old fixture exactly. It must not be allowed to run.
    @MainActor
    func testDipoleInsideTheAbsorberIsRefused() throws {
        let runner = SimulationRunner()

        XCTAssertThrowsError(try runner.run(document: CADDocument(state: dipole(domain: padded(62))))) { error in
            guard case SimulationRunner.RunnerError.absorberOverlapsModel(let report) = error else {
                return XCTFail("expected .absorberOverlapsModel, got \(error)")
            }
            XCTAssertEqual(Set(report.overlaps.map(\.face)), self.everyFace, "the layer reaches the arms on every face")
            XCTAssertTrue(report.overlaps.allSatisfy { $0.bodyName.hasPrefix("Arm") })
            XCTAssertTrue(report.overlaps.allSatisfy { $0.clearance < 0 })

            let message = (error as? LocalizedError)?.errorDescription ?? ""
            XCTAssertTrue(message.contains("reaches into the model"), message)
            XCTAssertTrue(message.contains("Arm"), message)
        }
        XCTAssertFalse(runner.isRunning, "a refused run must never start")
    }

    /// The padding the refusal asks for has to be enough the first time.
    func testThePaddingTheRefusalAsksForClearsTheLayer() throws {
        let (tight, _) = try clearance(dipole(domain: padded(62)))
        XCTAssertFalse(tight.overlaps.isEmpty)
        let required = tight.requiredPadding

        let (enough, _) = try clearance(dipole(domain: padded(required.rounded(.up))))
        XCTAssertTrue(enough.overlaps.isEmpty, enough.overlapDescription ?? "")
        XCTAssertTrue(enough.tooClose.isEmpty, enough.warning ?? "")
    }

    // MARK: - Warning

    /// Clear of the layer but within λ/8 of it: the run goes ahead, and says so.
    @MainActor
    func testDipoleCloseToTheLayerRunsWithAWarning() throws {
        let runner = SimulationRunner()
        XCTAssertNoThrow(try runner.run(document: CADDocument(state: dipole(domain: padded(150)))))
        XCTAssertTrue(runner.solverWarnings.contains { $0.contains("λ/8") }, "\(runner.solverWarnings)")
    }

    /// Half a wavelength of padding, the default, leaves the dipole ample room.
    @MainActor
    func testDipoleWithTheDefaultDomainIsClearOfTheLayer() throws {
        let state = dipole(domain: DomainSettings())
        let (report, _) = try clearance(state)
        XCTAssertTrue(report.overlaps.isEmpty, report.overlapDescription ?? "")
        XCTAssertTrue(report.tooClose.isEmpty, report.warning ?? "")

        let runner = SimulationRunner()
        XCTAssertNoThrow(try runner.run(document: CADDocument(state: state)))
        XCTAssertTrue(runner.solverWarnings.isEmpty, "\(runner.solverWarnings)")
    }

    // MARK: - Measurement

    /// The clearance is the grid's: padding less the thickness of eight cells
    /// as meshed, not an estimate from the target cell size.
    func testClearanceIsMeasuredOnTheGridTheRunUses() throws {
        let (report, lines) = try clearance(cube(padding: 140))
        XCTAssertTrue(report.overlaps.isEmpty, report.overlapDescription ?? "")
        XCTAssertEqual(Set(report.tooClose.map(\.face)), everyFace, "eight 14 mm cells leave about 27 mm, under λ/8")
        XCTAssertEqual(report.recommendedClearance, 299.792458 / 8, accuracy: 1e-9, "λ/8 at 1 GHz, in mm")

        let x = lines.metersLines[0].map { $0 * 1000 }
        let xMin = try XCTUnwrap(report.tooClose.first { $0.face == .init(axis: .x, isUpper: false) })
        XCTAssertEqual(xMin.bodyName, "Cube")
        XCTAssertEqual(xMin.layerThickness, x[8] - x[0], accuracy: 1e-9)
        XCTAssertEqual(xMin.distanceFromFace, 140, accuracy: 1e-9)
        XCTAssertGreaterThan(xMin.clearance, 0)
        XCTAssertLessThan(xMin.clearance, report.recommendedClearance)
        XCTAssertNotNil(report.warning)
    }

    func testAmplePaddingIsSilent() throws {
        let (report, _) = try clearance(cube(padding: 250))
        XCTAssertTrue(report.overlaps.isEmpty)
        XCTAssertTrue(report.tooClose.isEmpty)
        XCTAssertNil(report.overlapDescription)
        XCTAssertNil(report.warning)
    }

    /// A board that runs out through the layer to the edge of the domain is how
    /// an infinite substrate or ground plane is modelled, so it is not an
    /// overlap. Vacuum is the background, so a vacuum body in the layer is not
    /// one either.
    func testBodiesRunningThroughTheLayerAndVacuumBodiesAreExempt() throws {
        var state = cube(padding: 250)
        state.simulation.domain = DomainSettings(
            mode: .manual,
            manualBounds: BoundsExpression(BodyBounds(center: .zero, size: Vec3(repeating: 520)))
        )
        state.bodies.append(
            CADBody(
                name: "Board",
                primitive: .box(BoxSpec(
                    beginX: Expression(-400), endX: Expression(400),
                    beginY: Expression(-20), endY: Expression(20),
                    beginZ: Expression(-60), endZ: Expression(-50)
                )),
                materialID: MaterialLibrary.pecID
            )
        )
        state.bodies.append(
            CADBody(
                name: "Air",
                primitive: .box(BoxSpec(
                    beginX: Expression(200), endX: Expression(250),
                    beginY: Expression(-10), endY: Expression(10),
                    beginZ: Expression(-10), endZ: Expression(10)
                )),
                materialID: MaterialLibrary.vacuumID
            )
        )

        let (report, _) = try clearance(state)
        XCTAssertTrue(report.overlaps.isEmpty, report.overlapDescription ?? "")
        XCTAssertTrue(report.tooClose.isEmpty, report.warning ?? "")
    }
}
