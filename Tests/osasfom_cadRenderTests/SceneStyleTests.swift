import SceneKit
import XCTest
import osasfom_cadCore

@testable import osasfom_cadRender

/// Switching between light and dark while a project is open. Most nodes are
/// only rebuilt when what they show changes, so a palette that is not part of
/// that check would leave some of the scene in the old colours.
@MainActor
final class SceneStyleTests: XCTestCase {

    private var document: CADDocument!
    private var controller: SceneController!

    override func setUp() async throws {
        document = CADDocument()
        document.addBody(.box)
        document.addPort()
        controller = SceneController()
        sync()
    }

    private func sync() {
        let resolved = document.resolved
        let domain = resolved.simulation.domain ?? BodyBounds(center: .zero, size: Vec3(repeating: 10))
        controller.sync(
            resolved: resolved,
            materials: document.state.materials,
            selectedBodyIDs: document.selectedBodyIDs,
            meshPreview: SceneController.MeshPreview(
                linesPerAxis: [[-5, 0, 5], [-5, 0, 5], [-5, 0, 5]], bounds: domain, focus: .zero
            ),
            options: SceneController.ViewOptions(showMesh: true)
        )
    }

    /// Every colour drawn in the scene, however deep its node is.
    private func colorsInScene() -> Set<NSColor> {
        var colors: Set<NSColor> = []
        controller.scene.rootNode.enumerateHierarchy { node, _ in
            for material in node.geometry?.materials ?? [] {
                for contents in [material.diffuse.contents, material.emission.contents] {
                    if let color = contents as? NSColor { colors.insert(color) }
                }
            }
        }
        return colors
    }

    private func lineColors(_ style: SceneStyle) -> [String: NSColor] {
        [
            "selection": style.selection, "grid": style.grid,
            "axisX": style.axisX, "axisY": style.axisY, "axisZ": style.axisZ,
            "domain": style.domain, "simulationMesh": style.simulationMesh, "port": style.port
        ]
    }

    private func missing(_ style: SceneStyle) -> [String] {
        let colors = colorsInScene()
        return lineColors(style).filter { !colors.contains($0.value) }.keys.sorted()
    }

    func testSwitchingRecoloursEverythingAlreadyInTheScene() {
        XCTAssertEqual(missing(.dark), [], "all of it is on show")

        controller.style = .light
        sync()

        XCTAssertEqual(missing(.light), [])
        XCTAssertEqual(missing(.dark), lineColors(.dark).keys.sorted(), "nothing left behind")
        XCTAssertFalse(colorsInScene().contains(SceneStyle.dark.selectionGlow))
    }

    /// Checked on an empty scene, whose floor has both kinds of line. Under a
    /// model the spacing can leave it without any major ones.
    func testBothKindsOfFloorLineAreRecoloured() {
        controller = SceneController()
        XCTAssertTrue(colorsInScene().isSuperset(of: [SceneStyle.dark.grid, SceneStyle.dark.gridMajor]))

        controller.style = .light

        XCTAssertTrue(colorsInScene().isSuperset(of: [SceneStyle.light.grid, SceneStyle.light.gridMajor]))
        XCTAssertTrue(colorsInScene().isDisjoint(with: [SceneStyle.dark.grid, SceneStyle.dark.gridMajor]))
    }

    func testSwitchingThereAndBackChangesNothing() {
        let before = colorsInScene()
        let nodeCount = controller.scene.rootNode.childNodes { _, _ in true }.count
        controller.cameraNode.position = SCNVector3(1, 2, 3)

        for style in [SceneStyle.light, .dark] {
            controller.style = style
            sync()
        }

        XCTAssertEqual(colorsInScene(), before)
        XCTAssertEqual(controller.scene.rootNode.childNodes { _, _ in true }.count, nodeCount, "no doubled nodes")
        XCTAssertEqual(controller.cameraNode.position.x, 1, "the view stays where the user put it")
    }

    /// Materials keep their own colour unless selected, in either palette.
    func testTheDarkPaletteLeavesASelectedBodysOwnColourAlone() {
        let copper = RGBAColor(red: 0.78, green: 0.46, blue: 0.18, alpha: 0.5)
        XCTAssertEqual(SceneStyle.dark.selected(copper), copper)
        XCTAssertNotEqual(SceneStyle.light.selected(copper), copper)
        XCTAssertEqual(SceneStyle.light.selected(copper).alpha, 0.5, "see-through stays see-through")
    }
}
