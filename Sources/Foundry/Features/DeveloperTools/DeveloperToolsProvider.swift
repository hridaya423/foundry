import Foundation
import FoundryDomain

final class DeveloperToolsProvider: CommandProvider {
    let id = "foundry.developer-tools"

    private static let uuidPrefixes = ["uuid", "guid"]
    private static let base64EncodePrefixes = ["base64 encode", "b64 encode", "encode base64"]
    private static let base64DecodePrefixes = ["base64 decode", "b64 decode", "decode base64"]
    private static let base64Prefixes = ["base64", "b64"]
    private static let jsonPrefixes = ["json", "format json", "pretty json"]
    private static let casePrefixes = ["case", "change case", "convert case"]
    private static let timestampPrefixes = ["unix", "timestamp"]
    private static let bitwisePrefixes = ["bit", "bits", "bitwise"]
    private static let basePrefixes = ["base", "radix", "convert base", "base convert"]
    private static let urlEncodePrefixes = ["url encode", "urlencode", "encode url"]
    private static let urlDecodePrefixes = ["url decode", "urldecode", "decode url"]
    private static let wordCountPrefixes = ["word count", "count words", "wc"]
    private static let loremPrefixes = ["lorem", "ipsum"]
    private static let randomPrefixes = ["random", "faker"]
    private static let hashAlgorithmsWithPrefixes: [(algorithm: DeveloperToolsEngine.HashAlgorithm, prefixes: [String])] =
        DeveloperToolsEngine.hashAlgorithms.map { ($0, [$0.prefix]) }

    func search(_ request: CommandSearchRequest) async -> [CommandResult] {
        let trimmed = request.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else { return [] }

        let prepared = SearchScoring.PreparedQuery(query: trimmed)
        var results = staticCommandResults(query: prepared, customAliases: request.customAliases, sensitivity: request.sensitivity)
        results.append(contentsOf: uuidResults(query: trimmed, prepared: prepared))
        results.append(contentsOf: base64Results(query: trimmed, prepared: prepared))
        results.append(contentsOf: jsonResults(query: trimmed, prepared: prepared))
        results.append(contentsOf: caseResults(query: trimmed, prepared: prepared))
        results.append(contentsOf: unixTimestampResults(query: trimmed, prepared: prepared))
        results.append(contentsOf: bitwiseResults(query: trimmed, prepared: prepared))
        results.append(contentsOf: baseConversionResults(query: trimmed, prepared: prepared))
        results.append(contentsOf: hashResults(query: trimmed, prepared: prepared))
        results.append(contentsOf: urlCodingResults(query: trimmed, prepared: prepared))
        results.append(contentsOf: colorResults(query: trimmed))
        results.append(contentsOf: wordCountResults(query: trimmed, prepared: prepared))
        results.append(contentsOf: loremResults(query: trimmed, prepared: prepared, sensitivity: request.sensitivity))
        results.append(contentsOf: randomDataResults(query: trimmed, prepared: prepared, sensitivity: request.sensitivity))

        return results
    }

    func defaultResults() async -> [CommandResult] {
        [
            makeResult(
                id: "dev.uuid.default",
                title: "Generate UUID",
                subtitle: "Copy a new UUID",
                icon: "number",
                fallback: "ID",
                route: nil,
                primary: CopyToClipboardAction(UUID().uuidString),
                isValue: false
            ),
            makeResult(
                id: "dev.lorem.default",
                title: "Generate Lorem Ipsum",
                subtitle: "Copy 24 placeholder words",
                icon: "text.alignleft",
                fallback: "LO",
                route: nil,
                primary: CopyToClipboardAction(DeveloperToolsEngine.lorem(words: 24)),
                isValue: false
            ),
            makeResult(
                id: "dev.random-email.default",
                title: "Generate Random Email",
                subtitle: "Copy a disposable-looking email address",
                icon: "at",
                fallback: "RD",
                route: nil,
                primary: CopyToClipboardAction(DeveloperToolsEngine.randomEmail()),
                isValue: false
            )
        ]
    }

    private func staticCommandResults(query: SearchScoring.PreparedQuery, customAliases: [String: [String]],
                                      sensitivity: SearchSensitivity) -> [CommandResult] {
        var results: [CommandResult] = []
        for command in Self.staticCommands {
            let aliases = customAliases[command.id] ?? []
            guard SearchScoring.matches(
                query,
                searchableMask: command.searchableMask,
                normalizedTitle: command.normalizedTitle,
                normalizedSubtitle: command.normalizedSubtitle,
                normalizedKeywords: [],
                normalizedAliases: command.normalizedAliases,
                customAliases: aliases,
                sensitivity: sensitivity
            ) else { continue }
            let combinedAliases = aliases.isEmpty ? command.aliases : command.aliases + aliases
            let combinedNormalizedAliases = aliases.isEmpty
                ? command.normalizedAliases
                : command.normalizedAliases + aliases.map(SearchScoring.normalize)
            results.append(CommandResult(
                id: command.id,
                title: command.title,
                subtitle: command.subtitle,
                icon: CommandIcon(fallback: command.fallback, systemName: command.icon),
                searchAliases: combinedAliases,
                searchKeywords: [],
                normalizedSearchTitle: command.normalizedTitle,
                normalizedSearchSubtitle: command.normalizedSubtitle,
                normalizedSearchAliases: combinedNormalizedAliases,
                normalizedSearchKeywords: [],
                route: .developerTool,
                payload: .command,
                primaryAction: CommandAction(id: command.id + ".primary", title: "Copy", behavior: command.makeAction()),
                secondaryActions: []
            ))
        }
        return results
    }

    private func uuidResults(query: String, prepared: SearchScoring.PreparedQuery) -> [CommandResult] {
        guard let payload = SearchScoring.payload(in: query, preparedQuery: prepared, normalizedPrefixes: Self.uuidPrefixes) else { return [] }
        let count = min(max(Int(payload.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 1, 1), 20)
        let values = (0..<count).map { _ in UUID().uuidString }
        return values.enumerated().map { index, value in
            makeResult(
                id: "dev.uuid.\(index).\(value)",
                title: value,
                subtitle: count == 1 ? "UUID" : "UUID \(index + 1) of \(count)",
                icon: "number",
                fallback: "ID",
                primary: CopyToClipboardAction(value)
            )
        }
    }

    private func base64Results(query: String, prepared: SearchScoring.PreparedQuery) -> [CommandResult] {
        if let payload = SearchScoring.payload(in: query, preparedQuery: prepared, normalizedPrefixes: Self.base64EncodePrefixes),
           payload.isEmpty == false,
           let encoded = DeveloperToolsEngine.base64Encode(payload) {
            return [
                makeResult(
                    id: "dev.base64.encode.\(encoded.hashValue)",
                    title: encoded,
                    subtitle: "Base64 encoded",
                    icon: "lock.doc",
                    fallback: "64",
                    primary: CopyToClipboardAction(encoded),
                    secondary: [CommandAction(id: "dev.base64.encode.paste", title: "Paste", behavior: PasteTextAction(encoded))]
                )
            ]
        }

        if let payload = SearchScoring.payload(in: query, preparedQuery: prepared, normalizedPrefixes: Self.base64DecodePrefixes),
           payload.isEmpty == false,
           let decoded = DeveloperToolsEngine.base64Decode(payload) {
            return [
                makeResult(
                    id: "dev.base64.decode.\(decoded.hashValue)",
                    title: decoded,
                    subtitle: "Base64 decoded",
                    icon: "lock.open",
                    fallback: "64",
                    primary: CopyToClipboardAction(decoded),
                    secondary: [CommandAction(id: "dev.base64.decode.paste", title: "Paste", behavior: PasteTextAction(decoded))]
                )
            ]
        }

        guard let payload = SearchScoring.payload(in: query, preparedQuery: prepared, normalizedPrefixes: Self.base64Prefixes),
              payload.isEmpty == false else { return [] }
        var results: [CommandResult] = []
        if let encoded = DeveloperToolsEngine.base64Encode(payload) {
            results.append(makeResult(id: "dev.base64.any.encode.\(encoded.hashValue)", title: encoded, subtitle: "Encoded", icon: "lock.doc",
                fallback: "64", primary: CopyToClipboardAction(encoded)))
        }
        if let decoded = DeveloperToolsEngine.base64Decode(payload) {
            results.append(makeResult(id: "dev.base64.any.decode.\(decoded.hashValue)", title: decoded, subtitle: "Decoded", icon: "lock.open",
                fallback: "64", primary: CopyToClipboardAction(decoded)))
        }
        return results
    }

    private func jsonResults(query: String, prepared: SearchScoring.PreparedQuery) -> [CommandResult] {
        guard let payload = SearchScoring.payload(in: query, preparedQuery: prepared, normalizedPrefixes: Self.jsonPrefixes),
              payload.isEmpty == false,
              let formatted = DeveloperToolsEngine.formatJSON(payload) else { return [] }
        return [
            makeResult(
                id: "dev.json.\(formatted.hashValue)",
                title: "Formatted JSON",
                subtitle: DeveloperToolsEngine.compactPreview(formatted),
                icon: "curlybraces.square",
                fallback: "JS",
                primary: CopyToClipboardAction(formatted),
                secondary: [CommandAction(id: "dev.json.paste", title: "Paste", behavior: PasteTextAction(formatted))],
                isValue: false
            )
        ]
    }

    private func caseResults(query: String, prepared: SearchScoring.PreparedQuery) -> [CommandResult] {
        guard let payload = SearchScoring.payload(in: query, preparedQuery: prepared, normalizedPrefixes: Self.casePrefixes),
              payload.isEmpty == false else { return [] }
        return DeveloperToolsEngine.caseVariants(for: payload).map { variant in
            makeResult(
                id: "dev.case.\(variant.style).\(variant.value.hashValue)",
                title: variant.value,
                subtitle: variant.style,
                icon: "character.cursor.ibeam",
                fallback: "Aa",
                primary: CopyToClipboardAction(variant.value),
                secondary: [CommandAction(id: "dev.case.\(variant.style).paste", title: "Paste", behavior: PasteTextAction(variant.value))]
            )
        }
    }

    private static func isBareTimestamp(_ query: String) -> Bool {
        let count = query.utf8.count
        guard count == 10 || count == 13 else { return false }
        return query.utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
    }

    private func unixTimestampResults(query: String, prepared: SearchScoring.PreparedQuery) -> [CommandResult] {
        guard let payload = Self.isBareTimestamp(query)
            ? query
            : SearchScoring.payload(in: query, preparedQuery: prepared, normalizedPrefixes: Self.timestampPrefixes),
              payload.isEmpty == false else { return [] }
        return DeveloperToolsEngine.timestampConversions(for: payload).enumerated().map { index, conversion in
            makeResult(
                id: "dev.timestamp.\(index).\(conversion.value.hashValue)",
                title: conversion.value,
                subtitle: conversion.label,
                icon: "clock",
                fallback: "TS",
                primary: CopyToClipboardAction(conversion.value)
            )
        }
    }

    private func bitwiseResults(query: String, prepared: SearchScoring.PreparedQuery) -> [CommandResult] {
        let candidate: String?
        if let payload = SearchScoring.payload(in: query, preparedQuery: prepared, normalizedPrefixes: Self.bitwisePrefixes),
           payload.isEmpty == false {
            candidate = payload
        } else if Self.couldBeBitwise(query), DeveloperToolsEngine.looksLikeBitwiseExpression(query) {
            candidate = query
        } else {
            candidate = nil
        }
        guard let candidate, let operation = DeveloperToolsEngine.bitwiseOperation(from: candidate) else { return [] }
        switch operation {
        case let .and(lhs, rhs):
            return bitwiseOutputs(lhs: lhs, rhs: rhs, label: "AND", value: lhs & rhs)
        case let .or(lhs, rhs):
            return bitwiseOutputs(lhs: lhs, rhs: rhs, label: "OR", value: lhs | rhs)
        case let .xor(lhs, rhs):
            return bitwiseOutputs(lhs: lhs, rhs: rhs, label: "XOR", value: lhs ^ rhs)
        case let .not(value, width):
            let mask = width >= 64 ? UInt64.max : (1 << width) - 1
            let output = (~value) & mask
            return [
                bitwiseResult(title: String(output), subtitle: "~\(value) over \(width)-bit mask", expression: String(output)),
                bitwiseResult(title: String(output, radix: 2), subtitle: "Binary", expression: String(output)),
                bitwiseResult(title: String(output, radix: 16).uppercased(), subtitle: "Hex", expression: String(output))
            ]
        case let .shiftLeft(value, amount):
            return shiftResults(output: amount >= 64 ? 0 : value << amount, subtitle: "Shift left")
        case let .shiftRight(value, amount):
            return shiftResults(output: amount >= 64 ? 0 : value >> amount, subtitle: "Shift right")
        }
    }

    private func shiftResults(output: UInt64, subtitle: String) -> [CommandResult] {
        [
            bitwiseResult(title: String(output), subtitle: subtitle, expression: String(output)),
            bitwiseResult(title: String(output, radix: 2), subtitle: "Binary", expression: String(output)),
            bitwiseResult(title: String(output, radix: 16).uppercased(), subtitle: "Hex", expression: String(output))
        ]
    }

    private func bitwiseOutputs(lhs: UInt64, rhs: UInt64, label: String, value: UInt64) -> [CommandResult] {
        [
            bitwiseResult(title: String(value), subtitle: "\(lhs) \(label) \(rhs)", expression: "\(lhs) \(label) \(rhs)"),
            bitwiseResult(title: String(value, radix: 2), subtitle: "Binary", expression: String(value)),
            bitwiseResult(title: String(value, radix: 16).uppercased(), subtitle: "Hex", expression: String(value))
        ]
    }

    private func bitwiseResult(title: String, subtitle: String, expression: String) -> CommandResult {
        makeResult(
            id: "dev.bitwise.\(expression.hashValue).\(subtitle)",
            title: title,
            subtitle: subtitle,
            icon: "candybarphone",
            fallback: "01",
            primary: CopyToClipboardAction(title)
        )
    }

    private static func couldBeBitwise(_ query: String) -> Bool {
        for byte in query.utf8 {
            switch byte {
            case 32, 38, 60, 62, 94, 124: // ' ', '&', '<', '>', '^', '|'
                return true
            default:
                break
            }
        }
        return false
    }

    private func baseConversionResults(query: String, prepared: SearchScoring.PreparedQuery) -> [CommandResult] {
        let candidate: String?
        if let payload = SearchScoring.payload(in: query, preparedQuery: prepared, normalizedPrefixes: Self.basePrefixes),
           payload.isEmpty == false {
            candidate = payload
        } else if query.utf8.first == 48, DeveloperToolsEngine.looksLikeRadixValue(query) {
            candidate = query
        } else {
            candidate = nil
        }
        let conversion = candidate.flatMap(DeveloperToolsEngine.baseConversion)
            ?? (query.split(separator: " ").count == 3 ? DeveloperToolsEngine.namedBaseConversion(from: query) : nil)
        guard let conversion else { return [] }
        return conversion.map { item in
            makeResult(
                id: "dev.base.\(item.label).\(item.value.hashValue)",
                title: item.value,
                subtitle: item.label,
                icon: "number",
                fallback: "10",
                primary: CopyToClipboardAction(item.value)
            )
        }
    }

    private func hashResults(query: String, prepared: SearchScoring.PreparedQuery) -> [CommandResult] {
        var results: [CommandResult] = []
        for entry in Self.hashAlgorithmsWithPrefixes {
            guard let payload = SearchScoring.payload(in: query, preparedQuery: prepared, normalizedPrefixes: entry.prefixes),
                  payload.isEmpty == false else { continue }
            let digest = entry.algorithm.digest(Data(payload.utf8))
            results.append(makeResult(id: "dev.hash.\(entry.algorithm.prefix).\(digest)", title: digest, subtitle: entry.algorithm.label,
                icon: "number.square", fallback: "#", primary: CopyToClipboardAction(digest)))
        }
        return results
    }

    private func urlCodingResults(query: String, prepared: SearchScoring.PreparedQuery) -> [CommandResult] {
        var results: [CommandResult] = []
        if let payload = SearchScoring.payload(in: query, preparedQuery: prepared, normalizedPrefixes: Self.urlEncodePrefixes),
           payload.isEmpty == false,
           let output = DeveloperToolsEngine.urlEncode(payload) {
            results.append(makeResult(id: "dev.url.URL encoded.\(output.hashValue)", title: output, subtitle: "URL encoded", icon: "link", fallback: "%",
                primary: CopyToClipboardAction(output),
                secondary: [CommandAction(id: "dev.url.URL encoded.paste", title: "Paste", behavior: PasteTextAction(output))]))
        }
        if let payload = SearchScoring.payload(in: query, preparedQuery: prepared, normalizedPrefixes: Self.urlDecodePrefixes),
           payload.isEmpty == false,
           let output = payload.removingPercentEncoding {
            results.append(makeResult(id: "dev.url.URL decoded.\(output.hashValue)", title: output, subtitle: "URL decoded", icon: "link", fallback: "%",
                primary: CopyToClipboardAction(output),
                secondary: [CommandAction(id: "dev.url.URL decoded.paste", title: "Paste", behavior: PasteTextAction(output))]))
        }
        return results
    }

    private func colorResults(query: String) -> [CommandResult] {
        guard let first = query.utf8.first, first == 35 || first == 114 || first == 82 else { return [] } // '#', 'r', 'R'
        return DeveloperToolsEngine.colorConversions(for: query).map { item in
            makeResult(id: "dev.color.\(item.label).\(item.value)", title: item.value, subtitle: item.label, icon: "paintpalette", fallback: "C",
                primary: CopyToClipboardAction(item.value))
        }
    }

    private func wordCountResults(query: String, prepared: SearchScoring.PreparedQuery) -> [CommandResult] {
        guard let payload = SearchScoring.payload(in: query, preparedQuery: prepared, normalizedPrefixes: Self.wordCountPrefixes),
              payload.isEmpty == false else { return [] }
        let stats = DeveloperToolsEngine.wordCount(payload)
        let title = "\(stats.words) words"
        let subtitle = "\(stats.characters) chars · \(stats.lines) lines · \(stats.paragraphs) paragraphs"
        return [
            makeResult(
                id: "dev.wordcount.\(payload.hashValue)",
                title: title,
                subtitle: subtitle,
                icon: "textformat.abc",
                fallback: "WC",
                primary: CopyToClipboardAction(String(stats.words)),
                secondary: [
                    CommandAction(id: "dev.wordcount.characters", title: "Copy Characters", behavior: CopyToClipboardAction(String(stats.characters))),
                    CommandAction(id: "dev.wordcount.summary", title: "Copy Summary", behavior: CopyToClipboardAction("\(title) · \(subtitle)"))
                ],
                isValue: false
            )
        ]
    }

    private func loremResults(query: String, prepared: SearchScoring.PreparedQuery, sensitivity: SearchSensitivity) -> [CommandResult] {
        guard let payload = SearchScoring.payload(in: query, preparedQuery: prepared, normalizedPrefixes: Self.loremPrefixes),
              payload.isEmpty == false
                || SearchScoring.matchPrepared(
                    query: prepared, normalizedTitle: "lorem ipsum", normalizedSubtitle: nil, normalizedKeywords: [],
                    normalizedAliases: Self.loremPrefixes, sensitivity: sensitivity
                ) != nil
        else { return [] }
        let count = min(max(Int(payload.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 24, 1), 200)
        let text = DeveloperToolsEngine.lorem(words: count)
        return [
            makeResult(
                id: "dev.lorem.\(count)",
                title: "Lorem Ipsum (\(count) words)",
                subtitle: DeveloperToolsEngine.compactPreview(text),
                icon: "text.alignleft",
                fallback: "LO",
                primary: CopyToClipboardAction(text),
                secondary: [CommandAction(id: "dev.lorem.paste", title: "Paste", behavior: PasteTextAction(text))],
                isValue: false
            )
        ]
    }

    private func randomDataResults(query: String, prepared: SearchScoring.PreparedQuery, sensitivity: SearchSensitivity) -> [CommandResult] {
        guard let payload = SearchScoring.payload(in: query, preparedQuery: prepared, normalizedPrefixes: Self.randomPrefixes),
              payload.isEmpty == false
                || SearchScoring.matchPrepared(
                    query: prepared, normalizedTitle: "random data", normalizedSubtitle: nil, normalizedKeywords: [],
                    normalizedAliases: Self.randomPrefixes, sensitivity: sensitivity
                ) != nil
        else { return [] }
        let kind = payload.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let items = DeveloperToolsEngine.randomItems(matching: kind)
        return items.map { item in
            makeResult(
                id: "dev.random.\(item.label).\(item.value.hashValue)",
                title: item.value,
                subtitle: item.label,
                icon: "dice",
                fallback: "RD",
                primary: CopyToClipboardAction(item.value),
                secondary: [CommandAction(id: "dev.random.\(item.label).paste", title: "Paste", behavior: PasteTextAction(item.value))]
            )
        }
    }

    private func makeResult(
        id: String,
        title: String,
        subtitle: String,
        icon: String,
        fallback: String,
        searchAliases: [String] = [],
        searchKeywords: [String] = [],
        route: SearchRoute? = .developerTool,
        primary: any ResultAction,
        secondary: [CommandAction] = [],
        isValue: Bool = true
    ) -> CommandResult {
        CommandResult(
            id: id,
            title: title,
            subtitle: subtitle,
            icon: CommandIcon(fallback: fallback, systemName: icon),
            searchAliases: searchAliases,
            searchKeywords: searchKeywords,
            route: route,
            payload: isValue ? .value(label: subtitle) : .command,
            primaryAction: CommandAction(id: id + ".primary", title: "Copy", behavior: primary),
            secondaryActions: secondary
        )
    }

    private static let staticCommands: [StaticCommand] = [
        StaticCommand(id: "dev.uuid", title: "Generate UUID", subtitle: "Copy a new UUID", aliases: ["uuid", "guid", "identifier"], icon: "number",
            fallback: "ID", makeAction: { CopyToClipboardAction(UUID().uuidString) }),
        StaticCommand(
            id: "dev.base64", title: "Base64 Encode or Decode", subtitle: "Transform text to or from base64",
            aliases: ["base64", "b64", "encode", "decode"], icon: "lock.doc", fallback: "64",
            makeAction: { OpenDeveloperToolsAction(tool: "base64") }
        ),
        StaticCommand(
            id: "dev.json", title: "Format JSON", subtitle: "Pretty-print JSON into readable output",
            aliases: ["json", "pretty json", "format json"], icon: "curlybraces.square", fallback: "JS",
            makeAction: { OpenDeveloperToolsAction(tool: "json") }
        ),
        StaticCommand(
            id: "dev.case", title: "Change Case", subtitle: "Convert text to camel, snake, kebab, and more",
            aliases: ["case", "change case", "convert case"], icon: "character.cursor.ibeam", fallback: "Aa",
            makeAction: { OpenDeveloperToolsAction(tool: "case") }
        ),
        StaticCommand(id: "dev.timestamp", title: "Unix Timestamp", subtitle: "Convert timestamps and ISO dates", aliases: ["unix", "timestamp",
            "epoch"], icon: "clock", fallback: "TS", makeAction: { OpenDeveloperToolsAction(tool: "timestamp") }),
        StaticCommand(
            id: "dev.wordcount", title: "Word Count", subtitle: "Count words, characters, lines, and paragraphs",
            aliases: ["word count", "count words", "wc"], icon: "textformat.abc", fallback: "WC",
            makeAction: { OpenDeveloperToolsAction(tool: "wordCount") }
        ),
        StaticCommand(
            id: "dev.lorem", title: "Lorem Ipsum", subtitle: "Generate placeholder copy",
            aliases: ["lorem", "ipsum", "placeholder text"], icon: "text.alignleft", fallback: "LO",
            makeAction: { CopyToClipboardAction(DeveloperToolsEngine.lorem(words: 24)) }
        ),
        StaticCommand(
            id: "dev.random", title: "Random Data", subtitle: "Generate emails, hex colors, numbers, and slugs",
            aliases: ["random", "faker", "fake data"], icon: "dice", fallback: "RD",
            makeAction: { CopyToClipboardAction(DeveloperToolsEngine.randomHexColor()) }
        )
    ]
}

private struct StaticCommand: Sendable {
    let id: String
    let title: String
    let subtitle: String
    let aliases: [String]
    let normalizedTitle: String
    let normalizedSubtitle: String
    let normalizedAliases: [String]
    let searchableMask: UInt64
    let icon: String
    let fallback: String
    let makeAction: @Sendable () -> any ResultAction

    init(
        id: String,
        title: String,
        subtitle: String,
        aliases: [String],
        icon: String,
        fallback: String,
        makeAction: @escaping @Sendable () -> any ResultAction
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.aliases = aliases
        let normTitle = SearchScoring.normalize(title)
        let normSubtitle = SearchScoring.normalize(subtitle)
        let normAliases = aliases.map(SearchScoring.normalize)
        self.normalizedTitle = normTitle
        self.normalizedSubtitle = normSubtitle
        self.normalizedAliases = normAliases
        var mask = SearchScoring.characterMask(normTitle) | SearchScoring.characterMask(normSubtitle)
        for alias in normAliases { mask |= SearchScoring.characterMask(alias) }
        self.searchableMask = mask
        self.icon = icon
        self.fallback = fallback
        self.makeAction = makeAction
    }
}
