import XCTest
import osasfom_cadCore
@testable import osasfom_cadSolver

/// How a patch's and a dipole's resonances move as the mesh is refined.
///
/// A study, not a check: it asserts nothing beyond each run producing a
/// spectrum, takes the better part of an hour in release, and so only runs
/// when asked for:
///
///     OSASFOM_MESH_STUDY=1 swift test -c release --filter MeshConvergenceStudy
///
/// Each resonance is the deepest point of |S11|, re-swept finely around the
/// coarse minimum and placed by a parabola through the three lowest samples.
@MainActor
final class MeshConvergenceStudy: XCTestCase {

    private struct Row {
        let label: String
        let cellsPerWavelength: Double
        let cells: Int
        let steps: Int?
        let seconds: Double
        let hertz: Double
        let depthDb: Double
    }

    private let history = RunHistoryStore(
        directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("osasfom-mesh-study-\(UUID().uuidString)")
    )

    private func requireOptIn() throws {
        guard ProcessInfo.processInfo.environment["OSASFOM_MESH_STUDY"] != nil else {
            throw XCTSkip("Set OSASFOM_MESH_STUDY=1 to run the mesh convergence study.")
        }
    }

    // MARK: - Models

    /// Balanis's 2.42 GHz design on 1.575 mm of RT5880 (εr 2.2, tan δ 0.0009),
    /// zero-thickness PEC patch and ground, probe feed at the 50 Ω point.
    private func patch(cellsPerWavelength: Double, thirds: Bool) -> CADModelState {
        let h = 1.575, width = 48.97, length = 40.98, board = 68.0
        var state = CADModelState(name: "Patch", lengthUnit: .millimeter)
        var substrate = MaterialDefinition(name: "RT5880", color: .neutralGray, epsilonR: 2.2)
        substrate.setLossTangent(0.0009, atHertz: 10e9)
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
            sheet("Patch", width: width, depth: length, at: h)
        ]
        state.simulation.frequency = FrequencyRange(minimumHertz: 2.1e9, maximumHertz: 2.8e9)
        state.simulation.mesh = MeshSettings(cellsPerWavelength: cellsPerWavelength, thirdsRuleOnMetalEdges: thirds)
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

    /// A thin half-wave dipole near 1 GHz: PEC arms of radius 1 mm, 70 mm
    /// each, either side of a 2 mm gap, fed at 73 Ω.
    private func dipole(cellsPerWavelength: Double) -> CADModelState {
        let arm = 70.0, gap = 2.0, radius = 1.0
        var state = CADModelState(name: "Dipole", lengthUnit: .millimeter)
        state.bodies = [1.0, -1.0].map { sign in
            CADBody(
                name: sign > 0 ? "Arm+Y" : "Arm-Y",
                primitive: .cylinder(CylinderSpec(
                    radius: Expression(radius),
                    begin: Expression(sign > 0 ? gap / 2 : -(gap / 2 + arm)),
                    end: Expression(sign > 0 ? gap / 2 + arm : -gap / 2),
                    axis: .y
                )),
                materialID: MaterialLibrary.pecID
            )
        }
        state.simulation.frequency = FrequencyRange(minimumHertz: 0.8e9, maximumHertz: 1.3e9)
        state.simulation.mesh = MeshSettings(cellsPerWavelength: cellsPerWavelength)
        state.simulation.ports = [
            SimulationPort(
                name: "Feed",
                begin: Vector3Expression(x: Expression(0), y: Expression(-gap / 2), z: Expression(0)),
                end: Vector3Expression(x: Expression(0), y: Expression(gap / 2), z: Expression(0)),
                direction: .y,
                impedanceOhm: 73
            )
        ]
        return state
    }

    // MARK: - Measurement

    private func resonance(of state: CADModelState, label: String) async throws -> Row {
        let runner = SimulationRunner(historyStore: history)
        runner.spectrumPointCount = 121
        let start = Date()
        await (try runner.run(document: CADDocument(state: state))).value
        let seconds = Date().timeIntervalSince(start)

        let coarse = try XCTUnwrap(runner.s11Spectrum.min { $0.decibels < $1.decibels })
        let band = state.simulation.frequency
        let step = (band.maximumHertz - band.minimumHertz) / 120
        runner.spectrumPointCount = 201
        runner.setPlotRange(minimumHertz: coarse.hertz - 2 * step, maximumHertz: coarse.hertz + 2 * step)

        let fine = runner.s11Spectrum
        let index = try XCTUnwrap(fine.indices.min { fine[$0].decibels < fine[$1].decibels })
        var hertz = fine[index].hertz
        if index > 0, index + 1 < fine.count {
            let (a, b, c) = (fine[index - 1].decibels, fine[index].decibels, fine[index + 1].decibels)
            let curvature = a - 2 * b + c
            if curvature > 0 {
                hertz += 0.5 * (a - c) / curvature * (fine[index + 1].hertz - fine[index].hertz)
            }
        }

        var steps: Int?
        if case .energyDecay(_, let atStep)? = runner.completionReason { steps = atStep }
        let row = Row(
            label: label,
            cellsPerWavelength: state.simulation.mesh.cellsPerWavelength,
            cells: runner.gridSize.0 * runner.gridSize.1 * runner.gridSize.2,
            steps: steps,
            seconds: seconds,
            hertz: hertz,
            depthDb: fine[index].decibels
        )
        print("study: \(format(row))")
        return row
    }

    private func format(_ row: Row) -> String {
        func pad(_ text: String, _ width: Int) -> String {
            String(repeating: " ", count: max(0, width - text.count)) + text
        }
        return row.label.padding(toLength: 14, withPad: " ", startingAt: 0)
            + pad(String(format: "%.0f", row.cellsPerWavelength), 8)
            + pad("\(row.cells)", 10)
            + pad(row.steps.map { "\($0)" } ?? "cap", 9)
            + pad(String(format: "%.0f s", row.seconds), 9)
            + pad(String(format: "%.4f GHz", row.hertz / 1e9), 14)
            + pad(String(format: "%.2f dB", row.depthDb), 11)
    }

    private func report(_ title: String, _ rows: [Row]) {
        print("\nstudy: === \(title) ===")
        print("study: case          cells/λ     cells    steps     time      resonance      |S11|")
        for row in rows { print("study: \(format(row))") }
    }

    // MARK: - Studies

    func testPatchResonanceConvergence() async throws {
        try requireOptIn()
        var rows: [Row] = []
        for thirds in [false, true] {
            for cellsPerWavelength in [10.0, 15, 20, 30] {
                rows.append(try await resonance(
                    of: patch(cellsPerWavelength: cellsPerWavelength, thirds: thirds),
                    label: thirds ? "thirds rule" : "line on edge"
                ))
            }
        }
        report("Patch 48.97 × 40.98 mm on 1.575 mm RT5880, Balanis design 2.42 GHz", rows)
    }

    func testDipoleResonanceConvergence() async throws {
        try requireOptIn()
        var rows: [Row] = []
        for cellsPerWavelength in [10.0, 20, 30, 45] {
            rows.append(try await resonance(of: dipole(cellsPerWavelength: cellsPerWavelength), label: "dipole"))
        }
        report("Dipole, 2 × 70 mm arms, radius 1 mm, 2 mm gap, 73 Ω", rows)
    }
}
