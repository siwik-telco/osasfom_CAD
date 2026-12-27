import AppKit
import SwiftUI
import osasfom_cadCore

/// The application window: the tab bar, and under it whatever the front tab
/// holds — the editor, or the welcome screen while there is no project in it.
///
/// Everything that adds, replaces or closes a tab happens here, along with
/// saving, because each of those can put a project somewhere the others have
/// to know about. The editor only ever sees the one project it is showing.
struct RootView: View {
    @ObservedObject var workspace: ProjectWorkspace
    let appDelegate: AppDelegate
    @StateObject private var sessions = EditorSessions()
    @StateObject private var recentProjects = RecentProjects()

    @State private var alert: AlertContent?

    var body: some View {
        VStack(spacing: 0) {
            if showsTabBar {
                ProjectTabBar(
                    workspace: workspace,
                    activate: { tab in finishingEdits { workspace.activate(tab.id) } },
                    close: { tab in finishingEdits { close(tab) } },
                    addTab: { finishingEdits { workspace.showStartPage() } }
                )
                Divider()
            }

            if let session = sessions.session(for: workspace.activeTab) {
                MainView(session: session)
                    .frame(minWidth: 1_180, minHeight: 780)
            } else {
                WelcomeView(
                    recentProjects: recentProjects,
                    newProject: { workspace.startNewProject() },
                    openProject: { browseForProject() },
                    openRecent: { url in open(url) }
                )
                .frame(
                    maxWidth: showsTabBar ? .infinity : nil,
                    maxHeight: showsTabBar ? .infinity : nil
                )
                .toolbar {
                    // A window without toolbar items has a shorter title bar,
                    // so the tabs would jump on every switch to this one.
                    if showsTabBar {
                        ToolbarItem { Text("").accessibilityHidden(true) }
                    }
                }
            }
        }
        .background(CloseButtonQuits())
        .onAppear { appDelegate.confirmQuit = { confirmLeavingAllTabs() } }
        .onChange(of: workspace.tabs.map(\.id)) { _ in
            sessions.keepOnly(workspace.tabs)
        }
        .onReceive(NotificationCenter.default.publisher(for: .cadDocumentCommand)) { notification in
            handle(notification)
        }
        .alert(item: $alert) { content in
            Alert(
                title: Text(content.title),
                message: Text(content.message),
                dismissButton: .default(Text("OK"))
            )
        }
    }

    /// At launch there is nothing to switch between, only the welcome screen.
    private var showsTabBar: Bool {
        workspace.tabs.count > 1 || !workspace.activeTab.isStartPage
    }

    // MARK: - Commands

    private func handle(_ notification: Notification) {
        guard let command = notification.object as? DocumentCommand else { return }
        switch command {
        case .new: finishingEdits { workspace.startNewProject() }
        case .open: finishingEdits { browseForProject() }
        case .showWelcome: finishingEdits { workspace.showStartPage() }
        case .closeTab: finishingEdits { closeActiveTab() }
        case .save: save(workspace.activeTab, forcingPrompt: false)
        case .saveAs: save(workspace.activeTab, forcingPrompt: true)
        // Handled by the editor and its Run tab, which hold what they act on.
        case .exportSolverDeck, .exportSTL, .importSTL, .zoomToFit, .exportResults: break
        }
    }

    // MARK: - Opening

    private func browseForProject() {
        guard let url = ProjectPanels.chooseProjectToOpen() else { return }
        open(url)
    }

    private func open(_ url: URL) {
        if let existing = workspace.tab(showing: url), existing.id != workspace.activeTabID {
            workspace.activate(existing.id)
            recentProjects.record(url)
            return
        }

        // Read before asking anything, so a file that cannot be opened says so
        // straight away and leaves every tab as it was.
        let document = CADDocument()
        do {
            try document.load(from: url)
            guard try place(document, from: url) else { return }
            recentProjects.record(url)
        } catch {
            // A project that has been moved or deleted is the common case, so
            // it stays in the recent list and the reason is shown rather than
            // the click doing nothing.
            alert = AlertContent(title: "Could not open project", message: message(for: error))
        }
    }

    /// Puts a loaded project in a tab, asking which one if the active tab
    /// already holds a project. False if the user backed out.
    private func place(_ document: CADDocument, from url: URL) throws -> Bool {
        let current = workspace.activeTab
        guard let currentDocument = current.document, !workspace.activeTabIsVacant else {
            workspace.openInActiveTab(document)
            return true
        }

        // Opening the file that is already in front reloads it from disk. A
        // second tab is not on offer: both would save over the same file.
        let isReload = workspace.tab(showing: url)?.id == current.id
        if !isReload {
            switch ProjectPanels.askWhereToOpen(
                document.displayName,
                currentProject: currentDocument.displayName
            ) {
            case .newTab:
                workspace.openInNewTab(document)
                return true
            case .currentTab:
                break
            case nil:
                return false
            }
        }

        guard confirmLeaving(current) else { return false }
        // Saving on the way out may have rewritten this very file. What was
        // read before that is stale, and saving it again would undo the save.
        try document.load(from: url)
        workspace.openInActiveTab(document)
        return true
    }

    // MARK: - Closing

    private func closeActiveTab() {
        // With only the welcome screen left there is no tab to close.
        guard showsTabBar else {
            NSApp.keyWindow?.performClose(nil)
            return
        }
        close(workspace.activeTab)
    }

    private func close(_ tab: ProjectTab) {
        guard confirmLeaving(tab) else { return }
        workspace.close(tab.id)
    }

    /// Goes through the tabs one by one before quitting. The first Cancel
    /// calls it off; nothing has been closed by then, so a project answered
    /// with Don't Save before it is still open, changes and all.
    private func confirmLeavingAllTabs() -> Bool {
        workspace.tabs.allSatisfy(confirmLeaving)
    }

    /// Asks before a project leaves its tab, if that would lose anything:
    /// unsaved changes, or a simulation that is still running.
    private func confirmLeaving(_ tab: ProjectTab) -> Bool {
        guard let session = sessions.session(for: tab) else { return true }
        let name = session.document.displayName

        if session.document.hasUnsavedChanges {
            // Show what the question is about.
            workspace.activate(tab.id)
            switch ProjectPanels.askToSaveChanges(
                to: name,
                simulationIsRunning: session.runner.isRunning
            ) {
            case .save: return save(tab, forcingPrompt: false)
            case .discard: return true
            case .cancel: return false
            }
        }
        if session.runner.isRunning {
            return ProjectPanels.confirmStoppingSimulation(of: name)
        }
        return true
    }

    // MARK: - Saving

    /// False if the project was not written, including when the user cancelled
    /// the save panel — a caller about to discard it must then not go ahead.
    @discardableResult
    private func save(_ tab: ProjectTab, forcingPrompt: Bool) -> Bool {
        guard let session = sessions.session(for: tab) else { return false }
        let document = session.document
        do {
            if forcingPrompt || document.fileURL == nil {
                guard let url = ProjectPanels.chooseProjectSaveLocation(
                    suggestedName: document.displayName
                ) else { return false }
                if let other = workspace.tab(showing: url), other.id != tab.id {
                    alert = AlertContent(
                        title: "Could not save project",
                        message: "“\(url.lastPathComponent)” is open in another tab. Close that tab first, or save under a different name."
                    )
                    return false
                }
                try document.save(to: url)
            } else {
                _ = try document.save()
            }
        } catch {
            alert = AlertContent(title: "Could not save project", message: message(for: error))
            return false
        }

        if let url = document.fileURL {
            recentProjects.record(url)
            // The Run tab does this too, but only while it is showing, and an
            // untitled project's runs have to move to its file either way.
            session.runner.loadHistory(for: url)
        }
        return true
    }

    private func message(for error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}

/// Runs `action` once the text field being edited has written its value into
/// the document. Some fields only do that when they lose focus, and a tab that
/// leaves the screen first would drop what was typed.
///
/// SwiftUI reports the lost focus when the run loop next goes idle, and a timer
/// fires only after that; a block handed to the run loop comes too early. The
/// main queue will not do either: while the app holds off quitting, a queue
/// that was busy when that began never gets to its next block.
@MainActor
func finishingEdits(_ action: @escaping @MainActor () -> Void) {
    NSApp.keyWindow?.makeFirstResponder(nil)
    let timer = Timer(timeInterval: 0, repeats: false) { _ in
        MainActor.assumeIsolated(action)
    }
    RunLoop.main.add(timer, forMode: .common)
}

/// Makes the window's close button quit instead of closing the window.
///
/// Closing the only window ends the app anyway, but by then the window is gone
/// and Cancel would have nothing to go back to. Quitting asks first.
private struct CloseButtonQuits: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { WindowObserver() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class WindowObserver: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let button = window?.standardWindowButton(.closeButton)
            button?.target = NSApp
            button?.action = #selector(NSApplication.terminate(_:))
        }
    }
}
