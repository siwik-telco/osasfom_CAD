import AppKit
import SwiftUI
import osasfom_cadCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Asks about whatever quitting would lose, and answers whether to go
    /// ahead. Set by the root view, which is what knows the open tabs.
    var confirmQuit: (() -> Bool)?

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Projects have tabs of their own inside the window. The system's
        // window tabs would add a second bar with a second meaning.
        NSWindow.allowsAutomaticWindowTabbing = false
        // Before there is a window, so it does not open in one and switch.
        AppAppearance.stored.apply()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Every way out leads here: ⌘Q, the Dock, logging out, and the window's
    /// close button (see `CloseButtonQuits`).
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let confirmQuit else { return .terminateNow }
        // Answered a turn later, so that a field still being edited has
        // written its value and counts as an unsaved change.
        finishingEdits { sender.reply(toApplicationShouldTerminate: confirmQuit()) }
        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
struct osasfom_cad: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var workspace = ProjectWorkspace()
    @AppStorage(AppAppearance.storageKey) private var appearance = AppAppearance.system

    var body: some Scene {
        WindowGroup {
            RootView(workspace: workspace, appDelegate: appDelegate)
                .onAppear {
                    NSApp.activate(ignoringOtherApps: true)
                }
        }
        .commands { commands }
    }

    @CommandsBuilder
    private var commands: some Commands {
        // Undo is a snapshot stack on the document rather than UndoManager, so
        // the standard menu items are replaced with ones that drive it.
        CommandGroup(replacing: .undoRedo) {
            if let document = workspace.activeTab.document {
                UndoMenuItems(document: document)
            } else {
                Button("Undo") {}
                    .keyboardShortcut("z", modifiers: .command)
                    .disabled(true)
                Button("Redo") {}
                    .keyboardShortcut("z", modifiers: [.command, .shift])
                    .disabled(true)
            }
        }

        // Replaced rather than added to: the default here is New Window, and
        // a second window would show these same tabs.
        CommandGroup(replacing: .newItem) {
            Button("New") { postDocumentCommand(.new) }
                .keyboardShortcut("n", modifiers: .command)

            Button("Open…") { postDocumentCommand(.open) }
                .keyboardShortcut("o", modifiers: .command)

            Button("Welcome Screen") { postDocumentCommand(.showWelcome) }
        }

        CommandGroup(replacing: .saveItem) {
            Button("Close Tab") { postDocumentCommand(.closeTab) }
                .keyboardShortcut("w", modifiers: .command)

            Divider()

            Button("Save") { postDocumentCommand(.save) }
                .keyboardShortcut("s", modifiers: .command)

            Button("Save As…") { postDocumentCommand(.saveAs) }
                .keyboardShortcut("s", modifiers: [.command, .shift])

            Divider()

            Button("Export Solver Deck…") { postDocumentCommand(.exportSolverDeck) }
                .keyboardShortcut("e", modifiers: .command)

            Button("Import STL…") { postDocumentCommand(.importSTL) }
                .keyboardShortcut("i", modifiers: .command)

            Button("Export STL…") { postDocumentCommand(.exportSTL) }
                .keyboardShortcut("e", modifiers: [.command, .shift])

            Button("Export Return Loss…") { postDocumentCommand(.exportResults) }
                .keyboardShortcut("r", modifiers: [.command, .shift])
        }

        CommandGroup(after: .sidebar) {
            Button("Zoom to Fit") { postDocumentCommand(.zoomToFit) }
                .keyboardShortcut("0", modifiers: .command)

            Divider()

            Picker("Appearance", selection: Binding(
                get: { appearance },
                set: { choice in
                    appearance = choice
                    choice.apply()
                }
            )) {
                ForEach(AppAppearance.allCases) { choice in
                    Text(choice.rawValue).tag(choice)
                }
            }
        }
    }
}

/// The front tab's undo and redo. A view of its own so that it observes the
/// document, and moves to another one along with the tab.
private struct UndoMenuItems: View {
    @ObservedObject var document: CADDocument

    var body: some View {
        Button(document.undoActionName.map { "Undo \($0)" } ?? "Undo") {
            document.undo()
        }
        .keyboardShortcut("z", modifiers: .command)
        .disabled(!document.canUndo)

        Button(document.redoActionName.map { "Redo \($0)" } ?? "Redo") {
            document.redo()
        }
        .keyboardShortcut("z", modifiers: [.command, .shift])
        .disabled(!document.canRedo)
    }
}
