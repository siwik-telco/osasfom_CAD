import XCTest

@testable import osasfom_cadCore

/// Which project is in which tab. The rules here decide whether opening one
/// project can cost the user another, so they are pinned without a window.
@MainActor
final class ProjectWorkspaceTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("osasfom-tabs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func savedDocument(_ name: String) throws -> CADDocument {
        let document = CADDocument(state: CADModelState(name: name))
        document.addBody(.box)
        try document.save(to: directory.appendingPathComponent("\(name).osasfomcad"))
        return document
    }

    private func titles(_ workspace: ProjectWorkspace) -> [String] {
        workspace.tabs.map { $0.document?.displayName ?? "start" }
    }

    func testLaunchesOnTheStartPage() {
        let workspace = ProjectWorkspace()
        XCTAssertEqual(titles(workspace), ["start"])
        XCTAssertTrue(workspace.activeTabIsVacant)
    }

    // MARK: - Opening

    func testANewTabLeavesTheOpenProjectAlone() throws {
        let workspace = ProjectWorkspace()
        let lpda = try savedDocument("lpda")
        workspace.openInActiveTab(lpda)
        workspace.openInNewTab(try savedDocument("patch"))

        XCTAssertEqual(titles(workspace), ["lpda", "patch"])
        XCTAssertEqual(workspace.activeTab.document?.displayName, "patch")
        XCTAssertTrue(workspace.tabs[0].document === lpda)
    }

    func testANewTabLandsRightOfTheActiveOne() throws {
        let workspace = ProjectWorkspace()
        workspace.openInActiveTab(try savedDocument("a"))
        workspace.openInNewTab(try savedDocument("b"))
        workspace.activate(workspace.tabs[0].id)
        workspace.openInNewTab(try savedDocument("c"))

        XCTAssertEqual(titles(workspace), ["a", "c", "b"])
    }

    /// The identity has to change with the project: the app keys the solver's
    /// results on it, and one model's must not show up on another.
    func testReplacingTheActiveProjectKeepsItsPlaceButNotItsIdentity() throws {
        let workspace = ProjectWorkspace()
        workspace.openInActiveTab(try savedDocument("a"))
        workspace.openInNewTab(try savedDocument("b"))
        workspace.activate(workspace.tabs[0].id)
        let replaced = workspace.activeTabID

        workspace.openInActiveTab(try savedDocument("c"))

        XCTAssertEqual(titles(workspace), ["c", "b"])
        XCTAssertEqual(workspace.activeTab.document?.displayName, "c")
        XCTAssertNotEqual(workspace.activeTabID, replaced)
    }

    func testOnlyAnUntouchedProjectIsVacant() throws {
        let workspace = ProjectWorkspace()
        workspace.startNewProject()
        XCTAssertTrue(workspace.activeTabIsVacant, "nothing in it yet")

        let document = try XCTUnwrap(workspace.activeTab.document)
        document.addBody(.box)
        XCTAssertFalse(workspace.activeTabIsVacant, "edited")

        try document.save(to: directory.appendingPathComponent("saved.osasfomcad"))
        XCTAssertFalse(workspace.activeTabIsVacant, "saved, but still an open project")
    }

    func testFindsAFileThatIsAlreadyOpenHoweverItIsSpelled() throws {
        let workspace = ProjectWorkspace()
        workspace.openInActiveTab(try savedDocument("patch"))
        let tab = workspace.activeTabID

        let dotted = directory.appendingPathComponent("./patch.osasfomcad")
        XCTAssertEqual(workspace.tab(showing: dotted)?.id, tab)

        let link = directory.appendingPathComponent("link.osasfomcad")
        try FileManager.default.createSymbolicLink(
            at: link,
            withDestinationURL: directory.appendingPathComponent("patch.osasfomcad")
        )
        XCTAssertEqual(workspace.tab(showing: link)?.id, tab)
        XCTAssertNil(workspace.tab(showing: directory.appendingPathComponent("other.osasfomcad")))
    }

    // MARK: - New projects and the start page

    func testNewProjectUsesTheStartPageThenTabsOfItsOwn() {
        let workspace = ProjectWorkspace()
        workspace.startNewProject()
        workspace.startNewProject()
        XCTAssertEqual(titles(workspace), ["Untitled", "Untitled 2"])
    }

    func testThereIsOnlyEverOneStartPage() throws {
        let workspace = ProjectWorkspace()
        workspace.openInActiveTab(try savedDocument("a"))
        workspace.showStartPage()
        workspace.activate(workspace.tabs[0].id)
        workspace.showStartPage()

        XCTAssertEqual(titles(workspace), ["a", "start"])
        XCTAssertTrue(workspace.activeTab.isStartPage)
    }

    // MARK: - Closing

    func testClosingTheActiveTabMovesToItsNeighbour() throws {
        let workspace = ProjectWorkspace()
        workspace.openInActiveTab(try savedDocument("a"))
        workspace.openInNewTab(try savedDocument("b"))
        workspace.openInNewTab(try savedDocument("c"))

        workspace.activate(workspace.tabs[1].id)
        workspace.close(workspace.activeTabID)
        XCTAssertEqual(workspace.activeTab.document?.displayName, "c", "the one to the right")

        workspace.close(workspace.activeTabID)
        XCTAssertEqual(workspace.activeTab.document?.displayName, "a", "nothing to the right")
    }

    func testClosingABackgroundTabKeepsTheActiveOneInFront() throws {
        let workspace = ProjectWorkspace()
        workspace.openInActiveTab(try savedDocument("a"))
        workspace.openInNewTab(try savedDocument("b"))
        workspace.close(workspace.tabs[0].id)

        XCTAssertEqual(titles(workspace), ["b"])
        XCTAssertEqual(workspace.activeTab.document?.displayName, "b")
    }

    func testClosingTheLastTabReturnsToTheStartPage() throws {
        let workspace = ProjectWorkspace()
        workspace.openInActiveTab(try savedDocument("a"))
        workspace.close(workspace.activeTabID)
        XCTAssertEqual(titles(workspace), ["start"])
        XCTAssertTrue(workspace.activeTab.isStartPage)
    }
}
