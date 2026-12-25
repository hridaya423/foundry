import Foundation
import FoundryDomain
import os

final class CommandRanker: Sendable {
    private struct NormalizedAliasCache {
        var sourcePreferences: [String: CommandPreference] = [:]
        var normalizedAliases: [String: [String]] = [:]
    }

    private let usageRanking: UsageRankingStore
    private let configService: ConfigService?
    private let aliasCache = OSAllocatedUnfairLock(initialState: NormalizedAliasCache())

    private static let homeLeadRanks: [String: Int] = [
        "foundry.clipboard-history": 0,
        "foundry.ai": 1,
        "foundry.snippets": 2,
        "foundry.emoji-picker": 3,
        "foundry.file-shelf": 4
    ]

    init(usageRanking: UsageRankingStore, configService: ConfigService?) {
        self.usageRanking = usageRanking
        self.configService = configService
    }

    func deduplicated(_ candidates: [RankCandidate]) -> [RankCandidate] {
        var seen = Set<String>(minimumCapacity: candidates.count)
        return candidates.filter { seen.insert($0.result.id).inserted }
    }

    func ordered(_ candidates: [RankCandidate], query: String?) -> [CommandResult] {
        let config = configService?.current
        let preferences = config?.commandPreferences ?? [:]
        let sensitivity = config?.searchSensitivity ?? .medium
        let normalizedAliasesByID = normalizedConfiguredAliases(for: preferences)
        let normalizedQuery = query.map { SearchScoring.PreparedQuery(query: $0) }
        let usageBoosts = usageRanking.usageBoosts(for: candidates.map { $0.result.id }, query: query)
        let normalizedQueryText = normalizedQuery?.normalized

        var ranked: [RankedResult] = []
        ranked.reserveCapacity(candidates.count)
        let hasPreferences = preferences.isEmpty == false
        let hasConfiguredAliases = normalizedAliasesByID.isEmpty == false
        let hasUsageBoosts = usageBoosts.isEmpty == false
        for index in candidates.indices {
            let candidate = candidates[index]
            let result = candidate.result
            let preference = hasPreferences ? preferences[result.id] : nil
            let configuredAliases = hasConfiguredAliases ? (normalizedAliasesByID[result.id] ?? []) : []
            let combinedAliases = configuredAliases.isEmpty
                ? result.normalizedSearchAliases
                : result.normalizedSearchAliases + configuredAliases
            let match = normalizedQuery.flatMap { normalizedQuery in
                SearchScoring.matchPrepared(
                    query: normalizedQuery,
                    normalizedTitle: result.normalizedSearchTitle,
                    normalizedSubtitle: result.normalizedSearchSubtitle,
                    normalizedKeywords: result.normalizedSearchKeywords,
                    normalizedAliases: combinedAliases,
                    sensitivity: sensitivity
                )
            }
            let computedScore = result.payload.computedScore
            let base: Double
            if query == nil {
                base = 0
            } else if let computed = computedScore {
                base = computed
            } else if let match, match.field == .alias, let prepared = normalizedQuery {
                let text = prepared.normalized
                if match.tier == .aliasExact {
                    base = configuredAliases.contains(text) ? match.score : SearchMatchTier.titleExact.score
                } else if configuredAliases.contains(where: { $0.hasPrefix(text) || text.hasPrefix($0 + " ") }) {
                    base = match.score
                } else {
                    // A built-in alias may cover only the first word of a longer request.
                    base = match.matchedTokenCount == prepared.tokenCount ? SearchMatchTier.titlePrefix.score : SearchMatchTier.titleContains.score
                }
            } else {
                // Results a provider matched through channels we don't
                // re-score (file contents, process tables) sit below the
                // weakest real text match.
                base = match?.score ?? 0.10
            }
            // Frecency contribution is capped below the smallest tier
            // gap (0.15): it reorders within a tier, never across one.
            let rawUsageBoost = hasUsageBoosts ? (usageBoosts[result.id] ?? 0) : 0
            let usage = min(rawUsageBoost, 3.2) * 0.04
            ranked.append(RankedResult(
                candidateIndex: index,
                sourceOrder: candidate.sourceOrder,
                favoriteRank: preference?.favoriteRank ?? .max,
                isComputed: computedScore != nil,
                isExactTitle: normalizedQueryText.map { result.normalizedSearchTitle == $0 } ?? false,
                matchedTokenCount: match?.matchedTokenCount ?? 0,
                exactTokenCount: match?.exactTokenCount ?? 0,
                candidateLength: match?.candidateLength ?? .max,
                homeLeadRank: query == nil ? (Self.homeLeadRanks[result.id] ?? .max) : .max,
                score: computedScore ?? base + usage + (preference?.favoriteRank == nil ? 0 : 0.01),
                usageBoost: rawUsageBoost
            ))
        }

        ranked.sort { lhs, rhs in
            // Home has no query score — favorites first by rank.
            if query == nil {
                if lhs.favoriteRank != rhs.favoriteRank {
                    return lhs.favoriteRank < rhs.favoriteRank
                }
                if lhs.usageBoost != rhs.usageBoost { return lhs.usageBoost > rhs.usageBoost }
                if lhs.homeLeadRank != rhs.homeLeadRank { return lhs.homeLeadRank < rhs.homeLeadRank }
            } else if lhs.score != rhs.score {
                return lhs.score > rhs.score
            }

            if lhs.isComputed, rhs.isComputed, lhs.sourceOrder != rhs.sourceOrder {
                return lhs.sourceOrder < rhs.sourceOrder
            }

            // Deterministic tie-breaks — a strict weak ordering, so the
            // sort is stable and repeatable.
            if lhs.isExactTitle != rhs.isExactTitle { return lhs.isExactTitle }
            if lhs.matchedTokenCount != rhs.matchedTokenCount { return lhs.matchedTokenCount > rhs.matchedTokenCount }
            if lhs.exactTokenCount != rhs.exactTokenCount { return lhs.exactTokenCount > rhs.exactTokenCount }
            if lhs.candidateLength != rhs.candidateLength { return lhs.candidateLength < rhs.candidateLength }
            let lhsResult = candidates[lhs.candidateIndex].result
            let rhsResult = candidates[rhs.candidateIndex].result
            let lhsNorm = lhsResult.normalizedSearchTitle
            let rhsNorm = rhsResult.normalizedSearchTitle
            if lhsNorm != rhsNorm {
                return lhsNorm < rhsNorm
            }
            let titleComparison = lhsResult.title.localizedCaseInsensitiveCompare(rhsResult.title)
            if titleComparison != .orderedSame {
                return titleComparison == .orderedAscending
            }
            if lhsResult.id != rhsResult.id {
                return lhsResult.id < rhsResult.id
            }
            return lhs.sourceOrder < rhs.sourceOrder
        }

        return ranked.map { candidates[$0.candidateIndex].result }
    }

    private func normalizedConfiguredAliases(for preferences: [String: CommandPreference]) -> [String: [String]] {
        guard preferences.isEmpty == false else { return [:] }
        return aliasCache.withLock { cache in
            if cache.sourcePreferences == preferences {
                return cache.normalizedAliases
            }
            var normalized: [String: [String]] = [:]
            for (commandID, preference) in preferences where preference.aliases.isEmpty == false {
                normalized[commandID] = preference.aliases.map(SearchScoring.normalize)
            }
            cache.sourcePreferences = preferences
            cache.normalizedAliases = normalized
            return normalized
        }
    }
}

private struct RankedResult {
    let candidateIndex: Int
    let sourceOrder: Int
    let favoriteRank: Int
    let isComputed: Bool
    let isExactTitle: Bool
    let matchedTokenCount: Int
    let exactTokenCount: Int
    let candidateLength: Int
    let homeLeadRank: Int
    let score: Double
    let usageBoost: Double
}
