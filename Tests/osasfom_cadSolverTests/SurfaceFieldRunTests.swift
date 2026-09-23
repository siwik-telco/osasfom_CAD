import XCTest
import osasfom_cadCore
@testable import osasfom_cadSolver

/// End-to-end surface fields: a real FDTD run, read back on the antenna's own
/// metal. The geometry tests pin which faces are found; this pins that what
/// is recorded on them is the physics.
@MainActor
final class SurfaceFieldRunTests: XCTestCase {

    private let armLength = 68.0
    private let gap = 6.0
    private let stripWidth = 16.0

    /// A half-wave strip dipole at 1 GHz, in the z = 0 plane.
    ///
    /// Zero thickness on purpose: an infinitely thin conductor occupies no
    /// volume, so it is invisible to material averaging and exists only as
    /// forced edges. It is the case a surface finder is most likely to get
    /// wrong, and the one a patch antenna is actually built from.
    ///
    /// Its current distribution is the textbook one — a maximum at the feed
    /// falling as cos(kz) to a null at each tip — which is what the map has
    /// to reproduce.
    private func makeDipoleDocument(surfaceFields: SurfaceFieldSettings) -> CADDocument {
        var state = CADModelState(name: "Strip dipole", lengthUnit: .millimeter)

        func arm(_ name: String, centreY: Double) -> CADBody {
            CADBody(
                name: name,
                primitive: .sheet(SheetSpec(
                    width: Expression(stripWidth),
                    depth: Expression(armLength),
                    begin: Expression(0),
                    end: Expression(0),
                    normal: .z
                )),
                transform: BodyTransform(
                    position: Vector3Expression(
                        x: Expression(0),
                        y: Expression(centreY),
                        z: Expression(0)
                    )
                ),
                materialID: MaterialLibrary.pecID
            )
        }

        state.bodies = [
            arm("Arm+Y", centreY: gap / 2 + armLength / 2),
            arm("Arm-Y", centreY: -(gap / 2 + armLength / 2))
        ]
        // Padding has to clear the absorbing layer, which is eight cells
        // thick and so scales with the mesh: 16 cells per wavelength puts the
        // base cell near 14 mm and the layer near 115 mm, which 180 mm of
        // padding clears with room to spare.
        state.simulation.domain = DomainSettings(
            mode: .automatic,
            padding: Vector3Expression(Vec3(repeating: 180))
        )
        state.simulation.frequency = FrequencyRange(minimumHertz: 0.7e9, maximumHertz: 1.3e9)
        state.simulation.mesh = MeshSettings(cellsPerWavelength: 16)
        state.simulation.ports = [
            SimulationPort(
                name: "Feed",
                begin: Vector3Expression(x: Expression(0), y: Expression(-gap / 2), z: Expression(0)),
                end: Vector3Expression(x: Expression(0), y: Expression(gap / 2), z: Expression(0)),
                direction: .y,
                impedanceOhm: 73
            )
        ]
        state.simulation.solver.maximumTimeSteps = 2500
        state.simulation.surfaceFields = surfaceFields
        return CADDocument(state: state)
    }

    func testStripDipoleCurrentPeaksAtTheFeedAndFallsAwayTowardTheTips() async throws {
        let document = makeDipoleDocument(
            surfaceFields: SurfaceFieldSettings(isEnabled: true, frequenciesHertz: [1.0e9])
        )
        let runner = SimulationRunner()
        await (try runner.run(document: document)).value

        let map = try XCTUnwrap(runner.surfaceFieldMaps.first, "a surface-field map should have been produced")
        XCTAssertEqual(map.hertz, 1.0e9)
        XCTAssertFalse(map.isEmpty, "a zero-thickness conductor must still be found")
        XCTAssertTrue(
            map.samples.allSatisfy(\.isTwoSided),
            "an infinitely thin sheet has free space on both sides of every face"
        )

        // Grouped by the row of cell faces they belong to, ordered from the
        // feed outward. Fixed geometric bands do not survive a change of
        // mesh — the rows land where the grid puts them, and a band between
        // two of them is empty, which averages to zero and makes every
        // comparison below pass for the wrong reason.
        let tip = (gap / 2 + armLength) / 1000
        let rows = Dictionary(grouping: map.samples.indices) { index in
            // Rounded, because the two arms' rows mirror each other and
            // floating point will not make them identical.
            ((abs(map.samples[index].center.y) / tip) * 1000).rounded()
        }
        .sorted { $0.key < $1.key }

        XCTAssertGreaterThanOrEqual(rows.count, 4, "too few rows of faces along the arm to read a profile")

        func profile(_ values: [Double]) -> [Double] {
            rows.map { row in row.value.reduce(0) { $0 + values[$1] } / Double(row.value.count) }
        }

        let current = profile(map.surfaceCurrent)
        let field = profile(map.electricField)
        // A half-wave dipole's current is I₀cos(kz): largest at the feed and
        // falling all the way to the tip. Asserted on every consecutive pair
        // rather than on the two ends, which is the whole shape and cannot be
        // satisfied by a single outlier.
        for index in 1..<current.count {
            XCTAssertLessThan(
                current[index], current[index - 1],
                "surface current must fall monotonically from the feed to the tip — "
                    + "row \(index) broke it in \(current)"
            )
        }

        // The ideal cos taper over these rows would be about 4:1. A strip
        // this fat (0.05λ) on a mesh this coarse flattens it, so the test
        // asks only that the fall is unmistakable rather than pinning a
        // number the mesh decides.
        XCTAssertLessThan(
            current.last!, 0.6 * current.first!,
            "the current at the tip must be well below the feed's, not merely lower"
        )

        // E is the complement: the charge piles up where the current runs
        // out, so the tip is the maximum of the whole profile. Near the feed
        // E rises again — that is the source gap's own field, not the
        // antenna's — which is why this is a maximum test and not a
        // monotonicity one.
        XCTAssertEqual(
            field.firstIndex(of: field.max()!), field.count - 1,
            "E must peak at the tip, a quarter wavelength from the current maximum — \(field)"
        )
        XCTAssertGreaterThan(
            field.last!, 2 * field.min()!,
            "the tip's field must stand out from the minimum, not edge past it"
        )

        assertFieldsCanBeRestatedAtAChosenDriveLevel(map)
    }

    /// Asserted on the same run rather than its own: an FDTD solve is minutes,
    /// and this is a property of the map that run produced.
    ///
    /// Recording the port's power is what turns an arbitrary-unit
    /// distribution into volts per metre. Both DFTs use the same unnormalized
    /// convention, so the excitation pulse's own spectrum cancels in E/√P —
    /// which is what makes the restatement exact rather than approximate.
    private func assertFieldsCanBeRestatedAtAChosenDriveLevel(_ map: SurfaceFieldMap) {
        guard let accepted = map.acceptedPowerWatts else {
            return XCTFail("an excited lumped port should have delivered measurable power")
        }
        XCTAssertGreaterThan(accepted, 0)

        guard let peak = map.peak(.electricField)?.magnitude else {
            return XCTFail("the map should have a non-zero peak")
        }

        func peakVoltsPerMetre(atWatts watts: Double) -> Double {
            FieldScaling(
                scale: .linear,
                powerScaling: .acceptedPower(watts: watts),
                normalizesToPeak: false
            )
            .mapping(peakMagnitude: peak, acceptedPowerWatts: accepted, unitLabel: "V/m")
            .displayValue(magnitude: peak)
        }

        let atOneWatt = peakVoltsPerMetre(atWatts: 1)
        XCTAssertGreaterThan(atOneWatt, 0)
        // Four times the power is twice the field, wherever the run landed.
        XCTAssertEqual(peakVoltsPerMetre(atWatts: 4), 2 * atOneWatt, accuracy: atOneWatt * 1e-9)
    }

}
