import SwiftUI
import osasfom_cadCore
import osasfom_cadRender
import osasfom_cadSolver

struct MainView: View {
    @ObservedObject private var session: EditorSession
    @ObservedObject private var document: CADDocument
    @ObservedObject private var simulationRunner: SimulationRunner

    @State private var alert: AlertContent?

    init(session: EditorSession) {
        self.session = session
        self.document = session.document
        self.simulationRunner = session.runner
    }

    enum InspectorTab: String, CaseIterable, Identifiable {
        case body = "Body"
        case simulation = "Simulation"
        case materials = "Materials"
        case run = "Run"

        var id: String { rawValue }

        var symbolName: String {
            switch self {
            case .body: return "cube"
            case .simulation: return "waveform.path"
            case .materials: return "paintpalette"
            case .run: return "play.circle"
            }
        }
    }

    var body: some View {
        // Each pane is rebuilt for the tab it shows, so a half-typed value or
        // an open popover cannot end up on another project. The split view
        // around them is not, which keeps the pane widths across tabs.
        HSplitView {
            VStack(spacing: 0) { ModelSidebarView(document: document).id(session.id) }
                .frame(minWidth: 240, idealWidth: 280, maxWidth: 460)

            VStack(spacing: 0) { workspace.id(session.id) }
                .frame(minWidth: 460, maxWidth: .infinity, maxHeight: .infinity)

            VStack(spacing: 0) { inspector.id(session.id) }
                .frame(minWidth: 320, idealWidth: 380, maxWidth: 560)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .toolbar { toolbarContent }
        .alert(item: $alert) { content in
            Alert(
                title: Text(content.title),
                message: Text(content.message),
                dismissButton: .default(Text("OK"))
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: .cadDocumentCommand)) { notification in
            handle(notification)
        }
    }

    // MARK: - Workspace

    private var workspace: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                SceneViewport(
                    document: document,
                    coordinator: session.viewport,
                    farField: farFieldOverlayMesh,
                    surfaceField: surfaceFieldOverlayMesh,
                    meshPreview: simulationMeshPreview,
                    options: session.viewOptions,
                    frameRequestToken: session.frameRequestToken
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                HStack {
                    Spacer()
                    if let request = document.facePickRequest {
                        facePickBanner(request)
                    }
                    Spacer()
                }
                .padding(.top, 12)

                HStack(alignment: .top) {
                    // Bottom-left, clear of the option checkboxes on the right.
                    VStack(alignment: .leading, spacing: 10) {
                        Spacer()
                        surfaceFieldLegendOverlay
                        farFieldLegendOverlay
                    }
                    Spacer()
                    VStack {
                        viewOptionsOverlay
                        Spacer()
                    }
                }
                .padding(12)
            }
            .onExitCommand {
                if document.facePickRequest != nil { document.facePickRequest = nil }
            }

            DiagnosticsBar(
                document: document,
                isExpanded: $session.isShowingDiagnostics
            )
        }
    }

    private func facePickBanner(_ request: FacePickRequest) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "hand.point.up.left.fill")
            Text("Click a body's face to set the \(request.terminal == .begin ? "Begin" : "End") terminal")
                .font(.callout)
            Button("Cancel") {
                document.facePickRequest = nil
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.thinMaterial, in: Capsule())
        .shadow(radius: 2)
    }

    /// The pattern drawn over the model: the selected frequency's, scaled to
    /// the model so it reads against the geometry rather than dwarfing it or
    /// vanishing inside it. A pattern is a shape, not a size — its true
    /// radius is meaningless — so the scale is presentational on purpose.
    private var farFieldOverlayMesh: FarFieldMesh? {
        guard session.viewOptions.showFarField else { return nil }
        let patterns = simulationRunner.farFieldPatterns
        guard !patterns.isEmpty else { return nil }
        let pattern = patterns.indices.contains(session.farFieldFrequencyIndex)
            ? patterns[session.farFieldFrequencyIndex]
            : patterns[0]

        let extent = document.resolved.modelBounds?.size.largestComponent ?? 0
        let radius = extent > 0 ? extent * 0.75 : 10
        return pattern.mesh(quantity: session.farFieldQuantity, radius: radius)
    }

    /// The field map painted on the model's surface: the selected frequency
    /// and quantity, scaled by the settings the results panel owns.
    ///
    /// Unlike the radiation pattern this is not scaled to the model — every
    /// quad is already where the solver recorded it. Only the lift off the
    /// geometry is presentational, and it exists so the map and the body it
    /// covers do not fight over the depth buffer.
    private var surfaceFieldOverlayMesh: SurfaceFieldMesh? {
        guard session.viewOptions.showSurfaceFields else { return nil }
        let maps = simulationRunner.surfaceFieldMaps
        guard !maps.isEmpty else { return nil }
        let map = maps.indices.contains(session.surfaceFieldFrequencyIndex)
            ? maps[session.surfaceFieldFrequencyIndex]
            : maps[0]

        let extent = document.resolved.modelBounds?.size.largestComponent ?? 0
        let unit = document.state.lengthUnit
        let separation = extent > 0 ? extent * 0.002 : 0.01

        var hasher = Hasher()
        hasher.combine(map.identity)
        hasher.combine(session.surfaceFieldQuantity)
        hasher.combine(session.surfaceFieldScaling)
        hasher.combine(unit)
        hasher.combine(separation)
        let key = hasher.finalize()

        return session.surfaceFieldMeshCache.mesh(key: key) {
            SurfaceFieldMesh.make(
                faces: map.faces(quantity: session.surfaceFieldQuantity, unit: unit),
                quantity: session.surfaceFieldQuantity,
                scaling: session.surfaceFieldScaling,
                acceptedPowerWatts: map.acceptedPowerWatts,
                separation: separation,
                signature: key
            )
        }
    }

    /// The grid the solver would build for the model as it stands.
    ///
    /// Meshed on demand from the same `GridMesher` the run uses, so what the
    /// viewport shows is the real thing rather than a second implementation
    /// that could drift from it — including the lines snapped to body faces,
    /// port terminals and refinement regions. Only computed while the toggle
    /// is on: meshing is milliseconds, but this is recomputed on every
    /// document change.
    private var simulationMeshPreview: SceneController.MeshPreview? {
        guard session.viewOptions.showMesh else { return nil }
        let resolved = document.resolved
        guard let domain = resolved.simulation.domain else { return nil }
        guard let lines = GridMesher.makeDiscLines(
            resolved: resolved,
            setup: document.state.simulation,
            unit: document.state.lengthUnit
        ) else { return nil }

        // GridMesher works in metres; the scene is in project units.
        let unit = document.state.lengthUnit
        return SceneController.MeshPreview(
            linesPerAxis: lines.metersLines.map { $0.map(unit.fromMeters) },
            bounds: domain,
            focus: resolved.modelBounds?.center ?? domain.center
        )
    }

    private var viewOptionsOverlay: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Grid", isOn: $session.viewOptions.showGrid)
            Toggle("Domain", isOn: $session.viewOptions.showDomain)
            Toggle("Ports", isOn: $session.viewOptions.showPorts)
            Toggle("Mesh", isOn: $session.viewOptions.showMesh)
                .help("Show the Yee grid the solver will use, sliced through the model on three planes")
            if session.viewOptions.showMesh, let preview = simulationMeshPreview {
                // The real count, unlike the inspector's uniform-fill
                // estimate, which ignores snapping and refinement.
                Text("\(preview.cellCount.formatted()) cells")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.leading, 18)
            }
            if !simulationRunner.farFieldPatterns.isEmpty {
                Toggle("Far field", isOn: $session.viewOptions.showFarField)
                if session.viewOptions.showFarField {
                    farFieldOpacityControl
                }
            }
            if !simulationRunner.surfaceFieldMaps.isEmpty {
                Toggle("Surface fields", isOn: $session.viewOptions.showSurfaceFields)
                    .help("Paint the recorded E, H or surface current on the model's metal")
                if session.viewOptions.showSurfaceFields {
                    surfaceFieldOpacityControl
                }
            }
        }
        .toggleStyle(.checkbox)
        .font(.caption)
        .padding(10)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 8))
    }

    /// Fades the pattern back so the antenna inside it stays visible. The
    /// slider reaches zero, which hides the surface outright — the same
    /// result as the checkbox, but reachable without letting go of the
    /// control you are already dragging.
    private var farFieldOpacityControl: some View {
        HStack(spacing: 6) {
            Image(systemName: "circle.lefthalf.filled")
                .foregroundStyle(.secondary)
            Slider(value: $session.viewOptions.farFieldOpacity, in: 0...1)
                .frame(width: 92)
            Text("\(Int(session.viewOptions.farFieldOpacity * 100))%")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 32, alignment: .trailing)
        }
        .padding(.leading, 2)
        .help("Pattern opacity. Drag to zero to hide it.")
    }

    /// Fades the map back toward the bodies under it — useful when the map
    /// wraps a shape whose outline matters as much as its colour.
    private var surfaceFieldOpacityControl: some View {
        HStack(spacing: 6) {
            Image(systemName: "circle.lefthalf.filled")
                .foregroundStyle(.secondary)
            Slider(value: $session.viewOptions.surfaceFieldOpacity, in: 0...1)
                .frame(width: 92)
            Text("\(Int(session.viewOptions.surfaceFieldOpacity * 100))%")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 32, alignment: .trailing)
        }
        .padding(.leading, 2)
        .help("Map opacity. Drag to zero to hide it.")
    }

    /// The colour scale for the surface map currently drawn.
    @ViewBuilder
    private var surfaceFieldLegendOverlay: some View {
        if session.viewOptions.showSurfaceFields,
           session.viewOptions.surfaceFieldOpacity > 0.001,
           let mesh = surfaceFieldOverlayMesh,
           !mesh.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(mesh.quantity.displayName)
                    .font(.caption.bold())
                FieldLegendView(mapping: mesh.mapping)
            }
            .padding(10)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 8))
        }
    }

    /// The colour scale for the pattern currently drawn.
    @ViewBuilder
    private var farFieldLegendOverlay: some View {
        if session.viewOptions.showFarField,
           session.viewOptions.farFieldOpacity > 0.001,
           let mesh = farFieldOverlayMesh,
           !mesh.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(session.farFieldQuantity.displayName)
                    .font(.caption.bold())
                FarFieldLegendView(mesh: mesh, unitLabel: session.farFieldQuantity.unitLabel)
            }
            .padding(10)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 8))
        }
    }

    // MARK: - Inspector

    private var inspector: some View {
        VStack(spacing: 0) {
            Picker("", selection: $session.inspectorTab) {
                ForEach(InspectorTab.allCases) { tab in
                    Label(tab.rawValue, systemImage: tab.symbolName).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(8)

            Divider()

            switch session.inspectorTab {
            case .body:
                if document.canCombineSelectedBodies {
                    CombineSelectionView(document: document)
                } else if let selectedBodyID = document.selectedBodyID,
                          document.state.body(id: selectedBodyID) != nil {
                    BodyInspectorView(document: document, bodyID: selectedBodyID)
                } else {
                    emptySelection
                }
            case .simulation:
                SimulationInspectorView(document: document)
            case .materials:
                MaterialsInspectorView(document: document)
            case .run:
                SimulationRunnerView(
                    document: document,
                    runner: simulationRunner,
                    farFieldFrequencyIndex: $session.farFieldFrequencyIndex,
                    farFieldQuantity: $session.farFieldQuantity,
                    surfaceFieldFrequencyIndex: $session.surfaceFieldFrequencyIndex,
                    surfaceFieldQuantity: $session.surfaceFieldQuantity,
                    surfaceFieldScaling: $session.surfaceFieldScaling
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var emptySelection: some View {
        VStack(spacing: 10) {
            Image(systemName: "cursorarrow.click.2")
                .font(.system(size: 30))
                .foregroundStyle(.secondary)
            Text("No Selection")
                .font(.headline)
            Text("Pick a body from the list or click one in the viewport.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup {
            ForEach(PrimitiveKind.creatableCases) { kind in
                Button {
                    document.addBody(kind)
                } label: {
                    Label(kind.displayName, systemImage: kind.symbolName)
                }
                .help("Add a \(kind.displayName.lowercased())")
            }

            Divider()

            Button {
                document.duplicateSelectedBody()
            } label: {
                Label("Duplicate", systemImage: "plus.square.on.square")
            }
            .disabled(document.selectedBodyID == nil)

            Button(role: .destructive) {
                document.deleteSelectedBody()
            } label: {
                Label("Delete", systemImage: "trash")
            }
            .disabled(document.selectedBodyID == nil)

            Menu {
                if let target = document.combineTargetBody {
                    Text("Keeps “\(target.name)”")
                }
                ForEach(BooleanKind.allCases) { kind in
                    Button {
                        document.combineSelectedBodies(kind)
                    } label: {
                        Label(kind.displayName, systemImage: kind.symbolName)
                    }
                }
            } label: {
                Label("Combine", systemImage: "square.on.square.dashed")
            }
            .disabled(!document.canCombineSelectedBodies)
            .help("Combine the selected bodies. Select two or more; the first one picked is kept.")

            Divider()

            Button {
                session.frameRequestToken += 1
            } label: {
                Label("Zoom to Fit", systemImage: "viewfinder")
            }
            .help("Frame the model. Editing never moves the camera on its own.")

            Divider()

            Button {
                exportSolverDeck()
            } label: {
                Label("Export Solver Deck", systemImage: "square.and.arrow.up")
            }
            .help("Write the resolved, all-SI FDTD setup")

            Button {
                exportSTL()
            } label: {
                Label("Export STL", systemImage: "cube.transparent")
            }
            .help("Write visible geometry as STL, for comparison in another EM tool")
        }
    }

    // MARK: - Commands

    private func handle(_ notification: Notification) {
        guard let command = notification.object as? DocumentCommand else { return }
        switch command {
        case .exportSolverDeck: exportSolverDeck()
        case .exportSTL: exportSTL()
        case .importSTL: importSTL()
        case .zoomToFit: session.frameRequestToken += 1
        // Owned by RootView, which holds the tabs these act on.
        case .new, .open, .save, .saveAs, .closeTab, .showWelcome: break
        // Handled by the Run tab, which is what holds the results and the
        // history selection the export acts on.
        case .exportResults: break
        }
    }

    private func exportSolverDeck() {
        do {
            // Produce the data first: the export refuses while the model has
            // errors, so we should not ask for a filename we cannot fill.
            let data = try document.solverExportData()
            guard let url = ProjectPanels.chooseSolverExportLocation(
                suggestedName: document.displayName
            ) else { return }
            try data.write(to: url, options: .atomic)
        } catch {
            alert = AlertContent(title: "Could not export", message: message(for: error))
        }
    }

    private func exportSTL() {
        let data = document.stlExportData()
        guard let url = ProjectPanels.chooseSTLExportLocation(
            suggestedName: document.displayName,
            unitSymbol: document.state.lengthUnit.symbol
        ) else { return }
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            alert = AlertContent(title: "Could not export", message: message(for: error))
        }
    }

    private func importSTL() {
        guard let choice = ProjectPanels.chooseSTLToImport(projectUnit: document.state.lengthUnit) else { return }
        do {
            try document.importMesh(from: choice.url, fileUnit: choice.unit)
            // Frame the result: an imported mesh can land anywhere and at any
            // scale, and a model that is off-screen reads as a failed import.
            session.frameRequestToken += 1
        } catch {
            alert = AlertContent(title: "Could not import STL", message: message(for: error))
        }
    }

    private func message(for error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}

struct AlertContent: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

/// Bottom status strip summarising validation, expandable into a full list.
private struct DiagnosticsBar: View {
    @ObservedObject var document: CADDocument
    @Binding var isExpanded: Bool

    private var diagnostics: [Diagnostic] {
        document.resolved.diagnostics.sortedForDisplay()
    }

    var body: some View {
        VStack(spacing: 0) {
            Divider()

            Button {
                isExpanded.toggle()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2)

                    if document.resolved.errorCount > 0 {
                        Label("\(document.resolved.errorCount) errors", systemImage: "exclamationmark.octagon.fill")
                            .foregroundStyle(.red)
                    }
                    if document.resolved.warningCount > 0 {
                        Label("\(document.resolved.warningCount) warnings", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                    if diagnostics.isEmpty {
                        Label("Model is valid", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }

                    Spacer()

                    if let domain = document.resolved.simulation.domain {
                        Text(domainSummary(domain))
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded && !diagnostics.isEmpty {
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(diagnostics) { diagnostic in
                            DiagnosticRow(diagnostic: diagnostic)
                                .padding(.horizontal, 12)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if let bodyID = diagnostic.subject.bodyID {
                                        document.selectedBodyID = bodyID
                                    }
                                }
                        }
                    }
                    .padding(.vertical, 6)
                }
                .frame(maxHeight: 150)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func domainSummary(_ domain: BodyBounds) -> String {
        let unit = document.state.lengthUnit.symbol
        let size = domain.size
        let extent = "\(Expression.literalSource(size.x)) × \(Expression.literalSource(size.y)) × \(Expression.literalSource(size.z)) \(unit)"
        guard let cells = document.resolved.simulation.mesh.estimatedCellCount(domain: domain) else {
            return "Domain \(extent)"
        }
        return "Domain \(extent)  ·  ~\(formatted(cells)) cells"
    }

    private func formatted(_ count: Int) -> String {
        switch count {
        case 1_000_000...: return "\(count / 1_000_000)M"
        case 1_000...: return "\(count / 1_000)k"
        default: return "\(count)"
        }
    }
}
