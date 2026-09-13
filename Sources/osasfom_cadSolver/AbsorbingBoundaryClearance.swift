import Foundation
import osasfom_cadCore

/// How close the model comes to the absorbing boundary, measured on the grid
/// the run will actually use.
///
/// The absorbing layer is not extra space around the domain. It is the
/// outermost `pmlCellCount` cells *of* the domain, cut from whatever padding
/// the model was given, and nothing used to check that the padding was wider
/// than the layer. On a coarse mesh it often was not: eight 15 mm cells are
/// 120 mm of lossy material, and a dipole padded by 62 mm sat inside it, damped
/// by a loss tangent near 1 a centimetre from the wire, while the run still
/// reported a plausible return-loss dip.
///
/// - A body that reaches into the layer makes the result describe the absorber
///   as much as the antenna, so the run is refused.
/// - A body clear of the layer but closer than λ/8 at the lowest frequency —
///   within reach of its reactive near field — runs with a warning.
///
/// A body that runs all the way through the layer to the edge of the domain is
/// exempt on that face. That is how a substrate or ground plane is made to look
/// infinite, and the layer is matched to the local medium so that it absorbs
/// what such a body guides.
///
/// Distances come from each body's axis-aligned bounding box, which can only
/// overstate how close a rotated or curved body comes.
public struct AbsorbingBoundaryClearance: Sendable {
    /// One face of the domain.
    public struct Face: Hashable, Sendable {
        public let axis: Axis
        public let isUpper: Bool

        public init(axis: Axis, isUpper: Bool) {
            self.axis = axis
            self.isUpper = isUpper
        }

        /// "X min", "Z max".
        public var name: String { "\(axis.displayName) \(isUpper ? "max" : "min")" }
    }

    /// The body that comes nearest one absorbing face.
    public struct Approach: Sendable {
        public let face: Face
        public let bodyName: String
        /// Thickness of the layer on this face as meshed, project units.
        public let layerThickness: Double
        /// Width of the outermost cell on this face, project units. Padding
        /// added there is filled at about this size, so it sets how thick the
        /// layer becomes once it has room.
        public let outermostCell: Double
        /// From the inner edge of the layer to the body, project units.
        /// Negative when the body reaches into the layer.
        public let clearance: Double

        /// From the face of the domain to the body, project units.
        public var distanceFromFace: Double { layerThickness + clearance }
    }

    public let unit: LengthUnit
    public let pmlCellCount: Int
    /// The lowest simulated frequency, which `recommendedClearance` is sized on.
    public let lowestHertz: Double
    /// λ/8 at `lowestHertz`, project units.
    public let recommendedClearance: Double
    /// Faces whose layer reaches into a body. Any entry means the run must not
    /// start.
    public let overlaps: [Approach]
    /// Faces the model is clear of, but by less than `recommendedClearance`.
    public let tooClose: [Approach]

    /// Measures every absorbing face against every body the solver would see.
    public init(
        bodies: [ResolvedBody],
        materials: [MaterialDefinition],
        domain: BodyBounds,
        boundaries: BoundarySettings,
        frequency: FrequencyRange,
        unit: LengthUnit,
        lines: GridMesher.Lines
    ) {
        let recommended = (unit.wavelength(atHertz: frequency.minimumHertz) ?? 0) / 8
        let cells = boundaries.pmlCellCount
        self.unit = unit
        self.pmlCellCount = cells
        self.lowestHertz = frequency.minimumHertz
        self.recommendedClearance = recommended

        // Only what the solver puts on the grid. Vacuum is the background
        // already, and a zero-thickness sheet exists only as a conductor.
        let byID = Dictionary(materials.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let simulated = bodies.filter { body in
            guard body.isVisible,
                  let material = byID[body.materialID],
                  !material.isVacuumEquivalent,
                  body.axisAlignedBounds.intersects(domain)
            else { return false }
            if case .sheet(let size, let normal) = body.shape, size[normal] == 0 {
                return body.isAxisAligned
                    && material.actsAsPerfectElectricConductor(upToHertz: frequency.maximumHertz)
            }
            return true
        }

        // Far below any feature, far above the rounding in a shared coordinate.
        let tolerance = 1e-9 * max(domain.size.x, domain.size.y, domain.size.z)
        var overlaps: [Approach] = []
        var tooClose: [Approach] = []

        // A layer of no cells is no layer.
        for axis in Axis.allCases where cells > 0 {
            let axisLines = lines.metersLines[axisIndex(axis)].map(unit.fromMeters)
            let count = axisLines.count
            guard count > 1 else { continue }
            let layerCells = min(cells, count - 1)

            for isUpper in [false, true] {
                let condition = isUpper ? boundaries.upper(on: axis) : boundaries.lower(on: axis)
                guard condition == .pml else { continue }

                let edge = isUpper ? axisLines[count - 1] : axisLines[0]
                let inner = isUpper ? axisLines[count - 1 - layerCells] : axisLines[layerCells]
                let outermostCell = isUpper
                    ? axisLines[count - 1] - axisLines[count - 2]
                    : axisLines[1] - axisLines[0]

                var nearest: (name: String, clearance: Double)?
                for body in simulated {
                    let bounds = body.axisAlignedBounds
                    let clearance: Double
                    // A body reaching the edge of the domain runs through the
                    // layer on purpose, so this face has nothing to say about it.
                    if isUpper {
                        guard bounds.maximum[axis] < edge - tolerance else { continue }
                        clearance = inner - bounds.maximum[axis]
                    } else {
                        guard bounds.minimum[axis] > edge + tolerance else { continue }
                        clearance = bounds.minimum[axis] - inner
                    }
                    if clearance < (nearest?.clearance ?? .infinity) {
                        nearest = (body.name, clearance)
                    }
                }
                guard let nearest else { continue }

                let approach = Approach(
                    face: Face(axis: axis, isUpper: isUpper),
                    bodyName: nearest.name,
                    layerThickness: abs(edge - inner),
                    outermostCell: outermostCell,
                    clearance: nearest.clearance
                )
                if nearest.clearance < -tolerance {
                    overlaps.append(approach)
                } else if nearest.clearance < recommended {
                    tooClose.append(approach)
                }
            }
        }
        self.overlaps = overlaps
        self.tooClose = tooClose
    }

    /// Padding `approach`'s face needs to clear the layer by
    /// `recommendedClearance`, project units.
    ///
    /// Sized on the outermost cell rather than on the layer as meshed, which
    /// is thinner wherever it overlaps the model's own finer cells, with one
    /// cell of slack for the way the mesher rounds a span to whole cells.
    public func requiredPadding(for approach: Approach) -> Double {
        let layer = max(approach.layerThickness, Double(pmlCellCount + 1) * approach.outermostCell)
        return layer + recommendedClearance
    }

    /// Why the run must not start, or `nil` when no body reaches into the layer.
    public var overlapDescription: String? {
        guard let worst = overlaps.min(by: { $0.clearance < $1.clearance }) else { return nil }
        let required = overlaps.map(requiredPadding(for:)).max() ?? 0
        return "The absorbing boundary reaches into the model on \(Self.listed(overlaps.map(\.face.name))). "
            + "On \(worst.face.name) the \(pmlCellCount)-cell layer is \(length(worst.layerThickness)) thick, "
            + "but “\(worst.bodyName)” is only \(length(worst.distanceFromFace)) from the edge of the domain. "
            + "A body inside the layer is damped and detuned by it, so the result would describe the absorber "
            + "as much as the antenna. Give \(overlaps.count == 1 ? "that face" : "those faces") at least "
            + "\(length(required)) of padding — room for the layer plus λ/8 at "
            + "\(FrequencyFormatter.string(hertz: lowestHertz)) — or use fewer PML cells."
    }

    /// A caution for a model that is clear of the layer but close to it, or
    /// `nil` when every face has room.
    public var warning: String? {
        guard !tooClose.isEmpty else { return nil }
        let details = tooClose
            .sorted { $0.clearance < $1.clearance }
            .map { "\(length($0.clearance)) from “\($0.bodyName)” on \($0.face.name)" }
        return "The model is closer to the absorbing boundary than λ/8 (\(length(recommendedClearance)) at "
            + "\(FrequencyFormatter.string(hertz: lowestHertz))): \(Self.listed(details)). Near fields that "
            + "reach the layer are absorbed instead of stored, which lowers Q and shifts the resonance. "
            + "Add padding on \(tooClose.count == 1 ? "that face" : "those faces")."
    }

    private func length(_ value: Double) -> String {
        String(format: "%.4g %@", value, unit.symbol)
    }

    /// "a", "a and b", "a, b and c".
    private static func listed(_ items: [String]) -> String {
        guard let last = items.last else { return "" }
        guard items.count > 1 else { return last }
        return items.dropLast().joined(separator: ", ") + " and " + last
    }
}
