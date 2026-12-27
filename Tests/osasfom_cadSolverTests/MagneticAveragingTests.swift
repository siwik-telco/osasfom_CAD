import XCTest
@testable import osasfom_cadSolver

/// Permeability seen by an H edge that crosses a material interface.
///
/// Such an edge joins the centres of the cells either side of a grid line, so
/// it runs half through each, and flux continuity makes the two reluctances
/// add: µ_eff = (d₁ + d₂) / (d₁/µ₁ + d₂/µ₂). On an even mesh the widths cancel
/// and a wrong one goes unnoticed; on a graded mesh it does not.
final class MagneticAveragingTests: XCTestCase {

    /// µr = 1 below `interface` on x, 10 above it.
    private final class Step: MaterialProvider {
        let interface: Double
        init(interface: Double) { self.interface = interface }
        var backgroundEpsR: Double { 1 }
        var backgroundMueR: Double { 1 }
        var backgroundKappa: Double { 0 }
        var backgroundSigma: Double { 0 }
        var backgroundDensity: Double { 0 }
        func material(direction ny: Int, coords: (Double, Double, Double), matType: Int) -> Double {
            switch matType {
            case 0: return 1
            case 2: return coords.0 > interface ? 10 : 1
            default: return 0
            }
        }
    }

    private func effectiveMu(_ method: Operator.MatAverageMethod) -> Double {
        // Cells of 1 mm below the interface at 3 mm, then 2, 4 and 8 mm.
        let x = [0.0, 1, 2, 3, 5, 9, 17].map { $0 * 1e-3 }
        let other = (0...6).map { Double($0) * 1e-3 }
        let op = Operator()
        op.setupGrid(discLines: [x, other, other], gridDeltaUnit: 1)
        op.materialProvider = Step(interface: 3e-3)
        op.matAverageMethod = method
        op.calcECOperator()

        // Lossless, so IV = Δt / L with L = µ · area / length.
        let pos = (3, 2, 2)
        let inductance = op.dT / op.getIV(0, pos.0, pos.1, pos.2)
        let length = op.getEdgeLength(0, pos, dualMesh: true)
        return inductance * length / 1e-6 / FDTDConstants.MUE0
    }

    func testGradedInterfaceWeighsEachSideByItsOwnCell() {
        // 1 mm of µr = 1 and 2 mm of µr = 10.
        let exact = (1.0 + 2.0) / (1.0 / 1 + 2.0 / 10)
        XCTAssertEqual(effectiveMu(.quarterCell), exact, accuracy: 1e-9)
        XCTAssertEqual(effectiveMu(.centralCell), exact, accuracy: 1e-9)
    }
}
