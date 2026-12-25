import AppKit
import SwiftUI

struct HomeAccessoryStrip: View {
    /// Returns the newest item in `items` in O(1)/bounded time for standard
    /// newest-first or pinned-prefix history ordering, falling back to a full
    /// scan if the array is not ordered newest-first.
    nonisolated static func newestClipboardItem(in items: [ClipboardHistoryItem]) -> ClipboardHistoryItem? {
        guard var best = items.first else { return nil }
        var index = 0
        while index < items.count, items[index].isPinned {
            if items[index].createdAt > best.createdAt {
                best = items[index]
            }
            index += 1
        }
        if index < items.count {
            let firstUnpinned = items[index]
            if firstUnpinned.createdAt > best.createdAt {
                best = firstUnpinned
            }
            let nextIndex = index + 1
            if (nextIndex < items.count && items[nextIndex].createdAt > firstUnpinned.createdAt)
                || (items.last!.createdAt > firstUnpinned.createdAt) {
                return items.max { $0.createdAt < $1.createdAt }
            }
        }
        return best
    }

    nonisolated static func clipboardSummary(_ item: ClipboardHistoryItem?) -> (value: String, caption: String) {
        guard let item else { return (String(localized: "Empty"), String(localized: "nothing copied")) }
        switch item.payload {
        case let .text(text): return (String(localized: "\(text.count) chars"), item.kindLabel.lowercased())
        case let .files(urls): return (urls.count == 1 ? String(localized: "1 file") : String(localized: "\(urls.count) files"), String(localized: "files"))
        case .image: return (String(localized: "Image"), String(localized: "image"))
        }
    }

    let state: CommandPanelState
    let dismiss: () -> Void
    private var board: WidgetBoardState { state.widgetBoard }

    var body: some View {
        let widgets = state.visibleWidgets
        VStack(spacing: FoundryTheme.Strip.gap) {
            if !widgets.isEmpty {
                HStack(spacing: FoundryTheme.Strip.gap) {
                    ForEach(widgets) { kind in
                        Button {
                            open(kind)
                        } label: {
                            widget(for: kind)
                        }
                        .help(kind.openLabel)
                        .accessibilityHint(kind.openLabel)
                        .contextMenu {
                            Button(kind.openLabel) { open(kind) }
                            Divider()
                            WidgetReplacementMenu(kind: kind, board: board) { state.presentSettings(.widgets) }
                            Button("Edit Widgets…") { state.presentSettings(.widgets) }
                            Button("Remove Widget") { board.remove(kind) }
                        }
                    }
                }
                .buttonStyle(WidgetButtonStyle())
                .frame(height: FoundryTheme.Panel.widgetHeight)
            }
            if !state.fileShelf.files.isEmpty {
                HomeFileShelf(shelf: state.fileShelf, open: state.router.openFileShelf)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Home widgets")
    }

    private func open(_ kind: WidgetKind) {
        let url: URL?
        switch kind {
        case .agents: return state.router.openAgents()
        case .clipboard: return state.router.openClipboardHistory()
        case .downloads: url = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        case .disk, .diskUsage: url = URL(fileURLWithPath: "/")
        case .battery: url = URL(string: "x-apple.systempreferences:com.apple.Battery-Settings.extension")
        case .network: url = URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension")
        case .calendar, .date: url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.iCal")
        case .clock: url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.clock")
        case .weather: url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.weather")
        case .stock: url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.stocks")
        case .system, .cpu, .memory, .loadAverage, .uptime, .thermal:
            url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.ActivityMonitor")
        }
        guard let url, NSWorkspace.shared.open(url) else {
            state.showActionFeedback(.failure(String(localized: "Couldn’t open \(String(localized: kind.title))")))
            return
        }
        dismiss()
    }

    @ViewBuilder
    private func widget(for kind: WidgetKind) -> some View {
        switch kind {
        case .agents:
            if let session = state.agents.visibleSessions.first {
                AgentWidgetRow(session: session, additionalCount: state.agents.hiddenCount)
            }
        case .calendar, .date:
            CompactDateWidget(showsWeek: kind == .calendar)
        case .clock:
            ClockWidget()
        case .system:
            SystemWidget(metrics: board.metrics)
        case .battery:
            BatteryWidget(metrics: board.metrics)
        case .disk, .diskUsage:
            StorageWidget(metrics: board.metrics, showsUsed: kind == .diskUsage)
        case .uptime:
            StatWidget(symbol: "clock.arrow.circlepath", title: "Uptime", value: board.metrics.uptimeDisplay, caption: "since boot")
        case .thermal:
            StatWidget(symbol: "fanblades", title: "Thermal", value: board.metrics.thermalDisplay, caption: "pressure", tint: board.metrics.thermalTint)
        case .weather:
            WeatherWidget(snapshot: board.weather, city: board.config.weatherCity, isLoading: board.isWeatherLoading, isStale: board.isWeatherStale)
        case .stock:
            StockWidget(snapshot: board.stock, symbol: board.config.stockSymbol, isLoading: board.isStockLoading, isStale: board.isStockStale)
        case .cpu:
            StatWidget(symbol: "cpu", title: "CPU", value: board.metrics.cpuDisplay, caption: "current")
        case .memory:
            StatWidget(symbol: "memorychip", title: "Memory", value: board.metrics.memoryDisplay, caption: "\(board.metrics.memoryUsedDisplay) used")
        case .loadAverage:
            StatWidget(symbol: "waveform.path.ecg", title: "Load average", value: board.metrics.loadAverageDisplay, caption: "1 min avg")
        case .network:
            WidgetReadout(value: board.metrics.localIPAddressDisplay, detail: String(localized: "Network")) {
                Image(systemName: "network")
                    .font(FoundryTheme.Glyph.lg)
                    .foregroundStyle(FoundryTheme.textSecondary)
            }
        case .clipboard:
            let summary = Self.clipboardSummary(Self.newestClipboardItem(in: state.clipboardHistory.items))
            StatWidget(symbol: "doc.on.clipboard", title: "Clipboard", value: summary.value, caption: summary.caption)
        case .downloads:
            let count = board.downloads.count
            let value = count == 1 ? String(localized: "1 file") : String(localized: "\(count) files")
            StatWidget(symbol: "arrow.down.circle", title: "Downloads", value: value, caption: board.downloads.newestName ?? "")
        }
    }
}

struct WidgetReplacementMenu: View {
    let kind: WidgetKind
    let board: WidgetBoardState
    var configure: (() -> Void)?

    var body: some View {
        Menu("Replace") {
            let choices = board.choices(replacing: kind)
            ForEach(WidgetCategory.allCases, id: \.self) { category in
                Section {
                    ForEach(choices.filter { $0.category == category }) { replacement in
                        Button {
                            board.replace(kind, with: replacement)
                            if board.missingRequirement(for: replacement) != nil { configure?() }
                        } label: {
                            Label { Text(replacement.title) } icon: { Image(systemName: replacement.symbol) }
                        }
                    }
                } header: {
                    Text(category.title)
                }
            }
        }
        .accessibilityLabel("Replace \(kind.title)")
    }
}

private extension WidgetKind {
    var openLabel: LocalizedStringKey {
        switch self {
        case .agents: "Open Agents"
        case .clipboard: "Open Clipboard History"
        case .downloads: "Open Downloads in Finder"
        case .disk, .diskUsage: "Open disk in Finder"
        case .battery: "Open Battery settings"
        case .network: "Open Network settings"
        case .calendar, .date: "Open Calendar"
        case .clock: "Open Clock"
        case .weather: "Open Weather"
        case .stock: "Open Stocks"
        case .system, .cpu, .memory, .loadAverage, .uptime, .thermal: "Open Activity Monitor"
        }
    }
}

struct WidgetSurface: View {
    @Environment(\.foundryIncreaseContrast) private var increaseContrast
    var highlighted = false

    var body: some View {
        let shape = FoundryTheme.Strip.shape
        shape.fill(FoundryTheme.Strip.wash)
            .overlay(shape.fill(highlighted ? FoundryTheme.fillHover : .clear))
            .overlay(shape.strokeBorder(increaseContrast ? FoundryTheme.stroke : .clear, lineWidth: FoundryTheme.hairline))
    }
}

private struct WidgetButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, FoundryTheme.Strip.inset)
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            .background(WidgetSurface(highlighted: hovering || configuration.isPressed))
            .contentShape(FoundryTheme.Strip.shape)
            .scaleEffect(configuration.isPressed && !reduceMotion ? FoundryTheme.Motion.enterScale : 1)
            .animation(reduceMotion ? nil : FoundryTheme.Motion.press, value: configuration.isPressed)
            .animation(reduceMotion ? nil : FoundryTheme.Motion.hover, value: hovering)
            .onHover { hovering = $0 }
    }
}

private struct WidgetReadout<Icon: View>: View {
    let value: String
    let detail: String
    var shortDetail: String?
    var detailColor = FoundryTheme.textSecondary
    @ViewBuilder var icon: Icon

    var body: some View {
        HStack(spacing: FoundryTheme.Spacing.sm) {
            VStack(alignment: .leading, spacing: 2) {
                Text(value)
                    .font(FoundryTheme.Strip.value)
                    .foregroundStyle(FoundryTheme.textPrimary)
                    .minimumScaleFactor(0.7)
                ViewThatFits(in: .horizontal) {
                    Text(detail)
                    if let shortDetail { Text(shortDetail) }
                }
                .font(FoundryTheme.Strip.detail)
                .foregroundStyle(detailColor)
                .minimumScaleFactor(0.9)
            }
            .lineLimit(1)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            icon
                .frame(width: FoundryTheme.Strip.symbolSize, height: FoundryTheme.Strip.symbolSize, alignment: .trailing)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct StatWidget: View {
    let symbol: String
    let title: LocalizedStringResource
    let value: String
    let caption: String
    var tint: Color = FoundryTheme.textSecondary

    var body: some View {
        WidgetReadout(value: value, detail: String(localized: title)) {
            Image(systemName: symbol)
                .font(FoundryTheme.Glyph.lg)
                .foregroundStyle(tint)
        }
        .accessibilityLabel(Text(title))
        .accessibilityValue(caption.isEmpty ? value : "\(value), \(caption)")
    }
}

private struct AgentWidgetRow: View {
    let session: AgentSessionCard
    var additionalCount = 0

    var body: some View {
        WidgetReadout(value: session.title, detail: statusLabel, detailColor: session.status.color) {
            AgentProviderIcon(provider: session.provider, size: 28)
                .overlay(alignment: .bottomTrailing) {
                    if additionalCount > 0 {
                        Text("+\(additionalCount)")
                            .font(FoundryTheme.micro)
                            .foregroundStyle(FoundryTheme.textOnDarkSurface)
                            .padding(.horizontal, 4)
                            .background(FoundryTheme.scrimStrong, in: Capsule())
                            .fixedSize()
                            .offset(x: 5, y: 3)
                    }
                }
        }
        .accessibilityLabel(session.title)
        .accessibilityValue(statusLabel)
    }

    private var statusLabel: String {
        let label: String
        switch session.status {
        case .needsInput:
            if session.capabilities.contains(.approve) || session.capabilities.contains(.questions) {
                label = "Needs you"
            } else {
                label = "Needs you in \(session.provider.rawValue)"
            }
        case .reviewReady:
            label = session.capabilities.contains(.reply) ? "Review" : "Review in \(session.provider.rawValue)"
        case .completed: label = "Done"
        case .idle, .recent: label = "Recent"
        default: label = session.status.rawValue
        }
        guard let updatedAt = session.updatedAt else { return label }
        return "\(label) · \(RelativeDateTimeFormatter.abbreviated.localizedString(for: updatedAt, relativeTo: Date()))"
    }
}

struct SystemWidget: View {
    let metrics: SystemMetrics

    var body: some View {
        VStack(spacing: FoundryTheme.Spacing.sm) {
            meter("CPU", value: metrics.cpuPercent, display: metrics.cpuDisplay, color: FoundryTheme.meterCPU)
            meter("RAM", value: metrics.memoryPercent, display: metrics.memoryDisplay, color: FoundryTheme.meterRAM)
        }
        .lineLimit(1)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("System load")
        .accessibilityValue("CPU \(metrics.cpuDisplay), memory \(metrics.memoryDisplay)")
    }

    private func meter(_ label: LocalizedStringKey, value: Double, display: String, color: Color) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(FoundryTheme.Strip.meterLabel)
                .foregroundStyle(FoundryTheme.textSecondary)
                .frame(width: 30, alignment: .leading)

            GeometryReader { proxy in
                Capsule().fill(FoundryTheme.fillEmphasis)
                    .overlay(alignment: .leading) {
                        Capsule().fill(color)
                            .frame(width: proxy.size.width * min(max(value / 100, 0), 1))
                    }
            }
            .frame(height: FoundryTheme.Strip.meterHeight)

            Text("100%")
                .hidden()
                .overlay(alignment: .trailing) { Text(display) }
                .font(FoundryTheme.Strip.meterValue)
                .foregroundStyle(FoundryTheme.textPrimary)
                .fixedSize()
        }
    }
}

private struct GaugeIcon: View {
    let symbol: String
    let fraction: Double
    let tint: Color

    var body: some View {
        ZStack {
            Circle().stroke(FoundryTheme.fillEmphasis, lineWidth: 2.5)
            Circle().trim(from: 0, to: min(max(fraction, 0), 1))
                .stroke(tint, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Image(systemName: symbol)
                .font(FoundryTheme.glyph(13, weight: .regular))
                .foregroundStyle(FoundryTheme.textPrimary)
        }
        .padding(1)
    }
}

private struct StorageWidget: View {
    let metrics: SystemMetrics
    let showsUsed: Bool

    var body: some View {
        let total = metrics.diskTotalBytes
        let free = total > 0 ? Double(metrics.diskFreeBytes) / Double(total) : 0
        let detail = showsUsed ? String(localized: "Disk used") : String(localized: "Free space")
        WidgetReadout(value: showsUsed ? metrics.diskUsedDisplay : metrics.diskDisplay, detail: detail) {
            GaugeIcon(symbol: "internaldrive", fraction: showsUsed && total > 0 ? 1 - free : free, tint: FoundryTheme.accent)
        }
    }
}

private struct BatteryWidget: View {
    let metrics: SystemMetrics

    var body: some View {
        let charge = metrics.batteryPercent ?? 0
        WidgetReadout(value: metrics.batteryDisplay, detail: metrics.batteryStateLabel) {
            GaugeIcon(symbol: metrics.batterySymbol, fraction: Double(charge) / 100, tint: charge > 20 ? FoundryTheme.success : metrics.batteryTint)
        }
        .accessibilityLabel("Battery")
        .accessibilityValue("\(metrics.batteryDisplay), \(metrics.batteryStateLabel)")
    }
}

private struct WeatherWidget: View {
    let snapshot: WeatherSnapshot?
    let city: String
    let isLoading: Bool
    let isStale: Bool

    var body: some View {
        let status = isLoading ? String(localized: "Loading") : String(localized: "Unavailable")
        let condition = isStale ? String(localized: "Offline · last known") : snapshot?.condition
        WidgetReadout(value: snapshot.map { "\(Int($0.temperature.rounded()))°" } ?? status, detail: condition ?? city) {
            Image(systemName: snapshot?.symbol ?? "cloud")
                .font(FoundryTheme.Glyph.lg)
                .symbolRenderingMode(.multicolor)
        }
        .accessibilityLabel("Weather")
        .accessibilityValue(snapshot.map { "\(Int($0.temperature.rounded())) degrees, \($0.condition)" } ?? status)
    }
}

private struct StockWidget: View {
    let snapshot: StockSnapshot?
    let symbol: String
    let isLoading: Bool
    let isStale: Bool

    var body: some View {
        let status = isLoading ? String(localized: "Loading") : String(localized: "Unavailable")
        let change = snapshot.map { String(format: "%+.1f%%", $0.changePercent) }
        let quote = snapshot.map { String(format: "%.2f", $0.price) + " " + (isStale ? String(localized: "offline") : $0.currency) }
        let gain = (snapshot?.changePercent ?? 0) >= 0
        WidgetReadout(value: snapshot?.symbol ?? symbol, detail: quote ?? status) {
            VStack(spacing: 1) {
                Image(systemName: gain ? "chart.line.uptrend.xyaxis" : "chart.line.downtrend.xyaxis")
                    .font(FoundryTheme.Glyph.md)
                if let change {
                    Text(change)
                        .font(FoundryTheme.micro.monospacedDigit())
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            .foregroundStyle(snapshot == nil ? FoundryTheme.textSecondary : gain ? FoundryTheme.success : FoundryTheme.destructive)
        }
        .accessibilityLabel("Stock")
        .accessibilityValue([snapshot?.symbol ?? symbol, quote ?? status, change].compactMap { $0 }.joined(separator: ", "))
    }
}

private struct CompactDateWidget: View {
    let showsWeek: Bool

    var body: some View {
        TimelineView(.everyMinute) { context in
            let date = context.date
            ViewThatFits(in: .horizontal) {
                if showsWeek {
                    HStack(spacing: FoundryTheme.Spacing.lg) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(date.formatted(.dateTime.weekday(.wide))).font(FoundryTheme.Strip.value)
                            Text(date.formatted(.dateTime.day().month(.wide)))
                                .font(FoundryTheme.Strip.detail)
                                .foregroundStyle(FoundryTheme.textSecondary)
                        }
                        week(date)
                    }
                    .fixedSize()
                    week(date)
                }
                WidgetReadout(value: date.formatted(.dateTime.weekday(.wide)), detail: date.formatted(.dateTime.month(.wide).year())) {
                    calendarPage(date)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Date")
            .accessibilityValue(date.formatted(date: .complete, time: .omitted))
        }
    }

    private func calendarPage(_ date: Date) -> some View {
        let page = RoundedRectangle(cornerRadius: FoundryTheme.Radius.control, style: .continuous)
        return VStack(spacing: 0) {
            Rectangle().fill(FoundryTheme.Strip.cap)
                .frame(height: FoundryTheme.Strip.calendarCapHeight)
                .overlay {
                    HStack(spacing: FoundryTheme.Spacing.sm) {
                        ForEach(0..<2, id: \.self) { _ in
                            Circle().fill(FoundryTheme.Brand.accentSide)
                                .frame(width: 3, height: 3)
                        }
                    }
                }
            Text(date.formatted(.dateTime.day()))
                .font(FoundryTheme.Strip.dateNumber)
                .foregroundStyle(FoundryTheme.Brand.ink)
                .frame(maxHeight: .infinity)
        }
        .frame(width: 26, height: 28)
        .background(FoundryTheme.Strip.face)
        .clipShape(page)
        .overlay(page.strokeBorder(FoundryTheme.Brand.chalkEdge, lineWidth: FoundryTheme.hairline))
        .shadow(color: FoundryTheme.scrim, radius: 2, y: 1)
    }

    private func week(_ date: Date) -> some View {
        let calendar = Calendar.autoupdatingCurrent
        let start = calendar.dateInterval(of: .weekOfYear, for: date)?.start ?? date
        return HStack(spacing: 0) {
            ForEach(0..<7, id: \.self) { index in
                let day = calendar.date(byAdding: .day, value: index, to: start) ?? date
                let today = calendar.isDate(date, inSameDayAs: day)
                VStack(spacing: 1) {
                    Text(day.formatted(.dateTime.weekday(.narrow)))
                        .font(FoundryTheme.caption)
                        .foregroundStyle(FoundryTheme.textSecondary)
                    Text(day.formatted(.dateTime.day()))
                        .font(FoundryTheme.caption.monospacedDigit())
                        .foregroundStyle(today ? FoundryTheme.Brand.ink : FoundryTheme.textPrimary)
                        .frame(width: 18, height: 18)
                        .background(today ? FoundryTheme.calendarToday : .clear, in: Circle())
                }
                .frame(width: 24)
            }
        }
        .fixedSize()
    }
}

private struct ClockWidget: View {
    var body: some View {
        TimelineView(.everyMinute) { context in
            let date = context.date
            WidgetReadout(value: date.formatted(date: .omitted, time: .shortened), detail: zoneLabel(date),
                          shortDetail: TimeZone.autoupdatingCurrent.abbreviation(for: date)) {
                dial(date)
                    .background(FoundryTheme.Strip.face, in: Circle())
                    .shadow(color: FoundryTheme.scrim, radius: 2, y: 1)
            }
        }
    }

    private func zoneLabel(_ date: Date) -> String {
        let zone = TimeZone.autoupdatingCurrent
        let abbreviation = zone.abbreviation(for: date) ?? zone.identifier
        guard zone.identifier.contains("/"), !zone.identifier.hasPrefix("Etc/"),
              let place = zone.identifier.split(separator: "/").last else { return abbreviation }
        let city = place.replacingOccurrences(of: "_", with: " ")
        return "\(city) · \(abbreviation)"
    }

    private func dial(_ date: Date) -> some View {
        let time = Calendar.autoupdatingCurrent.dateComponents([.hour, .minute], from: date)
        let minutes = Double(time.minute ?? 0)
        let hours = Double(time.hour ?? 0)
        return Canvas { context, size in
            context.translateBy(x: size.width / 2, y: size.height / 2)
            context.scaleBy(x: size.width / 40, y: size.height / 40)
            func mark(_ angle: Double, from: CGFloat, to: CGFloat, width: CGFloat, color: Color) {
                var copy = context
                copy.rotate(by: .degrees(angle))
                var path = Path()
                path.move(to: CGPoint(x: 0, y: -from))
                path.addLine(to: CGPoint(x: 0, y: -to))
                copy.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: width, lineCap: .round))
            }
            for tick in 0..<12 {
                let cardinal = tick.isMultiple(of: 3)
                mark(Double(tick * 30), from: cardinal ? 14 : 16, to: 17, width: cardinal ? 1.6 : 1, color: FoundryTheme.Brand.legend)
            }
            mark(hours * 30 + minutes / 2, from: 0, to: 9, width: 2.5, color: FoundryTheme.Brand.ink)
            mark(minutes * 6, from: -3, to: 14, width: 1.7, color: FoundryTheme.Brand.accentDeep)
            context.fill(Path(ellipseIn: CGRect(x: -2, y: -2, width: 4, height: 4)), with: .color(FoundryTheme.Brand.ink))
        }
    }
}
