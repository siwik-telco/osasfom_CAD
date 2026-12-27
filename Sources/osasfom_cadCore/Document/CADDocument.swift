import Combine
import Foundation

/// Identifies which port terminal a viewport face-click should write into.
public struct FacePickRequest: Equatable, Sendable {
    public enum Terminal: Sendable { case begin, end }

    public let portID: UUID
    public let terminal: Terminal

    public init(portID: UUID, terminal: Terminal) {
        self.portID = portID
        self.terminal = terminal
    }
}

/// The editable document.
///
/// Every mutation goes through `perform`, which is the one place that snapshots
/// for undo, re-resolves the model, and marks the file dirty. Views never mutate
/// `state` directly, so those three things cannot drift apart.
@MainActor
public final class CADDocument: ObservableObject {
    @Published public private(set) var state: CADModelState
    /// Derived geometry and diagnostics. Recomputed on every accepted mutation.
    @Published public private(set) var resolved: ResolvedModel
    /// The selected bodies. Multi-selection exists so two bodies can be
    /// combined with a boolean; everything else in the app works on one.
    @Published public var selectedBodyIDs: Set<UUID> = [] {
        didSet { recordSelectionOrder(previous: oldValue) }
    }
    @Published public var selectedPortID: UUID?

    /// Selection in the order it was made. A boolean keeps the body picked
    /// *first* — the blank, in CAD terms — so "cylinder 1, then cylinder 2,
    /// subtract" means cylinder 1 with a cylinder-2-shaped hole, regardless of
    /// how the two sit in the body list.
    ///
    /// SwiftUI hands over an unordered set, so the order is reconstructed by
    /// diffing. Bodies arriving together (a shift-click range, or a restored
    /// selection) have no pick order to recover and fall back to list order.
    @Published public private(set) var selectionOrder: [UUID] = []

    /// The single selected body, for everything that acts on one. Reading it
    /// with several selected gives the first one picked.
    public var selectedBodyID: UUID? {
        get { selectionOrder.first ?? selectedBodyIDs.first }
        set { selectedBodyIDs = newValue.map { [$0] } ?? [] }
    }

    private func recordSelectionOrder(previous: Set<UUID>) {
        var order = selectionOrder.filter { selectedBodyIDs.contains($0) }
        let added = selectedBodyIDs.subtracting(previous)
        if !added.isEmpty {
            for body in state.bodies where added.contains(body.id) {
                order.append(body.id)
            }
        }
        selectionOrder = order
    }
    /// Non-nil while the viewport is waiting for the user to click a body's
    /// face to set one terminal of a lumped port. The view layer arms this,
    /// the viewport clears it once a face is picked (or the user cancels).
    @Published public var facePickRequest: FacePickRequest?
    @Published public private(set) var fileURL: URL?
    @Published public private(set) var hasUnsavedChanges: Bool = false
    @Published public private(set) var canUndo: Bool = false
    @Published public private(set) var canRedo: Bool = false
    @Published public private(set) var undoActionName: String?
    @Published public private(set) var redoActionName: String?

    private var undoStack = UndoStack()

    public init(state: CADModelState = CADModelState()) {
        self.state = state
        self.resolved = ModelResolver.resolve(state)
    }

    // MARK: - Mutation

    /// The single mutation entry point.
    ///
    /// - Parameters:
    ///   - actionName: shown in the Undo menu item.
    ///   - coalescingKey: consecutive mutations with the same key form one undo
    ///     step. Use a per-field key such as `"body.<uuid>.width"` for text
    ///     fields, and `nil` for discrete commands.
    public func perform(
        _ actionName: String,
        coalescingKey: String? = nil,
        _ mutation: (inout CADModelState) -> Void
    ) {
        var draft = state
        mutation(&draft)
        guard draft != state else { return }

        undoStack.record(
            previousState: state,
            actionName: actionName,
            coalescingKey: coalescingKey
        )
        apply(draft, markDirty: true)
    }

    /// Ends the current coalescing run — call when focus leaves a field.
    public func endEditingSession() {
        undoStack.breakCoalescing()
    }

    private func apply(_ newState: CADModelState, markDirty: Bool) {
        state = newState
        resolved = ModelResolver.resolve(newState)
        if markDirty { hasUnsavedChanges = true }
        refreshSelection()
        refreshUndoState()
    }

    private func refreshSelection() {
        let surviving = selectedBodyIDs.filter { state.bodyIndex(id: $0) != nil }
        if surviving != selectedBodyIDs {
            selectedBodyIDs = surviving
        }
        if let selectedPortID, !state.simulation.ports.contains(where: { $0.id == selectedPortID }) {
            self.selectedPortID = nil
        }
    }

    private func refreshUndoState() {
        canUndo = undoStack.canUndo
        canRedo = undoStack.canRedo
        undoActionName = undoStack.undoActionName
        redoActionName = undoStack.redoActionName
    }

    public func undo() {
        guard let result = undoStack.undo(current: state) else { return }
        apply(result.state, markDirty: true)
    }

    public func redo() {
        guard let result = undoStack.redo(current: state) else { return }
        apply(result.state, markDirty: true)
    }

    // MARK: - Selection helpers

    public var selectedBody: CADBody? {
        guard let selectedBodyID else { return nil }
        return state.body(id: selectedBodyID)
    }

    /// The selected bodies in the order they were picked.
    public var orderedSelectedBodies: [CADBody] {
        selectionOrder.compactMap { state.body(id: $0) }
    }

    public var selectedResolvedBody: ResolvedBody? {
        resolved.body(id: selectedBodyID)
    }

    public var selectedPort: SimulationPort? {
        guard let selectedPortID else { return nil }
        return state.simulation.ports.first { $0.id == selectedPortID }
    }

    // MARK: - Bodies

    @discardableResult
    public func addBody(_ kind: PrimitiveKind, name: String? = nil) -> UUID {
        let resolvedName = state.uniqueBodyName(base: name ?? kind.displayName)
        let body = CADBody.make(kind: kind, name: resolvedName)
        perform("Add \(kind.displayName)") { state in
            state.bodies.append(body)
        }
        selectedBodyID = body.id
        return body.id
    }

    @discardableResult
    public func addBody(_ body: CADBody) -> UUID {
        var inserted = body
        inserted = CADBody(
            id: body.id,
            name: state.uniqueBodyName(base: body.name),
            primitive: body.primitive,
            transform: body.transform,
            materialID: body.materialID,
            priority: body.priority,
            isVisible: body.isVisible
        )
        perform("Add \(inserted.kind.displayName)") { state in
            state.bodies.append(inserted)
        }
        selectedBodyID = inserted.id
        return inserted.id
    }

    /// Brings an STL file in as a new body.
    ///
    /// `fileUnit` says what the file's numbers mean — STL stores none — and
    /// the geometry is converted into the project's own unit. The mesh is
    /// recentred on its bounding box and the offset becomes the body's
    /// position, so it lands exactly where the file put it while still
    /// obeying the centred-on-origin convention every primitive here uses.
    ///
    /// One undo step, like any other body add.
    @discardableResult
    public func importMesh(
        from url: URL,
        fileUnit: LengthUnit,
        materialID: UUID? = nil
    ) throws -> UUID {
        let data = try Data(contentsOf: url)
        let imported = try STLImporter.load(data, unit: fileUnit, projectUnit: state.lengthUnit)

        let sourceName = url.lastPathComponent
        let body = CADBody(
            name: state.uniqueBodyName(base: url.deletingPathExtension().lastPathComponent),
            primitive: .mesh(
                MeshSpec(mesh: imported.mesh, sourceName: sourceName, sourceUnit: fileUnit)
            ),
            transform: BodyTransform(position: Vector3Expression(imported.origin)),
            materialID: materialID
        )

        perform("Import \(sourceName)") { state in
            state.bodies.append(body)
        }
        selectedBodyID = body.id
        return body.id
    }

    /// Mutates one body. `coalescingKey` should identify the specific field.
    public func updateBody(
        _ id: UUID,
        actionName: String,
        coalescingKey: String? = nil,
        _ mutation: (inout CADBody) -> Void
    ) {
        perform(actionName, coalescingKey: coalescingKey) { state in
            guard let index = state.bodyIndex(id: id) else { return }
            mutation(&state.bodies[index])
        }
    }

    public func deleteBody(_ id: UUID) {
        guard let index = state.bodyIndex(id: id) else { return }
        let name = state.bodies[index].name

        // Select the neighbour rather than jumping to the end of the list.
        let nextSelection: UUID? = {
            if state.bodies.count <= 1 { return nil }
            let neighbourIndex = index < state.bodies.count - 1 ? index + 1 : index - 1
            return state.bodies[neighbourIndex].id
        }()

        // Captured before the mutation: `perform` clears a selection pointing at
        // a body that no longer exists, so testing afterwards is always false.
        let wasSelected = selectedBodyID == id

        perform("Delete \(name)") { state in
            state.bodies.remove(at: index)
        }
        if wasSelected {
            selectedBodyID = nextSelection
        }
    }

    public func deleteSelectedBody() {
        guard let selectedBodyID else { return }
        deleteBody(selectedBodyID)
    }

    public func duplicateSelectedBody() {
        guard let body = selectedBody else { return }
        let copy = body.duplicated(
            named: state.uniqueBodyName(base: body.name),
            offsetBy: Vec3(x: 0, y: 0, z: 0)
        )
        perform("Duplicate \(body.name)") { state in
            let insertionIndex = (state.bodyIndex(id: body.id).map { $0 + 1 }) ?? state.bodies.count
            state.bodies.insert(copy, at: insertionIndex)
        }
        selectedBodyID = copy.id
    }

    // MARK: - Transforms

    /// Bodies a transform would act on: the selection, in list order.
    public var transformTargets: [CADBody] { orderedSelectedBodies }

    /// Applies a translate / rotate / mirror to the selected bodies, either in
    /// place or as copies.
    ///
    /// One undo step for the whole operation, however many bodies and copies
    /// it touches — an array of twelve elements is one action to the user, so
    /// it should be one action to undo.
    ///
    /// Copies are inserted straight after the body they came from rather than
    /// appended, so an array reads in order in the model list instead of
    /// interleaving when several bodies are transformed at once.
    @discardableResult
    public func applyTransform(_ operation: BodyTransformOperation) throws -> [UUID] {
        let targets = transformTargets
        guard !targets.isEmpty else { return [] }

        let variables = resolved.variables.values
        let copies = max(0, min(operation.copyCount, operation.maximumCopies))

        // Everything is computed before anything is committed, so a bad
        // expression leaves the model untouched rather than half-transformed.
        var movedTransforms: [UUID: BodyTransform] = [:]
        var newBodies: [(after: UUID, body: CADBody)] = []
        var takenNames = Set(state.bodies.map(\.name))

        for body in targets {
            if copies == 0 {
                movedTransforms[body.id] = try operation.applied(
                    to: body.transform, repetition: 1, variables: variables
                )
                continue
            }
            for repetition in 1...copies {
                let transform = try operation.applied(
                    to: body.transform, repetition: repetition, variables: variables
                )
                let name = CADModelState.uniqueName(base: body.name, taken: takenNames)
                takenNames.insert(name)

                var copy = body.duplicated(named: name)
                copy.transform = transform
                newBodies.append((after: body.id, body: copy))
            }
        }

        perform(operation.actionName(copies: copies, bodyCount: targets.count)) { state in
            for (id, transform) in movedTransforms {
                guard let index = state.bodyIndex(id: id) else { continue }
                state.bodies[index].transform = transform
            }
            // Reversed, so several copies of one body keep their order once
            // each is inserted immediately after the original.
            for entry in newBodies.reversed() {
                let index = (state.bodyIndex(id: entry.after).map { $0 + 1 }) ?? state.bodies.count
                state.bodies.insert(entry.body, at: index)
            }
        }

        let created = newBodies.map(\.body.id)
        if !created.isEmpty { selectedBodyIDs = Set(created) }
        return created
    }

    public func moveBodies(fromOffsets source: IndexSet, toOffset destination: Int) {
        perform("Reorder Bodies") { state in
            state.bodies.moveElements(fromOffsets: source, toOffset: destination)
        }
    }

    // MARK: - Boolean operations

    /// Whether `combineSelectedBodies` has something to do.
    public var canCombineSelectedBodies: Bool { orderedSelectedBodies.count >= 2 }

    /// The body a combine would keep: the first one selected.
    public var combineTargetBody: CADBody? { orderedSelectedBodies.first }

    /// Promotes `id` to the body a combine would keep, leaving the rest of
    /// the selection alone — so picking in the wrong order can be corrected
    /// in place instead of deselecting everything and starting again.
    public func makeCombineTarget(_ id: UUID) {
        guard selectedBodyIDs.contains(id), selectionOrder.first != id else { return }
        selectionOrder = [id] + selectionOrder.filter { $0 != id }
    }

    /// Combines the selected bodies into the first one selected.
    ///
    /// The other bodies are consumed — their shape and placement move into
    /// the target's boolean history and they leave the body list. Nothing is
    /// baked: each consumed shape stays a live parametric primitive in the
    /// target's inspector, so a hole can still be resized by its own
    /// expression afterwards. Undo puts the originals back.
    ///
    /// A consumed body's material and priority are dropped, because the
    /// result is one body and one body has one material — the target's.
    @discardableResult
    public func combineSelectedBodies(_ kind: BooleanKind) -> UUID? {
        let ordered = orderedSelectedBodies
        guard ordered.count >= 2, let target = ordered.first else { return nil }
        let tools = Array(ordered.dropFirst())
        let toolIDs = Set(tools.map(\.id))

        let actionName = tools.count == 1
            ? "\(kind.displayName) \(tools[0].name)"
            : "\(kind.displayName) \(tools.count) Bodies"

        perform(actionName) { state in
            guard let index = state.bodyIndex(id: target.id) else { return }
            // Appended before the removal, so the target's index is still valid.
            for tool in tools {
                state.bodies[index].booleans.append(
                    BooleanOperation(kind: kind, primitive: tool.primitive, transform: tool.transform)
                )
            }
            state.bodies.removeAll { toolIDs.contains($0.id) }
        }

        selectedBodyIDs = [target.id]
        return target.id
    }

    /// Appends a boolean step to a body. The tool starts as a default
    /// primitive of `primitiveKind`, which the inspector then edits in place —
    /// same as a freshly added body.
    @discardableResult
    public func addBooleanOperation(
        to bodyID: UUID,
        kind: BooleanKind,
        primitiveKind: PrimitiveKind
    ) -> UUID {
        let operation = BooleanOperation.make(kind: kind, primitiveKind: primitiveKind)
        updateBody(bodyID, actionName: "\(kind.displayName) \(primitiveKind.displayName)") { body in
            body.booleans.append(operation)
        }
        return operation.id
    }

    public func updateBooleanOperation(
        _ operationID: UUID,
        on bodyID: UUID,
        actionName: String,
        coalescingKey: String? = nil,
        _ mutation: (inout BooleanOperation) -> Void
    ) {
        updateBody(bodyID, actionName: actionName, coalescingKey: coalescingKey) { body in
            guard let index = body.booleans.firstIndex(where: { $0.id == operationID }) else { return }
            mutation(&body.booleans[index])
        }
    }

    public func deleteBooleanOperation(_ operationID: UUID, from bodyID: UUID) {
        guard
            let body = state.body(id: bodyID),
            let operation = body.booleans.first(where: { $0.id == operationID })
        else { return }

        updateBody(bodyID, actionName: "Delete \(operation.kind.displayName)") { body in
            body.booleans.removeAll { $0.id == operationID }
        }
    }

    /// Steps apply in order, so moving one is a modelling operation rather
    /// than cosmetic reordering: a subtract before an add is a different
    /// solid than the same two the other way round.
    public func moveBooleanOperations(on bodyID: UUID, fromOffsets source: IndexSet, toOffset destination: Int) {
        updateBody(bodyID, actionName: "Reorder Boolean Steps") { body in
            body.booleans.moveElements(fromOffsets: source, toOffset: destination)
        }
    }

    // MARK: - Variables

    @discardableResult
    public func addVariable() -> UUID {
        let variable = CADVariable(
            name: nextVariableName(),
            value: 10
        )
        perform("Add Variable") { state in
            state.variables.append(variable)
        }
        return variable.id
    }

    private func nextVariableName() -> String {
        let taken = Set(state.variables.map(\.trimmedName))
        var index = state.variables.count + 1
        while taken.contains("var\(index)") { index += 1 }
        return "var\(index)"
    }

    /// Renames and rewrites every expression that referenced the old name.
    public func renameVariable(_ id: UUID, to newName: String) {
        guard let current = state.variable(id: id) else { return }
        guard current.trimmedName != newName.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return
        }
        perform("Rename Variable", coalescingKey: "variable.\(id.uuidString).name") { state in
            state.renameVariable(id: id, to: newName)
        }
    }

    public func updateVariable(
        _ id: UUID,
        actionName: String,
        coalescingKey: String? = nil,
        _ mutation: (inout CADVariable) -> Void
    ) {
        perform(actionName, coalescingKey: coalescingKey) { state in
            guard let index = state.variables.firstIndex(where: { $0.id == id }) else { return }
            mutation(&state.variables[index])
        }
    }

    public func deleteVariables(at offsets: IndexSet) {
        perform("Delete Variable") { state in
            state.variables.removeAt(offsets: offsets)
        }
    }

    public func deleteVariable(_ id: UUID) {
        guard let index = state.variables.firstIndex(where: { $0.id == id }) else { return }
        deleteVariables(at: IndexSet(integer: index))
    }

    /// Deletes the variable only if nothing refers to it, and reports how
    /// many references blocked it — 0 means it was deleted.
    ///
    /// The rule lives here rather than in the panel so there is one place that
    /// decides it. A view-only guard is easy to walk around: the list's
    /// swipe-to-delete did exactly that until this existed.
    @discardableResult
    public func deleteVariableIfUnused(_ id: UUID) -> Int {
        guard let variable = state.variable(id: id) else { return 0 }
        let uses = referencesToVariable(named: variable.trimmedName)
        guard uses == 0 else { return uses }
        deleteVariable(id)
        return 0
    }

    /// Which bodies, ports and settings would break if this variable went away.
    public func referencesToVariable(named name: String) -> Int {
        guard !name.isEmpty else { return 0 }
        var count = 0
        var probe = state
        probe.walkExpressions { expression in
            if expression.referencedVariableNames.contains(name) { count += 1 }
        }
        return count
    }

    // MARK: - Materials

    @discardableResult
    public func addMaterial() -> UUID {
        let material = MaterialDefinition(
            name: state.uniqueMaterialName(base: "Material"),
            color: .neutralGray,
            epsilonR: 1
        )
        perform("Add Material") { state in
            state.materials.append(material)
        }
        return material.id
    }

    public func updateMaterial(
        _ id: UUID,
        actionName: String,
        coalescingKey: String? = nil,
        _ mutation: (inout MaterialDefinition) -> Void
    ) {
        perform(actionName, coalescingKey: coalescingKey) { state in
            guard let index = state.materials.firstIndex(where: { $0.id == id }) else { return }
            mutation(&state.materials[index])
        }
    }

    /// Deleting a material clears the assignments that pointed at it, so no body
    /// is left holding a dangling ID.
    public func deleteMaterial(_ id: UUID) {
        guard let material = state.material(id: id) else { return }
        perform("Delete \(material.name)") { state in
            state.materials.removeAll { $0.id == id }
            for index in state.bodies.indices where state.bodies[index].materialID == id {
                state.bodies[index].materialID = nil
            }
        }
    }

    public func bodyCount(usingMaterial id: UUID) -> Int {
        state.bodies.filter { $0.materialID == id }.count
    }

    // MARK: - Simulation

    public func updateSimulation(
        actionName: String,
        coalescingKey: String? = nil,
        _ mutation: (inout SimulationSetup) -> Void
    ) {
        perform(actionName, coalescingKey: coalescingKey) { state in
            mutation(&state.simulation)
        }
    }

    @discardableResult
    public func addPort() -> UUID {
        // Default to a small gap at the origin along Y; the user positions it.
        let port = SimulationPort(
            name: state.uniquePortName(base: "Feed"),
            kind: .lumped,
            begin: Vector3Expression(Vec3.zero),
            end: Vector3Expression(Vec3(x: 0, y: 1, z: 0)),
            impedanceOhm: 50
        )
        perform("Add SimulationPort") { state in
            state.simulation.ports.append(port)
        }
        selectedPortID = port.id
        return port.id
    }

    public func updatePort(
        _ id: UUID,
        actionName: String,
        coalescingKey: String? = nil,
        _ mutation: (inout SimulationPort) -> Void
    ) {
        perform(actionName, coalescingKey: coalescingKey) { state in
            guard let index = state.simulation.ports.firstIndex(where: { $0.id == id }) else { return }
            mutation(&state.simulation.ports[index])
        }
    }

    public func deletePort(_ id: UUID) {
        guard let port = state.simulation.ports.first(where: { $0.id == id }) else { return }
        perform("Delete \(port.name)") { state in
            state.simulation.ports.removeAll { $0.id == id }
        }
    }

    @discardableResult
    public func addMonitor() -> UUID {
        let monitor = FieldMonitor(
            name: state.uniqueMonitorName(base: "Monitor"),
            quantity: .electricField,
            region: .wholeDomain,
            frequenciesHertz: [state.simulation.frequency.centerHertz]
        )
        perform("Add Monitor") { state in
            state.simulation.monitors.append(monitor)
        }
        return monitor.id
    }

    public func updateMonitor(
        _ id: UUID,
        actionName: String,
        coalescingKey: String? = nil,
        _ mutation: (inout FieldMonitor) -> Void
    ) {
        perform(actionName, coalescingKey: coalescingKey) { state in
            guard let index = state.simulation.monitors.firstIndex(where: { $0.id == id }) else { return }
            mutation(&state.simulation.monitors[index])
        }
    }

    public func deleteMonitor(_ id: UUID) {
        guard let monitor = state.simulation.monitors.first(where: { $0.id == id }) else { return }
        perform("Delete \(monitor.name)") { state in
            state.simulation.monitors.removeAll { $0.id == id }
        }
    }

    @discardableResult
    public func addMeshRefinement() -> UUID {
        let bounds = resolved.modelBounds ?? BodyBounds(center: .zero, size: Vec3(repeating: 10))
        let refinement = MeshRefinement(
            name: "Refinement",
            region: BoundsExpression(bounds),
            targetCellSize: Expression(
                resolved.simulation.mesh.effectiveMaxCellSize.map { $0 / 4 } ?? 1
            )
        )
        perform("Add Mesh Refinement") { state in
            state.simulation.mesh.refinements.append(refinement)
        }
        return refinement.id
    }

    public func deleteMeshRefinement(_ id: UUID) {
        perform("Delete Mesh Refinement") { state in
            state.simulation.mesh.refinements.removeAll { $0.id == id }
        }
    }

    // MARK: - Units

    /// Changing the unit *reinterprets* existing numbers rather than rescaling
    /// them; expressions such as `patch_w / 2` have no meaningful rescale. The
    /// UI says so at the point of change.
    public func setLengthUnit(_ unit: LengthUnit) {
        guard unit != state.lengthUnit else { return }
        perform("Change Units") { state in
            state.lengthUnit = unit
        }
    }

    public func setProjectName(_ name: String) {
        perform("Rename Project", coalescingKey: "project.name") { state in
            state.name = name
        }
    }

    // MARK: - Files

    public var displayName: String {
        fileURL?.deletingPathExtension().lastPathComponent ?? state.name
    }

    /// A new project with nothing in it to lose: never saved, never edited.
    public var isUntouched: Bool {
        fileURL == nil && !hasUnsavedChanges
    }

    public func projectData() throws -> Data {
        try ProjectSerializer.encode(state)
    }

    public func solverExportData() throws -> Data {
        try SolverExportEncoder.encode(state: state, resolved: resolved)
    }

    /// Binary STL of every visible body's surface, in the project's own
    /// length unit — for comparing this model's geometry against another EM
    /// tool (e.g. CST) that can import STL. Unlike the solver export, this
    /// never refuses on model errors: a body that failed to resolve is
    /// simply absent, same as everywhere else a resolved model is used.
    public func stlExportData(segments: Int = 32) -> Data {
        STLExporter.encode(resolved: resolved, segments: segments)
    }

    public func save(to url: URL) throws {
        try ProjectSerializer.write(state, to: url)
        fileURL = url
        hasUnsavedChanges = false
    }

    public func save() throws -> Bool {
        guard let fileURL else { return false }
        try save(to: fileURL)
        return true
    }

    public func load(from url: URL) throws {
        let loaded = try ProjectSerializer.read(from: url)
        undoStack.removeAll()
        selectedBodyID = loaded.bodies.first?.id
        selectedPortID = nil
        apply(loaded, markDirty: false)
        fileURL = url
        hasUnsavedChanges = false
    }

    /// Resets the document to a fresh, empty project — same starting point as
    /// a freshly launched app. The caller is responsible for confirming any
    /// unsaved changes first; this discards unconditionally.
    public func resetToNewDocument(name: String = "Untitled") {
        undoStack.removeAll()
        selectedBodyID = nil
        selectedPortID = nil
        facePickRequest = nil
        apply(CADModelState(name: name), markDirty: false)
        fileURL = nil
        hasUnsavedChanges = false
    }

    public func replaceState(_ newState: CADModelState, actionName: String) {
        perform(actionName) { state in
            state = newState
        }
    }
}
