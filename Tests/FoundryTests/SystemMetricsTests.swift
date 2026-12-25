import XCTest
@testable import Foundry

final class SystemMetricsTests: XCTestCase {
    func testMetricNeedsCanSkipExpensiveMeasurements() {
        let sampler = SystemMetricsSampler()

        let metrics = sampler.sample(needs: [])

        XCTAssertEqual(metrics.cpuPercent, 0)
        XCTAssertEqual(metrics.memoryUsed, 0)
        XCTAssertEqual(metrics.loadAverage1m, 0)
    }

    func testMetricNeedsCanRequestOnlyCPUAndMemory() {
        let sampler = SystemMetricsSampler()

        let metrics = sampler.sample(needs: [.cpu, .memory])

        XCTAssertGreaterThan(metrics.memoryTotal, 0)
        XCTAssertEqual(metrics.batteryPercent, nil)
        XCTAssertEqual(metrics.diskTotalBytes, 0)
        XCTAssertNil(metrics.localIPAddress)
        XCTAssertEqual(metrics.loadAverage1m, 0)
    }

    func testPollingPolicySlowsDownForLowPowerAndThermalPressure() {
        let normal = FoundryPollingPolicy.make(isLowPowerModeEnabled: false, thermalState: .nominal)
        let lowPower = FoundryPollingPolicy.make(isLowPowerModeEnabled: true, thermalState: .nominal)
        let critical = FoundryPollingPolicy.make(isLowPowerModeEnabled: false, thermalState: .critical)

        XCTAssertEqual(normal.metricsInterval, .seconds(2))
        XCTAssertEqual(lowPower.metricsInterval, .seconds(6))
        XCTAssertGreaterThan(critical.metricsInterval, lowPower.metricsInterval)
        XCTAssertGreaterThan(critical.downloadsInterval, lowPower.downloadsInterval)
    }

    func testDiskCapacityUsesStatfsAndHandlesInvalidPathGracefully() {
        let root = SystemMetricsSampler.diskCapacity()
        XCTAssertGreaterThan(root.total, 0)
        XCTAssertGreaterThanOrEqual(root.free, 0)
        XCTAssertLessThanOrEqual(root.free, root.total)

        let missing = SystemMetricsSampler.diskCapacity(path: "/nonexistent-foundry-volume-\(UUID().uuidString)")
        XCTAssertEqual(missing.free, 0)
        XCTAssertEqual(missing.total, 0)

        let sampler = SystemMetricsSampler()
        let first = sampler.sample(needs: .disk)
        let second = sampler.sample(needs: .disk)
        XCTAssertGreaterThan(first.diskTotalBytes, 0)
        XCTAssertEqual(first.diskTotalBytes, second.diskTotalBytes)
        XCTAssertEqual(first.diskFreeBytes, second.diskFreeBytes)
    }

    func testConcurrentSamplingDoesNotCorruptStateOrDeadlock() async {
        let sampler = SystemMetricsSampler()
        await withTaskGroup(of: SystemMetrics.self) { group in
            for index in 0..<24 {
                group.addTask {
                    sampler.sample(needs: index.isMultiple(of: 2) ? .all : [.cpu, .memory, .disk])
                }
            }
            var count = 0
            for await metrics in group {
                XCTAssertGreaterThan(metrics.memoryTotal, 0)
                XCTAssertGreaterThan(metrics.diskTotalBytes, 0)
                count += 1
            }
            XCTAssertEqual(count, 24)
        }
    }
}
