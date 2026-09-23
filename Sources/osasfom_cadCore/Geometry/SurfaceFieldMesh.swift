import Foundation

/// One recorded patch of the model's surface, ready to be drawn.
///
/// A face of one Yee cell: a rectangle lying in a coordinate plane, carrying
/// the magnitude recorded there. Positions are in project units, magnitudes
/// in SI — the split that lets the solver hand over results without knowing
/// how they will be scaled, and the renderer draw them without knowing what
/// they mean.
public struct SurfaceFieldFace: Sendable {
    /// Centre of the face, project units.
    public let center: Vec3
    /// Axis the face is normal to.
    public let normal: Axis
    /// Half-width along `normal.perpendicular.0`, project units.
    public let halfExtent1: Double
    /// Half-width along `normal.perpendicular.1`, project units.
    public let halfExtent2: Double
    /// True for a face of an infinitely thin conductor, which has field on
    /// both sides and so is drawn on both.
    public let isTwoSided: Bool
    /// The quantity's magnitude here, SI and as simulated — before any
    /// amplitude convention, power restatement or dB conversion.
    public let magnitude: Double

    public init(
        center: Vec3,
        normal: Axis,
        halfExtent1: Double,
        halfExtent2: Double,
        isTwoSided: Bool,
        magnitude: Double
    ) {
        self.center = center
        self.normal = normal
        self.halfExtent1 = halfExtent1
        self.halfExtent2 = halfExtent2
        self.isTwoSided = isTwoSided
        self.magnitude = magnitude
    }
}

/// A renderable surface-field map: the model's surface, one flat-shaded
/// quad per recorded cell face, each carrying a 0…1 colour level.
///
/// Lives in Core and carries levels rather than colours, exactly like
/// `FarFieldMesh`: the solver builds the geometry without knowing about the
/// renderer, and the renderer picks the palette without knowing about fields.
///
/// Flat per-quad shading is deliberate. The data has one value per cell face
/// and nothing finer; interpolating across faces would draw a smooth surface
/// the simulation never computed, and hide the staircasing that tells you the
/// mesh is too coarse.
public struct SurfaceFieldMesh: Sendable {
    public struct Vertex: Sendable {
        public let position: Vec3
        /// 0 at the bottom of the mapping's window, 1 at the top.
        public let level: Double

        public init(position: Vec3, level: Double) {
            self.position = position
            self.level = level
        }
    }

    public let vertices: [Vertex]
    /// Triples of indices into `vertices`.
    public let indices: [Int]
    /// The scaling the levels came from — what the legend must read so the
    /// numbers beside the surface describe the surface.
    public let mapping: FieldMapping
    public let quantity: SurfaceFieldQuantity
    /// Largest raw magnitude in the map, SI as simulated.
    public let peakMagnitude: Double
    /// How many cell faces the map covers.
    public let faceCount: Int
    /// An opaque identifier of everything this mesh was built from, supplied
    /// by whoever built it. The renderer compares it to decide whether to
    /// rebuild its geometry, which is the difference between a slider that
    /// drags smoothly and one that re-uploads a quarter of a million
    /// vertices per frame.
    public let signature: Int

    public init(
        vertices: [Vertex],
        indices: [Int],
        mapping: FieldMapping,
        quantity: SurfaceFieldQuantity,
        peakMagnitude: Double,
        faceCount: Int,
        signature: Int = 0
    ) {
        self.vertices = vertices
        self.indices = indices
        self.mapping = mapping
        self.quantity = quantity
        self.peakMagnitude = peakMagnitude
        self.faceCount = faceCount
        self.signature = signature
    }

    public var isEmpty: Bool { indices.isEmpty }

    /// Builds the quads.
    ///
    /// `separation` lifts each quad off the body it covers, project units.
    /// Without it the map and the geometry are exactly coplanar and the
    /// depth buffer picks between them per pixel, which shows up as the map
    /// flickering and tearing as the camera moves. A two-sided face is drawn
    /// twice, once lifted each way, so a zero-thickness patch reads the same
    /// from above and below.
    public static func make(
        faces: [SurfaceFieldFace],
        quantity: SurfaceFieldQuantity,
        scaling: FieldScaling,
        acceptedPowerWatts: Double?,
        separation: Double,
        signature: Int = 0
    ) -> SurfaceFieldMesh {
        let peak = faces.lazy.map(\.magnitude).filter(\.isFinite).max() ?? 0
        let mapping = scaling.mapping(
            peakMagnitude: peak,
            acceptedPowerWatts: acceptedPowerWatts,
            unitLabel: quantity.unitLabel
        )

        var vertices: [Vertex] = []
        var indices: [Int] = []
        vertices.reserveCapacity(faces.count * 4)
        indices.reserveCapacity(faces.count * 6)

        for face in faces {
            let level = mapping.level(magnitude: face.magnitude)
            let (first, second) = face.normal.perpendicular
            var edge1 = Vec3.zero, edge2 = Vec3.zero
            edge1[first] = face.halfExtent1
            edge2[second] = face.halfExtent2

            let offsets: [Double] = face.isTwoSided ? [separation, -separation] : [separation]
            for offset in offsets {
                var lift = Vec3.zero
                lift[face.normal] = offset
                let centre = face.center + lift
                let base = vertices.count
                vertices.append(Vertex(position: centre - edge1 - edge2, level: level))
                vertices.append(Vertex(position: centre + edge1 - edge2, level: level))
                vertices.append(Vertex(position: centre + edge1 + edge2, level: level))
                vertices.append(Vertex(position: centre - edge1 + edge2, level: level))
                indices += [base, base + 1, base + 2, base, base + 2, base + 3]
            }
        }

        return SurfaceFieldMesh(
            vertices: vertices,
            indices: indices,
            mapping: mapping,
            quantity: quantity,
            peakMagnitude: peak,
            faceCount: faces.count,
            signature: signature
        )
    }
}
