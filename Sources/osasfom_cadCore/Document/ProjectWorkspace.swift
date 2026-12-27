import Foundation

/// One tab: an open project, or the start page while there is none in it yet.
public struct ProjectTab: Identifiable {
    public let id: UUID
    /// `nil` on the start page.
    public let document: CADDocument?

    init(id: UUID = UUID(), document: CADDocument?) {
        self.id = id
        self.document = document
    }

    public var isStartPage: Bool { document == nil }
}

/// The open tabs, in the order they are shown, and which one is in front.
///
/// Lives in Core for the same reason `RecentProjects` does: where a tab lands,
/// which neighbour takes over when one closes, and whether a file is already
/// open are rules worth testing without a window. Asking the user anything —
/// where to open, whether to save — is the app's job; by the time a method
/// here is called the answer is known.
@MainActor
public final class ProjectWorkspace: ObservableObject {
    /// Never empty: closing the last tab leaves a start page behind.
    @Published public private(set) var tabs: [ProjectTab]
    @Published public private(set) var activeTabID: UUID

    public init() {
        let startPage = ProjectTab(document: nil)
        tabs = [startPage]
        activeTabID = startPage.id
    }

    private var activeIndex: Int {
        tabs.firstIndex { $0.id == activeTabID } ?? 0
    }

    public var activeTab: ProjectTab { tabs[activeIndex] }

    /// True when opening a project in the active tab would take nothing away:
    /// it shows the start page, or a new project nobody has touched.
    public var activeTabIsVacant: Bool {
        activeTab.document?.isUntouched ?? true
    }

    /// The tab a file is already open in, if any.
    ///
    /// One file in two tabs would be two documents saving over each other, so
    /// symlinks are resolved as well as `.` and `..`.
    public func tab(showing url: URL) -> ProjectTab? {
        let target = url.resolvingSymlinksInPath()
        return tabs.first { $0.document?.fileURL?.resolvingSymlinksInPath() == target }
    }

    public func activate(_ id: UUID) {
        guard id != activeTabID, tabs.contains(where: { $0.id == id }) else { return }
        activeTabID = id
    }

    /// Puts `document` in a tab of its own, right of the active one.
    public func openInNewTab(_ document: CADDocument) {
        insertAfterActive(ProjectTab(document: document))
    }

    /// Puts `document` where the active tab is.
    ///
    /// The tab gets a new identity along with the new project, so whatever the
    /// app keeps per tab — results, camera, a running solve — starts fresh
    /// instead of carrying over to a model it does not belong to.
    public func openInActiveTab(_ document: CADDocument) {
        let tab = ProjectTab(document: document)
        tabs[activeIndex] = tab
        activeTabID = tab.id
    }

    /// Starts an empty project, in the active tab if that is the start page
    /// and in a new one otherwise. Untitled projects are numbered apart, since
    /// the name is all that tells their tabs from one another.
    public func startNewProject() {
        let taken = Set(tabs.compactMap { $0.document?.displayName })
        let name = CADModelState.uniqueName(base: "Untitled", taken: taken)
        let document = CADDocument(state: CADModelState(name: name))
        if activeTab.isStartPage {
            openInActiveTab(document)
        } else {
            openInNewTab(document)
        }
    }

    /// Brings up the start page, reusing one that is already open.
    public func showStartPage() {
        if let existing = tabs.first(where: \.isStartPage) {
            activate(existing.id)
        } else {
            insertAfterActive(ProjectTab(document: nil))
        }
    }

    /// Closes a tab without asking. If it was in front, the tab to its right
    /// takes over, or the one to its left when it was the last in the row.
    public func close(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        var remaining = tabs
        remaining.remove(at: index)
        if remaining.isEmpty {
            remaining = [ProjectTab(document: nil)]
        }
        let wasActive = id == activeTabID
        tabs = remaining
        if wasActive {
            activeTabID = remaining[min(index, remaining.count - 1)].id
        }
    }

    private func insertAfterActive(_ tab: ProjectTab) {
        tabs.insert(tab, at: activeIndex + 1)
        activeTabID = tab.id
    }
}
