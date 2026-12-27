import XCTest
import osasfom_cadCore
@testable import osasfom_cadSolver

/// A port in a sealed, lossless box. Nothing can absorb power except the port
/// itself, so everything sent in comes back and |S11| is 0 dB at every
/// frequency — an exact answer, whatever the mesh and whatever is in the box.
///
/// What it pins is timing. V and I are half a timestep apart in a leap-frog
/// scheme; read on one clock, every impedance is turned by ωΔt/2, and a pure
/// reactance picks up a resistance that is not there. This box used to report
/// between −0.17 and +0.05 dB: absorbing power at some frequencies and
/// generating it at others.
@MainActor
final class PortTimingTests: XCTestCase {

    func testLosslessBoxReflectsEverything() async throws {
        let half = 20.0
        func post(_ name: String, from lower: Double, to upper: Double) -> CADBody {
            CADBody(
                name: name,
                primitive: .box(BoxSpec(
                    beginX: Expression(-1), endX: Expression(1),
                    beginY: Expression(-1), endY: Expression(1),
                    beginZ: Expression(lower), endZ: Expression(upper)
                )),
                materialID: MaterialLibrary.pecID
            )
        }

        var state = CADModelState(name: "Sealed box", lengthUnit: .millimeter)
        state.bodies = [post("Grounded", from: -half, to: -1), post("Probe", from: 1, to: 10)]
        state.simulation.domain = DomainSettings(
            mode: .manual,
            manualBounds: BoundsExpression(
                xMin: Expression(-half), xMax: Expression(half),
                yMin: Expression(-half), yMax: Expression(half),
                zMin: Expression(-half), zMax: Expression(half)
            )
        )
        state.simulation.boundaries = BoundarySettings(
            xMin: .electric, xMax: .electric,
            yMin: .electric, yMax: .electric,
            zMin: .electric, zMax: .electric,
            pmlCellCount: 8
        )
        state.simulation.frequency = FrequencyRange(minimumHertz: 1e9, maximumHertz: 5e9)
        state.simulation.mesh = MeshSettings(cellsPerWavelength: 15)
        state.simulation.ports = [
            SimulationPort(
                name: "Feed",
                begin: Vector3Expression(Vec3(x: 0, y: 0, z: -1)),
                end: Vector3Expression(Vec3(x: 0, y: 0, z: 1)),
                direction: .z,
                impedanceOhm: 50
            )
        ]
        // The spectrum is only as good as the ring-down is complete.
        state.simulation.solver.maximumTimeSteps = 60_000
        state.simulation.solver.energyDecayDecibels = -80

        let store = RunHistoryStore(
            directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("osasfom-box-\(UUID().uuidString)")
        )
        defer { store.clear(project: nil) }
        let runner = SimulationRunner(historyStore: store)
        runner.spectrumPointCount = 17
        await (try runner.run(document: CADDocument(state: state))).value

        guard case .energyDecay? = runner.completionReason else {
            return XCTFail("the box must ring down for the answer to be exact")
        }
        XCTAssertEqual(runner.s11Spectrum.count, 17)
        for point in runner.s11Spectrum {
            XCTAssertEqual(point.decibels, 0, accuracy: 0.005, "\(point.hertz / 1e9) GHz")
        }
    }
}
