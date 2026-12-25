import Foundation
import FoundryDomain

final class WindowManagementProvider: CommandProvider {
    let id = "foundry.windows"

    private let commands: [WindowCommand]
    private let cachedDefaultResults: [CommandResult]
    private let cachedOverviewResults: [CommandResult]

    init() {
        let commands = WindowPlacement.allCases.map { placement in
            let metadata = WindowPlacementMetadata(placement)
            let id = "window.\(placement.rawValue)"
            return WindowCommand(
                id: id,
                placement: placement,
                title: metadata.title,
                subtitle: metadata.subtitle,
                aliases: metadata.aliases,
                icon: CommandIcon(fallback: metadata.fallback, systemName: metadata.icon),
                primaryAction: CommandAction(
                    id: "\(id).perform",
                    title: "Tile",
                    behavior: TileWindowAction(placement)
                )
            )
        }
        self.commands = commands
        self.cachedDefaultResults = commands
            .filter { WindowPlacement.homeDefaults.contains($0.placement) }
            .map(\.result)
        self.cachedOverviewResults = commands.map(\.searchResult)
    }

    var searchPolicy: CommandProviderSearchPolicy {
        CommandProviderSearchPolicy(tier: .immediate, includesSupplementalResults: false)
    }

    func search(_ request: CommandSearchRequest) async throws -> [CommandResult] {
        let layoutOverviewQuery = WindowLayoutQuery.isOverview(request.query)
        let hasCustomAliases = request.customAliases.isEmpty == false
        if layoutOverviewQuery, hasCustomAliases == false {
            guard Task.isCancelled == false else { return [] }
            return cachedOverviewResults
        }
        let prepared = SearchScoring.PreparedQuery(query: request.query)
        if layoutOverviewQuery == false, prepared.normalized.isEmpty {
            return []
        }
        return commands.compactMap { command in
            guard Task.isCancelled == false else { return nil }
            let aliases = hasCustomAliases ? (request.customAliases[command.id] ?? []) : []
            if layoutOverviewQuery == false {
                if aliases.isEmpty {
                    guard SearchScoring.probableMatch(query: prepared, searchableMask: command.searchableMask, sensitivity: request.sensitivity),
                          SearchScoring.matchPrepared(
                              query: prepared,
                              normalizedTitle: command.normalizedTitle,
                              normalizedSubtitle: command.normalizedSubtitle,
                              normalizedKeywords: [],
                              normalizedAliases: command.normalizedAliases,
                              sensitivity: request.sensitivity
                          ) != nil else { return nil }
                } else {
                    guard SearchScoring.matches(prepared, searchableMask: command.searchableMask, normalizedTitle: command.normalizedTitle,
                        normalizedSubtitle: command.normalizedSubtitle, normalizedAliases: command.normalizedAliases, customAliases: aliases,
                        sensitivity: request.sensitivity) else { return nil }
                }
            }
            if aliases.isEmpty {
                return command.searchResult
            }
            return CommandResult(
                id: command.id,
                title: command.title,
                subtitle: command.subtitle,
                icon: command.icon,
                searchAliases: command.aliases + aliases,
                searchKeywords: [],
                payload: .command,
                primaryAction: command.primaryAction,
                secondaryActions: []
            )
        }
    }

    func defaultResults() async throws -> [CommandResult] {
        cachedDefaultResults
    }

}

private struct WindowCommand {
    let id: String
    let placement: WindowPlacement
    let title: String
    let subtitle: String
    let aliases: [String]
    let icon: CommandIcon
    let primaryAction: CommandAction
    let searchResult: CommandResult
    let normalizedTitle: String
    let normalizedSubtitle: String
    let normalizedAliases: [String]
    let searchableMask: UInt64

    init(id: String, placement: WindowPlacement, title: String, subtitle: String, aliases: [String],
         icon: CommandIcon, primaryAction: CommandAction) {
        self.id = id
        self.placement = placement
        self.title = title
        self.subtitle = subtitle
        self.aliases = aliases
        self.icon = icon
        self.primaryAction = primaryAction
        self.searchResult = CommandResult(
            id: id,
            title: title,
            subtitle: subtitle,
            icon: icon,
            searchAliases: aliases,
            searchKeywords: [],
            payload: .command,
            primaryAction: primaryAction,
            secondaryActions: []
        )
        self.normalizedTitle = SearchScoring.normalize(title)
        self.normalizedSubtitle = SearchScoring.normalize(subtitle)
        self.normalizedAliases = aliases.map(SearchScoring.normalize)
        self.searchableMask = ([normalizedTitle, normalizedSubtitle] + normalizedAliases).reduce(0) { $0 | SearchScoring.characterMask($1) }
    }

    var result: CommandResult {
        CommandResult(
            id: id,
            title: title,
            subtitle: subtitle,
            icon: icon,
            payload: .command,
            primaryAction: primaryAction,
            secondaryActions: []
        )
    }
}
