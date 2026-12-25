import XCTest
@testable import Foundry

final class AlfredSnippetImporterTests: XCTestCase {
    func testImportsAlfredSnippetsFromPreferencesBundle() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("alfred-\(UUID().uuidString)/Alfred.alfredpreferences")
        let collection = root.appendingPathComponent("snippets/Work")
        try FileManager.default.createDirectory(at: collection, withIntermediateDirectories: true)
        let files = [
            ("Signature [A1].json", #"{"alfredsnippet":{"snippet":"Best,\nSam","uid":"A1","name":"Signature","keyword":"sig"}}"#),
            ("Address [A2].json", #"{"alfredsnippet":{"snippet":"1 Infinite Loop","uid":"A2","name":"Address","keyword":"addr"}}"#),
            ("Short sig [A3].json", #"{"alfredsnippet":{"snippet":"Sam","uid":"A3","name":"","keyword":"sig"}}"#),
            ("info.plist", "not json"),
        ]
        for (name, body) in files {
            try body.write(to: collection.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let snippets = AlfredSnippetImporter(preferencesRoot: root).snippets()
        XCTAssertEqual(snippets.count, 3)
        XCTAssertEqual(Set(snippets.map(\.title)), ["Signature", "Address", "Sam"])
        XCTAssertEqual(snippets.first { $0.title == "Signature" }?.content, "Best,\nSam")
    }

    func testMissingPreferencesBundleImportsNothing() {
        XCTAssertEqual(AlfredSnippetImporter(preferencesRoot: nil).snippets().count, 0)
        XCTAssertEqual(AlfredSnippetImporter(preferencesRoot: URL(fileURLWithPath: "/nonexistent")).snippets().count, 0)
    }

    func testConcurrentImportPreservesSortedOrderAndHandlesLargeFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("alfred-par-\(UUID().uuidString)/Alfred.alfredpreferences")
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let collectionA = root.appendingPathComponent("snippets/A")
        let collectionB = root.appendingPathComponent("snippets/B")
        try FileManager.default.createDirectory(at: collectionA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: collectionB, withIntermediateDirectories: true)

        for i in 0..<80 {
            let folder = i % 2 == 0 ? collectionA : collectionB
            let padded = String(format: "%03d", i)
            let json = #"{"alfredsnippet":{"snippet":"Body \#(padded)","uid":"\#(padded)","name":"Item \#(padded)","keyword":"kw\#(padded)"}}"#
            try json.write(to: folder.appendingPathComponent("item-\(padded).json"), atomically: true, encoding: .utf8)
        }
        // Oversized (> 64 KB) snippet exercises fallback path
        let bigBody = String(repeating: "x", count: 70_000)
        let bigJSON = #"{"alfredsnippet":{"snippet":"\#(bigBody)","uid":"big","name":"BigSnippet","keyword":"big"}}"#
        try bigJSON.write(to: collectionB.appendingPathComponent("z-big.json"), atomically: true, encoding: .utf8)
        // Corrupt and empty snippets must be skipped
        try "not valid json".write(to: collectionA.appendingPathComponent("corrupt.json"), atomically: true, encoding: .utf8)
        try #"{"alfredsnippet":{"snippet":"","uid":"e","name":"Empty"}}"#.write(
            to: collectionA.appendingPathComponent("empty.json"),
            atomically: true,
            encoding: .utf8
        )

        let imported = AlfredSnippetImporter(preferencesRoot: root).snippets()
        XCTAssertEqual(imported.count, 81)
        let expectedA = stride(from: 0, to: 80, by: 2).map { String(format: "Item %03d", $0) }
        let expectedB = stride(from: 1, to: 80, by: 2).map { String(format: "Item %03d", $0) } + ["BigSnippet"]
        XCTAssertEqual(imported.map(\.title), expectedA + expectedB)
        XCTAssertEqual(imported.last?.content.count, 70_000)
    }
}
