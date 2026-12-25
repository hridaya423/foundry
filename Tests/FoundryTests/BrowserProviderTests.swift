import Foundation
import SQLite3
import XCTest
import FoundryDomain
import FoundryServices
@testable import Foundry

final class BrowserProviderTests: XCTestCase {
    func testRecordLoadsForDifferentCacheKeysDoNotBlockEachOther() {
        let gate = BrowserRecordsLoadGate()
        let firstEntered = DispatchSemaphore(value: 0)
        let releaseFirst = DispatchSemaphore(value: 0)
        let secondEntered = DispatchSemaphore(value: 0)
        let firstKey = BrowserRecordsCache.Key(source: .firefox, kind: .history)
        let secondKey = BrowserRecordsCache.Key(source: .safari, kind: .bookmark)

        DispatchQueue.global().async {
            gate.withLock(for: firstKey) {
                firstEntered.signal()
                releaseFirst.wait()
            }
        }
        XCTAssertEqual(firstEntered.wait(timeout: .now() + 1), .success)

        DispatchQueue.global().async {
            _ = gate.withLock(for: secondKey) { secondEntered.signal() }
        }
        XCTAssertEqual(secondEntered.wait(timeout: .now() + 1), .success)
        releaseFirst.signal()
    }

    func testFirefoxSessionDecoderRejectsUnreasonableOutputSizeBeforeAllocation() {
        XCTAssertFalse(FirefoxSessionParser.isAllowedDecodedSize(64 * 1024 * 1024))
        XCTAssertTrue(FirefoxSessionParser.isAllowedDecodedSize(8 * 1024 * 1024))
    }

    func testFirefoxSessionDecoderRejectsMatchExpansionBeyondDeclaredSize() {
        var encoded = Data([0x6d, 0x6f, 0x7a, 0x4c, 0x7a, 0x34, 0x30, 0x00])
        encoded.append(contentsOf: withUnsafeBytes(of: UInt32(1).littleEndian, Array.init))
        encoded.append(contentsOf: [0x10, 0x78, 0x01, 0x00])

        XCTAssertNil(FirefoxSessionParser.parse(encoded))
    }

    func testChromeBookmarkParserWalksNestedFolders() {
        let object: [String: Any] = [
            "bookmark_bar": [
                "type": "folder",
                "children": [
                    ["type": "url", "name": "Foundry", "url": "https://example.com/foundry"],
                    ["type": "folder", "children": [["type": "url", "name": "Docs", "url": "https://example.com/docs"]]]
                ]
            ]
        ]

        let bookmarks = ChromeBookmarkParser.parse(object)
        XCTAssertEqual(bookmarks.map(\.title), ["Foundry", "Docs"])
        XCTAssertEqual(bookmarks.map(\.url), ["https://example.com/foundry", "https://example.com/docs"])
    }

    func testSafariBookmarkParserWalksNestedChildren() {
        let object = NSDictionary(dictionary: [
            "WebBookmarkType": "WebBookmarkTypeList",
            "Children": [
                NSDictionary(dictionary: [
                    "WebBookmarkType": "WebBookmarkTypeLeaf",
                    "URLString": "https://example.com/safari",
                    "URIDictionary": ["title": "Safari bookmark"]
                ])
            ]
        ])

        let bookmarks = SafariBookmarkParser.parse(object)
        XCTAssertEqual(bookmarks.count, 1)
        XCTAssertEqual(bookmarks.first?.title, "Safari bookmark")
        XCTAssertEqual(bookmarks.first?.url, "https://example.com/safari")
    }

    func testFirefoxSessionParserReadsSelectedEntryFromEachWindow() throws {
        let object: [String: Any] = [
            "windows": [
                ["tabs": [[
                    "index": 2,
                    "entries": [
                        ["title": "Old", "url": "https://example.com/old"],
                        ["title": "Current", "url": "https://example.com/current"]
                    ]
                ]]]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: object)

        let session = try XCTUnwrap(FirefoxSessionParser.parse(data))
        XCTAssertEqual(session.tabs.map(\.title), ["Current"])
        XCTAssertEqual(session.tabs.map(\.url), ["https://example.com/current"])
    }

    func testFirefoxSessionParserReadsMozillaLZ4LiteralBlock() throws {
        let json = #"{"windows":[{"tabs":[{"index":1,"entries":[{"title":"Current","url":"https://example.com/current"}]}]}]}"#.data(using: .utf8)!
        let literalLength = json.count
        var compressed = Data([0xf0, UInt8(literalLength - 15)])
        compressed.append(json)
        var encoded = Data([0x6d, 0x6f, 0x7a, 0x4c, 0x7a, 0x34, 0x30, 0x00])
        encoded.append(contentsOf: withUnsafeBytes(of: UInt32(literalLength).littleEndian, Array.init))
        encoded.append(compressed)

        let session = try XCTUnwrap(FirefoxSessionParser.parse(encoded))
        XCTAssertEqual(session.tabs.first?.url, "https://example.com/current")
    }

    func testBrowserLaunchDefaultsOnlyIncludeInstalledBrowsers() async {
        let results = await BrowserProvider(homeDirectory: temporaryHome()).defaultResults()
        XCTAssertTrue(results.contains { $0.id == "foundry.browser.safari" })
        XCTAssertEqual(results.count, BrowserSource.allCases.filter(\.isInstalled).count)
    }

    func testBrowserCategoryQueriesCanListAllItems() {
        let request = BrowserSearchRequest(query: "helium tabs")
        XCTAssertEqual(request.browser, .helium)
        XCTAssertEqual(request.kind, .tab)
        XCTAssertTrue(request.search.isEmpty)
    }

    func testBrowserProviderOnlyActivatesForExplicitBrowserIntent() {
        XCTAssertFalse(BrowserSearchRequest(query: "calculator").isBrowserIntent)
        XCTAssertTrue(BrowserSearchRequest(query: "helium tabs").isBrowserIntent)
        XCTAssertTrue(BrowserSearchRequest(query: "history github").isBrowserIntent)
    }

    func testFirefoxNativeMessagePayloadDecodesIntoLiveTabs() throws {
        let data = #"{"tabs":[{"title":"Firefox tab","url":"https://example.com"}]}"#.data(using: .utf8)!
        let payload = try JSONDecoder().decode(FirefoxLiveTabs.self, from: data)
        XCTAssertEqual(payload.tabs.count, 1)
        XCTAssertEqual(payload.tabs.first?.title, "Firefox tab")
        XCTAssertEqual(payload.tabs.first?.url, "https://example.com")
    }

    func testOneTabWithANullURLDoesNotDropTheOthers() throws {
        let data = Data(#"{"tabs":[{"title":"Kept","url":"https://example.com"},{"title":null,"url":null}]}"#.utf8)
        let payload = try JSONDecoder().decode(FirefoxLiveTabs.self, from: data)
        XCTAssertEqual(payload.tabs.map(\.title), ["Kept", ""])
    }

    func testHistoryKeepsPagesBeyondTheLastHundredVisitsAndNullTitlesFallBackToTheURL() async throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let profile = home.appendingPathComponent("Library/Application Support/Google/Chrome/Default")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        let visits = (1...150).map { "INSERT INTO visits (url, visit_time) VALUES (1, \(1_000 + $0));" }.joined()
        let script = "CREATE TABLE urls (id INTEGER PRIMARY KEY, title TEXT, url TEXT); CREATE TABLE visits (id INTEGER PRIMARY KEY, url INTEGER, visit_time INTEGER);"
            + "INSERT INTO urls VALUES (1, 'Busy page', 'https://busy.example'), (2, NULL, 'https://zebra.example');"
            + "INSERT INTO visits (url, visit_time) VALUES (2, 10);" + visits
        let created = ProcessRunner.runSynchronously(path: "/usr/bin/sqlite3", arguments: [profile.appendingPathComponent("History").path, script], timeout: 10)
        XCTAssertEqual(created?.succeeded, true)

        let results = await BrowserProvider(homeDirectory: home).results(matching: "history zebra")

        XCTAssertEqual(results.map(\.title), ["https://zebra.example"])
    }

    func testFirefoxShowsTabsFromTheCurrentSessionOnlyNotOlderBackups() async throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let backups = home.appendingPathComponent("Library/Application Support/Firefox/Profiles/abc.default/sessionstore-backups")
        try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
        let session = { (title: String) in
            Data(#"{"windows":[{"tabs":[{"index":1,"entries":[{"url":"https://example.com/\#(title)","title":"\#(title)"}]}]}]}"#.utf8)
        }
        try session("Current").write(to: backups.appendingPathComponent("recovery.js"))
        try session("Closed").write(to: backups.appendingPathComponent("previous.js"))

        let results = await BrowserProvider(homeDirectory: home, liveTabsCacheLifetime: 0).results(matching: "firefox tabs")

        XCTAssertEqual(results.filter { $0.title == "Current" || $0.title == "Closed" }.map(\.title), ["Current"])
    }

    func testProviderReturnsNoResultsWhenBrowserDataIsUnavailable() async {
        let results = await BrowserProvider(homeDirectory: temporaryHome()).results(matching: "history example")
        XCTAssertTrue(results.isEmpty)
    }

    func testLiveTabsAreNotHeldByTheDurableRecordsCache() async throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let tabsURL = FirefoxNativeTabsStore.url(home: home)
        try FileManager.default.createDirectory(at: tabsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"tabs":[{"title":"First tab","url":"https://example.com/first"}]}"#.utf8).write(to: tabsURL)
        let provider = BrowserProvider(homeDirectory: home, liveTabsCacheLifetime: 0)

        let first = await provider.results(matching: "firefox tabs")
        XCTAssertEqual(first.first?.title, "First tab")

        try Data(#"{"tabs":[{"title":"Second tab","url":"https://example.com/second"}]}"#.utf8).write(to: tabsURL)

        let refreshed = await provider.results(matching: "firefox tabs")
        XCTAssertEqual(refreshed.first?.title, "Second tab")
    }

    func testChromeBookmarkParserHandlesRealChromiumRootsStructure() {
        let object: [String: Any] = [
            "checksum": "deadbeef",
            "version": 1,
            "roots": [
                "bookmark_bar": [
                    "type": "folder",
                    "name": "Bookmarks Bar",
                    "children": [
                        ["type": "url", "name": "GitHub", "url": "https://github.com"],
                        [
                            "type": "folder",
                            "name": "Dev",
                            "children": [
                                ["type": "url", "name": "Swift", "url": "https://swift.org"]
                            ]
                        ]
                    ]
                ],
                "other": [
                    "type": "folder",
                    "name": "Other Bookmarks",
                    "children": [
                        ["type": "url", "name": "Docs", "url": "https://docs.example.com"]
                    ]
                ],
                "synced": [
                    "type": "folder",
                    "name": "Mobile Bookmarks",
                    "children": [
                        ["type": "url", "name": "Mobile", "url": "https://m.example.com"]
                    ]
                ]
            ]
        ]

        let bookmarks = ChromeBookmarkParser.parse(object)
        XCTAssertEqual(bookmarks.map(\.title), ["GitHub", "Swift", "Docs", "Mobile"])
        XCTAssertEqual(
            bookmarks.map(\.url),
            ["https://github.com", "https://swift.org", "https://docs.example.com", "https://m.example.com"]
        )
    }

    func testChromeBookmarkParserHandlesDirectFolderAndURLNode() {
        let node: [String: Any] = [
            "type": "folder",
            "children": [
                ["type": "url", "name": "Direct", "url": "https://direct.example.com"]
            ]
        ]
        let bookmarks = ChromeBookmarkParser.parse(node)
        XCTAssertEqual(bookmarks.map(\.title), ["Direct"])
        XCTAssertEqual(bookmarks.map(\.url), ["https://direct.example.com"])
    }

    func testSafariHistoryDeduplicatesAndUsesMostRecentVisitTitle() async throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let safariDir = home.appendingPathComponent("Library/Safari")
        try FileManager.default.createDirectory(at: safariDir, withIntermediateDirectories: true)
        let dbURL = safariDir.appendingPathComponent("History.db")
        try createSQLiteDatabase(at: dbURL, statements: [
            "CREATE TABLE history_items (id INTEGER PRIMARY KEY, url TEXT NOT NULL);",
            "CREATE TABLE history_visits (id INTEGER PRIMARY KEY, history_item INTEGER NOT NULL, visit_time REAL NOT NULL, title TEXT);",
            "CREATE INDEX history_visits_time_idx ON history_visits(visit_time);",
            "INSERT INTO history_items VALUES (1, 'https://apple.example'), (2, 'https://swift.example');",
            "INSERT INTO history_visits VALUES (1, 1, 100.0, 'Old Apple Title'), (2, 1, 300.0, 'New Apple Title'), (3, 2, 200.0, 'Swift Docs');"
        ])

        let results = await BrowserProvider(homeDirectory: home).results(matching: "safari history")
        XCTAssertEqual(results.map(\.title), ["New Apple Title", "Swift Docs"])
        XCTAssertEqual(results.first?.subtitle, "History - https://apple.example")
    }

    func testFirefoxHistoryUsesIndexedLastVisitDateAndBookmarksViaLibSQLite() async throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let profile = home.appendingPathComponent("Library/Application Support/Firefox/Profiles/test.default")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        let dbURL = profile.appendingPathComponent("places.sqlite")
        try createSQLiteDatabase(at: dbURL, statements: [
            "CREATE TABLE moz_places (id INTEGER PRIMARY KEY, url TEXT, title TEXT, last_visit_date INTEGER);",
            "CREATE INDEX moz_places_lastvisitdateindex ON moz_places(last_visit_date);",
            "CREATE TABLE moz_historyvisits (id INTEGER PRIMARY KEY, place_id INTEGER, visit_date INTEGER);",
            "CREATE TABLE moz_bookmarks (id INTEGER PRIMARY KEY, type INTEGER, fk INTEGER, title TEXT);",
            "INSERT INTO moz_places VALUES (1, 'https://mozilla.example', 'Mozilla Home', 2000), (2, 'https://mdn.example', 'MDN Web Docs', 5000);",
            "INSERT INTO moz_places VALUES (3, 'https://bookmarked.example', 'Bookmarked Page', NULL);",
            "INSERT INTO moz_bookmarks VALUES (1, 1, 3, 'Saved Bookmark'), (2, 2, NULL, 'Folder');"
        ])

        let provider = BrowserProvider(homeDirectory: home, liveTabsCacheLifetime: 0)
        let history = await provider.results(matching: "firefox history")
        XCTAssertEqual(history.map(\.title), ["MDN Web Docs", "Mozilla Home"])

        let bookmarks = await provider.results(matching: "firefox bookmarks")
        XCTAssertEqual(bookmarks.map(\.title), ["Saved Bookmark"])
        XCTAssertEqual(bookmarks.first?.subtitle, "Bookmark - Firefox")

        let combined = await provider.results(matching: "firefox example")
        XCTAssertEqual(Set(combined.map(\.title)), ["MDN Web Docs", "Mozilla Home", "Saved Bookmark"])
    }

    func testFirefoxHistoryFallsBackToHistoryVisitsWhenLastVisitDateIsEmpty() async throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let profile = home.appendingPathComponent("Library/Application Support/Firefox/Profiles/minimal.default")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        let dbURL = profile.appendingPathComponent("places.sqlite")
        try createSQLiteDatabase(at: dbURL, statements: [
            "CREATE TABLE moz_places (id INTEGER PRIMARY KEY, url TEXT, title TEXT);",
            "CREATE TABLE moz_historyvisits (id INTEGER PRIMARY KEY, place_id INTEGER, visit_date INTEGER);",
            "INSERT INTO moz_places VALUES (1, 'https://fallback.example', 'Fallback Entry');",
            "INSERT INTO moz_historyvisits VALUES (1, 1, 100), (2, 1, 200);"
        ])

        let results = await BrowserProvider(homeDirectory: home).results(matching: "firefox history fallback")
        XCTAssertEqual(results.map(\.title), ["Fallback Entry"])
    }

    func testReadingHistoryNeverTouchesTheBrowsersOwnFiles() async throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let profile = home.appendingPathComponent("Library/Application Support/Google/Chrome/Default")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        let dbURL = profile.appendingPathComponent("History")
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &handle), SQLITE_OK)
        defer { sqlite3_close(handle) }
        let sql = """
            PRAGMA journal_mode = WAL;
            CREATE TABLE urls (id INTEGER PRIMARY KEY, title TEXT, url TEXT, last_visit_time INTEGER, visit_count INTEGER, hidden INTEGER DEFAULT 0);
            INSERT INTO urls VALUES (1, 'Live Page', 'https://live.example', 1, 1, 0);
            CREATE TABLE visits (id INTEGER PRIMARY KEY, url INTEGER, visit_time INTEGER);
            INSERT INTO visits VALUES (1, 1, 1);
            """
        XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK)
        let shm = URL(fileURLWithPath: dbURL.path + "-shm")
        let wal = URL(fileURLWithPath: dbURL.path + "-wal")
        let before = try [shm, wal, dbURL].map { try Data(contentsOf: $0) }

        let results = await BrowserProvider(homeDirectory: home).results(matching: "chrome history live")

        XCTAssertEqual(results.map(\.title), ["Live Page"])
        XCTAssertEqual(try [shm, wal, dbURL].map { try Data(contentsOf: $0) }, before)
    }

    func testLockedDatabaseFallsBackToTemporaryCopyUnderBeginExclusive() async throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let profile = home.appendingPathComponent("Library/Application Support/Google/Chrome/Default")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        let dbURL = profile.appendingPathComponent("History")
        try createSQLiteDatabase(at: dbURL, statements: [
            "PRAGMA journal_mode=WAL;",
            "CREATE TABLE urls (id INTEGER PRIMARY KEY, title TEXT, url TEXT);",
            "CREATE TABLE visits (id INTEGER PRIMARY KEY, url INTEGER, visit_time INTEGER);",
            "CREATE INDEX visits_time_index ON visits(visit_time);",
            "INSERT INTO urls VALUES (1, 'Locked Committed Page', 'https://locked.example');",
            "INSERT INTO visits VALUES (1, 1, 5000);"
        ])

        var lockingHandle: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dbURL.path, &lockingHandle, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer {
            if let lockingHandle {
                sqlite3_exec(lockingHandle, "ROLLBACK;", nil, nil, nil)
                sqlite3_close(lockingHandle)
            }
        }
        XCTAssertEqual(sqlite3_exec(lockingHandle, "BEGIN EXCLUSIVE;", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(
            sqlite3_exec(lockingHandle, "INSERT INTO urls VALUES (2, 'Uncommitted', 'https://uncommitted.example');", nil, nil, nil),
            SQLITE_OK
        )

        let results = await BrowserProvider(homeDirectory: home).results(matching: "chrome history locked")
        XCTAssertEqual(results.map(\.title), ["Locked Committed Page"])
    }

    func testRollbackJournalLockedDatabaseFallsBackAndSpecialURIPathWorks() async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("foundry-browser-#?%20-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let profile = home.appendingPathComponent("Library/Application Support/Google/Chrome/Profile 1")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        let dbURL = profile.appendingPathComponent("History")
        try createSQLiteDatabase(at: dbURL, statements: [
            "PRAGMA journal_mode=DELETE;",
            "CREATE TABLE urls (id INTEGER PRIMARY KEY, title TEXT, url TEXT);",
            "CREATE TABLE visits (id INTEGER PRIMARY KEY, url INTEGER, visit_time INTEGER);",
            "INSERT INTO urls VALUES (1, 'Special URI Page', 'https://uri.example');",
            "INSERT INTO visits VALUES (1, 1, 9000);"
        ])

        let unlocked = await BrowserProvider(homeDirectory: home).results(matching: "chrome history special")
        XCTAssertEqual(unlocked.map(\.title), ["Special URI Page"])

        var lockingHandle: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dbURL.path, &lockingHandle, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer {
            if let lockingHandle {
                sqlite3_exec(lockingHandle, "ROLLBACK;", nil, nil, nil)
                sqlite3_close(lockingHandle)
            }
        }
        XCTAssertEqual(sqlite3_exec(lockingHandle, "BEGIN EXCLUSIVE;", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(
            sqlite3_exec(lockingHandle, "INSERT INTO urls VALUES (2, 'Pending', 'https://pending.example');", nil, nil, nil),
            SQLITE_OK
        )

        let locked = await BrowserProvider(homeDirectory: home).results(matching: "chrome history special")
        XCTAssertEqual(locked.map(\.title), ["Special URI Page"])
    }

    func testCorruptedDatabaseReturnsEmptyWithoutCrashing() async throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let profile = home.appendingPathComponent("Library/Application Support/Google/Chrome/Default")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        try Data("not a valid sqlite database payload".utf8).write(to: profile.appendingPathComponent("History"))

        let results = await BrowserProvider(homeDirectory: home).results(matching: "chrome history test")
        XCTAssertTrue(results.isEmpty)
    }

    func testBrowserRecordsCacheEvictsOldestEntriesAndSweepsExpiredOnes() {
        let cache = BrowserRecordsCache(lifetime: 60, maxEntries: 3)
        let sample = [BrowserRecord(id: "1", kind: .history, browser: .safari, title: "Example", url: URL(string: "https://example.com")!)]

        let k1 = BrowserRecordsCache.Key(source: .safari, kind: .history)
        let k2 = BrowserRecordsCache.Key(source: .chrome, kind: .history)
        let k3 = BrowserRecordsCache.Key(source: .firefox, kind: .history)
        let k4 = BrowserRecordsCache.Key(source: .brave, kind: .history)

        cache.store(sample, for: k1)
        cache.store(sample, for: k2)
        cache.store(sample, for: k3)
        XCTAssertEqual(cache.count, 3)

        // Touch k1 so k2 becomes the least-recently used entry.
        XCTAssertNotNil(cache.value(for: k1))
        cache.store(sample, for: k4)

        XCTAssertEqual(cache.count, 3)
        XCTAssertNotNil(cache.value(for: k1))
        XCTAssertNil(cache.value(for: k2))
        XCTAssertNotNil(cache.value(for: k3))
        XCTAssertNotNil(cache.value(for: k4))

        let expiring = BrowserRecordsCache(lifetime: 0, maxEntries: 8)
        expiring.store(sample, for: k1)
        expiring.store(sample, for: k2)
        XCTAssertEqual(expiring.count, 1)
        XCTAssertNil(expiring.value(for: k2))
        XCTAssertEqual(expiring.count, 0)
    }

    func testBrowserRecordPreNormalizedMatchingCoversTitleURLAndSubtitles() {
        let historyRecord = BrowserRecord(
            id: "h1",
            kind: .history,
            browser: .chrome,
            title: "Foundry Architecture Guide",
            url: URL(string: "https://docs.foundry.dev/guide/sqlite")!
        )
        XCTAssertEqual(historyRecord.subtitle, "History - https://docs.foundry.dev/guide/sqlite")
        XCTAssertEqual(historyRecord.normalizedTitle, SearchScoring.normalize(historyRecord.title))
        XCTAssertEqual(historyRecord.normalizedURL, SearchScoring.normalize(historyRecord.url.absoluteString))
        XCTAssertEqual(historyRecord.titleMask, SearchScoring.characterMask(historyRecord.normalizedTitle))
        XCTAssertEqual(historyRecord.urlMask, SearchScoring.characterMask(historyRecord.normalizedURL))
        XCTAssertTrue(historyRecord.matches(SearchScoring.PreparedQuery(query: "architecture")))
        XCTAssertTrue(historyRecord.matches(SearchScoring.PreparedQuery(query: "sqlite")))
        XCTAssertTrue(historyRecord.matches(SearchScoring.PreparedQuery(query: "history docs")))
        XCTAssertFalse(historyRecord.matches(SearchScoring.PreparedQuery(query: "nonexistent")))

        let unicodeRecord = BrowserRecord(
            id: "h2",
            kind: .history,
            browser: .safari,
            title: "Café — Engineering Guide",
            url: URL(string: "https://example.com/cafe")!
        )
        XCTAssertEqual(unicodeRecord.normalizedTitle, SearchScoring.normalize(unicodeRecord.title))
        XCTAssertEqual(unicodeRecord.titleMask, SearchScoring.characterMask(unicodeRecord.normalizedTitle))
        XCTAssertTrue(unicodeRecord.matches(SearchScoring.PreparedQuery(query: "cafe guide")))

        let bookmarkRecord = BrowserRecord(
            id: "b1",
            kind: .bookmark,
            browser: .firefox,
            title: "Rust Book",
            url: URL(string: "https://doc.rust-lang.org/book/")!
        )
        XCTAssertEqual(bookmarkRecord.subtitle, "Bookmark - Firefox")
        XCTAssertTrue(bookmarkRecord.matches(SearchScoring.PreparedQuery(query: "bookmark firefox")))
        XCTAssertTrue(bookmarkRecord.matches(SearchScoring.PreparedQuery(query: "rust lang")))
        XCTAssertFalse(bookmarkRecord.matches(SearchScoring.PreparedQuery(query: "safari")))
    }

    func testConcurrentMultiBrowserSearchPreservesDeterministicBrowserOrder() async throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let safariDir = home.appendingPathComponent("Library/Safari")
        try FileManager.default.createDirectory(at: safariDir, withIntermediateDirectories: true)
        try createSQLiteDatabase(at: safariDir.appendingPathComponent("History.db"), statements: [
            "CREATE TABLE history_items (id INTEGER PRIMARY KEY, url TEXT NOT NULL);",
            "CREATE TABLE history_visits (id INTEGER PRIMARY KEY, history_item INTEGER NOT NULL, visit_time REAL NOT NULL, title TEXT);",
            "INSERT INTO history_items VALUES (1, 'https://shared-token.example/safari');",
            "INSERT INTO history_visits VALUES (1, 1, 500.0, 'Safari Shared Token');"
        ])

        let chromeDir = home.appendingPathComponent("Library/Application Support/Google/Chrome/Default")
        try FileManager.default.createDirectory(at: chromeDir, withIntermediateDirectories: true)
        try createSQLiteDatabase(at: chromeDir.appendingPathComponent("History"), statements: [
            "CREATE TABLE urls (id INTEGER PRIMARY KEY, title TEXT, url TEXT);",
            "CREATE TABLE visits (id INTEGER PRIMARY KEY, url INTEGER, visit_time INTEGER);",
            "INSERT INTO urls VALUES (1, 'Chrome Shared Token', 'https://shared-token.example/chrome');",
            "INSERT INTO visits VALUES (1, 1, 500);"
        ])

        let results = await BrowserProvider(homeDirectory: home).results(matching: "history shared token")
        let titles = results.map(\.title)
        XCTAssertTrue(titles.contains("Safari Shared Token"))
        if BrowserSource.chrome.isInstalled {
            let safariIndex = try XCTUnwrap(titles.firstIndex(of: "Safari Shared Token"))
            let chromeIndex = try XCTUnwrap(titles.firstIndex(of: "Chrome Shared Token"))
            XCTAssertLessThan(safariIndex, chromeIndex)
        }
    }

    private func createSQLiteDatabase(at url: URL, statements: [String]) throws {
        var db: OpaquePointer?
        let openRC = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        defer { if let db { sqlite3_close(db) } }
        guard openRC == SQLITE_OK, let db else {
            throw NSError(domain: "BrowserProviderTests", code: Int(openRC))
        }
        for sql in statements {
            let execRC = sqlite3_exec(db, sql, nil, nil, nil)
            guard execRC == SQLITE_OK else {
                let message = String(cString: sqlite3_errmsg(db))
                throw NSError(domain: "BrowserProviderTests", code: Int(execRC), userInfo: [NSLocalizedDescriptionKey: message])
            }
        }
    }

    private func temporaryHome() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("foundry-browser-tests-\(UUID().uuidString)")
    }
}

final class FirefoxNativeHostLaunchTests: XCTestCase {
    func testFirefoxsOwnLaunchArgumentsStartTheHost() {
        let firefoxLaunch = ["/Applications/Foundry.app/Contents/MacOS/Foundry",
            "/Users/me/Library/Application Support/Mozilla/NativeMessagingHosts/com.hridya.foundry.json", "firefox-connector@foundry.local"]
        XCTAssertTrue(FirefoxNativeHost.isLaunch(firefoxLaunch))
        XCTAssertFalse(FirefoxNativeHost.isLaunch(["/Applications/Foundry.app/Contents/MacOS/Foundry"]))
    }

    func testFirefoxNativeHostWritesRawValidObjectAndSkipsInvalidPayloads() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fx-host-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let outputURL = root.appendingPathComponent("nested/firefox-tabs.json")

        let firstPayload = Data(#"{"tabs":[{"title":"Café 🚀","url":"https://example.com/1"}]}"#.utf8)
        let invalidArray = Data(#"[1, 2, 3]"#.utf8)
        let invalidJSON = Data(#"{"tabs": [broken"#.utf8)
        let secondPayload = Data(#"{"tabs":[{"title":"Second","url":"https://example.com/2","pinned":true,"count":42}]}"#.utf8)

        var stream = Data()
        for payload in [firstPayload, invalidArray, invalidJSON, secondPayload] {
            var length = UInt32(payload.count).littleEndian
            withUnsafeBytes(of: &length) { stream.append(contentsOf: $0) }
            stream.append(payload)
        }

        let pipe = Pipe()
        pipe.fileHandleForWriting.write(stream)
        try pipe.fileHandleForWriting.close()

        FirefoxNativeHost.run(input: pipe.fileHandleForReading, outputURL: outputURL)

        let written = try Data(contentsOf: outputURL)
        XCTAssertEqual(written, secondPayload)
    }

    func testFirefoxNativeHostEnforcesMaxMessageLengthCap() throws {
        let pipe = Pipe()
        var oversize = UInt32(FirefoxNativeHost.maxMessageLength + 1).littleEndian
        var header = Data()
        withUnsafeBytes(of: &oversize) { header.append(contentsOf: $0) }
        pipe.fileHandleForWriting.write(header)
        try pipe.fileHandleForWriting.close()

        XCTAssertNil(FirefoxNativeHost.readMessageData(from: pipe.fileHandleForReading))
    }

    func testFirefoxJSONObjectValidatorRejectsMalformedUTF8AndSyntax() {
        XCTAssertTrue(FirefoxNativeHost.isValidJSONObjectPayload(Data(#"{"a":1,"b":[true,false,null,-3.14e+2],"c":"hi\n\u0041"}"#.utf8)))
        XCTAssertFalse(FirefoxNativeHost.isValidJSONObjectPayload(Data(#"[]"#.utf8)))
        XCTAssertFalse(FirefoxNativeHost.isValidJSONObjectPayload(Data(#"{"a":1} trailing"#.utf8)))
        XCTAssertFalse(FirefoxNativeHost.isValidJSONObjectPayload(Data([0x7B, 0x22, 0xFF, 0x22, 0x3A, 0x31, 0x7D])))
    }
}
