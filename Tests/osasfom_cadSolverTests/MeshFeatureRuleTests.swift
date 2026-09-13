import XCTest
import osasfom_cadCore
@testable import osasfom_cadSolver

/// The mesher's rules beyond cells per wavelength: no cell wider than its
/// target, minimum cells across thin layers, metal features and feed gaps,
/// thin metal meshed on one plane, and the thirds rule at metal sheet edges.
final class MeshFeatureRuleTests: XCTestCase {

    private let h = 1.575, patchW = 48.97, patchL = 40.98, board = 68.0

    // MARK: - Fixtures

    /// A probe-fed patch for 2.42 GHz on 1.575 mm of εr 2.2, built from
    /// zero-thickness PEC sheets — with no hand-placed grid lines at all.
    private func patch(thirds: Bool = true) -> CADModelState {
        var state = CADModelState(name: "Patch", lengthUnit: .millimeter)
        let substrate = MaterialDefinition(name: "RT5880", color: .neutralGray, epsilonR: 2.2)
        state.materials.append(substrate)

        func sheet(_ name: String, width: Double, depth: Double, at z: Double) -> CADBody {
            CADBody(
                name: name,
                primitive: .sheet(SheetSpec(
                    width: Expression(width), depth: Expression(depth),
                    begin: Expression(z), end: Expression(z), normal: .z
                )),
                materialID: MaterialLibrary.pecID,
                priority: 2
            )
        }
        state.bodies = [
            CADBody(
                name: "Substrate",
                primitive: .box(BoxSpec(
                    beginX: Expression(-board / 2), endX: Expression(board / 2),
                    beginY: Expression(-board / 2), endY: Expression(board / 2),
                    beginZ: Expression(0), endZ: Expression(h)
                )),
                materialID: substrate.id,
                priority: 0
            ),
            sheet("Ground", width: board, depth: board, at: 0),
            sheet("Patch", width: patchW, depth: patchL, at: h)
        ]
        state.simulation.frequency = FrequencyRange(minimumHertz: 2.0e9, maximumHertz: 2.9e9)
        state.simulation.mesh = MeshSettings(cellsPerWavelength: 10, thirdsRuleOnMetalEdges: thirds)
        state.simulation.ports = [
            SimulationPort(
                name: "Feed",
                begin: Vector3Expression(x: Expression(0), y: Expression(6.18), z: Expression(0)),
                end: Vector3Expression(x: Expression(0), y: Expression(6.18), z: Expression(h)),
                direction: .z,
                impedanceOhm: 50
            )
        ]
        return state
    }

    private func grid(_ state: CADModelState) throws -> (GridMesher.Lines, ResolvedModel) {
        let resolved = ModelResolver.resolve(state)
        XCTAssertEqual(resolved.errorCount, 0, "\(resolved.diagnostics.errors)")
        let lines = try XCTUnwrap(
            GridMesher.makeDiscLines(resolved: resolved, setup: state.simulation, unit: state.lengthUnit)
        )
        return (lines, resolved)
    }

    private func millimetres(_ lines: GridMesher.Lines, _ axis: Axis) -> [Double] {
        lines.metersLines[axisIndex(axis)].map { $0 * 1000 }
    }

    private func hasLine(_ values: [Double], at coordinate: Double) -> Bool {
        values.contains { abs($0 - coordinate) < 1e-9 }
    }

    // MARK: - Cell size

    /// A span 1.33 targets long used to round to one cell 33 % too wide.
    func testASpanSplitsIntoCellsNoWiderThanItsTarget() {
        let short = GridMesher.gradedCellSizes(length: 3.2, target: 2.4, startCell: 2.4, endCell: 2.4, growth: 1.4)
        XCTAssertEqual(short.count, 2)
        XCTAssertLessThanOrEqual(short.max() ?? .infinity, 2.4)

        let ramped = GridMesher.gradedCellSizes(length: 61, target: 3.5, startCell: 0.4, endCell: 3.5, growth: 1.4)
        XCTAssertEqual(ramped.reduce(0, +), 61, accuracy: 1e-9)
        XCTAssertLessThanOrEqual(ramped.max() ?? .infinity, 3.5 * (1 + 1e-9))
    }

    func testNoCellIsWiderThanTheBaseCell() throws {
        let (lines, _) = try grid(patch())
        for axis in 0..<3 {
            let widest = zip(lines.metersLines[axis], lines.metersLines[axis].dropFirst()).map { $1 - $0 }.max() ?? 0
            XCTAssertLessThanOrEqual(widest, lines.baseCellMeters * (1 + 1e-9), "axis \(axis)")
        }
    }

    // MARK: - Minimum cells

    /// 1.575 mm of substrate under a 7 mm cell used to be a single cell.
    func testThinSubstrateGetsItsMinimumCells() throws {
        let (lines, _) = try grid(patch())
        let z = millimetres(lines, .z)
        let bottom = try XCTUnwrap(z.firstIndex { abs($0) < 1e-9 })
        let top = try XCTUnwrap(z.firstIndex { abs($0 - h) < 1e-9 })
        XCTAssertGreaterThanOrEqual(top - bottom, 4)
    }

    /// A 3 mm feed strip on a 7 mm grid gets cells no wider than a third of it.
    func testMetalStripGetsItsMinimumCells() throws {
        var state = patch(thirds: false)
        var feed = CADBody(
            name: "Feed line",
            primitive: .sheet(SheetSpec(
                width: Expression(3), depth: Expression((board - patchL) / 2),
                begin: Expression(h), end: Expression(h), normal: .z
            )),
            materialID: MaterialLibrary.pecID,
            priority: 2
        )
        feed.transform.position = Vector3Expression(Vec3(x: 0, y: -(board + patchL) / 4, z: 0))
        state.bodies.append(feed)

        let (lines, _) = try grid(state)
        let x = millimetres(lines, .x)
        let across = zip(x, x.dropFirst()).filter { $0 >= -1.5 - 1e-9 && $1 <= 1.5 + 1e-9 }
        XCTAssertGreaterThanOrEqual(across.count, 3)
        XCTAssertLessThanOrEqual(across.map { $1 - $0 }.max() ?? .infinity, 1 + 1e-9)
    }

    /// A 6 mm dipole feed gap on a 15 mm grid used to be a single cell.
    func testFeedGapGetsItsMinimumCells() throws {
        var state = CADModelState(name: "Dipole", lengthUnit: .millimeter)
        state.bodies = [-1.0, 1.0].map { sign in
            CADBody(
                name: sign > 0 ? "Arm+Y" : "Arm-Y",
                primitive: .cylinder(CylinderSpec(
                    radius: Expression(3),
                    begin: Expression(sign > 0 ? 3 : -59),
                    end: Expression(sign > 0 ? 59 : -3),
                    axis: .y
                )),
                materialID: MaterialLibrary.pecID
            )
        }
        state.simulation.frequency = FrequencyRange(minimumHertz: 0.8e9, maximumHertz: 2.0e9)
        state.simulation.mesh = MeshSettings(cellsPerWavelength: 10)
        state.simulation.ports = [
            SimulationPort(
                name: "Feed",
                begin: Vector3Expression(x: Expression(0), y: Expression(-3), z: Expression(0)),
                end: Vector3Expression(x: Expression(0), y: Expression(3), z: Expression(0)),
                direction: .y,
                impedanceOhm: 50
            )
        ]

        let (lines, resolved) = try grid(state)
        let port = try XCTUnwrap(resolved.simulation.ports.first)
        XCTAssertEqual(LumpedPortExtension.gridEdges(for: port, unit: state.lengthUnit, lines: lines).count, 2)
    }

    // MARK: - Thin metal

    /// 35 µm copper drawn as boxes used to put a line on both faces of each
    /// foil: 35 µm cells, and a time step some forty times too short.
    func testThinCopperIsMeshedOnOnePlane() throws {
        let foil = 0.035, height = 1.6, side = 40.0
        var state = CADModelState(name: "Board", lengthUnit: .millimeter)
        state.bodies = [
            CADBody(
                name: "Substrate",
                primitive: .box(BoxSpec(
                    beginX: Expression(-side / 2), endX: Expression(side / 2),
                    beginY: Expression(-side / 2), endY: Expression(side / 2),
                    beginZ: Expression(0), endZ: Expression(height)
                )),
                materialID: MaterialLibrary.fr4ID,
                priority: 0
            ),
            CADBody(
                name: "Trace",
                primitive: .sheet(SheetSpec(
                    width: Expression(3), depth: Expression(side),
                    begin: Expression(0), end: Expression(foil), normal: .z
                )),
                materialID: MaterialLibrary.copperID,
                priority: 1
            ),
            CADBody(
                name: "Ground",
                primitive: .sheet(SheetSpec(
                    width: Expression(side), depth: Expression(side),
                    begin: Expression(height), end: Expression(height + foil), normal: .z
                )),
                materialID: MaterialLibrary.copperID,
                priority: 1
            )
        ]
        state.simulation.frequency = FrequencyRange(minimumHertz: 2.0e9, maximumHertz: 3.0e9)
        state.simulation.mesh = MeshSettings(cellsPerWavelength: 10)
        state.simulation.ports = [
            SimulationPort(
                name: "Feed",
                begin: Vector3Expression(x: Expression(0), y: Expression(side / 2 - 2), z: Expression(foil)),
                end: Vector3Expression(x: Expression(0), y: Expression(side / 2 - 2), z: Expression(height)),
                direction: .z,
                impedanceOhm: 50
            )
        ]

        let (lines, resolved) = try grid(state)
        let z = millimetres(lines, .z)
        XCTAssertTrue(hasLine(z, at: 0), "the trace is meshed on the substrate's face")
        XCTAssertTrue(hasLine(z, at: height), "and so is the ground")
        XCTAssertFalse(z.contains { $0 > 1e-9 && $0 < 0.1 }, "no line within or just past the trace's foil")
        XCTAssertFalse(z.contains { $0 > height + 1e-9 && $0 < height + 0.1 }, "nor the ground's")
        XCTAssertGreaterThan(zip(z, z.dropFirst()).map { $1 - $0 }.min() ?? 0, 0.1)

        // The port drawn from the trace's top face starts on its plane.
        let port = try XCTUnwrap(resolved.simulation.ports.first)
        let edges = LumpedPortExtension.gridEdges(for: port, unit: state.lengthUnit, lines: lines)
        let first = try XCTUnwrap(edges.first), last = try XCTUnwrap(edges.last)
        XCTAssertEqual(z[first.pos.2], 0, accuracy: 1e-9)
        XCTAssertEqual(z[last.pos.2 + 1], height, accuracy: 1e-9)
    }

    // MARK: - Thirds rule

    /// The patch's +X edge sits a third of the way into its cell from the
    /// metal side, and the metal's last edges are on the inner line.
    func testThirdsRulePutsAPatchEdgeAThirdIntoItsCell() throws {
        let state = patch()
        let (lines, resolved) = try grid(state)
        let x = millimetres(lines, .x)
        let edge = patchW / 2
        XCTAssertFalse(x.contains { abs($0 - edge) < 1e-6 }, "no line on the edge itself")

        let outerIndex = try XCTUnwrap(x.firstIndex { $0 > edge })
        let inner = x[outerIndex - 1], outer = x[outerIndex]
        let cell = outer - inner
        XCTAssertEqual(edge - inner, cell / 3, accuracy: 1e-6, "a third of the cell inside the metal")
        XCTAssertEqual(outer - edge, 2 * cell / 3, accuracy: 1e-6, "two thirds outside")

        var warnings: [String] = []
        let claimed = ZeroThicknessConductors.edges(
            bodies: resolved.bodies,
            materials: state.materials,
            unit: state.lengthUnit,
            lines: lines,
            maximumHertz: state.simulation.frequency.maximumHertz,
            warnings: &warnings
        )
        let plane = try XCTUnwrap(millimetres(lines, .z).firstIndex { abs($0 - h) < 1e-9 })
        let y = nearestIndex(lines.metersLines[1], 0)
        XCTAssertTrue(claimed.contains { $0.direction == 1 && $0.pos == (outerIndex - 1, y, plane) }, "inner line is metal")
        XCTAssertFalse(claimed.contains { $0.direction == 1 && $0.pos == (outerIndex, y, plane) }, "outer line is not")
    }

    func testWithoutTheThirdsRuleTheEdgeGetsItsLine() throws {
        let (lines, _) = try grid(patch(thirds: false))
        XCTAssertTrue(hasLine(millimetres(lines, .x), at: patchW / 2))
    }

    /// The ground ends where the substrate does, and the substrate's line on
    /// that edge would split the ground's thirds cell: the edge keeps a line.
    func testThirdsRuleYieldsToALineAnotherBodyNeeds() throws {
        let (lines, _) = try grid(patch())
        XCTAssertTrue(hasLine(millimetres(lines, .x), at: board / 2))
    }
}
