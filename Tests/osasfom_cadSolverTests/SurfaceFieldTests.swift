import XCTest
import osasfom_cadCore
@testable import osasfom_cadSolver

/// A cube of perfect conductor, for testing which faces the surface finder
/// picks up. Containment is inclusive of the boundary, as the solver's own
/// material lookup is, so an edge lying exactly in a face counts as metal.
private final class CubeProvider: MaterialProvider {
    let low: Double
    let high: Double

    init(low: Double, high: Double) {
        self.low = low
        self.high = high
    }

    let backgroundEpsR: Double = 1
    let backgroundMueR: Double = 1
    let backgroundKappa: Double = 0
    let backgroundSigma: Double = 0
    let backgroundDensity: Double = 0

    func material(direction ny: Int, coords: (Double, Double, Double), matType: Int) -> Double {
        switch matType {
        case 0, 2: return 1
        default: return 0
        }
    }

    func isPerfectConductor(at coords: (Double, Double, Double)) -> Bool {
        let tolerance = 1e-12
        for value in [coords.0, coords.1, coords.2] {
            guard value >= low - tolerance, value <= high + tolerance else { return false }
        }
        return true
    }
}

final class SurfaceFieldGeometryTests: XCTestCase {

    /// A 21-line cube grid at 1 mm, with a PEC block filling lines 5…10 on
    /// every axis.
    private func makeOperator(spacing: Double = 0.001, lines: Int = 21) -> Operator {
        let coordinates = (0..<lines).map { Double($0) * spacing }
        let op = Operator()
        op.setupGrid(discLines: [coordinates, coordinates, coordinates], gridDeltaUnit: 1.0)
        op.materialProvider = CubeProvider(low: 5 * spacing, high: 10 * spacing)
        op.calcECOperator()
        return op
    }

    /// The surface of a solid block is its six faces and nothing else. The
    /// interior planes are metal on every edge too — the test that keeps them
    /// out is the one that asks whether both cells either side are solid.
    func testASolidBlockYieldsItsSixFacesAndNoInteriorPlanes() {
        let op = makeOperator()
        let surface = SurfaceFieldRecorder.makeSurface(op: op, marginCells: 2, maximumSampleCount: 100_000)

        // Five cells across each face, two faces per axis, three axes.
        XCTAssertEqual(surface.samples.count, 6 * 25)
        XCTAssertNil(surface.discardedFrom, "nothing should have been decimated")

        for axis in [Axis.x, .y, .z] {
            let onAxis = surface.samples.filter { $0.normal == axis }
            XCTAssertEqual(onAxis.count, 50, "\(axis) should contribute two faces of 25 cells")

            // Both planes land on the block's own surface, not inside it.
            let planes = Set(onAxis.map { (($0.center[axis] * 1e6).rounded()) / 1e6 })
            XCTAssertEqual(planes, [0.005, 0.010], "faces must lie on the block's boundary")
        }

        XCTAssertFalse(
            surface.samples.contains(where: \.isTwoSided),
            "a solid block has metal on one side of every face"
        )
    }

    /// The map is capped, not truncated: a budget smaller than the surface
    /// must still describe the whole of it, just more coarsely.
    func testExceedingTheSampleBudgetDecimatesAcrossTheWholeSurface() {
        let op = makeOperator()
        let surface = SurfaceFieldRecorder.makeSurface(op: op, marginCells: 2, maximumSampleCount: 40)

        XCTAssertEqual(surface.discardedFrom, 150, "the full surface should be reported")
        XCTAssertLessThanOrEqual(surface.samples.count, 40)
        XCTAssertGreaterThan(surface.samples.count, 0)
        XCTAssertEqual(
            Set(surface.samples.map(\.normal)).count,
            3,
            "decimation must not drop whole faces of the model"
        )
    }

    /// Free space has no surface, and saying so is what lets the caller
    /// explain an empty map instead of showing one.
    func testAnEmptyDomainHasNoSurface() {
        let coordinates = (0..<21).map { Double($0) * 0.001 }
        let op = Operator()
        op.setupGrid(discLines: [coordinates, coordinates, coordinates], gridDeltaUnit: 1.0)
        op.calcECOperator()

        let surface = SurfaceFieldRecorder.makeSurface(op: op, marginCells: 2, maximumSampleCount: 100_000)
        XCTAssertTrue(surface.samples.isEmpty)
    }

    /// The margin has to keep the search off the domain faces: edges there
    /// have no length and read as metal, so without it an empty domain would
    /// be reported as a box of metal the size of the grid.
    func testTheDomainBoundaryIsNotMistakenForMetal() {
        let coordinates = (0..<21).map { Double($0) * 0.001 }
        let op = Operator()
        op.setupGrid(discLines: [coordinates, coordinates, coordinates], gridDeltaUnit: 1.0)
        op.calcECOperator()

        let surface = SurfaceFieldRecorder.makeSurface(op: op, marginCells: 1, maximumSampleCount: 100_000)
        XCTAssertTrue(surface.samples.isEmpty, "the grid's own edge is not a structure")
    }
}
