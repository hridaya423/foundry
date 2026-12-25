import SwiftUI

struct AgentShelfView: View {
    var agents: AgentMonitorState
    var openSettings: () -> Void = {}
    var open: (AgentSessionCard) -> Void = { _ in }

    nonisolated static func tabs(for sessions: [AgentSessionCard]) -> [AgentProviderKind] {
        let preferred: [AgentProviderKind] = [.claude, .codex, .cursor, .opencode]
        let present = Set(sessions.map(\.provider))
        let others = present.subtracting(preferred).sorted { $0.rawValue < $1.rawValue }
        return preferred.filter(present.contains) + others
    }

    static func canOpen(_ session: AgentSessionCard) -> Bool {
        session.capabilities.intersection([.jumpApplication, .jumpTerminal, .jumpTask]).isEmpty == false
    }

    nonisolated static func sessions(for provider: AgentProviderKind?, in sessions: [AgentSessionCard]) -> [AgentSessionCard] {
        guard let provider else { return sessions }
        return sessions.filter { $0.provider == provider }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if agents.socketListening == false {
                InlineNotice(level: .warning, text: "Live updates are off. Open Settings › Agents.", actionTitle: "Open Settings", action: openSettings)
                    .padding(.horizontal, 18)
                    .padding(.top, 10)
            }
            AgentProviderTabsBar(agents: agents)
            AgentShelfList(agents: agents, openSettings: openSettings, open: open)
        }
    }
}

private struct AgentProviderTabsBar: View {
    var agents: AgentMonitorState

    var body: some View {
        let tabs = AgentShelfView.tabs(for: agents.sessions)
        var counts: [AgentProviderKind: Int] = [:]
        for session in agents.sessions {
            counts[session.provider, default: 0] += 1
        }
        return HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    providerTab(title: "All", provider: nil, count: agents.sessions.count)
                    ForEach(tabs, id: \.self) { provider in
                        providerTab(
                            title: provider.rawValue,
                            provider: provider,
                            count: counts[provider, default: 0]
                        )
                    }
                }
            }
            .scrollClipDisabled()
            .scrollIndicators(.never)
            Button(action: agents.refresh) {
                Image(systemName: "arrow.clockwise")
                    .font(FoundryTheme.Glyph.xs)
                    .foregroundStyle(FoundryTheme.textSecondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Refresh sessions")
            .accessibilityLabel("Refresh sessions")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
    }

    private func providerTab(title: String, provider: AgentProviderKind?, count: Int) -> some View {
        Button {
            agents.selectedProvider = provider
        } label: {
            HStack(spacing: 6) {
                if let provider {
                    AgentProviderIcon(provider: provider, size: 16)
                }
                Text(title)
                    .font(FoundryTheme.micro)
                Text("\(count)")
                    .font(FoundryTheme.micro)
                    .foregroundStyle(FoundryTheme.textQuaternary)
            }
            .foregroundStyle(agents.selectedProvider == provider ? FoundryTheme.textPrimary : FoundryTheme.textTertiary)
            .padding(.horizontal, 10)
            .frame(height: FoundryTheme.Control.compact)
            .background(agents.selectedProvider == provider ? FoundryTheme.fillSelected : FoundryTheme.fillSubtle)
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .stroke(agents.selectedProvider == provider ? FoundryTheme.separator : FoundryTheme.fillHover, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
}

private struct AgentShelfList: View {
    var agents: AgentMonitorState
    var openSettings: () -> Void
    var open: (AgentSessionCard) -> Void

    var body: some View {
        let filtered = AgentShelfView.sessions(for: agents.selectedProvider, in: agents.sessions)
        let activeSessions = filtered.filter { $0.status.isActive }
        let recentSessions = filtered.filter { $0.status.isActive == false }
        let selectedID = agents.selectedSessionID
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    Color.clear
                        .frame(height: .zero)
                        .id("agent-shelf-top")
                    if activeSessions.isEmpty == false {
                        flatSection(title: "Active", sessions: activeSessions, selectedID: selectedID, topPadding: 0)
                    }
                    if recentSessions.isEmpty == false {
                        flatSection(title: "Recent", sessions: recentSessions, selectedID: selectedID, topPadding: activeSessions.isEmpty ? 0 : 14)
                    }
                    if filtered.isEmpty && agents.hasLoaded == false {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Looking for agent sessions…")
                                .font(FoundryTheme.bodySecondary)
                                .foregroundStyle(FoundryTheme.textTertiary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 38)
                    } else if filtered.isEmpty {
                        FoundryEmptyState(
                            symbol: "sparkles.rectangle.stack",
                            title: "No agent sessions yet",
                            message: "Install a bridge in Settings › Agents to see Claude Code, Codex, Cursor and OpenCode here.",
                            actionTitle: "Open Agent Settings",
                            action: openSettings
                        )
                        .padding(.vertical, 38)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
            }
            .scrollIndicators(.never)
            .id(agents.selectedProvider?.rawValue ?? "all")
            .onChange(of: agents.selectedProvider) { _, _ in
                proxy.scrollTo("agent-shelf-top", anchor: .top)
            }
            .onChange(of: agents.selectedSessionID) { _, id in
                guard let id else { return }
                proxy.scrollTo(id, anchor: .center)
            }
        }
    }

    private func age(of session: AgentSessionCard) -> String? {
        session.updatedAt.map { RelativeDateTimeFormatter.abbreviated.localizedString(for: $0, relativeTo: Date()) }
    }

    @ViewBuilder
    private func flatSection(title: String, sessions: [AgentSessionCard], selectedID: String?, topPadding: CGFloat) -> some View {
        let firstID = sessions.first?.id
        let lastID = sessions.last?.id
        FoundrySectionHeader(title: title, count: "\(sessions.count)")
            .padding(.top, topPadding)
            .padding(.bottom, 7)
        ForEach(sessions) { session in
            let isFirst = session.id == firstID
            let isLast = session.id == lastID
            let shape = UnevenRoundedRectangle(
                topLeadingRadius: isFirst ? FoundryTheme.Radius.row : .zero,
                bottomLeadingRadius: isLast ? FoundryTheme.Radius.row : .zero,
                bottomTrailingRadius: isLast ? FoundryTheme.Radius.row : .zero,
                topTrailingRadius: isFirst ? FoundryTheme.Radius.row : .zero,
                style: .continuous
            )
            AgentShelfRow(session: session, age: age(of: session), isSelected: selectedID == session.id) { open(session) }
                .equatable()
                .background(FoundryTheme.fillSubtle)
                .clipShape(shape)
                .overlay(alignment: .bottom) {
                    if !isLast {
                        Rectangle()
                            .fill(FoundryTheme.fillHover)
                            .frame(height: FoundryTheme.hairline)
                            .padding(.leading, 48)
                    }
                }
                .id(session.id)
        }
    }
}

private struct AgentShelfRow: View, Equatable {
    let session: AgentSessionCard
    let age: String?
    let isSelected: Bool
    let open: () -> Void
    @State private var hovering = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.session == rhs.session && lhs.age == rhs.age && lhs.isSelected == rhs.isSelected
    }

    var body: some View {
        Button(action: open) {
            HStack(spacing: 11) {
                AgentProviderIcon(provider: session.provider, size: 30)
                    .frame(width: 30, height: 30)
                    .background(statusColor.opacity(FoundryTheme.Alpha.subtle))
                    .clipShape(RoundedRectangle(cornerRadius: FoundryTheme.Radius.control, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(session.title)
                        .font(FoundryTheme.body)
                        .foregroundStyle(FoundryTheme.textPrimary)
                        .lineLimit(1)
                    Text(detail)
                        .font(FoundryTheme.caption)
                        .foregroundStyle(FoundryTheme.textTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 3) {
                    if let label = session.status.label {
                        Text(label)
                            .font(FoundryTheme.micro)
                            .foregroundStyle(statusColor)
                    }
                    if let age {
                        Text(age)
                            .font(FoundryTheme.caption)
                            .foregroundStyle(FoundryTheme.textQuaternary)
                    }
                }
                Image(systemName: "arrow.up.right")
                    .font(FoundryTheme.Glyph.xs)
                    .foregroundStyle(FoundryTheme.textTertiary)
                    .opacity(hovering || isSelected ? 1 : FoundryTheme.Alpha.half)
            }
            .padding(.horizontal, 10)
            .frame(height: FoundryTheme.Control.rowDouble)
            .background(RowBackground(isSelected: isSelected, isHovering: hovering))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }

    private var detail: String {
        [session.provider.rawValue, session.project, session.subtitle].compactMap { value in
            guard let value, value.isEmpty == false else { return nil }
            return value
        }.joined(separator: " · ")
    }

    private var statusColor: Color { session.status.color }
}
