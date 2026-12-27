import AppKit
import SceneKit
import osasfom_cadCore

/// Owns one long-lived `SCNScene` and reconciles it against the resolved model.
///
/// The previous implementation rebuilt the whole scene — camera, lights, grid
/// and all — inside `updateNSView`. Assigning `SCNView.scene` resets
/// `pointOfView`, so every keystroke in the inspector threw away the user's
/// orbit. Here the camera, lights and grid are created once and never replaced;
/// only body nodes are added, updated or removed, and a body's `SCNGeometry` is
/// rebuilt only when its shape signature actually changes.
@MainActor
public final class SceneController {
    public let scene: SCNScene
    public let cameraNode: SCNNode

    /// The palette everything here is drawn in. Changing it leaves the camera
    /// and the bodies alone; what is drawn in its colours is rebuilt.
    public var style = SceneStyle.dark {
        didSet {
            if style != oldValue { rebuildStyledNodes() }
        }
    }

    private let bodiesRoot = SCNNode()
    private let overlayRoot = SCNNode()
    private let gridRoot = SCNNode()

    private struct BodyEntry {
        var node: SCNNode
        var geometryNode: SCNNode
        var selectionNode: SCNNode?
        var shapeSignature: SceneGeometryFactory.ShapeSignature
        var appearance: Appearance
        var placement: Placement
    }

    /// Everything that affects the material, so it is only rebuilt when needed.
    private struct Appearance: Equatable {
        var color: RGBAColor
        var glow: NSColor
        var isSelected: Bool
        var isDoubleSided: Bool
    }

    private struct Placement: Equatable {
        var position: Vec3
        var rotationDegrees: Vec3
        var scale: Vec3
    }

    private var entries: [UUID: BodyEntry] = [:]
    private var gridConfiguration: GridConfiguration?
    private var axesNode: SCNNode
    private var domainNode: SCNNode?
    private var farFieldNode: SCNNode?
    /// What the current far-field node was built from, so an unchanged
    /// pattern doesn't rebuild its mesh on every scene sync.
    private var farFieldSignature: Int?
    private var surfaceFieldNode: SCNNode?
    private var surfaceFieldSignature: Int?
    private var domainBounds: BodyBounds?
    private var meshNode: SCNNode?
    private var meshSignature: MeshPreview?
    private var portNodes: [UUID: SCNNode] = [:]
    private var portSignatures: [UUID: BodyBounds] = [:]

    private struct GridConfiguration: Equatable {
        var extent: Double
        var step: Double
    }

    public init() {
        scene = SCNScene()
        cameraNode = Self.makeCameraNode()
        axesNode = Self.makeAxesNode(length: Self.axesLength, style: style)

        scene.rootNode.addChildNode(cameraNode)
        scene.rootNode.addChildNode(Self.makeAmbientLightNode())
        scene.rootNode.addChildNode(Self.makeDirectionalLightNode())
        scene.rootNode.addChildNode(axesNode)
        scene.rootNode.addChildNode(gridRoot)
        scene.rootNode.addChildNode(bodiesRoot)
        scene.rootNode.addChildNode(overlayRoot)

        configureGrid(extent: 100, step: 10)
    }

    /// The axes and the floor grid are redrawn here. The overlays only forget
    /// what they were built from, so the next `sync` — which knows what they
    /// should show — makes them again. Bodies notice by themselves, through
    /// the colours in their `Appearance`.
    private func rebuildStyledNodes() {
        axesNode.removeFromParentNode()
        axesNode = Self.makeAxesNode(length: Self.axesLength, style: style)
        scene.rootNode.addChildNode(axesNode)

        if let gridConfiguration {
            configureGrid(extent: gridConfiguration.extent, step: gridConfiguration.step)
        }
        domainBounds = nil
        meshSignature = nil
        portSignatures.removeAll()
    }

    // MARK: - Reconciliation

    /// The solver's grid, ready to draw.
    ///
    /// Passed in rather than computed here because the mesher lives in
    /// `osasfom_cadSolver` and this target deliberately depends only on Core —
    /// the app layer, which sees both, does the conversion.
    public struct MeshPreview: Equatable, Sendable {
        /// Grid line positions per axis (x, y, z), in **project units**.
        /// `GridMesher` works in metres, so the caller converts.
        public let linesPerAxis: [[Double]]
        /// The simulation domain the lines span.
        public let bounds: BodyBounds
        /// Where the three cutting planes sit — the model's centre, so the
        /// slices cut through the geometry rather than through empty padding.
        public let focus: Vec3

        public init(linesPerAxis: [[Double]], bounds: BodyBounds, focus: Vec3) {
            self.linesPerAxis = linesPerAxis
            self.bounds = bounds
            self.focus = focus
        }

        /// Cells the grid actually contains — the real number, not the
        /// uniform-fill estimate the inspector shows.
        public var cellCount: Int {
            linesPerAxis.reduce(1) { $0 * Swift.max($1.count - 1, 0) }
        }
    }

    public struct ViewOptions: Equatable, Sendable {
        public var showGrid: Bool
        public var showDomain: Bool
        public var showPorts: Bool
        /// The Yee grid the solver will actually use. Off by default: it is a
        /// pre-flight check, not something to model against all day.
        public var showMesh: Bool
        public var showFarField: Bool
        /// 0 hides the pattern entirely, 1 draws it solid. Separate from
        /// `showFarField` so the surface can be faded back far enough to see
        /// the geometry through it without being switched off and losing the
        /// legend with it.
        public var farFieldOpacity: Double
        /// The field map painted on the model's own surface.
        public var showSurfaceFields: Bool
        /// Fades the map back toward the bodies underneath it. Drawn solid by
        /// default: unlike the far-field shell this *is* the surface, so
        /// seeing through it mostly means seeing the same geometry again.
        public var surfaceFieldOpacity: Double

        public init(
            showGrid: Bool = true,
            showDomain: Bool = true,
            showPorts: Bool = true,
            showMesh: Bool = false,
            showFarField: Bool = true,
            farFieldOpacity: Double = 0.85,
            showSurfaceFields: Bool = true,
            surfaceFieldOpacity: Double = 1.0
        ) {
            self.showGrid = showGrid
            self.showDomain = showDomain
            self.showPorts = showPorts
            self.showMesh = showMesh
            self.showFarField = showFarField
            self.farFieldOpacity = farFieldOpacity
            self.showSurfaceFields = showSurfaceFields
            self.surfaceFieldOpacity = surfaceFieldOpacity
        }
    }

    public func sync(
        resolved: ResolvedModel,
        materials: [MaterialDefinition],
        selectedBodyIDs: Set<UUID>,
        farField: FarFieldMesh? = nil,
        surfaceField: SurfaceFieldMesh? = nil,
        meshPreview: MeshPreview? = nil,
        options: ViewOptions
    ) {
        let materialsByID = Dictionary(
            materials.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var liveIDs: Set<UUID> = []

        for body in resolved.bodies where body.isVisible {
            liveIDs.insert(body.id)
            let material = materialsByID[body.materialID] ?? MaterialLibrary.vacuum
            update(body: body, material: material, isSelected: selectedBodyIDs.contains(body.id))
        }

        for (id, entry) in entries where !liveIDs.contains(id) {
            entry.node.removeFromParentNode()
            entries.removeValue(forKey: id)
        }

        gridRoot.isHidden = !options.showGrid
        syncGrid(for: resolved)
        syncDomain(resolved.simulation.domain, isVisible: options.showDomain)
        syncPorts(resolved.simulation.ports, isVisible: options.showPorts)
        syncSimulationMesh(options.showMesh ? meshPreview : nil)
        syncFarField(
            farField,
            isVisible: options.showFarField,
            opacity: options.farFieldOpacity,
            modelBounds: resolved.modelBounds
        )
        syncSurfaceField(
            surfaceField,
            isVisible: options.showSurfaceFields,
            opacity: options.surfaceFieldOpacity
        )
    }

    private func update(body: ResolvedBody, material: MaterialDefinition, isSelected: Bool) {
        let signature = SceneGeometryFactory.signature(for: body)
        let isZeroThicknessSheet = body.shape.degenerateAxis != nil
        let appearance = Appearance(
            color: isSelected ? style.selected(material.color) : material.color,
            glow: isSelected ? style.selectionGlow : .black,
            isSelected: isSelected,
            isDoubleSided: isZeroThicknessSheet || material.color.alpha < 1
        )
        let placement = Placement(
            position: body.position,
            rotationDegrees: body.rotationDegrees,
            scale: body.scale
        )

        guard var entry = entries[body.id] else {
            entries[body.id] = makeEntry(
                for: body,
                signature: signature,
                appearance: appearance,
                placement: placement
            )
            return
        }

        // Rebuilding an SCNGeometry is the expensive part, so only do it when
        // the shape genuinely changed.
        if entry.shapeSignature != signature {
            entry.geometryNode.geometry = SceneGeometryFactory.makeGeometry(for: body)
            entry.geometryNode.eulerAngles = SceneGeometryFactory.intrinsicRotation(for: body)
            entry.shapeSignature = signature
            entry.appearance = Appearance(color: .neutralGray, glow: .black, isSelected: false, isDoubleSided: false)
        }

        if entry.appearance != appearance {
            entry.geometryNode.geometry?.materials = [
                SceneGeometryFactory.makeMaterial(
                    color: appearance.color,
                    glow: appearance.glow,
                    isDoubleSided: appearance.isDoubleSided
                )
            ]
            entry.appearance = appearance
        }

        if entry.placement != placement {
            applyPlacement(placement, to: entry.node)
            entry.placement = placement
        }

        entry.node.name = body.id.uuidString

        // Selection outline: present only while selected, and sized from the
        // resolved local extents so it hugs the body without z-fighting.
        if isSelected {
            let outlineSize = body.shape.localSize
            if let existing = entry.selectionNode {
                existing.removeFromParentNode()
            }
            let outline = SceneGeometryFactory.makeWireBox(
                size: outlineSize,
                color: style.selection,
                lineWidthScale: 1.0
            )
            outline.renderingOrder = 10
            entry.node.addChildNode(outline)
            entry.selectionNode = outline
        } else if let existing = entry.selectionNode {
            existing.removeFromParentNode()
            entry.selectionNode = nil
        }

        entries[body.id] = entry
    }

    private func makeEntry(
        for body: ResolvedBody,
        signature: SceneGeometryFactory.ShapeSignature,
        appearance: Appearance,
        placement: Placement
    ) -> BodyEntry {
        // Two nodes: the outer one carries the user's transform, the inner one
        // the primitive's intrinsic orientation (a cylinder's axis, a plane's
        // normal). Keeping them apart means the user's rotation composes
        // correctly with any primitive.
        let node = SCNNode()
        node.name = body.id.uuidString
        applyPlacement(placement, to: node)

        let geometryNode = SCNNode(geometry: SceneGeometryFactory.makeGeometry(for: body))
        geometryNode.eulerAngles = SceneGeometryFactory.intrinsicRotation(for: body)
        geometryNode.geometry?.materials = [
            SceneGeometryFactory.makeMaterial(
                color: appearance.color,
                glow: appearance.glow,
                isDoubleSided: appearance.isDoubleSided
            )
        ]
        node.addChildNode(geometryNode)
        bodiesRoot.addChildNode(node)

        var entry = BodyEntry(
            node: node,
            geometryNode: geometryNode,
            selectionNode: nil,
            shapeSignature: signature,
            appearance: appearance,
            placement: placement
        )

        if appearance.isSelected {
            let outline = SceneGeometryFactory.makeWireBox(
                size: body.shape.localSize,
                color: style.selection
            )
            outline.renderingOrder = 10
            node.addChildNode(outline)
            entry.selectionNode = outline
        }
        return entry
    }

    private func applyPlacement(_ placement: Placement, to node: SCNNode) {
        node.position = SceneGeometryFactory.vector(placement.position)
        node.eulerAngles = SceneGeometryFactory.degreesToRadians(placement.rotationDegrees)
        node.scale = SceneGeometryFactory.vector(placement.scale)
    }

    // MARK: - Overlays

    private func syncGrid(for resolved: ResolvedModel) {
        let reference = resolved.simulation.domain ?? resolved.modelBounds
        let span = reference.map { max($0.size.x, $0.size.z) } ?? 100
        let extent = max(50, (span * 0.75).rounded(.up))
        let step = max(1, pow(10, (log10(extent / 10)).rounded(.down)))
        let configuration = GridConfiguration(extent: extent, step: step)
        guard configuration != gridConfiguration else { return }
        configureGrid(extent: extent, step: step)
    }

    private func configureGrid(extent: Double, step: Double) {
        gridRoot.childNodes.forEach { $0.removeFromParentNode() }
        gridConfiguration = GridConfiguration(extent: extent, step: step)

        var minorVertices: [SCNVector3] = []
        var majorVertices: [SCNVector3] = []

        var offset = -extent
        while offset <= extent + step / 2 {
            let isMajor = abs(offset.truncatingRemainder(dividingBy: step * 5)) < step / 2
            let pair = [
                SCNVector3(CGFloat(offset), 0, CGFloat(-extent)),
                SCNVector3(CGFloat(offset), 0, CGFloat(extent)),
                SCNVector3(CGFloat(-extent), 0, CGFloat(offset)),
                SCNVector3(CGFloat(extent), 0, CGFloat(offset))
            ]
            if isMajor {
                majorVertices.append(contentsOf: pair)
            } else {
                minorVertices.append(contentsOf: pair)
            }
            offset += step
        }

        if let node = Self.makeLineSetNode(vertices: minorVertices, color: style.grid) {
            gridRoot.addChildNode(node)
        }
        if let node = Self.makeLineSetNode(vertices: majorVertices, color: style.gridMajor) {
            gridRoot.addChildNode(node)
        }
    }

    private func syncDomain(_ bounds: BodyBounds?, isVisible: Bool) {
        guard isVisible, let bounds else {
            domainNode?.removeFromParentNode()
            domainNode = nil
            domainBounds = nil
            return
        }
        guard bounds != domainBounds || domainNode == nil else { return }

        domainNode?.removeFromParentNode()
        let node = SceneGeometryFactory.makeWireBox(size: bounds.size, color: style.domain)
        node.position = SceneGeometryFactory.vector(bounds.center)
        node.opacity = 0.6
        overlayRoot.addChildNode(node)
        domainNode = node
        domainBounds = bounds
    }

    /// Rebuilds the Yee-grid overlay, and only when the grid actually
    /// changed — remeshing is cheap but rebuilding a few thousand line
    /// vertices on every inspector keystroke is not.
    private func syncSimulationMesh(_ preview: MeshPreview?) {
        guard let preview else {
            meshNode?.removeFromParentNode()
            meshNode = nil
            meshSignature = nil
            return
        }
        guard meshSignature != preview || meshNode == nil else { return }

        meshNode?.removeFromParentNode()
        let node = SceneGeometryFactory.makeMeshLinesNode(
            linesPerAxis: preview.linesPerAxis,
            bounds: preview.bounds,
            focus: preview.focus,
            color: style.simulationMesh
        )
        // Faded back so the geometry the mesh is wrapped around stays the
        // thing you are looking at.
        node.opacity = 0.5
        overlayRoot.addChildNode(node)
        meshNode = node
        meshSignature = preview
    }

    private func syncPorts(_ ports: [ResolvedPort], isVisible: Bool) {
        guard isVisible else {
            portNodes.values.forEach { $0.removeFromParentNode() }
            portNodes.removeAll()
            portSignatures.removeAll()
            return
        }

        var liveIDs: Set<UUID> = []
        for port in ports {
            liveIDs.insert(port.id)
            if portSignatures[port.id] == port.bounds, portNodes[port.id] != nil { continue }

            portNodes[port.id]?.removeFromParentNode()

            let container = SCNNode()

            if let begin = port.begin, let end = port.end {
                // A lumped port is a two-terminal element: draw it as a
                // visibly thick tube (a hairline `.line` primitive is easy to
                // lose in a real model) with its begin/end terminals marked
                // in distinct colors, since voltage is measured begin->end.
                let radius = max(port.gapLength * 0.024, 0.05)
                container.addChildNode(
                    SceneGeometryFactory.makeTubeNode(from: begin, to: end, radius: radius, color: style.port)
                )
                container.addChildNode(
                    SceneGeometryFactory.makeMarkerNode(at: begin, radius: radius * 2.5, color: style.portBegin)
                )
                container.addChildNode(
                    SceneGeometryFactory.makeMarkerNode(at: end, radius: radius * 2.5, color: style.portEnd)
                )
            } else {
                container.position = SceneGeometryFactory.vector(port.bounds.center)
                // A waveguide port has no discrete terminals, just a
                // cross-section and a propagation direction — keep the wire
                // box + direction arrow.
                let outline = SceneGeometryFactory.makeWireBox(
                    size: port.bounds.size,
                    color: style.port
                )
                container.addChildNode(outline)

                let half = port.bounds.span(on: port.direction) / 2
                let sign: Double = port.isReversed ? -1 : 1
                let tip = port.direction.unitVector * (half * sign)
                container.addChildNode(
                    SceneGeometryFactory.makeLineNode(from: tip * -1, to: tip, color: style.port)
                )
            }

            overlayRoot.addChildNode(container)
            portNodes[port.id] = container
            portSignatures[port.id] = port.bounds
        }

        for (id, node) in portNodes where !liveIDs.contains(id) {
            node.removeFromParentNode()
            portNodes.removeValue(forKey: id)
            portSignatures.removeValue(forKey: id)
        }
    }

    // MARK: - Camera

    /// Frames the given box. Called explicitly, never as a side effect of an
    /// edit — the whole point is that editing leaves the camera alone.
    public func frame(bounds: BodyBounds?) {
        let target = bounds ?? BodyBounds(center: .zero, size: Vec3(repeating: 100))
        let size = target.size
        let radius = max(max(size.x, size.y), size.z) / 2
        let distance = max(radius * 3.2, 25)
        let center = target.center

        let direction = Vec3(x: 0.62, y: 0.52, z: 0.78)
        let length = (direction.x * direction.x + direction.y * direction.y + direction.z * direction.z).squareRoot()
        let offset = direction * (distance / length)

        cameraNode.position = SceneGeometryFactory.vector(center + offset)
        cameraNode.look(at: SceneGeometryFactory.vector(center))
        cameraNode.camera?.zFar = Double(max(5_000, distance * 20))
    }

    private static func makeCameraNode() -> SCNNode {
        let camera = SCNCamera()
        camera.fieldOfView = 45
        camera.zNear = 0.05
        camera.zFar = 20_000
        camera.wantsHDR = false

        let node = SCNNode()
        node.name = "camera"
        node.camera = camera
        node.position = SCNVector3(120, 95, 145)
        node.look(at: SCNVector3Zero)
        return node
    }

    private static func makeAmbientLightNode() -> SCNNode {
        let light = SCNLight()
        light.type = .ambient
        light.intensity = 450
        let node = SCNNode()
        node.light = light
        return node
    }

    private static func makeDirectionalLightNode() -> SCNNode {
        let light = SCNLight()
        light.type = .directional
        light.intensity = 1_100
        light.castsShadow = false
        let node = SCNNode()
        node.light = light
        node.eulerAngles = SCNVector3(-0.8, 0.9, 0)
        return node
    }

    private static let axesLength = 60.0

    private static func makeAxesNode(length: Double, style: SceneStyle) -> SCNNode {
        let node = SCNNode()
        node.name = "axes"
        node.addChildNode(
            SceneGeometryFactory.makeLineNode(
                from: .zero,
                to: Vec3(x: length, y: 0, z: 0),
                color: style.axisX
            )
        )
        node.addChildNode(
            SceneGeometryFactory.makeLineNode(
                from: .zero,
                to: Vec3(x: 0, y: length, z: 0),
                color: style.axisY
            )
        )
        node.addChildNode(
            SceneGeometryFactory.makeLineNode(
                from: .zero,
                to: Vec3(x: 0, y: 0, z: length),
                color: style.axisZ
            )
        )

        // Labels so a viewer can tell the axes apart by name, not just colour.
        let labelOffset = length * 1.06
        let xLabel = SceneGeometryFactory.makeLabelNode(text: "X", color: style.axisX)
        xLabel.position = SceneGeometryFactory.vector(Vec3(x: labelOffset, y: 0, z: 0))
        node.addChildNode(xLabel)

        let yLabel = SceneGeometryFactory.makeLabelNode(text: "Y", color: style.axisY)
        yLabel.position = SceneGeometryFactory.vector(Vec3(x: 0, y: labelOffset, z: 0))
        node.addChildNode(yLabel)

        let zLabel = SceneGeometryFactory.makeLabelNode(text: "Z", color: style.axisZ)
        zLabel.position = SceneGeometryFactory.vector(Vec3(x: 0, y: 0, z: labelOffset))
        node.addChildNode(zLabel)

        return node
    }

    /// One geometry for all grid lines rather than one node per line — the old
    /// code created 80+ nodes for a single grid.
    private static func makeLineSetNode(vertices: [SCNVector3], color: NSColor) -> SCNNode? {
        guard !vertices.isEmpty else { return nil }
        let indices = (0..<vertices.count).map { UInt32($0) }
        let source = SCNGeometrySource(vertices: vertices)
        let element = SCNGeometryElement(indices: indices, primitiveType: .line)
        let geometry = SCNGeometry(sources: [source], elements: [element])
        geometry.materials = [SceneGeometryFactory.makeLineMaterial(color: color)]
        let node = SCNNode(geometry: geometry)
        node.renderingOrder = -10
        return node
    }

    // MARK: - Far field

    /// Draws the radiation pattern centred on the model.
    ///
    /// The pattern is a shape, not a size — its physical radius is
    /// meaningless — so it is scaled to the model it belongs to rather than
    /// drawn at some absolute extent that would be invisible on one project
    /// and swamp the geometry on the next.
    private func syncFarField(
        _ mesh: FarFieldMesh?,
        isVisible: Bool,
        opacity: Double,
        modelBounds: BodyBounds?
    ) {
        // Fully transparent is the same as absent, and dropping the node
        // keeps a faded-out pattern from still catching hit tests.
        guard isVisible, opacity > 0.001, let mesh, !mesh.isEmpty else {
            farFieldNode?.removeFromParentNode()
            farFieldNode = nil
            farFieldSignature = nil
            return
        }

        var hasher = Hasher()
        hasher.combine(mesh.vertices.count)
        hasher.combine(mesh.peakDb)
        hasher.combine(mesh.floorDb)
        hasher.combine(mesh.radius)
        let signature = hasher.finalize()

        if farFieldSignature == signature, let node = farFieldNode {
            node.position = SceneGeometryFactory.vector(modelBounds?.center ?? .zero)
            // Opacity is a material tweak, not a reason to rebuild the mesh —
            // dragging the slider must stay smooth.
            node.geometry?.materials.first?.transparency = CGFloat(opacity)
            return
        }

        farFieldNode?.removeFromParentNode()
        let node = SCNNode(geometry: SceneGeometryFactory.makeFarFieldGeometry(mesh, opacity: opacity))
        node.position = SceneGeometryFactory.vector(modelBounds?.center ?? .zero)
        // Drawn after the solids and without writing depth, so the lobes read
        // as a translucent shell around the antenna rather than hiding it.
        node.renderingOrder = 10
        scene.rootNode.addChildNode(node)
        farFieldNode = node
        farFieldSignature = signature
    }


    // MARK: - Surface fields

    /// Draws the field map on the model's own surface.
    ///
    /// Unlike the far-field shell this is not scaled or centred: every quad
    /// is already at the position the solver recorded it, in project units,
    /// so it lands on the geometry it belongs to. The mesh is rebuilt only
    /// when it actually changes — a map is tens of thousands of quads, and
    /// the opacity slider must not pay for that on every frame.
    private func syncSurfaceField(
        _ mesh: SurfaceFieldMesh?,
        isVisible: Bool,
        opacity: Double
    ) {
        guard isVisible, opacity > 0.001, let mesh, !mesh.isEmpty else {
            surfaceFieldNode?.removeFromParentNode()
            surfaceFieldNode = nil
            surfaceFieldSignature = nil
            return
        }

        // The builder's own signature, not one re-derived from the vertices:
        // hashing a quarter of a million of them to find out whether they
        // changed costs as much as rebuilding them.
        let signature = mesh.signature

        if surfaceFieldSignature == signature, let node = surfaceFieldNode {
            node.geometry?.materials.first?.transparency = CGFloat(opacity)
            return
        }

        surfaceFieldNode?.removeFromParentNode()
        let node = SCNNode(geometry: SceneGeometryFactory.makeSurfaceFieldGeometry(mesh, opacity: opacity))
        // Drawn after the solids so a map sitting a hair off a body's face
        // wins that comparison rather than flickering against it.
        node.renderingOrder = 5
        scene.rootNode.addChildNode(node)
        surfaceFieldNode = node
        surfaceFieldSignature = signature
    }

}
