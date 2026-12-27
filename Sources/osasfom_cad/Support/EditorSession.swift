import Foundation
import osasfom_cadCore
import osasfom_cadRender
import osasfom_cadSolver

/// What the editor holds for one open project beyond the project itself: the
/// solver and its results, the camera, and how the results are displayed.
///
/// Kept outside the views because only the front tab has any. A solve started
/// in one tab has to keep running, and its results have to still be there,
/// while another tab is in front.
@MainActor
final class EditorSession: ObservableObject, Identifiable {
    let document: CADDocument
    let runner: SimulationRunner
    let viewport: SceneViewport.Coordinator
    let surfaceFieldMeshCache = SurfaceFieldMeshCache()

    @Published var inspectorTab: MainView.InspectorTab = .body
    @Published var viewOptions = SceneController.ViewOptions()
    @Published var farFieldFrequencyIndex = 0
    @Published var farFieldQuantity: FarFieldQuantity = .directivity
    @Published var surfaceFieldFrequencyIndex = 0
    /// Surface current first: on an antenna it is the quantity that shows
    /// where the structure is actually working.
    @Published var surfaceFieldQuantity: SurfaceFieldQuantity = .surfaceCurrent
    @Published var surfaceFieldScaling = FieldScaling()
    @Published var frameRequestToken = 0
    @Published var isShowingDiagnostics = false

    init(document: CADDocument, historyStore: RunHistoryStore) {
        self.document = document
        self.runner = SimulationRunner(historyStore: historyStore)
        self.viewport = SceneViewport.Coordinator(document: document)
    }
}

/// The sessions of the open tabs, made on first use and dropped with the tab.
@MainActor
final class EditorSessions: ObservableObject {
    private var sessions: [UUID: EditorSession] = [:]
    /// All unsaved projects share one history file, so only the first of a
    /// launch gets it. Handing it to a second would show one model's runs
    /// under another.
    private var hasAssignedUntitledHistory = false

    func session(for tab: ProjectTab) -> EditorSession? {
        guard let document = tab.document else { return nil }
        if let existing = sessions[tab.id] { return existing }

        let isUntitled = document.fileURL == nil
        let session = EditorSession(
            document: document,
            historyStore: RunHistoryStore(storesUntitled: isUntitled && !hasAssignedUntitledHistory)
        )
        if isUntitled { hasAssignedUntitledHistory = true }
        sessions[tab.id] = session
        return session
    }

    /// Drops the sessions of tabs that are gone. The solver runs detached from
    /// its runner, so it has to be told to stop or it would keep every core
    /// busy for a result nobody can see.
    func keepOnly(_ tabs: [ProjectTab]) {
        let open = Set(tabs.map(\.id))
        for (id, session) in sessions where !open.contains(id) {
            session.runner.stop()
            sessions[id] = nil
        }
    }
}
