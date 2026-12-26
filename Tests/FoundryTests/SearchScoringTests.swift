import XCTest
@testable import Foundry
import FoundryDomain

final class SearchScoringTests: XCTestCase {
    func testPayloadPreservesRawInputAfterWhitespace() {
        for (prefix, value) in [("json", #"{"a":1}"#), ("epoch", "-123"), ("unix", "-123"), ("url decode", "%2Fdocs"),
                                ("base64", "café"), ("base64", "🙌"), ("base64", "👩‍💻 café!")] {
            let query = prefix + " " + value
            XCTAssertEqual(SearchScoring.payload(in: query, preparedQuery: .init(query: query), normalizedPrefixes: [prefix]), value)
        }
    }

    func testFuzzyMatchLeavesRoomForLaterTokens() {
        for title in ["Safari Files", "Safari Files SFR", "Safari Files SFR Notes"] {
            XCTAssertEqual(SearchScoring.match(query: "sfr fi", title: title)?.editDistance, 6, title)
        }
    }

    func testFieldPrecedenceAndBestMatchWithinEachField() {
        let aliases = SearchScoring.match(query: "set", title: "Tools", aliases: ["settings", "setup"])
        XCTAssertEqual(aliases?.tier, .aliasPrefix)
        XCTAssertEqual(aliases?.candidateLength, 5)
        let exact = SearchScoring.match(query: "set", title: "Set", aliases: ["settings", "setup"])
        XCTAssertEqual(exact?.tier, .titleExact)
        XCTAssertTrue(SearchScoring.isBetter(exact!, than: aliases!))
        XCTAssertEqual(SearchScoring.match(query: "set", title: "Set", aliases: ["setup", "set"])?.tier, .aliasExact)

        let title = SearchScoring.match(query: "kbrd", title: "Keyboard", subtitle: "kbrd", keywords: [], aliases: [])
        XCTAssertEqual(title?.tier, .titleFuzzy)
        let keyword = SearchScoring.match(query: "set", title: "Tools", subtitle: nil, keywords: ["settings", "set"], aliases: [])
        XCTAssertEqual(keyword?.kind, .exact)
    }

    func testNormalizationKeepsPunctuationAndDiacriticsEquivalent() {
        XCTAssertEqual(SearchScoring.normalize("  WI-FI__2.0! "), "wi fi 2 0")
        XCTAssertEqual(SearchScoring.normalize("  WÍ-FÍ__2.0! "), "wi fi 2 0")
        let match = SearchScoring.match(query: "wifi settings", title: "Wi-Fi Settings")
        XCTAssertEqual(match?.kind, .tokenMatch)
        XCTAssertEqual(match?.exactTokenCount, 1)
    }

    func testExactAliasIsStrongestMatch() {
        let match = SearchScoring.match(query: "ship", title: "Deploy Project", aliases: ["ship"])
        XCTAssertEqual(match?.kind, .exact)
        XCTAssertEqual(match?.field, .alias)
        XCTAssertEqual(match?.tier, .aliasExact)
    }

    func testTitlePrefixBeatsOrderedTokenMatch() {
        let prefixMatch = SearchScoring.match(query: "keyboard", title: "Keyboard Settings")
        let tokenMatch = SearchScoring.match(query: "system settings", title: "Open System Settings")

        XCTAssertEqual(prefixMatch?.kind, .phrasePrefix)
        XCTAssertEqual(prefixMatch?.tier, .titlePrefix)
        XCTAssertEqual(tokenMatch?.kind, .tokenMatch)
        XCTAssertEqual(tokenMatch?.tier, .titleToken)
        XCTAssertTrue(SearchScoring.isBetter(prefixMatch!, than: tokenMatch!))
    }

    func testMultiWordQueriesRequireOrderedTokenCoverage() {
        XCTAssertEqual(SearchScoring.match(query: "system settings", title: "Open System Settings")?.kind, .tokenMatch)
        XCTAssertNil(SearchScoring.match(query: "settings system", title: "Open System Settings"))
    }

    func testTokenMatchKeepsOrderedCoverageAcrossTokens() {
        let match = SearchScoring.match(query: "open settings", title: "Open System Settings")
        XCTAssertEqual(match?.kind, .tokenMatch)
        XCTAssertEqual(match?.exactTokenCount, 2)
        XCTAssertNil(SearchScoring.match(query: "settings open", title: "Open System Settings"))
    }

    func testInitialsAndJoinedWordsConsumeOnlyTheirOwnTitleTokens() {
        let match = SearchScoring.match(query: "vs code", title: "Visual Studio Code")
        XCTAssertEqual(match?.tier, .titleAcronym)
        XCTAssertEqual(match?.exactTokenCount, 1)
        XCTAssertEqual(SearchScoring.match(query: "vs co", title: "Visual Studio Code")?.tier, .titleAcronym)
        XCTAssertEqual(SearchScoring.match(query: "wifi set", title: "Open Wi-Fi Settings")?.tier, .titleToken)
        XCTAssertNil(SearchScoring.match(query: "vs studio", title: "Visual Studio Code", allowFuzzy: false))
        XCTAssertNil(SearchScoring.match(query: "vs mail", title: "Visual Studio Code"))
    }

    func testCompoundNamesAcceptSplitWordsAndJoinedInitials() {
        XCTAssertEqual(SearchScoring.match(query: "text edit", title: "TextEdit")?.tier, .titleToken)
        XCTAssertEqual(SearchScoring.match(query: "screen shot", title: "Screenshot")?.tier, .titleToken)
        XCTAssertEqual(SearchScoring.match(query: "vscode", title: "Visual Studio Code")?.tier, .titleAcronym)
        XCTAssertEqual(SearchScoring.match(query: "abeditor", title: "Alpha Beta Editor")?.tier, .titleAcronym)
        XCTAssertNil(SearchScoring.match(query: "edit text", title: "TextEdit", allowFuzzy: false))
        XCTAssertNil(SearchScoring.match(query: "vscoder", title: "Visual Studio Code", allowFuzzy: false))
        XCTAssertNil(SearchScoring.match(query: "abeditor", title: "Alpha Other Beta Editor", allowFuzzy: false))
    }

    func testShortNameAbbreviationBeatsIncidentalLettersInSubtitle() throws {
        let app = try XCTUnwrap(SearchScoring.match(query: "mps", title: "Maps"))
        let command = try XCTUnwrap(SearchScoring.match(query: "mps", title: "Unix Timestamp",
            subtitle: "Convert timestamps and ISO dates", keywords: [], aliases: []))
        XCTAssertGreaterThan(app.score, command.score)
    }

    func testAdjacentSwapIsOneEditOnlyForWholeNames() {
        for (query, title) in [("slcak", "Slack"), ("safrai", "Safari"), ("termianl", "Terminal")] {
            XCTAssertEqual(SearchScoring.match(query: query, title: title)?.editDistance, 1)
            XCTAssertNil(SearchScoring.match(query: query, title: title, allowFuzzy: false))
        }
        XCTAssertNil(SearchScoring.match(query: "mial", title: "Mail"))
        XCTAssertNil(SearchScoring.match(query: "safiar", title: "Safari"))
        XCTAssertNil(SearchScoring.match(query: "trahs", title: "Empty Trash", aliases: ["trash"]))
        XCTAssertNil(SearchScoring.match(query: "resatrt", title: "Restart Mac", aliases: ["restart"]))
    }

    func testFuzzyMatchingHandlesTyposButRejectsShortQueries() {
        let match = SearchScoring.match(query: "keybord", title: "Keyboard Settings")
        XCTAssertEqual(match?.kind, .fuzzy)
        XCTAssertEqual(match?.editDistance, 1)
        XCTAssertEqual(SearchScoring.match(query: "calender", title: "Calendar")?.editDistance, 1)
        XCTAssertNil(SearchScoring.match(query: "x", title: "Example Command", allowFuzzy: true))
        XCTAssertNil(SearchScoring.match(query: "keybord", title: "Keyboard Settings", allowFuzzy: false))
    }

    func testExactMetadataMatchBeatsFuzzyMetadataMatch() {
        let exact = SearchScoring.match(query: "workspace", title: "Project", subtitle: "Workspace", keywords: [], aliases: [])
        let fuzzy = SearchScoring.match(query: "workspace", title: "Project", subtitle: "Workspace Tools", keywords: [], aliases: [])

        XCTAssertTrue(SearchScoring.isBetter(exact!, than: fuzzy!))
    }

    func testFuzzyMatchingSupportsRaycastStyleAbbreviations() {
        XCTAssertNotNil(SearchScoring.match(query: "msg", title: "Messages"))
        XCTAssertNotNil(SearchScoring.match(query: "vs code", title: "Visual Studio Code"))
        XCTAssertNotNil(SearchScoring.match(query: "utub vid", title: "Search YouTube Videos"))
        XCTAssertNotNil(SearchScoring.match(query: "wifi settings", title: "Wi-Fi Settings"))
    }

    func testFuzzyMatchingRequiresEveryQueryToken() {
        XCTAssertNotNil(SearchScoring.match(query: "project dash", title: "Open Project Dashboard"))
        XCTAssertNil(SearchScoring.match(query: "project missing", title: "Open Project Dashboard"))
    }

    func testAliasesAreStrictAndDoNotUseFuzzyMatching() {
        XCTAssertEqual(SearchScoring.match(query: "ship", title: "Deploy Project", aliases: ["ship"])?.tier, .aliasExact)
        XCTAssertNil(SearchScoring.match(query: "shp", title: "Deploy Project", aliases: ["ship"]))
        XCTAssertNil(SearchScoring.match(query: "ch", title: "Emoji & Symbols", aliases: ["characters"]))
    }

    func testAliasPrefixRequiresThreeCharacters() {
        XCTAssertEqual(SearchScoring.match(query: "char", title: "Emoji & Symbols", aliases: ["characters"])?.tier, .aliasPrefix)
        XCTAssertNil(SearchScoring.match(query: "ch", title: "Emoji & Symbols", aliases: ["characters"]))
    }

    func testSubtitleAndKeywordMatchesRankBelowTitleMatches() {
        let titleMatch = SearchScoring.match(query: "project dashboard", title: "Project Dashboard", subtitle: "Open the workspace", keywords: [], aliases: [])
        let subtitleMatch = SearchScoring.match(query: "workspace", title: "Project Dashboard", subtitle: "Open the workspace", keywords: [], aliases: [])
        let keywordMatch = SearchScoring.match(query: "deploy", title: "Project Dashboard", subtitle: nil, keywords: ["deploy", "release"], aliases: [])

        XCTAssertEqual(titleMatch?.tier, .titleExact)
        XCTAssertEqual(subtitleMatch?.tier, .subtitle)
        XCTAssertEqual(keywordMatch?.tier, .keyword)
        XCTAssertTrue(SearchScoring.isBetter(titleMatch!, than: subtitleMatch!))
        XCTAssertTrue(SearchScoring.isBetter(subtitleMatch!, than: keywordMatch!))
    }

    func testExactTokenCountBreaksTiesWithinATier() {
        let bothExact = SearchScoring.match(query: "open settings", title: "Open System Settings")
        let oneExact = SearchScoring.match(query: "sys settings", title: "Open System Settings")

        XCTAssertEqual(bothExact?.kind, .tokenMatch)
        XCTAssertEqual(bothExact?.exactTokenCount, 2)
        XCTAssertEqual(oneExact?.exactTokenCount, 1)
        XCTAssertTrue(SearchScoring.isBetter(bothExact!, than: oneExact!))
    }

    func testSensitivityControlsFuzzyBreadth() {
        XCTAssertNil(SearchScoring.match(query: "kbrd", title: "Keyboard Settings", subtitle: nil, keywords: [], aliases: [], sensitivity: .high))
        XCTAssertNotNil(SearchScoring.match(query: "kbrd", title: "Keyboard Settings", subtitle: nil, keywords: [], aliases: [], sensitivity: .medium))
        XCTAssertNotNil(SearchScoring.match(query: "kbrd", title: "Keyboard Settings", subtitle: nil, keywords: [], aliases: [], sensitivity: .low))
    }

    func testLooseSubsequenceRequiresReasonableDensity() {
        XCTAssertNotNil(SearchScoring.match(query: "kbrd", title: "Keyboard Settings"))
        XCTAssertNil(SearchScoring.match(query: "xyz", title: "A Very Long Unrelated Command Name"))
    }

    func testPayloadReturnsRawRemainderAfterPrefix() {
        XCTAssertEqual(SearchScoring.payload(in: "base64 SGVsbG8=", prefixes: ["base64", "b64"]), "SGVsbG8=")
        XCTAssertEqual(SearchScoring.payload(in: "KILL Finder", prefixes: ["kill"]), "Finder")
        XCTAssertEqual(SearchScoring.payload(in: "kill process Safari", prefixes: ["kill process"]), "Safari")
    }

    func testPayloadIgnoresPunctuationBetweenPrefixAndValue() {
        XCTAssertEqual(SearchScoring.payload(in: "base64!!x", prefixes: ["base64"]), "x")
        XCTAssertEqual(SearchScoring.payload(in: "port: 3000", prefixes: ["port"]), "3000")
        XCTAssertEqual(SearchScoring.payload(in: "kill,process Finder", prefixes: ["kill process"]), "Finder")
    }

    func testPayloadHandlesDiacriticsInPrefixRegion() {
        XCTAssertEqual(SearchScoring.payload(in: "kíll finder", prefixes: ["kill"]), "finder")
    }

    func testPayloadReturnsEmptyForBarePrefixAndNilForNonMatch() {
        XCTAssertEqual(SearchScoring.payload(in: "kill", prefixes: ["kill"]), "")
        XCTAssertNil(SearchScoring.payload(in: "kil now", prefixes: ["kill"]))
        XCTAssertNil(SearchScoring.payload(in: "port", prefixes: ["base64"]))
    }

    func testAliasFollowedByInputPassesThePrefilter() {
        let title = SearchScoring.normalize("Unix Timestamp")
        XCTAssertTrue(SearchScoring.matches(
            SearchScoring.PreparedQuery(query: "epoch 1700000000"),
            searchableMask: SearchScoring.characterMask(title),
            normalizedTitle: title,
            normalizedSubtitle: nil,
            normalizedAliases: ["epoch"],
            normalizedCustomAliases: [],
            sensitivity: .medium
        ))
    }

    func testPreparedPayloadAndNormalizedCustomAliasesMatchUnpreparedBehavior() {
        let prepared = SearchScoring.PreparedQuery(query: "base64!!SGVsbG8=")
        XCTAssertEqual(
            SearchScoring.payload(in: "base64!!SGVsbG8=", preparedQuery: prepared, normalizedPrefixes: ["base64", "b64"]),
            "SGVsbG8="
        )
        let query = SearchScoring.PreparedQuery(query: "ship")
        let title = SearchScoring.normalize("Deploy Project")
        let mask = SearchScoring.characterMask(title)
        XCTAssertTrue(SearchScoring.matches(
            query,
            searchableMask: mask,
            normalizedTitle: title,
            normalizedSubtitle: nil,
            normalizedAliases: [],
            normalizedCustomAliases: ["ship"],
            sensitivity: .medium
        ))
        XCTAssertFalse(SearchScoring.matches(
            query,
            searchableMask: mask,
            normalizedTitle: title,
            normalizedSubtitle: nil,
            normalizedAliases: [],
            normalizedCustomAliases: ["other"],
            sensitivity: .medium
        ))
    }
}
