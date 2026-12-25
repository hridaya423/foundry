import Foundation
import FoundryServices
import os

enum WebSearch {
    static let maximumResponseBytes = 1_048_576
    private static let sessionDelegate = WebSearchSessionDelegate()
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        return URLSession(configuration: configuration, delegate: sessionDelegate, delegateQueue: nil)
    }()

    static func search(_ query: String) async -> String {
        let results = await results(query)
        guard results.isEmpty == false else { return "No web results found for \"\(query)\"." }
        return formatted(results)
    }

    static func results(_ query: String) async -> [WebSearchResult] {
        let braveResults = await braveResults(query)
        if braveResults.isEmpty == false { return Array(braveResults.filter(WebSearchURLPolicy.isAllowed).prefix(4)) }

        var components = URLComponents(string: "https://html.duckduckgo.com/html/")
        components?.queryItems = [URLQueryItem(name: "q", value: query)]
        guard let url = components?.url else { return [] }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X) Foundry/1.0", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await boundedData(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200, isHTMLResponse(response) else { return [] }
            return Array(WebSearchHTMLParser.parse(data).filter(WebSearchURLPolicy.isAllowed).prefix(4))
        } catch {
            return []
        }
    }

    static func enrichAll(_ results: [WebSearchResult], limit: Int) async -> [WebSearchEvidence] {
        let selected = Array(results.prefix(max(limit, 0)))
        return await withTaskGroup(of: WebSearchEvidence.self, returning: [WebSearchEvidence].self) { group in
            for result in selected {
                group.addTask { await enrich(result) }
            }
            var enriched: [WebSearchEvidence] = []
            for await evidence in group { enriched.append(evidence) }
            let order = Dictionary(uniqueKeysWithValues: selected.enumerated().map { ($1.url, $0) })
            return enriched.sorted { (order[$0.result.url] ?? .max) < (order[$1.result.url] ?? .max) }
        }
    }

    static func enrich(_ result: WebSearchResult) async -> WebSearchEvidence {
        guard WebSearchURLPolicy.isAllowed(result.url), let url = URL(string: result.url) else {
            return WebSearchEvidence(result: result, pageText: "")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X) Foundry/1.0", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await boundedData(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200, isHTMLResponse(response) else {
                return WebSearchEvidence(result: result, pageText: "")
            }
            let pageText = WebPageTextExtractor.extract(data: data, limit: 2400)
            return WebSearchEvidence(result: result, pageText: pageText)
        } catch {
            return WebSearchEvidence(result: result, pageText: "")
        }
    }

    static func formatted(_ evidence: [WebSearchEvidence], maxResults: Int = 8, summaryLimit: Int = 180, pageLimit: Int = 900) -> String {
        evidence.prefix(maxResults).enumerated().map { index, item in
            let result = item.result
            let title = String(result.title.prefix(160))
            let summary = String(result.summary.prefix(summaryLimit))
            let pageText = String(item.pageText.prefix(pageLimit))
            let pageSection = pageText.isEmpty ? "" : "\nPage excerpt: \(pageText)"
            return "\(index + 1). \(title)\n\(summary)\(pageSection)\nSource: \(result.url)"
        }.joined(separator: "\n\n")
    }

    private static func braveResults(_ query: String) async -> [WebSearchResult] {
        var components = URLComponents(string: "https://search.brave.com/search")
        components?.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "source", value: "web")
        ]
        guard let url = components?.url else { return [] }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 Version/18.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        do {
            let (data, response) = try await boundedData(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200, isHTMLResponse(response) else { return [] }
            return BraveSearchHTMLParser.parse(data).filter(WebSearchURLPolicy.isAllowed)
        } catch {
            return []
        }
    }

    static func boundedData(for request: URLRequest, maxBytes: Int = maximumResponseBytes) async throws -> (Data, URLResponse) {
        guard maxBytes >= 0 else { throw WebSearchError.responseTooLarge }
        let task = session.dataTask(with: request)
        let taskID = task.taskIdentifier
        sessionDelegate.prepare(taskID: taskID, maxBytes: maxBytes)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if sessionDelegate.attach(taskID: taskID, continuation: continuation) {
                    task.resume()
                } else {
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let continuation = sessionDelegate.cancel(taskID: taskID)
            task.cancel()
            continuation?.resume(throwing: CancellationError())
        }
    }

    private static func isHTMLResponse(_ response: URLResponse) -> Bool {
        guard let mimeType = response.mimeType?.lowercased() else { return true }
        return mimeType == "text/html" || mimeType == "application/xhtml+xml" || mimeType == "text/plain"
    }

    static func formatted(_ results: [WebSearchResult], maxResults: Int = 3, summaryLimit: Int = 320) -> String {
        results.prefix(maxResults).enumerated().map { index, result in
            let title = String(result.title.prefix(160))
            let summary = String(result.summary.prefix(summaryLimit))
            return "\(index + 1). \(title)\n\(summary)\nSource: \(result.url)"
        }.joined(separator: "\n\n")
    }
}

enum WebSearchError: Error, Equatable {
    case responseTooLarge
}

private final class WebSearchSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct TaskState {
        let maxBytes: Int
        var expectedLength: Int = -1
        var response: URLResponse?
        var data = Data()
        var continuation: CheckedContinuation<(Data, URLResponse), Error>?
    }

    private let tasks = OSAllocatedUnfairLock<[Int: TaskState]>(uncheckedState: [:])

    func prepare(taskID: Int, maxBytes: Int) {
        tasks.withLockUnchecked { $0[taskID] = TaskState(maxBytes: maxBytes) }
    }

    func attach(taskID: Int, continuation: CheckedContinuation<(Data, URLResponse), Error>) -> Bool {
        tasks.withLockUnchecked { table in
            guard !Task.isCancelled, var state = table[taskID] else {
                table.removeValue(forKey: taskID)
                return false
            }
            state.continuation = continuation
            table[taskID] = state
            return true
        }
    }

    func cancel(taskID: Int) -> CheckedContinuation<(Data, URLResponse), Error>? {
        tasks.withLockUnchecked { $0.removeValue(forKey: taskID)?.continuation }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @Sendable @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @Sendable @escaping (URLSession.ResponseDisposition) -> Void) {
        let taskID = dataTask.taskIdentifier
        let outcome: (URLSession.ResponseDisposition, CheckedContinuation<(Data, URLResponse), Error>?) = tasks.withLockUnchecked { table in
            guard var state = table[taskID] else { return (.cancel, nil) }
            let expected = response.expectedContentLength
            if expected > Int64(state.maxBytes) {
                table.removeValue(forKey: taskID)
                return (.cancel, state.continuation)
            }
            state.response = response
            if expected > 0 {
                state.expectedLength = Int(expected)
            }
            table[taskID] = state
            return (.allow, nil)
        }
        completionHandler(outcome.0)
        outcome.1?.resume(throwing: WebSearchError.responseTooLarge)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }
        let taskID = dataTask.taskIdentifier
        let oversized: CheckedContinuation<(Data, URLResponse), Error>? = tasks.withLockUnchecked { table in
            guard var state = table[taskID] else { return nil }
            if data.count > state.maxBytes - state.data.count {
                table.removeValue(forKey: taskID)
                return state.continuation
            }
            if state.data.isEmpty {
                if state.expectedLength > 0 && data.count >= state.expectedLength {
                    state.data = data
                } else {
                    let initial = state.expectedLength > 0
                        ? min(state.expectedLength, state.maxBytes)
                        : min(state.maxBytes, 64 * 1024)
                    state.data.reserveCapacity(max(initial, data.count))
                    state.data.append(data)
                }
            } else {
                state.data.append(data)
            }
            table[taskID] = state
            return nil
        }
        if let continuation = oversized {
            dataTask.cancel()
            continuation.resume(throwing: WebSearchError.responseTooLarge)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let taskID = task.taskIdentifier
        let completion: (CheckedContinuation<(Data, URLResponse), Error>, Result<(Data, URLResponse), Error>)? = tasks.withLockUnchecked { table in
            guard let state = table.removeValue(forKey: taskID), let continuation = state.continuation else { return nil }
            if let error {
                return (continuation, .failure(error))
            }
            guard let response = state.response ?? task.response else {
                return (continuation, .failure(URLError(.badServerResponse)))
            }
            return (continuation, .success((state.data, response)))
        }
        if let (continuation, result) = completion {
            continuation.resume(with: result)
        }
    }
}

struct WebSearchResult: Equatable {
    let title: String
    let url: String
    let summary: String
}

struct WebSearchEvidence: Equatable {
    let result: WebSearchResult
    let pageText: String
}

enum WebSearchURLPolicy {
    static func isAllowed(_ result: WebSearchResult) -> Bool {
        isAllowed(result.url)
    }

    static func isAllowed(_ value: String) -> Bool {
        guard let url = URL(string: value), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
            let host = url.host?.lowercased() else { return false }
        guard host != "localhost", host.hasSuffix(".localhost") == false, host.hasSuffix(".local") == false else { return false }
        if let ipv4 = IPv4Address(host) {
            return ipv4.isPublic
        }
        if host.contains(":"), host == "::1" || host.hasPrefix("fe80:") || host.hasPrefix("fc") || host.hasPrefix("fd") {
            return false
        }
        return true
    }
}

enum WebSearchQuerySet {
    static func validated(_ candidates: [String], maxCount: Int) -> [String] {
        var seen = Set<String>()
        return candidates.compactMap { candidate -> String? in
            let query = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard query.isEmpty == false, isURL(query) == false else { return nil }
            let normalized = query.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            return seen.insert(normalized).inserted ? query : nil
        }.prefix(max(maxCount, 0)).map { $0 }
    }

    private static func isURL(_ value: String) -> Bool {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.hasPrefix("http://") || normalized.hasPrefix("https://") || normalized.hasPrefix("www.")
    }
}

enum GroundedAnswerFormatter {
    static func format(answer: String, details: [String], sourceURLs: [String], results: [WebSearchResult], detailed: Bool) -> String {
        let trimmedAnswer = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        let directAnswer = detailed ? trimmedAnswer : trimmedAnswer.split(whereSeparator: \.isNewline).first.map(String.init) ?? trimmedAnswer
        var sections = [directAnswer]
        if detailed {
            let supportedDetails = details
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { $0.isEmpty == false && $0 != directAnswer }
            if supportedDetails.isEmpty == false { sections.append(supportedDetails.map { "• \($0)" }.joined(separator: "\n")) }
        }
        let allowedURLs = Set(results.map(\.url))
        var sources = sourceURLs.filter { allowedURLs.contains($0) }
        if sources.isEmpty { sources = Array(results.prefix(2).map(\.url)) }
        sources = Array(sources.reduce(into: [String]()) { unique, source in
            if unique.contains(source) == false { unique.append(source) }
        }.prefix(3))
        if sources.isEmpty == false { sections.append("Sources:\n" + sources.map { "• \($0)" }.joined(separator: "\n")) }
        return sections.filter { $0.isEmpty == false }.joined(separator: "\n\n")
    }
}

struct GroundedListItem: Equatable {
    let name: String
    let sourceURL: String
}

enum GroundedListFormatter {
    static func format(items: [GroundedListItem], results: [WebSearchResult], requestedCount: Int, pageTextByURL: [String: String] = [:]) -> String {
        let resultsByURL = results.reduce(into: [String: WebSearchResult]()) { indexed, result in
            if indexed[result.url] == nil { indexed[result.url] = result }
        }
        let limit = min(max(requestedCount, 1), 5)
        var seenNames = Set<String>()
        let verified = items.compactMap { item -> GroundedListItem? in
            let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let result = resultsByURL[item.sourceURL], name.isEmpty == false else { return nil }
            let normalizedName = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            let evidence = "\(result.title) \(result.summary) \(pageTextByURL[result.url] ?? "")".folding(options: [.caseInsensitive,
                .diacriticInsensitive], locale: .current)
            guard evidence.contains(normalizedName), seenNames.insert(normalizedName).inserted else { return nil }
            return GroundedListItem(name: name, sourceURL: item.sourceURL)
        }.prefix(limit)

        guard verified.isEmpty == false else {
            return "I couldn't identify specific items explicitly named by the live search results."
        }
        let heading = verified.count < limit
            ? "I could only verify \(verified.count) of the requested \(limit) items:"
            : "Latest verified items (checked live):"
        let rows = verified.enumerated().map { index, item in
            let result = resultsByURL[item.sourceURL]
            let summary = result?.summary.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let detail = summary.isEmpty ? "" : "\n   \(String(summary.prefix(240)))"
            return "\(index + 1). **\(item.name)**\(detail)\n   ([source](\(item.sourceURL)))"
        }
        return ([heading] + rows).joined(separator: "\n")
    }
}

enum GroundedWebFallbackFormatter {
    static func format(results: [WebSearchResult], wantsList: Bool, requestedItemCount: Int) -> String {
        let limit = wantsList ? min(max(requestedItemCount, 1), 5) : 1
        let selected = results.prefix(limit)
        guard selected.isEmpty == false else { return "I couldn't verify that with live web sources." }
        let heading = wantsList ? "I found these verified source results:" : "Closest verified source result:"
        let rows = selected.enumerated().map { index, result in
            let summary = String(result.summary.prefix(240))
            return "\(index + 1). **\(result.title)**\n\(summary) ([source](\(result.url)))"
        }
        return ([heading] + rows).joined(separator: "\n")
    }
}

enum WebSearchHTMLParser {
    private static let classResultPrefix = Array("class=\"result".utf8)
    private static let snippetSuffix = Array("snippet\"".utf8)
    private static let hrefPrefix = Array("href=\"".utf8)

    static func parse(_ data: Data) -> [WebSearchResult] {
        guard !data.isEmpty else { return [] }
        return data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return [] }
            let count = raw.count
            var links: [(href: String, title: String)] = []
            var snippets: [String] = []
            var minLinkCursor = 0
            var minSnippetCursor = 0
            var cursor = 0

            while cursor + 1 < count {
                guard let under = HTMLScanSupport.findByte(0x5F, in: base, from: cursor, count: count) else { break }
                if under + 1 >= count { break }
                if base[under + 1] != 0x5F {
                    cursor = under + 1
                    continue
                }
                guard under >= 13,
                      HTMLScanSupport.matchesASCII(base, at: under - 13, count: count, lowercaseLiteral: classResultPrefix) else {
                    cursor = under + 2
                    continue
                }
                let classStart = under - 13
                if under + 3 < count, HTMLScanSupport.lowerASCII(base[under + 2]) == 0x61, base[under + 3] == 0x22 {
                    let afterClass = under + 4
                    if classStart >= minLinkCursor,
                       hasOpenAnchor(in: base, before: classStart, floor: minLinkCursor),
                       let tagEnd = HTMLScanSupport.findByte(0x3E, in: base, from: afterClass, count: count),
                       let hrefRange = findHrefRange(in: base, from: afterClass, limit: tagEnd),
                       let closeStart = findCloseAnchor(in: base, from: tagEnd + 1, count: count) {
                        let href = String(
                            decoding: UnsafeBufferPointer(start: base + hrefRange.lowerBound, count: hrefRange.count),
                            as: UTF8.self
                        )
                        let title = WebPageTextExtractor.extractClean(
                            base: base + tagEnd + 1,
                            count: closeStart - (tagEnd + 1),
                            limit: .max,
                            skipBlocks: false,
                            tagsAsSpace: false
                        )
                        links.append((href: href, title: title))
                        minLinkCursor = closeStart + 4
                    }
                    cursor = afterClass
                } else if under + 9 < count,
                          HTMLScanSupport.matchesASCII(base, at: under + 2, count: count, lowercaseLiteral: snippetSuffix) {
                    let afterClass = under + 10
                    if classStart >= minSnippetCursor,
                       let tagEnd = HTMLScanSupport.findByte(0x3E, in: base, from: afterClass, count: count),
                       let close = findCloseAnchorOrDiv(in: base, from: tagEnd + 1, count: count) {
                        let snippet = WebPageTextExtractor.extractClean(
                            base: base + tagEnd + 1,
                            count: close.start - (tagEnd + 1),
                            limit: .max,
                            skipBlocks: false,
                            tagsAsSpace: false
                        )
                        snippets.append(snippet)
                        minSnippetCursor = close.end
                    }
                    cursor = afterClass
                } else {
                    cursor = under + 2
                }
            }

            return links.enumerated().compactMap { index, link in
                guard let url = destinationURL(link.href) else { return nil }
                return WebSearchResult(
                    title: link.title,
                    url: url,
                    summary: index < snippets.count ? snippets[index] : ""
                )
            }
        }
    }

    private static func hasOpenAnchor(in base: UnsafePointer<UInt8>, before classStart: Int, floor: Int) -> Bool {
        var windowStart = classStart
        while windowStart > floor && base[windowStart - 1] != 0x3E {
            windowStart -= 1
        }
        var j = windowStart
        while j + 1 < classStart {
            if base[j] == 0x3C && HTMLScanSupport.lowerASCII(base[j + 1]) == 0x61 {
                return true
            }
            j += 1
        }
        return false
    }

    private static func findHrefRange(in base: UnsafePointer<UInt8>, from start: Int, limit: Int) -> Range<Int>? {
        var j = start
        while j + 6 < limit {
            if HTMLScanSupport.lowerASCII(base[j]) == 0x68,
               HTMLScanSupport.matchesASCII(base, at: j, count: limit, lowercaseLiteral: hrefPrefix) {
                let valueStart = j + 6
                if let quote = HTMLScanSupport.findByte(0x22, in: base, from: valueStart, count: limit), quote > valueStart {
                    return valueStart..<quote
                }
            }
            j += 1
        }
        return nil
    }

    private static func findCloseAnchor(in base: UnsafePointer<UInt8>, from start: Int, count: Int) -> Int? {
        var j = start
        while j + 3 < count {
            guard let lt = HTMLScanSupport.findByte(0x3C, in: base, from: j, count: count), lt + 3 < count else { return nil }
            if base[lt + 1] == 0x2F, HTMLScanSupport.lowerASCII(base[lt + 2]) == 0x61, base[lt + 3] == 0x3E {
                return lt
            }
            j = lt + 1
        }
        return nil
    }

    private static func findCloseAnchorOrDiv(in base: UnsafePointer<UInt8>, from start: Int, count: Int) -> (start: Int, end: Int)? {
        var j = start
        while j + 3 < count {
            guard let lt = HTMLScanSupport.findByte(0x3C, in: base, from: j, count: count), lt + 3 < count else { return nil }
            if base[lt + 1] == 0x2F {
                let c2 = HTMLScanSupport.lowerASCII(base[lt + 2])
                if c2 == 0x61, base[lt + 3] == 0x3E {
                    return (lt, lt + 4)
                }
                if c2 == 0x64, lt + 5 < count,
                   HTMLScanSupport.lowerASCII(base[lt + 3]) == 0x69,
                   HTMLScanSupport.lowerASCII(base[lt + 4]) == 0x76,
                   base[lt + 5] == 0x3E {
                    return (lt, lt + 6)
                }
            }
            j = lt + 1
        }
        return nil
    }

    private static func destinationURL(_ rawValue: String) -> String? {
        let decoded = rawValue.replacingOccurrences(of: "&amp;", with: "&")
        let absolute = decoded.hasPrefix("//") ? "https:\(decoded)" : decoded
        guard let components = URLComponents(string: absolute) else { return nil }
        if let destination = components.queryItems?.first(where: { $0.name == "uddg" })?.value { return destination }
        guard components.host?.contains("duckduckgo.com") != true else { return nil }
        guard let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        return components.url?.absoluteString
    }
}

enum BraveSearchHTMLParser {
    private static let resultRegex: NSRegularExpression? = BestEffort.attempt("compile brave results pattern") {
        let pattern = #"\{title:\"((?:\\.|[^\"])*)\",url:\"((?:\\.|[^\"])*)\",full_title:(?:void 0|\"(?:\\.|[^\"])*\"),description:\"((?:\\.|[^\"])*)\""#
        return try NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators])
    }

    static func parse(_ data: Data) -> [WebSearchResult] {
        guard let html = String(data: data, encoding: .utf8), let regex = resultRegex else { return [] }
        let range = NSRange(html.startIndex..., in: html)
        var seenURLs = Set<String>()
        return regex.matches(in: html, range: range).compactMap { match in
            guard match.numberOfRanges == 4,
                  let titleRange = Range(match.range(at: 1), in: html),
                  let urlRange = Range(match.range(at: 2), in: html),
                  let summaryRange = Range(match.range(at: 3), in: html),
                  let title = decode(String(html[titleRange])),
                  let url = decode(String(html[urlRange])),
                  let summary = decode(String(html[summaryRange])),
                  WebSearchURLPolicy.isAllowed(url),
                  seenURLs.insert(url).inserted else { return nil }
            return WebSearchResult(title: clean(title), url: url, summary: clean(summary))
        }
    }

    private static func decode(_ value: String) -> String? {
        if !value.contains("\\") { return value }
        guard let data = "\"\(value)\"".data(using: .utf8) else { return nil }
        return BestEffort.attempt("web search decode") { try JSONDecoder().decode(String.self, from: data) }
    }

    private static func clean(_ value: String) -> String {
        WebPageTextExtractor.extractClean(from: value, limit: .max, skipBlocks: false, tagsAsSpace: false)
    }
}

enum WebPageTextExtractor {
    private enum SkipTag {
        case script
        case style
        case noscript
        case svg

        var bytes: [UInt8] {
            switch self {
            case .script: return Self.scriptBytes
            case .style: return Self.styleBytes
            case .noscript: return Self.noscriptBytes
            case .svg: return Self.svgBytes
            }
        }

        private static let scriptBytes = Array("script".utf8)
        private static let styleBytes = Array("style".utf8)
        private static let noscriptBytes = Array("noscript".utf8)
        private static let svgBytes = Array("svg".utf8)
    }

    static func extract(data: Data, limit: Int) -> String {
        guard limit > 0, !data.isEmpty, !data.starts(with: [0xFF, 0xFE]), !data.starts(with: [0xFE, 0xFF]) else { return "" }
        return data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return "" }
            return extractClean(base: base, count: raw.count, limit: limit, skipBlocks: true, tagsAsSpace: true)
        }
    }

    static func extract(from html: String, limit: Int) -> String {
        extractClean(from: html, limit: limit, skipBlocks: true, tagsAsSpace: true)
    }

    static func extractClean(from html: String, limit: Int, skipBlocks: Bool, tagsAsSpace: Bool) -> String {
        guard limit > 0, !html.isEmpty else { return "" }
        if let result = html.utf8.withContiguousStorageIfAvailable({ buffer -> String in
            guard let base = buffer.baseAddress else { return "" }
            return extractClean(base: base, count: buffer.count, limit: limit, skipBlocks: skipBlocks, tagsAsSpace: tagsAsSpace)
        }) {
            return result
        }
        let bytes = Array(html.utf8)
        return bytes.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return "" }
            return extractClean(base: base, count: buffer.count, limit: limit, skipBlocks: skipBlocks, tagsAsSpace: tagsAsSpace)
        }
    }

    static func extractClean(
        base: UnsafePointer<UInt8>,
        count: Int,
        limit: Int,
        skipBlocks: Bool,
        tagsAsSpace: Bool
    ) -> String {
        guard limit > 0, count > 0 else { return "" }
        var out: [UInt8] = []
        out.reserveCapacity(limit == .max ? min(count, 4096) : min(count, min(limit, 4096)))
        var emittedScalars = 0
        var scalarStop = limit
        var hasNonASCII = false
        var pendingSpace = false
        var i = 0

        func shouldContinueAfterLimit() -> Bool {
            if limit == .max { return true }
            if out.count / 32 > limit { return false }
            let charCount = String(decoding: out, as: UTF8.self).count
            if charCount > limit { return false }
            scalarStop = emittedScalars + max(limit - charCount, emittedScalars / 8) + 1
            return true
        }

        func emitASCII(_ byte: UInt8) -> Bool {
            if pendingSpace {
                if !hasNonASCII && emittedScalars >= scalarStop { return false }
                out.append(0x20)
                emittedScalars += 1
                pendingSpace = false
                if emittedScalars >= scalarStop {
                    if !hasNonASCII { return false }
                    if !shouldContinueAfterLimit() { return false }
                }
            }
            if !hasNonASCII && emittedScalars >= scalarStop { return false }
            out.append(byte)
            emittedScalars += 1
            if hasNonASCII && emittedScalars >= scalarStop {
                return shouldContinueAfterLimit()
            }
            return true
        }

        func emitNonASCII(_ scalar: Unicode.Scalar) -> Bool {
            if pendingSpace {
                if !hasNonASCII && emittedScalars >= scalarStop { return false }
                out.append(0x20)
                emittedScalars += 1
                pendingSpace = false
                if hasNonASCII && emittedScalars >= scalarStop {
                    if !shouldContinueAfterLimit() { return false }
                }
            }
            for unit in scalar.utf8 {
                out.append(unit)
            }
            hasNonASCII = true
            emittedScalars += 1
            if emittedScalars >= scalarStop {
                return shouldContinueAfterLimit()
            }
            return true
        }

        while i < count {
            let b = base[i]
            if b == 0x3C {
                if i + 1 < count, isTagOpenByte(base[i + 1]) {
                    if base[i + 1] == 0x21, i + 3 < count, base[i + 2] == 0x2D, base[i + 3] == 0x2D {
                        i = skipComment(base: base, from: i + 4, count: count)
                        if tagsAsSpace && !out.isEmpty { pendingSpace = true }
                        continue
                    }
                    if skipBlocks, let skipTag = matchSkipTag(base: base, at: i + 1, count: count) {
                        i = skipBlock(tag: skipTag, base: base, nameStart: i + 1, count: count)
                        if tagsAsSpace && !out.isEmpty { pendingSpace = true }
                        continue
                    }
                    if let gt = HTMLScanSupport.findByte(0x3E, in: base, from: i + 1, count: count) {
                        i = gt + 1
                    } else {
                        i = count
                    }
                    if tagsAsSpace && !out.isEmpty { pendingSpace = true }
                    continue
                }
                if !emitASCII(0x3C) { break }
                i += 1
                continue
            }

            if b == 0x26 {
                if let (scalar, nextIndex) = decodeEntity(base: base, from: i, count: count) {
                    i = nextIndex
                    if scalar.value < 0x80 {
                        let ascii = UInt8(scalar.value)
                        if HTMLScanSupport.isASCIIWhitespace(ascii) {
                            if !out.isEmpty { pendingSpace = true }
                        } else if !emitASCII(ascii) {
                            break
                        }
                    } else if scalar.properties.isWhitespace {
                        if !out.isEmpty { pendingSpace = true }
                    } else if !emitNonASCII(scalar) {
                        break
                    }
                    continue
                }
                if !emitASCII(0x26) { break }
                i += 1
                continue
            }

            if b < 0x80 {
                if HTMLScanSupport.isASCIIWhitespace(b) {
                    if !out.isEmpty { pendingSpace = true }
                } else if !emitASCII(b) {
                    break
                }
                i += 1
            } else {
                let (scalar, step) = decodeUTF8Scalar(base: base, at: i, count: count)
                i += step
                if scalar.properties.isWhitespace {
                    if !out.isEmpty { pendingSpace = true }
                } else if !emitNonASCII(scalar) {
                    break
                }
            }
        }

        if out.isEmpty { return "" }
        let result = String(decoding: out, as: UTF8.self)
        if hasNonASCII && limit != .max && result.count > limit {
            return String(result.prefix(limit))
        }
        return result
    }

    private static func isTagOpenByte(_ byte: UInt8) -> Bool {
        (byte >= 0x41 && byte <= 0x5A)
            || (byte >= 0x61 && byte <= 0x7A)
            || byte == 0x2F
            || byte == 0x21
            || byte == 0x3F
    }

    private static func isTagNameTerminator(_ byte: UInt8) -> Bool {
        byte == 0x3E || byte == 0x2F || HTMLScanSupport.isASCIIWhitespace(byte)
    }

    private static func matchSkipTag(base: UnsafePointer<UInt8>, at start: Int, count: Int) -> SkipTag? {
        guard start < count else { return nil }
        switch HTMLScanSupport.lowerASCII(base[start]) {
        case 0x73:
            if matchTagName(base: base, at: start, count: count, tag: .script) { return .script }
            if matchTagName(base: base, at: start, count: count, tag: .style) { return .style }
            if matchTagName(base: base, at: start, count: count, tag: .svg) { return .svg }
        case 0x6E:
            if matchTagName(base: base, at: start, count: count, tag: .noscript) { return .noscript }
        default:
            break
        }
        return nil
    }

    private static func matchTagName(base: UnsafePointer<UInt8>, at start: Int, count: Int, tag: SkipTag) -> Bool {
        let name = tag.bytes
        guard HTMLScanSupport.matchesASCII(base, at: start, count: count, lowercaseLiteral: name) else { return false }
        let after = start + name.count
        return after == count || isTagNameTerminator(base[after])
    }

    private static func skipComment(base: UnsafePointer<UInt8>, from start: Int, count: Int) -> Int {
        var j = start
        while j + 2 < count {
            guard let dash = HTMLScanSupport.findByte(0x2D, in: base, from: j, count: count), dash + 2 < count else {
                return count
            }
            if base[dash + 1] == 0x2D && base[dash + 2] == 0x3E {
                return dash + 3
            }
            j = dash + 1
        }
        return count
    }

    private static func skipBlock(tag: SkipTag, base: UnsafePointer<UInt8>, nameStart: Int, count: Int) -> Int {
        let name = tag.bytes
        guard let openEnd = HTMLScanSupport.findByte(0x3E, in: base, from: nameStart + name.count, count: count) else {
            return count
        }
        if tag == .svg && openEnd > nameStart && base[openEnd - 1] == 0x2F {
            return openEnd + 1
        }
        var depth = 1
        var j = openEnd + 1
        while j < count {
            guard let lt = HTMLScanSupport.findByte(0x3C, in: base, from: j, count: count) else {
                return count
            }
            if lt + 1 < count && base[lt + 1] == 0x2F {
                let closeNameStart = lt + 2
                if HTMLScanSupport.matchesASCII(base, at: closeNameStart, count: count, lowercaseLiteral: name) {
                    let after = closeNameStart + name.count
                    if after < count && (base[after] == 0x3E || HTMLScanSupport.isASCIIWhitespace(base[after])) {
                        let closeEnd = HTMLScanSupport.findByte(0x3E, in: base, from: after, count: count).map { $0 + 1 } ?? count
                        depth -= 1
                        if depth == 0 { return closeEnd }
                        j = closeEnd
                        continue
                    }
                }
            } else if tag == .svg && matchTagName(base: base, at: lt + 1, count: count, tag: .svg) {
                if let nestedEnd = HTMLScanSupport.findByte(0x3E, in: base, from: lt + 4, count: count) {
                    if base[nestedEnd - 1] != 0x2F {
                        depth += 1
                    }
                    j = nestedEnd + 1
                    continue
                }
                return count
            }
            j = lt + 1
        }
        return count
    }

    private static func decodeEntity(base: UnsafePointer<UInt8>, from start: Int, count: Int) -> (Unicode.Scalar, Int)? {
        let maxEnd = min(count, start + 13)
        var semi = -1
        var j = start + 1
        while j < maxEnd {
            let c = base[j]
            if c == 0x3B {
                semi = j
                break
            }
            if c == 0x26 || c == 0x3C || HTMLScanSupport.isASCIIWhitespace(c) {
                return nil
            }
            j += 1
        }
        guard semi > start + 1 else { return nil }
        let bodyStart = start + 1
        let len = semi - bodyStart
        if base[bodyStart] == 0x23 {
            guard len >= 2 else { return nil }
            var value: UInt32 = 0
            if base[bodyStart + 1] == 0x78 || base[bodyStart + 1] == 0x58 {
                guard len >= 3 else { return nil }
                for idx in (bodyStart + 2)..<semi {
                    guard let digit = hexDigit(base[idx]) else { return nil }
                    value = value &* 16 &+ digit
                    if value > 0x10FFFF { return nil }
                }
            } else {
                for idx in (bodyStart + 1)..<semi {
                    let c = base[idx]
                    guard c >= 0x30 && c <= 0x39 else { return nil }
                    value = value &* 10 &+ UInt32(c - 0x30)
                    if value > 0x10FFFF { return nil }
                }
            }
            guard value > 0, let scalar = Unicode.Scalar(value) else { return nil }
            return (scalar, semi + 1)
        }

        switch len {
        case 2:
            if base[bodyStart] == 0x6C && base[bodyStart + 1] == 0x74 { return (Unicode.Scalar(0x3C), semi + 1) }
            if base[bodyStart] == 0x67 && base[bodyStart + 1] == 0x74 { return (Unicode.Scalar(0x3E), semi + 1) }
        case 3:
            if base[bodyStart] == 0x61 && base[bodyStart + 1] == 0x6D && base[bodyStart + 2] == 0x70 {
                return (Unicode.Scalar(0x26), semi + 1)
            }
        case 4:
            if base[bodyStart] == 0x71 && base[bodyStart + 1] == 0x75 && base[bodyStart + 2] == 0x6F && base[bodyStart + 3] == 0x74 {
                return (Unicode.Scalar(0x22), semi + 1)
            }
            if base[bodyStart] == 0x61 && base[bodyStart + 1] == 0x70 && base[bodyStart + 2] == 0x6F && base[bodyStart + 3] == 0x73 {
                return (Unicode.Scalar(0x27), semi + 1)
            }
            if base[bodyStart] == 0x6E && base[bodyStart + 1] == 0x62 && base[bodyStart + 2] == 0x73 && base[bodyStart + 3] == 0x70 {
                return (Unicode.Scalar(0xA0), semi + 1)
            }
        case 6:
            if base[bodyStart] == 0x68 && base[bodyStart + 1] == 0x65 && base[bodyStart + 2] == 0x6C
                && base[bodyStart + 3] == 0x6C && base[bodyStart + 4] == 0x69 && base[bodyStart + 5] == 0x70 {
                return (Unicode.Scalar(0x2026)!, semi + 1)
            }
        default:
            break
        }
        return nil
    }

    private static func hexDigit(_ byte: UInt8) -> UInt32? {
        if byte >= 0x30 && byte <= 0x39 { return UInt32(byte - 0x30) }
        if byte >= 0x41 && byte <= 0x46 { return UInt32(byte - 0x41 + 10) }
        if byte >= 0x61 && byte <= 0x66 { return UInt32(byte - 0x61 + 10) }
        return nil
    }

    private static func decodeUTF8Scalar(base: UnsafePointer<UInt8>, at index: Int, count: Int) -> (Unicode.Scalar, Int) {
        let b0 = base[index]
        if b0 >= 0xC2 && b0 <= 0xDF, index + 1 < count {
            let b1 = base[index + 1]
            if (b1 & 0xC0) == 0x80 {
                let code = (UInt32(b0 & 0x1F) << 6) | UInt32(b1 & 0x3F)
                if let scalar = Unicode.Scalar(code) { return (scalar, 2) }
            }
        } else if b0 >= 0xE0 && b0 <= 0xEF, index + 2 < count {
            let b1 = base[index + 1]
            let b2 = base[index + 2]
            if (b1 & 0xC0) == 0x80 && (b2 & 0xC0) == 0x80 {
                let code = (UInt32(b0 & 0x0F) << 12) | (UInt32(b1 & 0x3F) << 6) | UInt32(b2 & 0x3F)
                if code >= 0x800, let scalar = Unicode.Scalar(code) { return (scalar, 3) }
            }
        } else if b0 >= 0xF0 && b0 <= 0xF4, index + 3 < count {
            let b1 = base[index + 1]
            let b2 = base[index + 2]
            let b3 = base[index + 3]
            if (b1 & 0xC0) == 0x80 && (b2 & 0xC0) == 0x80 && (b3 & 0xC0) == 0x80 {
                let code = (UInt32(b0 & 0x07) << 18) | (UInt32(b1 & 0x3F) << 12)
                    | (UInt32(b2 & 0x3F) << 6) | UInt32(b3 & 0x3F)
                if code >= 0x10000 && code <= 0x10FFFF, let scalar = Unicode.Scalar(code) { return (scalar, 4) }
            }
        }
        return (Unicode.Scalar(0xFFFD)!, 1)
    }
}

private enum HTMLScanSupport {
    @inline(__always)
    static func lowerASCII(_ byte: UInt8) -> UInt8 {
        (byte >= 0x41 && byte <= 0x5A) ? (byte | 0x20) : byte
    }

    @inline(__always)
    static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || (byte >= 0x09 && byte <= 0x0D)
    }

    @inline(__always)
    static func findByte(_ target: UInt8, in base: UnsafePointer<UInt8>, from start: Int, count: Int) -> Int? {
        guard start < count else { return nil }
        guard let found = memchr(base + start, Int32(target), count - start) else { return nil }
        return UnsafePointer(found.assumingMemoryBound(to: UInt8.self)) - base
    }

    @inline(__always)
    static func matchesASCII(
        _ base: UnsafePointer<UInt8>,
        at start: Int,
        count: Int,
        lowercaseLiteral: [UInt8]
    ) -> Bool {
        let len = lowercaseLiteral.count
        guard start >= 0 && start + len <= count else { return false }
        for idx in 0..<len {
            if lowerASCII(base[start + idx]) != lowercaseLiteral[idx] {
                return false
            }
        }
        return true
    }
}
