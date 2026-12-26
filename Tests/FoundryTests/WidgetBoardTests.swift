import AppKit
import SwiftUI
import XCTest
import FoundryServices
@testable import Foundry

final class WidgetBoardTests: XCTestCase {
    @MainActor
    func testWeatherFailureDoesNotRefetchFreshStockOnReopen() async throws {
        let service = ConfigService(diagnostics: DiagnosticsService(), url: TestScratch.directory().appendingPathComponent("widgets.json"))
        var widgets = service.current.widgets
        widgets.enabled = [.weather, .stock]
        widgets.weatherCity = "London"
        widgets.stockSymbol = "TEST"
        try service.updateWidgets(widgets, showAgentShelf: false)
        var forecasts = 0
        var quotes = 0
        let board = WidgetBoardState(configService: service, weatherService: { _ in
            forecasts += 1
            return nil
        }, stockService: { symbol in
            quotes += 1
            return StockSnapshot(symbol: symbol, price: 10, changePercent: 0, currency: "USD")
        })
        defer { board.stop() }
        for attempt in 1...3 {
            board.start()
            for _ in 0..<100 where forecasts < attempt || board.stock == nil {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertEqual(forecasts, attempt)
            XCTAssertEqual(board.stock?.symbol, "TEST")
            board.stop()
        }
        XCTAssertEqual(quotes, 1)
    }

    @MainActor
    func testSystemMetersKeepTheirHeightAtFullLoad() {
        func height(_ percent: Double) -> CGFloat {
            var metrics = SystemMetrics.placeholder
            metrics.cpuPercent = percent
            metrics.memoryPercent = percent
            let view = SystemWidget(metrics: metrics).frame(width: 140).fixedSize(horizontal: false, vertical: true)
            return NSHostingView(rootView: view).fittingSize.height
        }
        let idle = height(0)
        XCTAssertGreaterThan(idle, 0)
        XCTAssertEqual(height(100), idle)
        XCTAssertLessThanOrEqual(idle, FoundryTheme.Panel.widgetHeight - 14)
    }

    @MainActor
    func testWideAndTallShelfThumbnailsStayInsideTheIconSlot() throws {
        let side = FoundryTheme.Control.compact
        for size in [CGSize(width: 120, height: 30), CGSize(width: 30, height: 120)] {
            let image = NSImage(size: size, flipped: false) { bounds in
                NSColor.white.setFill()
                bounds.fill()
                return true
            }
            let view = ShelfThumbnail(image: image).frame(width: 3 * side, height: 3 * side)
            let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(ImageRenderer(content: view).cgImage))
            let mid = rep.pixelsWide / 2
            let outside = mid + Int(side / 2) + 1
            XCTAssertEqual(rep.colorAt(x: mid, y: mid)?.alphaComponent, 1)
            XCTAssertEqual(rep.colorAt(x: outside, y: mid)?.alphaComponent, 0)
            XCTAssertEqual(rep.colorAt(x: mid, y: outside)?.alphaComponent, 0)
        }
    }

    @MainActor
    func testReplacingAWidgetKeepsItsPositionAndChecksTheOtherSlots() {
        let service = ConfigService(diagnostics: DiagnosticsService(), url: TestScratch.directory().appendingPathComponent("widgets.json"))
        let board = WidgetBoardState(configService: service, hasBattery: false)
        XCTAssertTrue(board.choices().isEmpty)
        XCTAssertFalse(board.choices(replacing: .battery).contains(.cpu))
        board.replace(.battery, with: .cpu)
        board.replace(.calendar, with: .system)
        XCTAssertEqual(board.config, .default)
        board.replace(.battery, with: .clock)
        board.replace(.system, with: .cpu)
        board.replace(.agents, with: .downloads)
        XCTAssertEqual(board.homeWidgets, [.downloads, .calendar, .cpu, .clock])
        XCTAssertFalse(board.choices(replacing: .clock).contains(.battery))
        XCTAssertFalse(service.current.showAgentShelf)
        XCTAssertEqual(WidgetBoardState(configService: service).config, board.config)
    }

    @MainActor
    func testStorageGetsASampleWhenAddedToAnActiveBoard() async throws {
        let service = ConfigService(diagnostics: DiagnosticsService(), url: TestScratch.directory().appendingPathComponent("widgets.json"))
        let board = WidgetBoardState(configService: service)
        board.remove(.battery)
        board.start()
        defer { board.stop() }
        for _ in 0..<100 where board.metrics.memoryUsed == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertGreaterThan(board.metrics.memoryUsed, 0)
        board.add(.disk)
        for _ in 0..<100 where board.metrics.diskTotalBytes == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertGreaterThan(board.metrics.diskTotalBytes, 0)
        XCTAssertNotEqual(SystemMetrics.placeholder.diskDisplay, ByteCountFormatter.string(fromByteCount: 0, countStyle: .decimal))
    }

    func testClipboardWidgetSummarisesTheNewestHistoryItem() {
        XCTAssertEqual(HomeAccessoryStrip.clipboardSummary(nil).value, "Empty")
        let text = ClipboardHistoryItem(payload: .text("hello"))
        XCTAssertEqual(HomeAccessoryStrip.clipboardSummary(text).value, "5 chars")
        let files = ClipboardHistoryItem(payload: .files([URL(fileURLWithPath: "/a"), URL(fileURLWithPath: "/b")]))
        XCTAssertEqual(HomeAccessoryStrip.clipboardSummary(files).value, "2 files")
    }
}
