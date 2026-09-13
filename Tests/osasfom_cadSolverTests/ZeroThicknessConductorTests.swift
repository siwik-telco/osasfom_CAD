import XCTest
import osasfom_cadCore
@testable import osasfom_cadSolver

/// Infinitely thin perfect conductors — the natural way to draw a PCB antenna,
/// and what `ShapeContainment` keeps sheets as on purpose so `snapToBodyEdges`
/// can land a grid line on them.
///
/// They used to be invisible to the physics. `calcEffMatPos` averages material
/// over cell *volumes*, and a surface has none: probing a patch drawn this way
/// gave σ = 1e7 exactly on the plane and 0 one nanometre off it, while the
/// quarter-cell sampler only ever asks at quarter-cell offsets. A patch fed
/// against one reflected everything — S11 flat at -0.01 dB across the band,
/// the signature of a port driving a resistor sitting in plain dielectric.
///
/// They are now imposed the standard way instead: tangential E vanishes on a
/// perfect conductor, so the edges lying in the sheet's plane are forced to
/// zero.
final class ZeroThicknessConductorTests: XCTestCase {

    private let h = 1.575, patchW = 48.97, patchL = 40.98, board = 68.0

    private func makeState(rotated: Bool = false) -> CADModelState {
        var state = CADModelState(name: "Patch", lengthUnit: .millimeter)
        var patch = CADBody(
            name: "Patch",
            primitive: .sheet(SheetSpec(
                width: Expression(patchW), depth: Expression(patchL),
                begin: Expression(h), end: Expression(h), normal: .z
            )),
            materialID: MaterialLibrary.pecID,
            priority: 2
        )
        if rotated { patch.transform.rotationDegrees = Vector3Expression(Vec3(x: 0, y: 20, z: 0)) }

        state.bodies = [
            CADBody(
                name: "Substrate",
                primitive: .box(BoxSpec(
                    beginX: Expression(-board / 2), endX: Expression(board / 2),
                    beginY: Expression(-board / 2), endY: Expression(board / 2),
                    beginZ: Expression(0), endZ: Expression(h)
                )),
                materialID: MaterialLibrary.fr4ID,
                priority: 0
            ),
            CADBody(
                name: "Ground",
                primitive: .sheet(SheetSpec(
                    width: Expression(board), depth: Expression(board),
                    begin: Expression(0), end: Expression(0), normal: .z
                )),
                materialID: MaterialLibrary.pecID,
                priority: 2
            ),
            patch
        ]
        state.simulation.domain = DomainSettings(mode: .automatic, padding: Vector3Expression(Vec3(repeating: 62)))
        state.simulation.frequency = FrequencyRange(minimumHertz: 2.0e9, maximumHertz: 2.9e9)
        state.simulation.mesh = MeshSettings(
            cellsPerWavelength: 10,
            fixedLinesZ: [Expression(h / 4), Expression(h / 2), Expression(3 * h / 4)]
        )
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

    private func edges(_ state: CADModelState, warnings: inout [String]) throws
        -> [(direction: Int, pos: (Int, Int, Int))] {
        let resolved = ModelResolver.resolve(state)
        XCTAssertEqual(resolved.errorCount, 0, "\(resolved.diagnostics.errors)")
        let lines = try XCTUnwrap(
            GridMesher.makeDiscLines(resolved: resolved, setup: state.simulation, unit: state.lengthUnit)
        )
        return ZeroThicknessConductors.edges(
            bodies: resolved.bodies,
            materials: state.materials,
            unit: state.lengthUnit,
            lines: lines,
            maximumHertz: state.simulation.frequency.maximumHertz,
            warnings: &warnings
        )
    }

    /// Both sheets must claim edges, and only in-plane ones: a conductor
    /// constrains the *tangential* field, never the normal component.
    func testSheetsClaimTheirInPlaneEdges() throws {
        var warnings: [String] = []
        let edges = try edges(makeState(), warnings: &warnings)

        XCTAssertTrue(warnings.isEmpty, "\(warnings)")
        XCTAssertGreaterThan(edges.count, 100, "a 49x41 mm patch and a 68 mm ground cover many edges")
        XCTAssertTrue(
            edges.allSatisfy { $0.direction != 2 },
            "both sheets have a Z normal, so no Z-directed edge is tangential to them"
        )
        // Both in-plane directions are represented.
        XCTAssertTrue(edges.contains { $0.direction == 0 })
        XCTAssertTrue(edges.contains { $0.direction == 1 })
    }

    /// A body the solver cannot represent must say so rather than vanish. A
    /// tilted plane does not lie along grid edges, and staircasing it silently
    /// would be worse than declining.
    func testRotatedSheetIsReportedRatherThanSilentlyDropped() throws {
        var warnings: [String] = []
        _ = try edges(makeState(rotated: true), warnings: &warnings)

        XCTAssertEqual(warnings.count, 1)
        let warning = try XCTUnwrap(warnings.first)
        XCTAssertTrue(warning.contains("Patch"), warning)
        XCTAssertTrue(warning.contains("rotated"), warning)
    }

    /// End to end: the patch has to actually radiate. Before this, S11 was
    /// flat within 0.1 dB of zero across the whole band.
    @MainActor
    func testSheetPatchActuallyResonates() async throws {
        var state = makeState()
        state.simulation.solver.maximumTimeSteps = 40_000
        let runner = SimulationRunner()
        runner.spectrumPointCount = 91
        await (try runner.run(document: CADDocument(state: state))).value

        let deepest = try XCTUnwrap(runner.s11Spectrum.min { $0.decibels < $1.decibels })
        XCTAssertLessThan(
            deepest.decibels, -6,
            "a fed patch built from sheets must resonate; deepest was \(deepest.decibels) dB "
                + "at \(deepest.hertz / 1e9) GHz"
        )
        for point in runner.s11Spectrum {
            XCTAssertLessThanOrEqual(point.decibels, 0.01, "passivity at \(point.hertz / 1e9) GHz")
        }
    }

    // MARK: - Conductors other than PEC

    /// A sheet assigned Copper — what most people pick for PCB metal — used to
    /// get no edges, and had no volume for the material path to find, so it
    /// vanished from the simulation without a word. It must be imposed
    /// exactly like PEC.
    func testCopperSheetsClaimTheSameEdgesAsPEC() throws {
        func key(_ edge: (direction: Int, pos: (Int, Int, Int))) -> String {
            "\(edge.direction):\(edge.pos.0),\(edge.pos.1),\(edge.pos.2)"
        }

        var pecWarnings: [String] = []
        let pec = try edges(makeState(), warnings: &pecWarnings)

        var copperState = makeState()
        for index in copperState.bodies.indices where copperState.bodies[index].materialID == MaterialLibrary.pecID {
            copperState.bodies[index].materialID = MaterialLibrary.copperID
        }
        var copperWarnings: [String] = []
        let copper = try edges(copperState, warnings: &copperWarnings)

        XCTAssertTrue(copperWarnings.isEmpty, "\(copperWarnings)")
        XCTAssertFalse(copper.isEmpty)
        XCTAssertEqual(Set(copper.map(key)), Set(pec.map(key)))
    }

    /// A surface of no thickness cannot hold a dielectric, so a zero-thickness
    /// FR-4 sheet has nothing to add — but that has to be said rather than
    /// discovered later from a result that quietly ignores it.
    func testNonConductingSheetIsReportedRatherThanSilentlyIgnored() throws {
        // Lines exactly on the patch's edges in both models: with the thirds
        // rule on, the coverlay's own lines would override it in only one.
        var plain = makeState()
        plain.simulation.mesh.thirdsRuleOnMetalEdges = false
        var baselineWarnings: [String] = []
        let baseline = try edges(plain, warnings: &baselineWarnings)

        var state = plain
        // Same outline as the patch, so the mesh — and every other edge — is
        // unchanged.
        state.bodies.append(
            CADBody(
                name: "Coverlay",
                primitive: .sheet(SheetSpec(
                    width: Expression(patchW), depth: Expression(patchL),
                    begin: Expression(h), end: Expression(h), normal: .z
                )),
                materialID: MaterialLibrary.fr4ID,
                priority: 1
            )
        )
        var warnings: [String] = []
        let withSheet = try edges(state, warnings: &warnings)

        XCTAssertEqual(withSheet.count, baseline.count, "an FR-4 sheet must not claim edges")
        XCTAssertEqual(warnings.count, 1)
        let warning = try XCTUnwrap(warnings.first)
        XCTAssertTrue(warning.contains("Coverlay"), warning)
        XCTAssertTrue(warning.contains("not a conductor"), warning)
    }

    /// The line between "conducts like PEC" and "does not" is σ/ωε at the top
    /// of the band: metals qualify, everything else in the library does not.
    func testConductorClassificationFollowsTheLossTangentAtTheTopOfTheBand() {
        let library = Dictionary(uniqueKeysWithValues: MaterialLibrary.defaults().map { ($0.id, $0) })
        let top = 5e9

        for id in [MaterialLibrary.pecID, MaterialLibrary.copperID, MaterialLibrary.aluminumID] {
            let material = library[id]
            XCTAssertTrue(material?.actsAsPerfectElectricConductor(upToHertz: top) == true, material?.name ?? "")
        }
        for id in [MaterialLibrary.vacuumID, MaterialLibrary.fr4ID, MaterialLibrary.rogers4003CID, MaterialLibrary.ptfeID] {
            let material = library[id]
            XCTAssertTrue(material?.actsAsPerfectElectricConductor(upToHertz: top) == false, material?.name ?? "")
        }

        let resistive = MaterialDefinition(name: "Resistive film", color: .neutralGray, electricConductivity: 1e3)
        XCTAssertFalse(resistive.actsAsPerfectElectricConductor(upToHertz: top))
        let pmc = MaterialDefinition(name: "PMC", color: .neutralGray, kind: .perfectMagneticConductor)
        XCTAssertFalse(pmc.actsAsPerfectElectricConductor(upToHertz: top))
    }

    // MARK: - Boolean steps

    /// The claimed edges, keyed as `key` makes them, with the grid they sit on.
    private func claimedEdges(_ state: CADModelState) throws -> (
        edges: [(direction: Int, pos: (Int, Int, Int))],
        keys: Set<String>,
        lines: GridMesher.Lines
    ) {
        var warnings: [String] = []
        let claimed = try edges(state, warnings: &warnings)
        XCTAssertTrue(warnings.isEmpty, "\(warnings)")
        let lines = try XCTUnwrap(
            GridMesher.makeDiscLines(resolved: ModelResolver.resolve(state), setup: state.simulation, unit: state.lengthUnit)
        )
        return (claimed, Set(claimed.map { key($0.direction, $0.pos) }), lines)
    }

    private func key(_ direction: Int, _ pos: (Int, Int, Int)) -> String {
        "\(direction):\(pos.0),\(pos.1),\(pos.2)"
    }

    /// Index of the grid line at `millimetres` on `axis`, which must exist.
    private func line(_ lines: GridMesher.Lines, _ axis: Axis, _ millimetres: Double) -> Int {
        let axisLines = lines.metersLines[axisIndex(axis)]
        let index = nearestIndex(axisLines, millimetres / 1000)
        XCTAssertEqual(
            axisLines[index] * 1000, millimetres, accuracy: 1e-9,
            "expected a line at \(axis.displayName) = \(millimetres) mm"
        )
        return index
    }

    /// Without boolean steps a sheet claims exactly the edges it always did:
    /// every edge within its rectangle, boundary lines included.
    func testSheetWithoutBooleansClaimsExactlyItsRectangle() throws {
        let (_, claimed, lines) = try claimedEdges(makeState())
        let xs = lines.metersLines[0].map { $0 * 1000 }
        let ys = lines.metersLines[1].map { $0 * 1000 }

        func rectangle(halfWidth: Double, halfDepth: Double, z: Double) -> Set<String> {
            let k = line(lines, .z, z)
            func inX(_ value: Double) -> Bool { abs(value) <= halfWidth + 1e-9 }
            func inY(_ value: Double) -> Bool { abs(value) <= halfDepth + 1e-9 }
            var keys = Set<String>()
            for i in 0..<(xs.count - 1) where inX(xs[i]) && inX(xs[i + 1]) {
                for j in ys.indices where inY(ys[j]) { keys.insert(key(0, (i, j, k))) }
            }
            for j in 0..<(ys.count - 1) where inY(ys[j]) && inY(ys[j + 1]) {
                for i in xs.indices where inX(xs[i]) { keys.insert(key(1, (i, j, k))) }
            }
            return keys
        }

        let expected = rectangle(halfWidth: board / 2, halfDepth: board / 2, z: 0)
            .union(rectangle(halfWidth: patchW / 2, halfDepth: patchL / 2, z: h))
        XCTAssertEqual(claimed, expected)
    }

    /// A slot cut by Subtract must be missing from the metal, rim kept. The
    /// outline used to be the bounding box, so every edge inside it was metal
    /// and the slot simply was not there.
    func testSubtractedSlotIsCutOutOfTheSheet() throws {
        var state = makeState()
        let patch = try XCTUnwrap(state.bodies.firstIndex { $0.name == "Patch" })
        // A 4 × 30 mm slot drawn as a sheet in the patch's own plane, centred
        // on x = 10 mm. The fixed line at x = 10 puts a node inside it.
        state.bodies[patch].booleans = [
            BooleanOperation(
                kind: .subtract,
                primitive: .sheet(SheetSpec(
                    width: Expression(4), depth: Expression(30),
                    begin: Expression(h), end: Expression(h), normal: .z
                )),
                transform: BodyTransform(position: Vector3Expression(Vec3(x: 10, y: 0, z: 0)))
            )
        ]
        state.simulation.mesh.fixedLinesX = [Expression(10)]
        // Rim lines exactly on the cut, so the edges around it can be named.
        state.simulation.mesh.thirdsRuleOnMetalEdges = false
        state.simulation.mesh.minimumCellsPerMetalFeature = 1

        let (_, claimed, lines) = try claimedEdges(state)
        let z = line(lines, .z, h)
        let x8 = line(lines, .x, 8), x10 = line(lines, .x, 10), x12 = line(lines, .x, 12)
        XCTAssertEqual(x10, x8 + 1, "one cell either side of the slot's middle line")
        XCTAssertEqual(x12, x10 + 1)
        // The y edge leaving the slot's lower rim runs inside the slot, and so
        // does the node it reaches.
        let yRim = line(lines, .y, -15)
        let yInside = yRim + 1
        XCTAssertLessThan(lines.metersLines[1][yInside], 0.015, "a node inside the slot")

        XCTAssertFalse(claimed.contains(key(1, (x10, yRim, z))), "the middle of the slot is not metal")
        XCTAssertTrue(claimed.contains(key(1, (x8, yRim, z))), "its rim is")
        XCTAssertTrue(claimed.contains(key(1, (x12, yRim, z))), "on both sides")
        XCTAssertFalse(claimed.contains(key(0, (x8, yInside, z))), "edges across the slot are cut")
        XCTAssertFalse(claimed.contains(key(0, (x10, yInside, z))))

        XCTAssertTrue(claimed.contains(key(0, (x8 - 1, yInside, z))), "the patch beside the slot is untouched")
        XCTAssertTrue(claimed.contains(key(0, (x12, yInside, z))))
        XCTAssertTrue(claimed.contains(key(1, (x10, line(lines, .y, 15), z))), "and so is the patch past its end")
    }

    /// A feed line joined with Add must add exactly itself. The bounding box of
    /// patch and feed used to be filled solid — and a solid tool like this one
    /// stretched that box off the surface, putting the sheet on the wrong plane.
    func testAddedFeedLineJoinsTheSheetWithoutFillingItsBoundingBox() throws {
        var state = makeState()
        let patch = try XCTUnwrap(state.bodies.firstIndex { $0.name == "Patch" })
        // A 3 mm strip from the board edge up to the patch, drawn as a solid
        // straddling the patch plane by half a millimetre either side.
        state.bodies[patch].booleans = [
            BooleanOperation(
                kind: .add,
                primitive: .box(BoxSpec(
                    beginX: Expression(-1.5), endX: Expression(1.5),
                    beginY: Expression(-board / 2), endY: Expression(-patchL / 2),
                    beginZ: Expression(h - 0.5), endZ: Expression(h + 0.5)
                ))
            )
        ]

        // Lines exactly on the strip's edges, so the edges around it can be named.
        state.simulation.mesh.thirdsRuleOnMetalEdges = false
        state.simulation.mesh.minimumCellsPerMetalFeature = 1
        let (edges, claimed, lines) = try claimedEdges(state)
        let ground = line(lines, .z, 0), surface = line(lines, .z, h)
        XCTAssertNotEqual(line(lines, .z, h - 0.5), surface, "the solid puts lines off the patch plane")
        XCTAssertTrue(
            edges.allSatisfy { $0.pos.2 == ground || $0.pos.2 == surface },
            "every edge lies on the ground or the patch plane, none on the added solid's faces"
        )

        // A node alongside the feed, below the patch.
        let yFeed = line(lines, .y, -board / 2) + 1
        XCTAssertLessThan(lines.metersLines[1][yFeed] * 1000, -patchL / 2, "a node below the patch")
        let xFeed = line(lines, .x, 0)
        let xBeside = line(lines, .x, 1.5) + 1
        XCTAssertLessThan(lines.metersLines[0][xBeside + 1] * 1000, patchW / 2, "beside the feed, within the patch's width")

        XCTAssertTrue(claimed.contains(key(0, (xFeed, yFeed, surface))), "the feed line is metal")
        XCTAssertFalse(claimed.contains(key(0, (xBeside, yFeed, surface))), "beside it, below the patch, is not")
        XCTAssertTrue(claimed.contains(key(0, (xBeside, line(lines, .y, 6.18), surface))), "the patch itself still is")
    }
}
