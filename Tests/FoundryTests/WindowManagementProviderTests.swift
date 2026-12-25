import XCTest
@testable import Foundry
import FoundryDomain
import FoundryServices

final class WindowManagementProviderTests: XCTestCase {
    private let provider = WindowManagementProvider()

    func testExposesOneCommandPerPlacement() async throws {
        for placement in WindowPlacement.allCases {
            let results = await provider.results(matching: WindowPlacementMetadata(placement).title)
            let result = try XCTUnwrap(results.first { $0.id == "window.\(placement.rawValue)" },
                                       "Missing command for \(placement)")
            XCTAssertEqual(result.primaryAction.behavior as? TileWindowAction, TileWindowAction(placement))
        }
    }

    func testEveryPlacementUsesARealSymbolAndAUniqueTitle() {
        let metadata = WindowPlacement.allCases.map(WindowPlacementMetadata.init)
        for item in metadata {
            XCTAssertNotNil(NSImage(systemSymbolName: item.icon, accessibilityDescription: nil), "Unknown SF Symbol \(item.icon) for \(item.title)")
        }
        XCTAssertEqual(Set(metadata.map(\.title)).count, metadata.count)
    }

    func testRegistryKeepsTheFullCatalogForAnOverviewQuery() async {
        let diagnostics = DiagnosticsService()
        let registry = CommandRegistry(
            providers: [provider],
            usageRanking: UsageRankingStore.scratch(diagnostics),
            diagnostics: diagnostics
        )

        let results = await registry.immediateResults(matching: "window")

        XCTAssertEqual(results.count, WindowPlacement.allCases.count)
    }

    func testAliasesResolveToTheExpectedPlacement() async throws {
        let matches: [(query: String, placement: WindowPlacement)] = [
            ("left half", .leftHalf),
            ("tile right", .rightHalf),
            ("max", .maximize),
            ("center window", .center),
            ("undo tile", .restore),
            ("next monitor", .nextDisplay),
            ("grow", .increaseSize),
            ("third right", .rightThird),
            ("top-left", .topLeft),
            ("nudge down", .nudgeDown),
        ]
        for match in matches {
            let results = await provider.results(matching: match.query)
            let result = try XCTUnwrap(results.first { $0.id == "window.\(match.placement.rawValue)" },
                                       "No result for query \(match.query)")
            XCTAssertEqual(result.primaryAction.behavior as? TileWindowAction, TileWindowAction(match.placement), "Wrong placement for query \(match.query)")
        }
    }

    func testHomeDefaultsSurfaceAsDefaultResults() async throws {
        let results = try await provider.defaultResults()
        XCTAssertEqual(results.map(\.id), WindowPlacement.homeDefaults.map { "window.\($0.rawValue)" })
    }

    func testLayoutOverviewIncludesEveryPlacementForEveryOverviewKeyword() async throws {
        for keyword in ["tile", "window", "layout", "snap"] {
            let results = await provider.results(matching: keyword)
            let placements = results.compactMap { result -> WindowPlacement? in
                (result.primaryAction.behavior as? TileWindowAction)?.placement
            }

            XCTAssertEqual(Set(placements), Set(WindowPlacement.allCases), "Incomplete layout catalog for \(keyword)")
            XCTAssertEqual(placements.count, WindowPlacement.allCases.count, "Duplicate layout result for \(keyword)")
        }
    }

    func testCachedDefaultsAndCustomAliasIsolation() async throws {
        let firstDefaults = try await provider.defaultResults()
        let secondDefaults = try await provider.defaultResults()
        XCTAssertEqual(firstDefaults.map(\.id), secondDefaults.map(\.id))

        let customRequest = CommandSearchRequest(query: "zoomie", customAliases: ["window.maximize": ["zoomie"]])
        let customResults = try await provider.search(customRequest)
        let maxCustom = try XCTUnwrap(customResults.first { $0.id == "window.maximize" })
        XCTAssertTrue(maxCustom.searchAliases.contains("zoomie"))

        let plainResults = await provider.results(matching: "maximize")
        let maxPlain = try XCTUnwrap(plainResults.first { $0.id == "window.maximize" })
        XCTAssertFalse(maxPlain.searchAliases.contains("zoomie"))
    }

}
