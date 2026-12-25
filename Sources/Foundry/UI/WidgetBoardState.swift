import Foundation
import SwiftUI
import FoundryServices
import Observation

@MainActor
@Observable
final class WidgetBoardState {
    private(set) var config: WidgetBoardConfig
    private(set) var metrics = SystemMetrics.placeholder
    private(set) var weather: WeatherSnapshot?
    private(set) var stock: StockSnapshot?
    private(set) var downloads = DownloadsSnapshot.empty
    private(set) var isWeatherLoading = false
    private(set) var isStockLoading = false
    private(set) var isWeatherStale = false
    private(set) var isStockStale = false

    private let configService: ConfigService
    private let diagnostics: DiagnosticsService
    var persistenceErrorHandler: ((Error) -> Void)?
    private let sampler = SystemMetricsSampler()
    private let hasBattery: Bool
    private let weatherService: @MainActor (String) async -> WeatherSnapshot?
    private let stockService: @MainActor (String) async -> StockSnapshot?

    private(set) var isRunning = false
    private var metricsTask: Task<Void, Never>?
    private var networkTask: Task<Void, Never>?
    private var nextNetworkRefresh: ContinuousClock.Instant?
    private var downloadsTask: Task<Void, Never>?
    private var weatherTask: Task<Void, Never>?
    private var stockTask: Task<Void, Never>?
    private var weatherRequestID: UUID?
    private var stockRequestID: UUID?

    init(configService: ConfigService, diagnostics: DiagnosticsService = DiagnosticsService(),
         hasBattery: Bool = SystemMetricsSampler.machineHasBattery,
         weatherService: @escaping @MainActor (String) async -> WeatherSnapshot? = WeatherService().fetch,
         stockService: @escaping @MainActor (String) async -> StockSnapshot? = StockService().fetch) {
        self.weatherService = weatherService
        self.stockService = stockService
        self.configService = configService
        self.hasBattery = hasBattery
        self.diagnostics = diagnostics
        self.config = configService.current.widgets
        reload()
    }

    /// Re-reads the widget config, normalising legacy layouts — at launch and after a backup restore.
    func reload() {
        let saved = configService.current.widgets
        var normalized = saved
        if saved == .legacyDefault || saved == .legacyExpandedDefault || saved == .legacyDemo {
            normalized = .default
        }
        normalized.enabled = Self.normalizedWidgets(from: normalized.enabled)
        if configService.current.showAgentShelf == false {
            normalized.enabled.removeAll { $0 == .agents }
        }
        normalized.enabled = Array(normalized.enabled.prefix(WidgetBoardConfig.maxEnabled))
        apply(normalized)
        if normalized != saved {
            do {
                try configService.updateWidgets(normalized, showAgentShelf: normalized.enabled.contains(.agents))
            } catch {
                diagnostics.log("Failed to persist normalized widget config: \(error.localizedDescription)")
            }
        }
    }

    var homeWidgets: [WidgetKind] {
        config.enabled.filter { missingRequirement(for: $0) == nil }
    }

    func missingRequirement(for kind: WidgetKind) -> LocalizedStringResource? {
        switch kind {
        case .weather where config.weatherCity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
            "Enter a city below to show the weather"
        case .stock where config.stockSymbol.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
            "Enter a ticker below to show a quote"
        case .battery where !hasBattery:
            "Hidden on Macs without a battery"
        default:
            nil
        }
    }

    func choices(replacing current: WidgetKind? = nil) -> [WidgetKind] {
        var layout = config
        if let current { layout.enabled.removeAll { $0 == current } }
        return layout.available.filter { $0 != current && (hasBattery || $0 != .battery) }
    }

    func replace(_ current: WidgetKind, with replacement: WidgetKind) {
        guard let index = config.enabled.firstIndex(of: current), choices(replacing: current).contains(replacement) else { return }
        var next = config
        next.enabled[index] = replacement
        persist(next)
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        updateMetricsTask()
        updateDownloadsTask()
        updateNetworkTask()
    }

    func stop() {
        isRunning = false
        isWeatherLoading = false
        isStockLoading = false
        metricsTask?.cancel()
        metricsTask = nil
        networkTask?.cancel()
        networkTask = nil
        downloadsTask?.cancel()
        downloadsTask = nil
        weatherTask?.cancel()
        weatherTask = nil
        stockTask?.cancel()
        stockTask = nil
        weatherRequestID = nil
        stockRequestID = nil
    }

    func add(_ kind: WidgetKind) {
        guard config.enabled.count < WidgetBoardConfig.maxEnabled, config.enabled.contains(kind) == false else { return }
        let normalized = Self.normalizedWidgets(from: config.enabled + [kind])
        guard normalized != config.enabled else { return }
        var next = config
        next.enabled = normalized
        persist(next)
    }

    func remove(_ kind: WidgetKind) {
        var next = config
        next.enabled.removeAll { $0 == kind }
        persist(next)
    }

    func moveUp(_ kind: WidgetKind) {
        guard let index = config.enabled.firstIndex(of: kind), index > 0 else { return }
        var next = config
        next.enabled.swapAt(index, index - 1)
        persist(next)
    }

    func moveDown(_ kind: WidgetKind) {
        guard let index = config.enabled.firstIndex(of: kind), index < config.enabled.count - 1 else { return }
        var next = config
        next.enabled.swapAt(index, index + 1)
        persist(next)
    }

    func setWeatherCity(_ city: String) {
        let trimmed = city.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false, trimmed != config.weatherCity else { return }
        var next = config
        next.weatherCity = trimmed
        persist(next)
    }

    func setStockSymbol(_ symbol: String) {
        let trimmed = symbol.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard trimmed.isEmpty == false, trimmed != config.stockSymbol else { return }
        var next = config
        next.stockSymbol = trimmed
        persist(next)
    }

    private func persist(_ next: WidgetBoardConfig) {
        do {
            try configService.updateWidgets(next, showAgentShelf: next.enabled.contains(.agents))
            apply(next)
        } catch {
            persistenceErrorHandler?(error)
        }
    }

    private func apply(_ next: WidgetBoardConfig) {
        let previous = config
        config = next
        if previous.weatherCity != next.weatherCity {
            weather = nil
            isWeatherStale = false
        }
        if previous.stockSymbol != next.stockSymbol {
            stock = nil
            isStockStale = false
        }
        guard isRunning else { return }
        if Set(previous.enabled) != Set(next.enabled) || previous.weatherCity != next.weatherCity || previous.stockSymbol != next.stockSymbol {
            stop()
            start()
        }
    }

    private static func normalizedWidgets(from widgets: [WidgetKind]) -> [WidgetKind] {
        var result: [WidgetKind] = []
        for kind in widgets where WidgetKind.allCases.contains(kind) {
            result.removeAll { kind.conflicts.contains($0) }
            if result.contains(kind) == false && result.contains(where: { $0.conflicts.contains(kind) }) == false {
                result.append(kind)
            }
        }
        return Array(result.prefix(WidgetBoardConfig.maxEnabled))
    }

    private func sampleMetrics() async {
        let sampler = sampler
        let needs = metricNeeds
        let span = diagnostics.startSpan("home.metrics")
        let sampled = await Task.detached(priority: .utility) {
            sampler.sample(needs: needs)
        }.value
        diagnostics.endSpan(span)
        guard Task.isCancelled == false else { return }
        metrics = sampled
    }

    private func updateMetricsTask() {
        guard !metricNeeds.isEmpty else { return }
        metricsTask = Task { [weak self] in
            while Task.isCancelled == false {
                await self?.sampleMetrics()
                do {
                    try await Task.sleep(for: FoundryPollingPolicy.current.metricsInterval)
                } catch {
                    return
                }
            }
        }
    }

    private func updateDownloadsTask() {
        guard homeWidgets.contains(.downloads) else { return }
        downloadsTask = Task { [weak self] in
            while Task.isCancelled == false {
                await self?.refreshDownloads()
                do {
                    try await Task.sleep(for: FoundryPollingPolicy.current.downloadsInterval)
                } catch {
                    return
                }
            }
        }
    }

    private func refreshDownloads() async {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let span = diagnostics.startSpan("home.downloads")
        let snapshot = await Task.detached(priority: .utility) {
            let directory = home.appendingPathComponent("Downloads")
            let files = FileManager.default.contentsOfDirectoryIfPresent(
                at: directory,
                keys: [.isRegularFileKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) ?? []
            var count = 0
            var newest: (date: Date, name: String)?
            for file in files {
                guard let values = file.fileResourceValues([.isRegularFileKey, .contentModificationDateKey]),
                      values.isRegularFile == true else { continue }
                count += 1
                if let date = values.contentModificationDate, newest?.date ?? .distantPast < date {
                    newest = (date, file.lastPathComponent)
                }
            }
            return DownloadsSnapshot(count: count, newestName: newest?.name)
        }.value
        diagnostics.endSpan(span)
        guard Task.isCancelled == false else { return }
        downloads = snapshot
    }

    private func updateNetworkTask() {
        let wantsWeather = homeWidgets.contains(.weather)
        let wantsStock = homeWidgets.contains(.stock)
        guard wantsWeather || wantsStock else { return }
        if let deadline = nextNetworkRefresh, deadline > .now {
            if wantsWeather && weather == nil { fetchWeather() }
            if wantsStock && stock == nil { fetchStock() }
        }
        networkTask = Task { [weak self] in
            while Task.isCancelled == false {
                if let deadline = self?.nextNetworkRefresh {
                    do { try await Task.sleep(until: deadline, clock: .continuous) }
                    catch { return }
                }
                guard let self, !Task.isCancelled else { return }
                if wantsWeather { fetchWeather() }
                if wantsStock { fetchStock() }
                nextNetworkRefresh = .now + FoundryPollingPolicy.current.networkInterval
            }
        }
    }

    private var metricNeeds: SystemMetricNeeds {
        homeWidgets.reduce(into: SystemMetricNeeds()) { needs, kind in
            switch kind {
            case .system:
                needs.formUnion([.cpu, .memory])
            case .cpu:
                needs.insert(.cpu)
            case .memory:
                needs.insert(.memory)
            case .battery:
                needs.insert(.battery)
            case .disk, .diskUsage:
                needs.insert(.disk)
            case .network:
                needs.insert(.network)
            case .loadAverage:
                needs.insert(.loadAverage)
            case .uptime, .thermal:
                needs.insert(.status)
            default:
                break
            }
        }
    }

    private func fetchWeather() {
        weatherTask?.cancel()
        if weather == nil { isWeatherLoading = true }
        let city = config.weatherCity
        let service = weatherService
        let requestID = UUID()
        weatherRequestID = requestID
        weatherTask = Task { [weak self] in
            let snapshot = await service(city)
            guard let self else { return }
            guard self.weatherRequestID == requestID, self.config.weatherCity == city else { return }
            if let snapshot { self.weather = snapshot }
            self.isWeatherStale = snapshot == nil && self.weather != nil
            self.isWeatherLoading = false
        }
    }

    private func fetchStock() {
        stockTask?.cancel()
        if stock == nil { isStockLoading = true }
        let symbol = config.stockSymbol
        let service = stockService
        let requestID = UUID()
        stockRequestID = requestID
        stockTask = Task { [weak self] in
            let snapshot = await service(symbol)
            guard let self else { return }
            guard self.stockRequestID == requestID, self.config.stockSymbol == symbol else { return }
            if let snapshot { self.stock = snapshot }
            self.isStockStale = snapshot == nil && self.stock != nil
            self.isStockLoading = false
        }
    }
}

struct DownloadsSnapshot: Sendable, Equatable {
    let count: Int
    let newestName: String?

    static let empty = DownloadsSnapshot(count: 0, newestName: nil)
}

extension SystemMetrics {
    var cpuDisplay: String {
        "\(Int(cpuPercent.rounded()))%"
    }

    var memoryDisplay: String {
        "\(Int(memoryPercent.rounded()))%"
    }

    var batteryDisplay: String {
        guard let batteryPercent else { return "—" }
        return "\(batteryPercent)%"
    }

    var batterySymbol: String {
        if isCharging { return "battery.100.bolt" }
        switch batteryPercent ?? 0 {
        case ...10: return "battery.0"
        case ...37: return "battery.25"
        case ...62: return "battery.50"
        case ...87: return "battery.75"
        default: return "battery.100"
        }
    }

    var batteryTint: Color {
        if isCharging { return FoundryTheme.success }
        if let batteryPercent, batteryPercent <= 20 { return FoundryTheme.destructive }
        return FoundryTheme.textSecondary
    }

    var batteryStateLabel: String {
        if isCharging { return "Charging" }
        if hasBattery { return "On battery" }
        return "Plugged in"
    }

    var diskDisplay: String {
        guard diskTotalBytes > 0 else { return "…" }
        return ByteCountFormatter.string(fromByteCount: diskFreeBytes, countStyle: .decimal)
    }

    var diskUsedDisplay: String {
        guard diskTotalBytes > 0 else { return "—" }
        let used = max(diskTotalBytes - diskFreeBytes, 0)
        return "\(Int((Double(used) / Double(diskTotalBytes) * 100).rounded()))%"
    }

    var memoryUsedDisplay: String {
        ByteCountFormatter.string(fromByteCount: Int64(memoryUsed), countStyle: .decimal)
    }

    var loadAverageDisplay: String {
        String(format: "%.2f", loadAverage1m)
    }

    var localIPAddressDisplay: String {
        localIPAddress ?? "Offline"
    }

    var uptimeDisplay: String {
        let total = Int(uptimeSeconds)
        let days = total / 86400
        let hours = (total % 86400) / 3600
        let minutes = (total % 3600) / 60
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(minutes)m" }
        return "\(minutes)m"
    }

    var thermalDisplay: String {
        switch thermal {
        case .nominal: return "Nominal"
        case .fair: return "Fair"
        case .serious: return "Serious"
        case .critical: return "Critical"
        @unknown default: return "Unknown"
        }
    }

    var thermalTint: Color {
        switch thermal {
        case .nominal: return FoundryTheme.success
        case .fair: return FoundryTheme.warning
        case .serious: return FoundryTheme.warning
        case .critical: return FoundryTheme.destructive
        @unknown default: return FoundryTheme.textSecondary
        }
    }
}
