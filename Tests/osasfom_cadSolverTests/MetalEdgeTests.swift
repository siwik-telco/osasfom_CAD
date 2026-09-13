import XCTest
import osasfom_cadCore
@testable import osasfom_cadSolver

/// Which grid edges are metal.
///
/// A conductor's σ used to be averaged over each edge's four quarter-cells like
/// any other material, and one quarter of metal was enough to pass the
/// threshold that makes an edge perfect conductor. Wherever a metal surface
/// missed a grid line, metal therefore reached up to a quarter of a cell past
/// it. An edge is now metal exactly when its midpoint is, as in openEMS, and
/// metal takes no part in the averaging.
final class MetalEdgeTests: XCTestCase {

    /// The operator a run would build for `state`.
    private func operatorFor(_ state: CADModelState) throws -> (Operator, GridMesher.Lines) {
        let resolved = ModelResolver.resolve(state)
        XCTAssertEqual(resolved.errorCount, 0, "\(resolved.diagnostics.errors)")
        let lines = try XCTUnwrap(
            GridMesher.makeDiscLines(resolved: resolved, setup: state.simulation, unit: state.lengthUnit)
        )
        let op = Operator()
        op.setupGrid(discLines: lines.metersLines, gridDeltaUnit: 1)
        op.materialProvider = CADMaterialProvider(
            bodies: resolved.bodies,
            materials: state.materials,
            unit: state.lengthUnit,
            maximumHertz: state.simulation.frequency.maximumHertz
        )
        op.calcECOperator()
        return (op, lines)
    }

    /// Index of the line at `millimetres` on `axis`, which must exist.
    private func line(_ lines: GridMesher.Lines, _ axis: Axis, _ millimetres: Double) -> Int {
        let axisLines = lines.metersLines[axisIndex(axis)]
        let index = nearestIndex(axisLines, millimetres / 1000)
        XCTAssertEqual(
            axisLines[index] * 1000, millimetres, accuracy: 1e-9,
            "expected a line at \(axis.displayName) = \(millimetres) mm"
        )
        return index
    }

    /// A 20 mm cube of `material` with snapping off and one line pinned half a
    /// millimetre outside its +X face, so that face falls inside a cell.
    private func cube(_ material: UUID) -> CADModelState {
        var state = CADModelState(name: "Cube", lengthUnit: .millimeter)
        state.bodies = [
            CADBody(
                name: "Cube",
                primitive: .box(BoxSpec(
                    beginX: Expression(-10), endX: Expression(10),
                    beginY: Expression(-10), endY: Expression(10),
                    beginZ: Expression(-10), endZ: Expression(10)
                )),
                materialID: material
            )
        ]
        state.simulation.frequency = FrequencyRange(minimumHertz: 1e9, maximumHertz: 2e9)
        state.simulation.mesh = MeshSettings(
            cellsPerWavelength: 10,
            snapToBodyEdges: false,
            fixedLinesX: [Expression(10.5)]
        )
        return state
    }

    /// Half a millimetre outside the copper, a quarter of the 14 mm cell on the
    /// copper's side reaches well inside it. That edge used to be metal; it
    /// must now update exactly as it would with no copper there at all.
    func testMetalDoesNotMakeTheEdgesBesideItConductive() throws {
        let (withCopper, lines) = try operatorFor(cube(MaterialLibrary.copperID))
        let (withoutCopper, vacuumLines) = try operatorFor(cube(MaterialLibrary.vacuumID))
        XCTAssertEqual(lines.metersLines, vacuumLines.metersLines, "the metal must not change the grid")

        let x = line(lines, .x, 10.5)
        let y = nearestIndex(lines.metersLines[1], 0)
        let z = nearestIndex(lines.metersLines[2], 0)
        XCTAssertLessThan(lines.metersLines[0][x - 1], 0.010, "the line before lies inside the copper")

        XCTAssertGreaterThan(withCopper.getVI(1, x, y, z), 0, "half a millimetre outside the copper is free space")
        XCTAssertEqual(withCopper.getVI(1, x, y, z), withoutCopper.getVI(1, x, y, z))
        XCTAssertEqual(withCopper.getVV(1, x, y, z), withoutCopper.getVV(1, x, y, z))
        XCTAssertEqual(withCopper.getVI(1, x - 1, y, z), 0, "the edge inside the copper is metal")
    }

    /// A conductor's surface belongs to it even where a higher-priority body
    /// shares the face: a ground plane under its substrate is still a ground.
    func testSurfaceSharedWithAHigherPriorityBodyStaysMetal() throws {
        var state = CADModelState(name: "Board", lengthUnit: .millimeter)
        state.bodies = [
            CADBody(
                name: "Substrate",
                primitive: .box(BoxSpec(
                    beginX: Expression(-20), endX: Expression(20),
                    beginY: Expression(-20), endY: Expression(20),
                    beginZ: Expression(0), endZ: Expression(1.6)
                )),
                materialID: MaterialLibrary.fr4ID,
                priority: 1
            ),
            CADBody(
                name: "Ground",
                primitive: .box(BoxSpec(
                    beginX: Expression(-20), endX: Expression(20),
                    beginY: Expression(-20), endY: Expression(20),
                    beginZ: Expression(-2), endZ: Expression(0)
                )),
                materialID: MaterialLibrary.copperID,
                priority: 0
            )
        ]
        state.simulation.frequency = FrequencyRange(minimumHertz: 2e9, maximumHertz: 3e9)
        state.simulation.mesh = MeshSettings(cellsPerWavelength: 10)
        let (op, lines) = try operatorFor(state)

        let face = line(lines, .z, 0)
        let x = nearestIndex(lines.metersLines[0], 0)
        let y = nearestIndex(lines.metersLines[1], 0)
        XCTAssertEqual(op.getVI(0, x, y, face), 0, "the ground's top face is metal under the substrate")
        XCTAssertEqual(op.getVI(1, x, y, face), 0)
        XCTAssertGreaterThan(op.getVI(0, x, y, face + 1), 0, "the substrate above it is not")
    }

    /// The wire of the end-to-end dipole tests — radius 3 mm along Y, lines at
    /// x and z = −3, 0 and 3 mm — is a plus-shaped cross-section of metal
    /// edges: the four surface points on the axes, not the square's corners
    /// 4.24 mm out.
    func testWireCrossSectionFollowsTheCircle() throws {
        var state = CADModelState(name: "Wire", lengthUnit: .millimeter)
        state.bodies = [
            CADBody(
                name: "Arm",
                primitive: .cylinder(CylinderSpec(
                    radius: Expression(3), begin: Expression(3), end: Expression(59), axis: .y
                )),
                materialID: MaterialLibrary.pecID
            )
        ]
        state.simulation.frequency = FrequencyRange(minimumHertz: 0.8e9, maximumHertz: 2.0e9)
        state.simulation.mesh = MeshSettings(
            cellsPerWavelength: 10,
            fixedLinesX: [Expression(0)],
            fixedLinesZ: [Expression(0)]
        )
        let (op, lines) = try operatorFor(state)

        // An edge along the arm, clear of its ends.
        let y = line(lines, .y, 3) + 1
        let xCentre = line(lines, .x, 0), xSide = line(lines, .x, 3)
        let zCentre = line(lines, .z, 0), zSide = line(lines, .z, 3)

        XCTAssertEqual(op.getVI(1, xCentre, y, zCentre), 0, "the axis is metal")
        XCTAssertEqual(op.getVI(1, xSide, y, zCentre), 0, "so is the surface at x = 3 mm")
        XCTAssertEqual(op.getVI(1, xCentre, y, zSide), 0, "and at z = 3 mm")
        XCTAssertGreaterThan(op.getVI(1, xSide, y, zSide), 0, "the corner, 4.24 mm off the axis, is not")
    }
}
