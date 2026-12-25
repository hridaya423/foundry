import FoundryDomain
import XCTest
@testable import Foundry

final class BuiltInCommandProviderTests: XCTestCase {
    func testDefaultResultsAreStableAcrossCalls() async {
        let provider = BuiltInCommandProvider()

        let first = await provider.defaultResults()
        let second = await provider.defaultResults()

        XCTAssertFalse(first.isEmpty)
        XCTAssertEqual(first.map(\.id), second.map(\.id))
        XCTAssertEqual(first.map(\.title), second.map(\.title))
        XCTAssertTrue(first.allSatisfy { $0.searchAliases.isEmpty })
    }

    func testEmptyQueryReturnsNoResultsAndCustomAliasesStayIsolated() async throws {
        let provider = BuiltInCommandProvider()

        let empty = await provider.results(matching: "   ")
        XCTAssertTrue(empty.isEmpty)

        let customRequest = CommandSearchRequest(query: "sparkleburst", customAliases: ["foundry.confetti": ["sparkleburst"]])
        let customResults = await provider.search(customRequest)
        let confettiCustom = try XCTUnwrap(customResults.first { $0.id == "foundry.confetti" })
        XCTAssertTrue(confettiCustom.searchAliases.contains("sparkleburst"))

        let plainResults = await provider.results(matching: "confetti")
        let confettiPlain = try XCTUnwrap(plainResults.first { $0.id == "foundry.confetti" })
        XCTAssertFalse(confettiPlain.searchAliases.contains("sparkleburst"))
    }
}
