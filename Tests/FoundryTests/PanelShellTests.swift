import XCTest
@testable import Foundry
import FoundryServices
import FoundryDomain
import AppKit

@MainActor
final class PanelShellTests: XCTestCase {

    @MainActor
    private final class FakeActivation: AppActivation {
        var activateCalls = 0
        var deactivateCalls = 0
        var isActive = true
        func activate() { activateCalls += 1; isActive = true }
        func deactivate() { deactivateCalls += 1; isActive = false }
    }

    private func makeState() -> (CommandPanelState, ConfigService) {
        let diagnostics = DiagnosticsService()
        let config = ConfigService(
            diagnostics: diagnostics,
            url: FileManager.default.temporaryDirectory.appendingPathComponent("foundry-shell-\(UUID().uuidString).json")
        )
        let registry = CommandRegistry(
            providers: [],
            usageRanking: UsageRankingStore.scratch(diagnostics),
            diagnostics: diagnostics,
            configService: config
        )
        let state = CommandPanelState.isolated(
            registry: registry,
            actionRunner: ActionRunner.isolated(diagnostics: diagnostics),
            diagnostics: diagnostics,
            config: config
        )
        return (state, config)
    }

    /// Raycast 2.6 caches its window's top-left per display. These are the
    /// three it stored on a 16-inch MacBook Pro and two external screens.
    func testPanelOpensWhereRaycastPlacesItsWindowAndGrowsDownFromAFixedTop() {
        let cases: [(screen: NSRect, visible: NSRect, raycastTopLeft: CGPoint)] = [
            (NSRect(x: 0, y: 0, width: 1728, height: 1117), NSRect(x: 0, y: 70, width: 1728, height: 1009), CGPoint(x: 489, y: 943)),
            (NSRect(x: 1728, y: 37, width: 1920, height: 1080), NSRect(x: 1728, y: 37, width: 1920, height: 1055), CGPoint(x: 2313, y: 953)),
            (NSRect(x: 1728, y: -323, width: 3440, height: 1440), NSRect(x: 1728, y: -323, width: 3440, height: 1415), CGPoint(x: 3073, y: 856))
        ]
        let heights = [FoundryTheme.Panel.headerHeight, 136, FoundryTheme.Panel.expandedHeight, FoundryTheme.Panel.featureHeight]
        for (screen, visible, raycast) in cases {
            let frames = heights.map { PanelController.frame(height: $0, screen: screen, visible: visible) }
            for frame in frames {
                XCTAssertEqual(frame.minX, raycast.x, "left edge on \(screen)")
                XCTAssertEqual(frame.maxY, raycast.y, "top edge on \(screen)")
                XCTAssertTrue(visible.contains(frame), "\(frame) leaves \(visible)")
            }
        }
    }

    func testPanelCentresOnAWideFrontWindowAndFallsBackToTheScreen() {
        let screen = NSRect(x: 0, y: 0, width: 1728, height: 1117)
        let visible = NSRect(x: 0, y: 70, width: 1728, height: 1009)
        func midX(_ window: NSRect?) -> CGFloat {
            PanelController.frame(height: 124, screen: screen, visible: visible, frontWindow: window).midX
        }
        XCTAssertEqual(midX(NSRect(x: 286, y: 80, width: 1594, height: 950)), 1083)
        XCTAssertEqual(midX(NSRect(x: 600, y: 300, width: 500, height: 400)), 864, "narrower than the panel")
        XCTAssertEqual(midX(NSRect(x: 2000, y: 100, width: 1200, height: 800)), 864, "on another screen")
        XCTAssertEqual(midX(nil), 864)
        let edge = PanelController.frame(height: 124, screen: screen, visible: visible,
                                         frontWindow: NSRect(x: 1000, y: 100, width: 800, height: 800))
        XCTAssertEqual(edge.maxX, visible.maxX, "stays on screen")
    }

    /// The launcher contract: when the panel dismisses, it must really leave
    /// the screen — an alpha-0 ordered-in window still composites and still
    /// shows up to window-list callers.
    func testHideOrdersPanelOut() async throws {
        try requireWindowTestsEnabled()
        let (state, _) = makeState()
        let activation = FakeActivation()
        let controller = PanelController(
            state: state,
            diagnostics: DiagnosticsService(),
            directPasteService: DirectPasteService.isolated(),
            activation: activation,
            otherWindowsVisible: { false }
        )
        controller.show()
        XCTAssertTrue(controller.isVisible, "precondition: panel should be visible after show()")

        controller.hide()
        let orderedOut = await waitForTrue { controller.isVisible == false }
        XCTAssertTrue(orderedOut, "hide() must orderOut — an invisible-but-onscreen panel is a leak")
    }

    func testExecutedHideLeavesTheScreenImmediately() throws {
        try requireWindowTestsEnabled()
        let (state, _) = makeState()
        let controller = PanelController(state: state, diagnostics: DiagnosticsService(), directPasteService: DirectPasteService.isolated(),
            activation: FakeActivation(), otherWindowsVisible: { false })
        controller.show()
        XCTAssertTrue(controller.isVisible)
        controller.hide(reason: .executed)
        XCTAssertFalse(controller.isVisible)
    }

    /// Focus goes back to the previously active app when nothing else of ours
    /// is on screen.
    func testHideRestoresFocusWhenNoOtherWindows() async throws {
        try requireWindowTestsEnabled()
        let (state, _) = makeState()
        let activation = FakeActivation()
        let controller = PanelController(
            state: state,
            diagnostics: DiagnosticsService(),
            directPasteService: DirectPasteService.isolated(),
            activation: activation,
            otherWindowsVisible: { false }
        )
        controller.show()
        controller.hide()
        let deactivated = await waitForTrue { activation.deactivateCalls > 0 }
        XCTAssertTrue(deactivated, "hide() should deactivate the app so focus returns to the prior app")
    }

    /// But deactivation must not tear down another Foundry window — e.g. the
    /// onboarding flow that stays open while the panel is hidden.
    func testHideKeepsAppActiveWhenOtherWindowVisible() async throws {
        try requireWindowTestsEnabled()
        let (state, _) = makeState()
        let activation = FakeActivation()
        let controller = PanelController(
            state: state,
            diagnostics: DiagnosticsService(),
            directPasteService: DirectPasteService.isolated(),
            activation: activation,
            otherWindowsVisible: { true }
        )
        controller.show()
        controller.hide()
        _ = await waitForTrue { controller.isVisible == false }
        XCTAssertEqual(activation.deactivateCalls, 0, "hide() must not hide the app while another window is up")
    }

    private func waitForTrue(timeout: Duration = .seconds(3), _ condition: @escaping () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(16))
        }
        return condition()
    }

    func testToastsShareOneHoldAndErrorsStayLonger() {
        XCTAssertEqual(ActionFeedback.success("Copied").displayDuration, FoundryTheme.Motion.toastHold)
        XCTAssertEqual(ActionFeedback.info("Copied").displayDuration, FoundryTheme.Motion.toastHold)
        XCTAssertGreaterThan(ActionFeedback.failure("No").displayDuration, FoundryTheme.Motion.toastHold)
    }
}