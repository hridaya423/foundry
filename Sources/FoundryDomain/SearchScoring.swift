import Foundation

public enum SearchSensitivity: String, Codable, CaseIterable, Identifiable, Sendable {
    case high
    case medium
    case low

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .high: "High"
        case .medium: "Medium"
        case .low: "Low"
        }
    }

    public var subtitle: String {
        switch self {
        case .high: "Fewer, closer matches"
        case .medium: "Balanced results"
        case .low: "Broader fuzzy matching"
        }
    }
}

public enum SearchMatchKind: String, CaseIterable, Equatable, Sendable {
    case exact
    case phrasePrefix
    case tokenMatch
    case acronym
    case contains
    case fuzzy
}

public enum SearchMatchField: String, CaseIterable, Equatable, Sendable {
    case alias
    case title
    case subtitle
    case keyword
}

public enum SearchMatchTier: String, CaseIterable, Equatable, Sendable {
    case aliasExact
    case titleExact
    case aliasPrefix
    case titlePrefix
    case titleToken
    case titleAcronym
    case titleContains
    case titleFuzzy
    case subtitle
    case keyword
}

extension SearchMatchTier: Comparable {
    public static func < (lhs: SearchMatchTier, rhs: SearchMatchTier) -> Bool {
        guard let lhsIndex = allCases.firstIndex(of: lhs), let rhsIndex = allCases.firstIndex(of: rhs) else { return false }
        return lhsIndex < rhsIndex
    }

    /// Scalar rank weight: the single number that decides result order.
    /// Word-boundary and prefix matches dominate mid-word substrings, which
    /// dominate fuzzy/keyword hits. Adjacent tiers are at least 0.15 apart
    /// so bounded usage frecency (< 0.15) can reorder within a tier but can
    /// never vault a weaker match over a stronger one.
    public var score: Double {
        switch self {
        case .aliasExact: 1.90
        case .titleExact: 1.70
        case .aliasPrefix: 1.50
        case .titlePrefix: 1.30
        case .titleToken: 1.10
        case .titleAcronym: 0.95
        case .titleContains: 0.75
        case .subtitle: 0.60
        case .titleFuzzy: 0.42
        case .keyword: 0.25
        }
    }
}

extension SearchMatch {
    /// Scalar rank value: tier sets the band, fuzzy alignment quality
    /// (word-boundary bonuses) nudges within the band — always under the
    /// 0.15 minimum tier gap, so it can never cross a tier boundary.
    public var score: Double {
        let incidental = field == .subtitle && (kind == .fuzzy || kind == .contains)
        let base = incidental ? SearchMatchTier.keyword.score : tier.score
        return base + Double(min(fuzzyScore ?? 0, 200)) / 200 * 0.10
    }
}

public struct SearchMatch: Equatable, Sendable {
    public let kind: SearchMatchKind
    public let field: SearchMatchField
    public let tier: SearchMatchTier
    public let matchedTokenCount: Int
    public let exactTokenCount: Int
    public let candidateLength: Int
    public let editDistance: Int?
    public let fuzzyScore: Int?
}

public enum SearchScoring {
    private static let alphanumerics = CharacterSet.alphanumerics
    private static let searchLocale = Locale(identifier: "en_US_POSIX")

    public struct PreparedQuery: Sendable {
        public let normalized: String
        let tokens: [String]
        public var tokenCount: Int { tokens.count }
        let tokenCharacters: [[Character]]
        fileprivate let joined: String
        private let allowsTwoEdits: Bool
        /// A character mask for each token rules out impossible matches before alignment.
        public let tokenMasks: [UInt64]

        public init(query: String) {
            self.init(normalized: SearchScoring.normalize(query))
        }

        public init(normalized: String) {
            self.normalized = normalized
            tokens = normalized.split(separator: " ").map(String.init)
            tokenCharacters = tokens.map(Array.init)
            tokenMasks = tokens.map(SearchScoring.characterMask)
            joined = tokens.count > 1 ? tokens.joined() : normalized
            allowsTwoEdits = joined.count >= 6
        }

        fileprivate func editLimit(for sensitivity: SearchSensitivity) -> Int {
            sensitivity == .low || allowsTwoEdits ? 2 : 1
        }
    }

    public static func match(query: String, title: String, aliases: [String] = [], allowFuzzy: Bool = true) -> SearchMatch? {
        let normalizedQuery = PreparedQuery(query: query)
        guard normalizedQuery.normalized.isEmpty == false else { return nil }
        return matchNormalized(
            query: normalizedQuery,
            title: title,
            subtitle: nil,
            keywords: [],
            aliases: aliases,
            sensitivity: allowFuzzy ? .medium : .high,
            allowFuzzy: allowFuzzy
        )
    }

    public static func match(
        query: String,
        title: String,
        subtitle: String?,
        keywords: [String],
        aliases: [String],
        sensitivity: SearchSensitivity = .medium
    ) -> SearchMatch? {
        match(query: PreparedQuery(query: query), title: title, subtitle: subtitle,
            keywords: keywords, aliases: aliases, sensitivity: sensitivity)
    }

    /// Prepared-query variant — providers scoring a catalog should build the
    /// `PreparedQuery` once per search instead of re-normalizing the query
    /// against every candidate.
    public static func match(
        query: PreparedQuery,
        title: String,
        subtitle: String?,
        keywords: [String],
        aliases: [String],
        sensitivity: SearchSensitivity = .medium
    ) -> SearchMatch? {
        guard query.normalized.isEmpty == false else { return nil }
        return matchNormalized(
            query: query,
            title: title,
            subtitle: subtitle,
            keywords: keywords,
            aliases: aliases,
            sensitivity: sensitivity
        )
    }

    public static func matchPrepared(
        query: PreparedQuery,
        normalizedTitle: String,
        normalizedSubtitle: String?,
        normalizedKeywords: [String],
        normalizedAliases: [String],
        sensitivity: SearchSensitivity = .medium
    ) -> SearchMatch? {
        guard query.normalized.isEmpty == false else { return nil }
        return matchNormalized(
            query: query,
            title: normalizedTitle,
            subtitle: normalizedSubtitle,
            keywords: normalizedKeywords,
            aliases: normalizedAliases,
            sensitivity: sensitivity,
            valuesAreNormalized: true
        )
    }

    public static func normalize(_ value: String) -> String {
        let utf8 = value.utf8
        // Preserve Foundation's folding behavior for embedded NULs and non-ASCII text.
        if utf8.allSatisfy({ $0 >= 1 && $0 <= 127 }) {
            return String(unsafeUninitializedCapacity: utf8.count) { buffer in
                var count = 0
                var needsSeparator = false
                for byte in utf8 {
                    let lower: UInt8
                    if byte >= 65 && byte <= 90 {
                        lower = byte &+ 32
                    } else if (byte >= 97 && byte <= 122) || (byte >= 48 && byte <= 57) {
                        lower = byte
                    } else {
                        if count > 0 { needsSeparator = true }
                        continue
                    }
                    if needsSeparator {
                        buffer[count] = 32
                        count &+= 1
                    }
                    buffer[count] = lower
                    count &+= 1
                    needsSeparator = false
                }
                return count
            }
        }
        let lowercased = value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: searchLocale)
            .lowercased(with: searchLocale)
        var normalized = String()
        normalized.reserveCapacity(lowercased.utf8.count)
        var needsSeparator = false
        for scalar in lowercased.unicodeScalars {
            guard alphanumerics.contains(scalar) else {
                if normalized.isEmpty == false { needsSeparator = true }
                continue
            }
            if needsSeparator { normalized.append(" ") }
            normalized.unicodeScalars.append(scalar)
            needsSeparator = false
        }
        return normalized
    }

    public static func payload(in query: String, prefixes: [String]) -> String? {
        payload(in: query, normalizedQuery: normalize(query), normalizedPrefixes: prefixes.map(normalize))
    }

    public static func payload(in query: String, preparedQuery: PreparedQuery, normalizedPrefixes: [String]) -> String? {
        payload(in: query, normalizedQuery: preparedQuery.normalized, normalizedPrefixes: normalizedPrefixes)
    }

    public static func payload(in query: String, normalizedQuery: String, normalizedPrefixes: [String]) -> String? {
        for normalizedPrefix in normalizedPrefixes {
            if normalizedQuery == normalizedPrefix { return "" }
            guard normalizedQuery.hasPrefix(normalizedPrefix),
                  let afterIndex = normalizedQuery.index(normalizedQuery.startIndex, offsetBy: normalizedPrefix.count, limitedBy: normalizedQuery.endIndex),
                  afterIndex < normalizedQuery.endIndex,
                  normalizedQuery[afterIndex] == " " else { continue }
            if query.utf8.allSatisfy({ $0 >= 1 && $0 <= 127 }) {
                var emitted = 0
                var needsSeparator = false
                var payloadStart = query.endIndex
                let utf8 = query.utf8
                var index = utf8.startIndex
                while index < utf8.endIndex {
                    let byte = utf8[index]
                    let isAlnum = (byte >= 97 && byte <= 122) || (byte >= 65 && byte <= 90) || (byte >= 48 && byte <= 57)
                    if isAlnum == false {
                        if emitted > 0 { needsSeparator = true }
                        index = utf8.index(after: index)
                        continue
                    }
                    if emitted == normalizedPrefix.count { payloadStart = index; break }
                    if needsSeparator { emitted += 1; needsSeparator = false }
                    emitted += 1
                    index = utf8.index(after: index)
                }
                return String(query[payloadStart...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let foldedQuery = query.folding(options: [.diacriticInsensitive], locale: searchLocale)
            var emitted = 0
            var needsSeparator = false
            var payloadStart = foldedQuery.endIndex
            let scalars = foldedQuery.unicodeScalars
            for index in scalars.indices {
                guard alphanumerics.contains(scalars[index]) else {
                    if emitted > 0 { needsSeparator = true }
                    continue
                }
                if emitted == normalizedPrefix.count { payloadStart = index; break }
                if needsSeparator { emitted += 1; needsSeparator = false }
                emitted += 1
            }
            return String(foldedQuery[payloadStart...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    private static func matchNormalized(
        query: PreparedQuery,
        title: String,
        subtitle: String?,
        keywords: [String],
        aliases: [String],
        sensitivity: SearchSensitivity,
        allowFuzzy: Bool = true,
        valuesAreNormalized: Bool = false
    ) -> SearchMatch? {
        let queryTokens = query.tokens
        guard queryTokens.isEmpty == false else { return nil }
        var bestAlias: SearchMatch?
        for rawAlias in aliases {
            let candidateAlias = valuesAreNormalized ? rawAlias : normalize(rawAlias)
            guard let match = aliasMatch(query: query.normalized, queryTokenCount: queryTokens.count, alias: candidateAlias) else { continue }
            if let existing = bestAlias {
                if isBetter(match, than: existing) { bestAlias = match }
            } else {
                bestAlias = match
            }
        }
        if let alias = bestAlias {
            if alias.tier == .aliasExact { return alias }
            let name = valuesAreNormalized ? title : normalize(title)
            if !name.hasPrefix(query.normalized) { return alias }
            let moreComplete = alias.matchedTokenCount < queryTokens.count
                || (alias.exactTokenCount < queryTokens.count && hasWordPrefix(name, query.normalized))
            if name != query.normalized, !moreComplete { return alias }
        }
        if let match = textMatch(query: query, candidate: title, field: .title, sensitivity: sensitivity,
            allowFuzzy: allowFuzzy, isNormalized: valuesAreNormalized) {
            return match
        }
        if let subtitle, let match = textMatch(query: query, candidate: subtitle, field: .subtitle, sensitivity: sensitivity,
            allowFuzzy: allowFuzzy, isNormalized: valuesAreNormalized) {
            return match
        }
        var bestKeyword: SearchMatch?
        for keyword in keywords {
            guard let match = textMatch(query: query, candidate: keyword, field: .keyword, sensitivity: sensitivity,
                allowFuzzy: allowFuzzy, isNormalized: valuesAreNormalized) else { continue }
            if let existing = bestKeyword {
                if isBetter(match, than: existing) { bestKeyword = match }
            } else {
                bestKeyword = match
            }
        }
        return bestKeyword
    }

    private static func aliasMatch(query: String, queryTokenCount: Int, alias: String) -> SearchMatch? {
        guard alias.isEmpty == false else { return nil }
        if alias == query {
            return SearchMatch(
                kind: .exact,
                field: .alias,
                tier: .aliasExact,
                matchedTokenCount: queryTokenCount,
                exactTokenCount: queryTokenCount,
                candidateLength: alias.count,
                editDistance: 0,
                fuzzyScore: nil
            )
        }

        guard query.count >= 3 else { return nil }
        let prefix = alias.hasPrefix(query)
        guard prefix || hasWordPrefix(query, alias) else { return nil }
        let covered = prefix ? queryTokenCount : alias.split(separator: " ").count
        return SearchMatch(
            kind: .phrasePrefix,
            field: .alias,
            tier: .aliasPrefix,
            matchedTokenCount: covered,
            exactTokenCount: covered - (prefix && !hasWordPrefix(alias, query) ? 1 : 0),
            candidateLength: alias.count,
            editDistance: nil,
            fuzzyScore: nil
        )
    }

    private static func hasWordPrefix(_ text: String, _ prefix: String) -> Bool {
        let textUTF8 = text.utf8
        let prefixUTF8 = prefix.utf8
        guard textUTF8.count > prefixUTF8.count, text.hasPrefix(prefix) else { return false }
        let afterIndex = textUTF8.index(textUTF8.startIndex, offsetBy: prefixUTF8.count)
        return textUTF8[afterIndex] == 32 // ' '
    }

    private static func textMatch(query: PreparedQuery, candidate: String, field: SearchMatchField, sensitivity: SearchSensitivity, allowFuzzy: Bool,
        isNormalized: Bool = false) -> SearchMatch? {
        let normalizedCandidate = isNormalized ? candidate : normalize(candidate)
        guard normalizedCandidate.isEmpty == false else { return nil }
        // Field-level coverability: no query token may be further than
        // `editLimit` characters outside this field's character multiset.
        // Sound for every match kind — non-fuzzy kinds need zero misses.
        guard probableMatch(query: query, searchableMask: characterMask(normalizedCandidate), sensitivity: sensitivity) else { return nil }
        let queryString = query.normalized
        let queryTokens = query.tokens
        guard queryTokens.isEmpty == false else { return nil }

        let details: MatchDetails
        if normalizedCandidate == queryString {
            details = MatchDetails(kind: .exact, matchedTokenCount: queryTokens.count, exactTokenCount: queryTokens.count, editDistance: 0, fuzzyScore: nil)
        } else if normalizedCandidate.hasPrefix(queryString) {
            let complete = hasWordPrefix(normalizedCandidate, queryString)
            details = MatchDetails(kind: .phrasePrefix, matchedTokenCount: queryTokens.count,
                exactTokenCount: queryTokens.count - (complete ? 0 : 1), editDistance: nil, fuzzyScore: nil)
        } else {
            let candidateTokens = normalizedCandidate.split(separator: " ")
            guard candidateTokens.isEmpty == false else { return nil }
            if field == .title, queryTokens.count > 1, candidateTokens.count == 1, query.joined == normalizedCandidate {
                details = MatchDetails(kind: .tokenMatch, matchedTokenCount: queryTokens.count, exactTokenCount: 0, editDistance: nil, fuzzyScore: nil)
            } else if let tokenDetails = tokenMatchDetails(queryTokens: queryTokens, candidateTokens: candidateTokens, allowInitials: field == .title) {
                details = tokenDetails
            } else {
                guard queryString.count >= 2 else { return nil }
                if queryTokens.count == 1, initialsMatch(queryString, candidateTokens, allowLastWord: field == .title) {
                    details = MatchDetails(kind: .acronym, matchedTokenCount: queryTokens.count, exactTokenCount: 0, editDistance: nil, fuzzyScore: nil)
                } else if normalizedCandidate.contains(queryString) {
                    details = MatchDetails(kind: .contains, matchedTokenCount: queryTokens.count, exactTokenCount: 0, editDistance: nil, fuzzyScore: nil)
                } else {
                    guard allowFuzzy,
                          let fuzzy = fuzzyDetails(query: query,
                              candidateTokens: candidateTokens, sensitivity: sensitivity, allowsSubsequence: field == .title) else {
                        return nil
                    }
                    details = fuzzy
                }
            }
        }

        return SearchMatch(
            kind: details.kind,
            field: field,
            tier: tier(for: field, kind: details.kind),
            matchedTokenCount: details.matchedTokenCount,
            exactTokenCount: details.exactTokenCount,
            candidateLength: normalizedCandidate.count,
            editDistance: details.editDistance,
            fuzzyScore: details.fuzzyScore
        )
    }

    private static func tier(for field: SearchMatchField, kind: SearchMatchKind) -> SearchMatchTier {
        switch field {
        case .title:
            switch kind {
            case .exact: .titleExact
            case .phrasePrefix: .titlePrefix
            case .tokenMatch: .titleToken
            case .acronym: .titleAcronym
            case .contains: .titleContains
            case .fuzzy: .titleFuzzy
            }
        case .subtitle: .subtitle
        case .keyword: .keyword
        case .alias: kind == .exact ? .aliasExact : .aliasPrefix
        }
    }

    private static func fuzzyDetails(query: PreparedQuery, candidateTokens: [Substring],
        sensitivity: SearchSensitivity, allowsSubsequence: Bool) -> MatchDetails? {
        let queryTokens = query.tokens
        let minimumQueryLength: Int
        let densityThreshold: Double
        switch sensitivity {
        case .high:
            minimumQueryLength = 4
            densityThreshold = 0.62
        case .medium:
            minimumQueryLength = 2
            densityThreshold = 0.25
        case .low:
            minimumQueryLength = 2
            densityThreshold = 0.15
        }
        let queryCharacters = query.tokenCharacters
        guard candidateTokens.count >= queryTokens.count else { return nil }
        guard queryTokens.count > 1 || queryCharacters[0].count >= minimumQueryLength else { return nil }
        let minimumEditLength = 5
        guard allowsSubsequence || queryCharacters.allSatisfy({ $0.count >= minimumEditLength }) else { return nil }
        let candidateMasks = candidateTokens.map(characterMask)
        var candidateCharactersCache: [[Character]?] = Array(repeating: nil, count: candidateTokens.count)
        func candidateCharacters(at index: Int) -> [Character] {
            if let cached = candidateCharactersCache[index] { return cached }
            let chars = Array(candidateTokens[index])
            candidateCharactersCache[index] = chars
            return chars
        }
        var score = 0
        var editDistance = 0
        var exactTokenCount = 0
        var candidateIndex = 0
        let editLimit = query.editLimit(for: sensitivity)
        for (tokenIndex, token) in queryTokens.enumerated() {
            var bestMatch: (index: Int, alignment: FuzzyAlignment, distance: Int?)?
            let qChars = queryCharacters[tokenIndex]
            let length = qChars.count
            let tokenEditLimit = length < minimumEditLength ? 0 : sensitivity == .low || length >= 8 ? editLimit : 1
            let tokenMask = query.tokenMasks[tokenIndex]
            for index in candidateTokens.indices where index >= candidateIndex {
                let missingMask = tokenMask & ~candidateMasks[index]
                if missingMask.nonzeroBitCount > tokenEditLimit { continue }
                let alignment: FuzzyAlignment?
                let distance: Int?
                let candidateToken = candidateTokens[index]
                let cChars = candidateCharacters(at: index)
                if allowsSubsequence,
                   missingMask == 0,
                   qChars.first == cChars.first || token.count >= 4 && candidateToken.contains(token),
                   let fuzzyAlignment = fuzzyAlignment(pattern: qChars, candidate: cChars) {
                    alignment = fuzzyAlignment
                    distance = nil
                } else {
                    guard tokenEditLimit > 0 else { continue }
                    let swapped = allowsSubsequence && candidateTokens.count == 1 && isAdjacentSwap(qChars, cChars)
                    let editDistance = swapped ? 1 : editDistanceWithin(qChars, cChars, limit: tokenEditLimit)
                    alignment = editDistance <= tokenEditLimit
                        ? FuzzyAlignment(score: max(1, 64 - editDistance * 20 - abs(length - cChars.count) * 2))
                        : nil
                    distance = editDistance <= tokenEditLimit ? editDistance : nil
                }
                guard let alignment else { continue }
                if bestMatch == nil || alignment.score > bestMatch!.alignment.score {
                    bestMatch = (index, alignment, distance)
                }
            }
            guard let bestMatch else { return nil }
            candidateIndex = bestMatch.index + 1
            let alignment = bestMatch.alignment
            score += alignment.score + (bestMatch.index == 0 ? 1 : 0)
            let matchedChars = candidateCharacters(at: bestMatch.index)
            let tokenDistance = bestMatch.distance ?? editDistanceBetween(qChars, matchedChars)
            editDistance += tokenDistance
            if candidateTokens[bestMatch.index].elementsEqual(token) { exactTokenCount += 1 }

            let density = Double(length) / Double(max(matchedChars.count, 1))
            guard density >= densityThreshold else { return nil }
        }

        return MatchDetails(
            kind: .fuzzy,
            matchedTokenCount: queryTokens.count,
            exactTokenCount: exactTokenCount,
            editDistance: editDistance,
            fuzzyScore: score / queryTokens.count
        )
    }

    private static func fuzzyAlignment(pattern patternCharacters: [Character], candidate candidateCharacters: [Character]) -> FuzzyAlignment? {
        let candidateCount = candidateCharacters.count
        guard patternCharacters.isEmpty == false, patternCharacters.count <= candidateCount else { return nil }

        let impossible = Int.min / 4
        var previous = Array(repeating: impossible, count: candidateCount)
        var current = Array(repeating: impossible, count: candidateCount)

        for (patternIndex, patternCharacter) in patternCharacters.enumerated() {
            for index in 0..<candidateCount { current[index] = impossible }
            var bestGapPrefix = impossible

            for candidateIndex in 0..<candidateCount {
                guard patternCharacter == candidateCharacters[candidateIndex] else {
                    if patternIndex > 0, candidateIndex >= 2, previous[candidateIndex - 2] > impossible {
                        bestGapPrefix = max(bestGapPrefix, previous[candidateIndex - 2] + candidateIndex - 2)
                    }
                    continue
                }

                let boundary = boundaryBonus(at: candidateIndex, in: candidateCharacters)
                let matchScore = 16 + boundary
                if patternIndex == 0 {
                    current[candidateIndex] = matchScore + (candidateIndex == 0 || boundary > 0 ? boundary : 0)
                } else {
                    if candidateIndex >= 1, previous[candidateIndex - 1] > impossible {
                        current[candidateIndex] = max(current[candidateIndex], previous[candidateIndex - 1] + matchScore + 4)
                    }
                    if candidateIndex >= 2, previous[candidateIndex - 2] > impossible {
                        bestGapPrefix = max(bestGapPrefix, previous[candidateIndex - 2] + candidateIndex - 2)
                    }
                    if bestGapPrefix > impossible {
                        current[candidateIndex] = max(current[candidateIndex], bestGapPrefix - candidateIndex - 1 + matchScore)
                    }
                }
            }

            swap(&previous, &current)
        }

        guard let score = previous.max(), score > impossible else { return nil }
        return FuzzyAlignment(score: score)
    }

    /// Necessary condition for ANY match kind: every query token's characters
    /// must be coverable by the candidate blob within `editLimit` misses —
    /// the mask difference lower-bounds edit distance. Providers iterating a
    /// catalog can precompute one mask per item (title + subtitle + keywords)
    /// and skip `match`/`matchPrepared` entirely for impossible candidates.
    /// Bitmask pre-filter, then the full match, over precomputed normalised
    /// fields plus the user's raw custom aliases.
    public static func matches(
        _ query: PreparedQuery,
        searchableMask: UInt64,
        normalizedTitle: String,
        normalizedSubtitle: String?,
        normalizedKeywords: [String] = [],
        normalizedAliases: [String],
        customAliases: [String],
        sensitivity: SearchSensitivity
    ) -> Bool {
        if customAliases.isEmpty {
            guard probableMatch(query: query, searchableMask: searchableMask, sensitivity: sensitivity)
                || startsWithAlias(query, normalizedAliases) else { return false }
            return matchPrepared(query: query, normalizedTitle: normalizedTitle, normalizedSubtitle: normalizedSubtitle,
                normalizedKeywords: normalizedKeywords, normalizedAliases: normalizedAliases,
                sensitivity: sensitivity) != nil
        }
        let normalizedCustom = customAliases.map(normalize)
        return matches(
            query,
            searchableMask: searchableMask,
            normalizedTitle: normalizedTitle,
            normalizedSubtitle: normalizedSubtitle,
            normalizedKeywords: normalizedKeywords,
            normalizedAliases: normalizedAliases,
            normalizedCustomAliases: normalizedCustom,
            sensitivity: sensitivity
        )
    }

    public static func matches(
        _ query: PreparedQuery,
        searchableMask: UInt64,
        normalizedTitle: String,
        normalizedSubtitle: String?,
        normalizedKeywords: [String] = [],
        normalizedAliases: [String],
        normalizedCustomAliases: [String],
        customAliasesMask: UInt64? = nil,
        sensitivity: SearchSensitivity
    ) -> Bool {
        let mask: UInt64
        if normalizedCustomAliases.isEmpty {
            mask = searchableMask
        } else if let customAliasesMask {
            mask = searchableMask | customAliasesMask
        } else {
            mask = normalizedCustomAliases.reduce(searchableMask) { $0 | characterMask($1) }
        }
        let aliases = normalizedCustomAliases.isEmpty ? normalizedAliases : normalizedAliases + normalizedCustomAliases
        guard probableMatch(query: query, searchableMask: mask, sensitivity: sensitivity)
            || startsWithAlias(query, aliases) else { return false }
        return matchPrepared(query: query, normalizedTitle: normalizedTitle, normalizedSubtitle: normalizedSubtitle,
            normalizedKeywords: normalizedKeywords, normalizedAliases: aliases,
            sensitivity: sensitivity) != nil
    }

    /// An alias followed by input ("epoch 1700000000") matches even though the input's characters are not in the candidate.
    private static func startsWithAlias(_ query: PreparedQuery, _ aliases: [String]) -> Bool {
        query.tokenMasks.count > 1 && aliases.contains { $0.isEmpty == false && query.normalized.hasPrefix($0 + " ") }
    }

    public static func probableMatch(query: PreparedQuery, searchableMask: UInt64, sensitivity: SearchSensitivity = .medium) -> Bool {
        let limit = query.editLimit(for: sensitivity)
        return query.tokenMasks.allSatisfy { ($0 & ~searchableMask).nonzeroBitCount <= limit }
    }

    /// 64-bit character multiset bound: a-z → bits 0-25, 0-9 → 26-35, any
    /// other scalar → bit 63. `a & ~b` popcount is a lower bound on how many
    /// `a` characters cannot be covered by `b`, which bounds edit distance.
    public static func characterMask(_ value: String) -> UInt64 {
        characterMaskUTF8(value.utf8)
    }

    private static func characterMask(_ value: Substring) -> UInt64 {
        characterMaskUTF8(value.utf8)
    }

    private static func characterMaskUTF8<C: Collection>(_ utf8: C) -> UInt64 where C.Element == UInt8 {
        var mask: UInt64 = 0
        for byte in utf8 {
            if byte >= 97 && byte <= 122 {
                mask |= 1 &<< UInt64(byte &- 97)
            } else if byte >= 48 && byte <= 57 {
                mask |= 1 &<< UInt64(byte &- 48 &+ 26)
            } else {
                mask |= 1 &<< 63
            }
        }
        return mask
    }

    private static func characterMask(_ characters: [Character]) -> UInt64 {
        var mask: UInt64 = 0
        for character in characters {
            if let ascii = character.asciiValue {
                if ascii >= 97 && ascii <= 122 {
                    mask |= 1 &<< UInt64(ascii &- 97)
                } else if ascii >= 48 && ascii <= 57 {
                    mask |= 1 &<< UInt64(ascii &- 48 &+ 26)
                } else {
                    mask |= 1 &<< 63
                }
            } else {
                for scalar in character.unicodeScalars {
                    switch scalar {
                    case "a"..."z": mask |= 1 &<< (scalar.value - 97)
                    case "0"..."9": mask |= 1 &<< (scalar.value - 48 + 26)
                    default: mask |= 1 &<< 63
                    }
                }
            }
        }
        return mask
    }

    private static func boundaryBonus(at index: Int, in candidate: [Character]) -> Int {
        guard index == 0 else {
            let previous = candidate[index - 1]
            return previous.isLetter || previous.isNumber ? 0 : 8
        }
        return 8
    }

    private static func initialsMatch(_ query: String, _ words: [Substring], allowLastWord: Bool) -> Bool {
        guard words.count > 1 else { return false }
        let initials = words.compactMap(\.first)
        if initials.starts(with: query) { return true }
        guard allowLastWord, words.count >= 3, let last = words.last, query.hasSuffix(last) else { return false }
        return query.dropLast(last.count).elementsEqual(initials.dropLast())
    }

    private static func isAdjacentSwap(_ lhs: [Character], _ rhs: [Character]) -> Bool {
        guard lhs.count == rhs.count, let i = lhs.indices.first(where: { lhs[$0] != rhs[$0] }),
              i + 1 < lhs.count, lhs[i] == rhs[i + 1], lhs[i + 1] == rhs[i] else { return false }
        return lhs[(i + 2)...] == rhs[(i + 2)...]
    }

    private static func tokenMatchDetails(queryTokens: [String], candidateTokens: [Substring], allowInitials: Bool) -> MatchDetails? {
        guard queryTokens.count <= candidateTokens.count else { return nil }

        var candidateIndex = 0
        var matchedExact = 0
        var usedInitials = false

        for queryToken in queryTokens {
            if let index = candidateTokens[candidateIndex...].firstIndex(where: { $0 == queryToken || $0.hasPrefix(queryToken) }) {
                if candidateTokens[index] == queryToken { matchedExact += 1 }
                candidateIndex = index + 1
                continue
            }

            guard candidateIndex + 1 < candidateTokens.count else { return nil }
            if allowInitials, queryTokens.count > 1, queryToken.count >= 2,
               candidateTokens[candidateIndex...].lazy.compactMap(\.first).starts(with: queryToken) {
                candidateIndex += queryToken.count
                usedInitials = true
                continue
            }
            var compacted = ""
            guard let start = candidateTokens[candidateIndex...].firstIndex(where: { queryToken.hasPrefix($0) }) else { return nil }
            var endIndex = start
            var matchEnd: Int?
            while endIndex < candidateTokens.count {
                compacted += candidateTokens[endIndex]
                if compacted == queryToken {
                    matchEnd = endIndex
                    break
                }
                if compacted.count >= queryToken.count { break }
                endIndex += 1
            }
            guard let matchEnd else { return nil }
            candidateIndex = matchEnd + 1
        }

        return MatchDetails(kind: usedInitials ? .acronym : .tokenMatch, matchedTokenCount: queryTokens.count,
            exactTokenCount: matchedExact, editDistance: nil, fuzzyScore: nil)
    }

    public static func isBetter(_ lhs: SearchMatch, than rhs: SearchMatch) -> Bool {
        if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
        if lhs.kind != rhs.kind {
            return SearchMatchKind.allCases.firstIndex(of: lhs.kind)! < SearchMatchKind.allCases.firstIndex(of: rhs.kind)!
        }
        if lhs.fuzzyScore != rhs.fuzzyScore {
            switch (lhs.fuzzyScore, rhs.fuzzyScore) {
            case let (lhsScore?, rhsScore?): return lhsScore > rhsScore
            case (_?, nil): return true
            case (nil, _?): return false
            default: break
            }
        }
        if lhs.matchedTokenCount != rhs.matchedTokenCount { return lhs.matchedTokenCount > rhs.matchedTokenCount }
        if lhs.exactTokenCount != rhs.exactTokenCount { return lhs.exactTokenCount > rhs.exactTokenCount }
        if let lhsDistance = lhs.editDistance, let rhsDistance = rhs.editDistance, lhsDistance != rhsDistance {
            return lhsDistance < rhsDistance
        }
        if lhs.editDistance != nil, rhs.editDistance == nil { return false }
        if lhs.candidateLength != rhs.candidateLength { return lhs.candidateLength < rhs.candidateLength }
        return SearchMatchKind.allCases.firstIndex(of: lhs.kind)! < SearchMatchKind.allCases.firstIndex(of: rhs.kind)!
    }

    private static func editDistanceBetween(_ lhsCharacters: [Character], _ rhsCharacters: [Character]) -> Int {
        let rhsCount = rhsCharacters.count
        guard lhsCharacters.isEmpty == false else { return rhsCount }
        guard rhsCount > 0 else { return lhsCharacters.count }

        var previous = Array(0...rhsCount)
        var current = Array(repeating: 0, count: rhsCount + 1)
        for (lhsIndex, lhsCharacter) in lhsCharacters.enumerated() {
            current[0] = lhsIndex + 1
            for rhsIndex in 0..<rhsCount {
                let insertion = current[rhsIndex] + 1
                let deletion = previous[rhsIndex + 1] + 1
                let substitution = previous[rhsIndex] + (lhsCharacter == rhsCharacters[rhsIndex] ? 0 : 1)
                current[rhsIndex + 1] = min(insertion, deletion, substitution)
            }
            swap(&previous, &current)
        }
        return previous[rhsCount]
    }

    private static func editDistanceWithin(_ lhs: [Character], _ rhs: [Character], limit: Int) -> Int {
        let rhsCount = rhs.count
        guard abs(lhs.count - rhsCount) <= limit else { return limit + 1 }
        var previous = Array(0...rhsCount)
        var current = Array(repeating: 0, count: rhsCount + 1)
        for (lhsIndex, lhsCharacter) in lhs.enumerated() {
            current[0] = lhsIndex + 1
            var rowMinimum = current[0]
            for rhsIndex in 0..<rhsCount {
                let insertion = current[rhsIndex] + 1
                let deletion = previous[rhsIndex + 1] + 1
                let substitution = previous[rhsIndex] + (lhsCharacter == rhs[rhsIndex] ? 0 : 1)
                let value = min(insertion, deletion, substitution)
                current[rhsIndex + 1] = value
                rowMinimum = min(rowMinimum, value)
            }
            if rowMinimum > limit { return limit + 1 }
            swap(&previous, &current)
        }
        return previous[rhsCount]
    }

    private struct MatchDetails {
        let kind: SearchMatchKind
        let matchedTokenCount: Int
        let exactTokenCount: Int
        let editDistance: Int?
        let fuzzyScore: Int?
    }

    private struct FuzzyAlignment {
        let score: Int
    }
}
