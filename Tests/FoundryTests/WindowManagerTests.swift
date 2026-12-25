import XCTest
@testable import Foundry
import FoundryDomain

final class WindowManagerTests: XCTestCase {
    private let foundryPID: pid_t = 100
    private let safariPID: pid_t = 200
    private let terminalPID: pid_t = 300

    func testFrontmostExternalAppIsTheTarget() {
        XCTAssertEqual(
            NativeWindowManager.resolvedTargetPID(frontmostPID: safariPID, ownPID: foundryPID, lastExternalPID: terminalPID),
            safariPID
        )
    }

    func testPanelOpenFallsBackToLastExternalApp() {
        XCTAssertEqual(
            NativeWindowManager.resolvedTargetPID(frontmostPID: foundryPID, ownPID: foundryPID, lastExternalPID: safariPID),
            safariPID
        )
    }

    func testFallbackIgnoresAMemoryOfFoundryItself() {
        XCTAssertEqual(
            NativeWindowManager.resolvedTargetPID(frontmostPID: nil, ownPID: foundryPID, lastExternalPID: foundryPID),
            nil
        )
    }

    func testNoExternalAppToControlReturnsNil() {
        XCTAssertEqual(
            NativeWindowManager.resolvedTargetPID(frontmostPID: foundryPID, ownPID: foundryPID, lastExternalPID: nil),
            nil
        )
        XCTAssertEqual(
            NativeWindowManager.resolvedTargetPID(frontmostPID: nil, ownPID: foundryPID, lastExternalPID: nil),
            nil
        )
    }

    func testAXFrameConvertsToAppKitYUpCoordinates() {
        let axFrame = CGRect(x: 100, y: 50, width: 300, height: 200)
        let appKit = NativeWindowManager.appkitFrame(fromAX: axFrame, anchorHeight: 900)
        XCTAssertEqual(appKit, CGRect(x: 100, y: 650, width: 300, height: 200))
    }

    func testAppKitFrameConvertsToAXYDownCoordinates() {
        let appKit = CGRect(x: 100, y: 650, width: 300, height: 200)
        let ax = NativeWindowManager.axFrame(fromAppKit: appKit, anchorHeight: 900)
        XCTAssertEqual(ax, CGRect(x: 100, y: 50, width: 300, height: 200))
    }

    func testSizeConstrainedWindowIsAcceptedWhenItsAXTopLeftAnchorMatches() {
        let requested = CGRect(x: 6, y: 39, width: 858, height: 971)
        let vscodeResult = CGRect(x: 6, y: 39, width: 858, height: 964)

        XCTAssertTrue(WindowFrameSettler.acceptable(vscodeResult, requested))
    }

    func testCoordinateConversionRoundTrips() {
        let original = CGRect(x: 50, y: 120, width: 400, height: 300)
        let roundTripped = NativeWindowManager.axFrame(
            fromAppKit: NativeWindowManager.appkitFrame(fromAX: original, anchorHeight: 1117),
            anchorHeight: 1117
        )
        XCTAssertEqual(roundTripped, original)
    }

    func testEngineTopHalfLandsAtTheTopInAXCoordinates() {
        let visible = CGRect(x: 0, y: 0, width: 1000, height: 700)
        let options = WindowLayoutOptions(gap: 0, nudgeDistance: 10, resizeStep: 10, minimumSize: CGSize(width: 200, height: 140))
        let topHalf = WindowLayoutEngine.frame(for: .topHalf, currentFrame: CGRect(x: 100, y: 100, width: 400, height: 300), visibleFrame: visible, options: options)!
        let axFrame = NativeWindowManager.axFrame(fromAppKit: topHalf, anchorHeight: 700)
        XCTAssertEqual(axFrame.minY, 0, accuracy: 0.001, "top half should be at the top of the screen in AX space")
    }

    func testEngineBottomRightBecomesBottomInAXCoordinates() {
        let visible = CGRect(x: 0, y: 0, width: 1000, height: 700)
        let options = WindowLayoutOptions(gap: 0, nudgeDistance: 10, resizeStep: 10, minimumSize: CGSize(width: 200, height: 140))
        let bottomRight = WindowLayoutEngine.frame(for: .bottomRight, currentFrame: CGRect(x: 100, y: 100, width: 400, height: 300), visibleFrame: visible, options: options)!
        let axFrame = NativeWindowManager.axFrame(fromAppKit: bottomRight, anchorHeight: 700)
        XCTAssertEqual(axFrame.minY, visible.maxY - visible.height / 2, accuracy: 0.001, "bottom-right should sit in the lower half (large AX y)")
        XCTAssertEqual(axFrame.minX, 500, accuracy: 0.001)
    }

    func testAccessibilityFallbackIdentityDoesNotDependOnWindowTitle() {
        XCTAssertEqual(
            WindowIdentity.accessibilityElement(pid: safariPID, elementHash: 42),
            WindowIdentity(pid: safariPID, windowNumber: "ax:42")
        )
    }

    func testWindowElementCacheRetainsTheDiscoveredElementForFrameApplication() {
        var cache = WindowElementCache<String>()
        let identity = WindowIdentity.accessibilityElement(pid: safariPID, elementHash: 42)

        cache.store("focused-window", for: identity)

        XCTAssertEqual(cache.element(for: identity), "focused-window")
    }

    func testWindowElementCacheReplacesStaleElementsForTheSameProcess() {
        var cache = WindowElementCache<String>()
        let stale = WindowIdentity.accessibilityElement(pid: safariPID, elementHash: 41)
        let current = WindowIdentity.accessibilityElement(pid: safariPID, elementHash: 42)
        cache.store("stale", for: stale)

        cache.store("current", for: current)

        XCTAssertNil(cache.element(for: stale))
        XCTAssertEqual(cache.element(for: current), "current")
    }

    func testWindowElementCacheHandles2000PIDsAndPerPIDReplacement() {
        var cache = WindowElementCache<Int>()
        for pid: pid_t in 1...2_000 {
            let first = WindowIdentity(pid: pid, windowNumber: "cg:\(pid)")
            cache.store(Int(pid), for: first)
        }
        for pid: pid_t in 1...2_000 {
            let stale = WindowIdentity(pid: pid, windowNumber: "cg:\(pid)")
            let fresh = WindowIdentity(pid: pid, windowNumber: "cg:\(pid + 10_000)")
            XCTAssertEqual(cache.element(for: stale), Int(pid))
            cache.store(Int(pid) + 10_000, for: fresh)
            XCTAssertNil(cache.element(for: stale))
            XCTAssertEqual(cache.element(for: fresh), Int(pid) + 10_000)
        }
    }

    func testWindowServerWindowExtractsByOwnerAndMatchesWithinTolerance() {
        let raw: [[String: Any]] = [
            [
                kCGWindowOwnerPID as String: Int(safariPID),
                kCGWindowNumber as String: UInt32(0),
                kCGWindowBounds as String: ["X": CGFloat(0), "Y": CGFloat(0), "Width": CGFloat(400), "Height": CGFloat(300)]
            ],
            [
                kCGWindowOwnerPID as String: Int(terminalPID),
                kCGWindowNumber as String: UInt32(99),
                kCGWindowBounds as String: ["X": CGFloat(100), "Y": CGFloat(50), "Width": CGFloat(800), "Height": CGFloat(600)]
            ],
            [
                kCGWindowOwnerPID as String: Int(safariPID),
                kCGWindowNumber as String: UInt32(77),
                kCGWindowBounds as String: ["X": CGFloat(100), "Y": CGFloat(50), "Width": CGFloat(800), "Height": CGFloat(600)]
            ]
        ]

        let extracted = WindowServerWindow.extract(from: raw, ownerPID: safariPID)
        XCTAssertEqual(extracted, [WindowServerWindow(number: 77, bounds: CGRect(x: 100, y: 50, width: 800, height: 600))])
        XCTAssertEqual(WindowServerWindow.matchingID(for: CGRect(x: 103, y: 47, width: 804, height: 596), in: extracted), 77)
        XCTAssertNil(WindowServerWindow.matchingID(for: CGRect(x: 105, y: 50, width: 800, height: 600), in: extracted))
    }

    func testRestoreStoreDoesNotCreateHistoryWhenReading() {
        var store = WindowRestoreStore()
        let identity = WindowIdentity(pid: 200, windowNumber: "42")
        XCTAssertNil(store.frame(for: identity))
        XCTAssertNil(store.removeFrame(for: identity))
    }

    func testRestoreStoreKeepsWindowsInOneProcessSeparate() {
        var store = WindowRestoreStore()
        let first = WindowIdentity(pid: 200, windowNumber: "42")
        let second = WindowIdentity(pid: 200, windowNumber: "43")
        store.save(CGRect(x: 10, y: 20, width: 300, height: 200), for: first)
        store.save(CGRect(x: 50, y: 60, width: 400, height: 300), for: second)

        XCTAssertEqual(store.frame(for: first), CGRect(x: 10, y: 20, width: 300, height: 200))
        XCTAssertEqual(store.frame(for: second), CGRect(x: 50, y: 60, width: 400, height: 300))
    }

    func testRestoreStoreTracksTheMostRecentWindowChange() {
        var store = WindowRestoreStore()
        let identity = WindowIdentity(pid: 200, windowNumber: "42")
        store.save(CGRect(x: 10, y: 20, width: 300, height: 200), for: identity)
        store.save(CGRect(x: 50, y: 60, width: 400, height: 300), for: identity)

        XCTAssertEqual(store.frame(for: identity), CGRect(x: 50, y: 60, width: 400, height: 300))
    }

    func testWindowFrameRoundTripUsesOneCoordinateSpace() {
        let appKit = CGRect(x: 140, y: 260, width: 500, height: 320)
        let ax = NativeWindowManager.axFrame(fromAppKit: appKit, anchorHeight: 900)
        XCTAssertEqual(NativeWindowManager.appkitFrame(fromAX: ax, anchorHeight: 900), appKit)
    }

    @MainActor
    func testRestoreWithoutHistoryDoesNotWriteToTheWindow() async {
        let client = FakeWindowAccessibilityClient()
        let manager = NativeWindowManager(
            accessibility: client,
            trustProvider: { true },
            targetProvider: { 200 }
        )

        let result = await manager.apply(.restore)
        let setCount = await client.setCount()

        XCTAssertEqual(result, .failed("No previous frame to restore"))
        XCTAssertEqual(setCount, 0)
    }

    @MainActor
    func testRepeatedDeniedApplyNeedsPermissionWithoutWritingToAccessibilityClient() async {
        let client = FakeWindowAccessibilityClient()
        let manager = NativeWindowManager(
            accessibility: client,
            trustProvider: { false },
            targetProvider: { 200 }
        )

        let first = await manager.apply(.leftHalf)
        let second = await manager.apply(.rightHalf)

        XCTAssertEqual(first, .needsAccessibilityPermission)
        XCTAssertEqual(second, .needsAccessibilityPermission)
        let readCount = await client.windowCount()
        let writeCount = await client.setCount()
        XCTAssertEqual(readCount, 0)
        XCTAssertEqual(writeCount, 0)
    }

    @MainActor
    func testAppRememberedAtThePermissionPromptIsTriedOnceThenForgotten() async {
        let client = FakeWindowAccessibilityClient(missing: [100])
        let machine = Locked((trusted: false, target: pid_t(100)))
        let manager = NativeWindowManager(accessibility: client, trustProvider: { machine.withLock { $0.trusted } },
            targetProvider: { machine.withLock { $0.target } })

        let denied = await manager.apply(.leftHalf)
        machine.withLock { $0 = (true, 200) }
        let staleTry = await manager.apply(.leftHalf)
        let nextTry = await manager.apply(.leftHalf)

        XCTAssertEqual(denied, .needsAccessibilityPermission)
        XCTAssertEqual(staleTry, .failed("No movable window to control"))
        XCTAssertEqual(nextTry, .tiled(.leftHalf))
    }

    // MARK: - WindowFrameSettler

    func testSettlerWritesSizePositionSizeInOrder() async {
        let log = Locked<[String]>([])
        let settler = WindowFrameSettler(
            setSize: { size in log.withLock { $0.append("size:\(Int(size.width))x\(Int(size.height))") }; return true },
            setPosition: { p in log.withLock { $0.append("pos:\(Int(p.x)),\(Int(p.y))") }; return true },
            readFrame: { CGRect(x: 10, y: 20, width: 800, height: 600) },
            rollback: { _ in log.withLock { $0.append("rollback") } },
            pollAttempts: 1,
            pollInterval: .milliseconds(1)
        )
        let result = await settler.apply(
            targetAX: CGRect(x: 10, y: 20, width: 800, height: 600),
            originalAX: CGRect(x: 0, y: 0, width: 400, height: 300)
        )
        XCTAssertEqual(log.withLock { $0 }, ["size:800x600", "pos:10,20", "size:800x600"])
        XCTAssertEqual(result, .applied(CGRect(x: 10, y: 20, width: 800, height: 600)))
    }

    func testSettlerAcceptsSettledFrameWithoutRollback() async {
        let rollbacks = Locked(0)
        let settled = CGRect(x: 10, y: 20, width: 750, height: 600) // app clamped the width
        let settler = WindowFrameSettler(
            setSize: { _ in true },
            setPosition: { _ in true },
            readFrame: { settled },
            rollback: { _ in rollbacks.withLock { $0 += 1 } },
            pollAttempts: 2,
            pollInterval: .milliseconds(1)
        )
        let result = await settler.apply(
            targetAX: CGRect(x: 10, y: 20, width: 800, height: 600),
            originalAX: CGRect(x: 0, y: 0, width: 400, height: 300)
        )
        XCTAssertEqual(result, .constrained(settled))
        XCTAssertEqual(rollbacks.withLock { $0 }, 0)
    }

    func testSettlerRollsBackOnlyWhenAXWriteErrors() async {
        let rollbacks = Locked(0)
        var settler = WindowFrameSettler(
            setSize: { _ in false },
            setPosition: { _ in true },
            readFrame: { CGRect(x: 0, y: 0, width: 400, height: 300) },
            rollback: { _ in rollbacks.withLock { $0 += 1 } },
            pollAttempts: 1,
            pollInterval: .milliseconds(1)
        )
        var result = await settler.apply(
            targetAX: CGRect(x: 10, y: 20, width: 800, height: 600),
            originalAX: CGRect(x: 0, y: 0, width: 400, height: 300)
        )
        XCTAssertEqual(result, .failed)
        XCTAssertEqual(rollbacks.withLock { $0 }, 1)

        // A failed read after successful writes is not a write error: no rollback.
        settler.setSize = { _ in true }
        settler.readFrame = { nil }
        rollbacks.withLock { $0 = 0 }
        result = await settler.apply(
            targetAX: CGRect(x: 10, y: 20, width: 800, height: 600),
            originalAX: CGRect(x: 0, y: 0, width: 400, height: 300)
        )
        XCTAssertEqual(result, .failed)
        XCTAssertEqual(rollbacks.withLock { $0 }, 0)
    }

    func testSettlerSkipsNoOpWrites() async {
        let writes = Locked(0)
        let frame = CGRect(x: 10, y: 20, width: 800, height: 600)
        let settler = WindowFrameSettler(
            setSize: { _ in writes.withLock { $0 += 1 }; return true },
            setPosition: { _ in writes.withLock { $0 += 1 }; return true },
            readFrame: { frame },
            rollback: { _ in },
            pollAttempts: 1,
            pollInterval: .milliseconds(1)
        )
        let result = await settler.apply(targetAX: frame, originalAX: frame)
        XCTAssertEqual(result, .applied(frame))
        XCTAssertEqual(writes.withLock { $0 }, 0)
    }

    private actor FakeWindowAccessibilityClient: WindowAccessibilityClient {
        private var reads = 0
        private var writes = 0
        private let missing: Set<pid_t>

        init(missing: Set<pid_t> = []) {
            self.missing = missing
        }

        func window(for pid: pid_t, anchorHeight: CGFloat) async -> AXWindowSnapshot? {
            reads += 1
            guard missing.contains(pid) == false else { return nil }
            return AXWindowSnapshot(
                identity: WindowIdentity(pid: pid, windowNumber: "window"),
                frame: CGRect(x: 100, y: 100, width: 500, height: 400),
                canMove: true,
                canResize: true
            )
        }

        func setFrame(_ frame: CGRect, for identity: WindowIdentity, anchorHeight: CGFloat) async -> WindowFrameApplicationResult {
            writes += 1
            return .applied(frame)
        }

        func setCount() -> Int {
            writes
        }

        func windowCount() -> Int {
            reads
        }
    }
}

/// Minimal lock wrapper for tests that mutate captured state from
/// concurrently-executing closures.
private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func withLock<T>(_ body: (inout Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}
