import XCTest
import osasfom_cadCore
@testable import osasfom_cadSolver

/// Setting a run up: sampling the model onto the grid and building the update
/// coefficients, before the first timestep.
///
/// All of it used to happen inside `run()`, on the main actor, and every
/// material sample walked every body. A log-periodic antenna of 35 tubes froze
/// the window for the better part of a minute.
final class RunSetupTests: XCTestCase {

    private func box(_ name: String, _ half: Double, _ material: UUID, priority: Int) -> CADBody {
        CADBody(
            name: name,
            primitive: .box(BoxSpec(
                beginX: Expression(-half), endX: Expression(half),
                beginY: Expression(-half), endY: Expression(half),
                beginZ: Expression(-half), endZ: Expression(half)
            )),
            materialID: material,
            priority: priority
        )
    }

    private func provider(_ bodies: [CADBody]) -> CADMaterialProvider {
        let state = CADModelState(name: "Setup", lengthUnit: .millimeter, bodies: bodies)
        return CADMaterialProvider(
            bodies: ModelResolver.resolve(state).bodies, materials: state.materials, unit: state.lengthUnit
        )
    }

    /// Under the metal is whichever dielectric would own the point without it,
    /// by the same priority rule as everywhere else.
    func testAveragingSeesTheHighestPriorityDielectricUnderTheMetal() {
        let provider = provider([
            box("PTFE", 10, MaterialLibrary.ptfeID, priority: 0),
            box("FR-4", 5, MaterialLibrary.fr4ID, priority: 1),
            box("Metal", 2, MaterialLibrary.pecID, priority: 2)
        ])
        func epsilon(atMillimetres x: Double) -> Double {
            provider.materialExcludingConductors(direction: 0, coords: (x / 1000, 0, 0), matType: 0)
        }
        XCTAssertTrue(provider.isPerfectConductor(at: (0, 0, 0)))
        XCTAssertEqual(epsilon(atMillimetres: 0), 4.3, "FR-4 under the metal")
        XCTAssertEqual(epsilon(atMillimetres: 7), 2.1, "PTFE beyond the FR-4")
        XCTAssertEqual(epsilon(atMillimetres: 20), 1, "background")
    }

    /// Metal has no part in the averaging, so adding more of it must not make
    /// each sample dearer.
    func testMaterialSamplingCostDoesNotScaleWithTheNumberOfConductors() {
        func seconds(conductors: Int) -> TimeInterval {
            let provider = provider(
                [box("PTFE", 10, MaterialLibrary.ptfeID, priority: 0)]
                    + (0..<conductors).map { box("Metal \($0)", 1, MaterialLibrary.pecID, priority: 1) }
            )
            var best = TimeInterval.infinity
            for _ in 0..<5 {
                let start = Date()
                for i in 0..<20_000 {
                    _ = provider.materialExcludingConductors(
                        direction: 0, coords: (Double(i) * 1e-6, 0, 0), matType: 0
                    )
                }
                best = min(best, Date().timeIntervalSince(start))
            }
            return best
        }
        // Two hundred times the metal; a scan would cost about that much more.
        XCTAssertLessThan(seconds(conductors: 200), 10 * seconds(conductors: 1))
    }

    /// `run()` hands the setup to its task instead of doing it on the caller.
    ///
    /// Whether a model has a surface to record fields on is read off the
    /// finished operator, so the warning that it has none cannot exist before
    /// the setup does. Nothing suspends between the call and the first check,
    /// so the task has had no chance to publish it.
    @MainActor
    func testRunReturnsBeforeTheOperatorIsBuilt() async throws {
        var state = CADModelState(name: "Guide", lengthUnit: .millimeter)
        func region(from begin: Double, to end: Double) -> BoundsExpression {
            BoundsExpression(
                xMin: Expression(0), xMax: Expression(22.86),
                yMin: Expression(0), yMax: Expression(10.16),
                zMin: Expression(begin), zMax: Expression(end)
            )
        }
        state.simulation.domain = DomainSettings(mode: .manual, manualBounds: region(from: 0, to: 60))
        state.simulation.boundaries = BoundarySettings(
            xMin: .electric, xMax: .electric, yMin: .electric, yMax: .electric
        )
        state.simulation.frequency = FrequencyRange(minimumHertz: 8e9, maximumHertz: 12e9)
        state.simulation.solver.maximumTimeSteps = 100
        state.simulation.surfaceFields = SurfaceFieldSettings(isEnabled: true)
        state.simulation.ports = [
            SimulationPort(
                name: "WG", kind: .waveguide, begin: .zero, end: .zero,
                region: region(from: 20, to: 24), direction: .z
            )
        ]
        let store = RunHistoryStore(
            directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("osasfom-setup-\(UUID().uuidString)")
        )
        defer { store.clear(project: nil) }
        let runner = SimulationRunner(historyStore: store)

        let task = try runner.run(document: CADDocument(state: state))
        XCTAssertTrue(runner.isRunning)
        XCTAssertNil(runner.surfaceFieldWarning, "the operator is not built yet")
        await task.value
        XCTAssertNotNil(runner.surfaceFieldWarning, "and by the end it is")
    }
}
