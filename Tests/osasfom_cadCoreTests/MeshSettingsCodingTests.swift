import XCTest

@testable import osasfom_cadCore

/// The mesh feature rules are new settings, and a project saved before they
/// existed has none of their keys.
final class MeshSettingsCodingTests: XCTestCase {

    private let ruleKeys = [
        "thirdsRuleOnMetalEdges", "minimumCellsPerLayer", "minimumCellsPerMetalFeature", "minimumCellsPerFeedGap"
    ]

    func testSettingsSavedBeforeTheFeatureRulesLoadWithTheRulesOn() throws {
        let saved = MeshSettings(cellsPerWavelength: 15, maxGrowthRatio: 1.3)
        var object = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any]
        )
        for key in ruleKeys {
            XCTAssertNotNil(object.removeValue(forKey: key), "\(key) is written")
        }

        let legacy = try JSONSerialization.data(withJSONObject: object)
        XCTAssertEqual(try JSONDecoder().decode(MeshSettings.self, from: legacy), saved)
    }

    func testFeatureRulesRoundTrip() throws {
        let settings = MeshSettings(
            thirdsRuleOnMetalEdges: false,
            minimumCellsPerLayer: 6,
            minimumCellsPerMetalFeature: 2,
            minimumCellsPerFeedGap: 1
        )
        let decoded = try JSONDecoder().decode(MeshSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(decoded, settings)
    }
}
