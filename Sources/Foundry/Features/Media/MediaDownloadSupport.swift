import Foundation
import FoundryServices
import os

final class YTDLPProgressParser: Sendable {
    private static let itemRegex = try! NSRegularExpression(pattern: #"Downloading item\s+(\d+)\s+of\s+(\d+)"#, options: [.caseInsensitive])
    private static let mergingRegex = try! NSRegularExpression(pattern: #"Merging formats into\s+[\"'](.+)[\"']"#, options: [.caseInsensitive])
    private static let downloadedRegex = try! NSRegularExpression(pattern: #"\[download\]\s+(.+)\s+has already been downloaded"#, options: [.caseInsensitive])
    private static let downloadingItemNeedle: [UInt8] = Array("downloading item".utf8)
    private static let destinationNeedle: [UInt8] = Array("Destination:".utf8)
    private static let mergingNeedle: [UInt8] = Array("merging formats into".utf8)
    private static let alreadyDownloadedNeedle: [UInt8] = Array("has already been downloaded".utf8)

    private static func containsASCIIExact(_ buf: UnsafeBufferPointer<UInt8>, needle: [UInt8]) -> Bool {
        let n = needle.count
        guard buf.count >= n else { return false }
        let first = needle[0]
        let limit = buf.count - n
        var i = 0
        while i <= limit {
            if buf[i] == first {
                var j = 1
                while j < n && buf[i + j] == needle[j] { j += 1 }
                if j == n { return true }
            }
            i += 1
        }
        return false
    }

    private static func containsASCIIInsensitive(_ buf: UnsafeBufferPointer<UInt8>, needle: [UInt8]) -> Bool {
        let n = needle.count
        guard buf.count >= n else { return false }
        let first = needle[0]
        let limit = buf.count - n
        var i = 0
        while i <= limit {
            if (buf[i] | 0x20) == first {
                var j = 1
                while j < n && (buf[i + j] | 0x20) == needle[j] { j += 1 }
                if j == n { return true }
            }
            i += 1
        }
        return false
    }
    private struct State {
        var title = "YouTube media"
        var currentItem: Int?
        var totalItems: Int?
    }

    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    func parse(_ line: String) -> MediaDownloadProgress? {
        var copy = line
        let scan = copy.withUTF8 { buf -> (hasPercent: Bool, hasDest: Bool, hasItem: Bool, hasMerge: Bool, hasAlready: Bool) in
            var hasPercent = false
            var hasColon = false
            var hasQuote = false
            var hasBracket = false
            for b in buf {
                if b == 0x25 { hasPercent = true }
                else if b == 0x3A { hasColon = true }
                else if b == 0x22 || b == 0x27 { hasQuote = true }
                else if b == 0x5B { hasBracket = true }
            }
            let hasItem = Self.containsASCIIInsensitive(buf, needle: Self.downloadingItemNeedle)
            let hasDest = hasColon && Self.containsASCIIExact(buf, needle: Self.destinationNeedle)
            let hasMerge = hasQuote && Self.containsASCIIInsensitive(buf, needle: Self.mergingNeedle)
            let hasAlready = hasBracket && Self.containsASCIIInsensitive(buf, needle: Self.alreadyDownloadedNeedle)
            return (hasPercent, hasDest, hasItem, hasMerge, hasAlready)
        }

        guard scan.hasPercent || scan.hasDest || scan.hasItem || scan.hasMerge || scan.hasAlready else { return nil }

        return state.withLock { state in
            if scan.hasItem, let itemMatch = Self.match(Self.itemRegex, in: line) {
                state.currentItem = Int(itemMatch[0])
                state.totalItems = Int(itemMatch[1])
                return makeProgress(state, message: "Downloading item \(itemMatch[0]) of \(itemMatch[1])")
            }

            if scan.hasDest, let destinationRange = line.range(of: "Destination:") {
                let nextTitle = line[destinationRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                if nextTitle.isEmpty == false { state.title = Self.displayName(nextTitle) }
                return makeProgress(state, message: "Downloading \(state.title)")
            }

            if scan.hasMerge, let merged = Self.match(Self.mergingRegex, in: line)?.first {
                state.title = Self.displayName(merged)
                return makeProgress(state, message: "Finishing \(state.title)")
            }

            if scan.hasAlready, let existing = Self.match(Self.downloadedRegex, in: line)?.first {
                state.title = Self.displayName(existing)
                return makeProgress(state, message: "Already downloaded")
            }

            guard scan.hasPercent, let parsed = Self.parseProgressUTF8(line) else { return nil }
            let totalBytes = parsed.totalBytes.map(Int64.init)
            let bytesReceived = parsed.totalBytes.map { Int64($0 * parsed.percent / 100) } ?? 0
            return MediaDownloadProgress(
                phase: .downloading,
                title: state.title,
                message: "Downloading",
                bytesReceived: bytesReceived,
                totalBytes: totalBytes,
                fractionCompletedOverride: min(max(parsed.percent / 100, 0), 1),
                speedBytesPerSecond: parsed.speed,
                estimatedTimeRemaining: parsed.eta,
                currentItem: state.currentItem,
                totalItems: state.totalItems
            )
        }
    }

    private func makeProgress(_ state: State, message: String) -> MediaDownloadProgress {
        MediaDownloadProgress(
            phase: .downloading,
            title: state.title,
            message: message,
            bytesReceived: 0,
            totalBytes: nil,
            fractionCompletedOverride: nil,
            speedBytesPerSecond: nil,
            estimatedTimeRemaining: nil,
            currentItem: state.currentItem,
            totalItems: state.totalItems
        )
    }

    private static func match(_ regex: NSRegularExpression, in value: String) -> [String]? {
        guard let match = regex.firstMatch(in: value, range: NSRange(value.startIndex..<value.endIndex, in: value)) else { return nil }
        return (1..<match.numberOfRanges).map { index in
            guard let range = Range(match.range(at: index), in: value) else { return "" }
            return String(value[range])
        }
    }

    private struct ParsedProgress {
        let percent: Double
        let totalBytes: Double?
        let speed: Double?
        let eta: TimeInterval?
    }

    private static func parseProgressUTF8(_ line: String) -> ParsedProgress? {
        var str = line
        return str.withUTF8 { buf -> ParsedProgress? in
            let count = buf.count
            var percent: Double?
            var totalBytes: Double?
            var speed: Double?
            var eta: TimeInterval?

            var i = 0
            while i < count {
                let b = buf[i]
                if percent == nil, b == 0x25 { // '%'
                    var start = i
                    var seenDot = false
                    while start > 0 {
                        let prev = buf[start - 1]
                        if prev >= 0x30 && prev <= 0x39 {
                            start -= 1
                        } else if prev == 0x2E && seenDot == false && start < i {
                            seenDot = true
                            start -= 1
                        } else {
                            break
                        }
                    }
                    if start < i && buf[start] != 0x2E {
                        percent = parseDecimal(buf, start: start, end: i)
                    }
                    i += 1
                    continue
                }

                let lower = b | 0x20
                if totalBytes == nil, lower == 0x6F, i + 2 < count, (buf[i + 1] | 0x20) == 0x66, isASCIIWhitespace(buf[i + 2]) {
                    var pos = skipASCIIWhitespace(buf, from: i + 2)
                    if pos < count && buf[pos] == 0x7E { // '~'
                        pos = skipASCIIWhitespace(buf, from: pos + 1)
                    }
                    if let parsed = parseByteValue(buf, from: pos, requirePerSecond: false) {
                        totalBytes = parsed.value
                        i = parsed.nextIndex
                        continue
                    }
                } else if speed == nil, lower == 0x61, i + 2 < count, (buf[i + 1] | 0x20) == 0x74, isASCIIWhitespace(buf[i + 2]) {
                    let pos = skipASCIIWhitespace(buf, from: i + 2)
                    if let parsed = parseByteValue(buf, from: pos, requirePerSecond: true) {
                        speed = parsed.value
                        i = parsed.nextIndex
                        continue
                    }
                } else if eta == nil, lower == 0x65, i + 3 < count, (buf[i + 1] | 0x20) == 0x74, (buf[i + 2] | 0x20) == 0x61,
                          isASCIIWhitespace(buf[i + 3]) {
                    let pos = skipASCIIWhitespace(buf, from: i + 3)
                    if let parsed = parseDurationUTF8(buf, from: pos) {
                        eta = parsed.value
                        i = parsed.nextIndex
                        continue
                    }
                }
                i += 1
            }

            guard let percent else { return nil }
            return ParsedProgress(percent: percent, totalBytes: totalBytes, speed: speed, eta: eta)
        }
    }

    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    private static func skipASCIIWhitespace(_ buf: UnsafeBufferPointer<UInt8>, from start: Int) -> Int {
        var i = start
        while i < buf.count && isASCIIWhitespace(buf[i]) { i += 1 }
        return i
    }

    private static func parseDecimal(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Double? {
        guard start < end else { return nil }
        var intPart = 0.0
        var fracPart = 0.0
        var fracScale = 1.0
        var inFrac = false
        var hasDigits = false
        for idx in start..<end {
            let b = buf[idx]
            if b >= 0x30 && b <= 0x39 {
                hasDigits = true
                let d = Double(b - 0x30)
                if inFrac {
                    fracPart = fracPart * 10 + d
                    fracScale *= 10
                } else {
                    intPart = intPart * 10 + d
                }
            } else if b == 0x2E && inFrac == false {
                inFrac = true
            } else {
                return nil
            }
        }
        guard hasDigits else { return nil }
        return inFrac ? intPart + fracPart / fracScale : intPart
    }

    private static func parseByteValue(
        _ buf: UnsafeBufferPointer<UInt8>,
        from start: Int,
        requirePerSecond: Bool
    ) -> (value: Double, nextIndex: Int)? {
        let count = buf.count
        var i = start
        while i < count && buf[i] >= 0x30 && buf[i] <= 0x39 { i += 1 }
        guard i > start else { return nil }
        if i + 1 < count && buf[i] == 0x2E && buf[i + 1] >= 0x30 && buf[i + 1] <= 0x39 {
            i += 1
            while i < count && buf[i] >= 0x30 && buf[i] <= 0x39 { i += 1 }
        }
        guard let number = parseDecimal(buf, start: start, end: i) else { return nil }
        let unitStart = skipASCIIWhitespace(buf, from: i)
        guard unitStart < count else { return nil }
        let u0 = buf[unitStart] | 0x20
        let multiplier: Double
        let unitEnd: Int
        if u0 == 0x62 { // 'b'
            multiplier = 1
            unitEnd = unitStart + 1
        } else if unitStart + 2 < count, (buf[unitStart + 1] | 0x20) == 0x69, (buf[unitStart + 2] | 0x20) == 0x62 {
            switch u0 {
            case 0x6B: multiplier = 1_024
            case 0x6D: multiplier = 1_048_576
            case 0x67: multiplier = 1_073_741_824
            case 0x74: multiplier = 1_099_511_627_776
            default: return nil
            }
            unitEnd = unitStart + 3
        } else {
            return nil
        }
        if requirePerSecond {
            guard unitEnd + 1 < count, buf[unitEnd] == 0x2F, (buf[unitEnd + 1] | 0x20) == 0x73 else { return nil }
            return (number * multiplier, unitEnd + 2)
        }
        return (number * multiplier, unitEnd)
    }

    private static func parseDurationUTF8(_ buf: UnsafeBufferPointer<UInt8>, from start: Int) -> (value: TimeInterval, nextIndex: Int)? {
        let count = buf.count
        var i = start
        var total = 0.0
        var current = 0.0
        var hasPartDigits = false
        var parts = 0
        while i < count {
            let b = buf[i]
            if b >= 0x30 && b <= 0x39 {
                current = current * 10 + Double(b - 0x30)
                hasPartDigits = true
            } else if b == 0x3A {
                if hasPartDigits {
                    total = total * 60 + current
                    current = 0
                    hasPartDigits = false
                    parts += 1
                }
            } else {
                break
            }
            i += 1
        }
        if hasPartDigits {
            total = total * 60 + current
            parts += 1
        }
        guard parts > 0 else { return nil }
        return (total, i)
    }

    private static func displayName(_ value: String) -> String {
        let unquoted = value.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        return unquoted.hasPrefix("/") ? URL(fileURLWithPath: unquoted).lastPathComponent : unquoted
    }
}

final class MediaProgressThrottle: Sendable {
    private let clock = ContinuousClock()
    private let lastReportedAt = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)

    func shouldReport(_ progress: MediaDownloadProgress) -> Bool {
        let now = clock.now
        return lastReportedAt.withLock { lastReportedAt in
            let isSignificant = progress.phase != .downloading
                || progress.message != "Downloading"
                || progress.fractionCompleted == 1
            if isSignificant == false,
               let lastReportedAt,
               lastReportedAt.duration(to: now) < .milliseconds(100) {
                return false
            }
            lastReportedAt = now
            return true
        }
    }
}

actor YTDLPInstallGate {
    private var task: Task<String, Error>?

    func install(_ operation: @escaping @Sendable () async throws -> String) async throws -> String {
        if let task { return try await task.value }
        let task = Task { try await operation() }
        self.task = task
        defer { self.task = nil }
        return try await task.value
    }
}

enum MediaDownloadError: LocalizedError, Equatable {
    case invalidURL
    case youtubeDependencyMissing
    case cobaltResponseInvalid
    case cobaltDidNotReturnFile
    case retryable(String)
    case message(String)

    var isRetryable: Bool {
        switch self {
        case .retryable, .cobaltResponseInvalid, .cobaltDidNotReturnFile: true
        default: false
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalidURL: "That isn't a link Foundry can download"
        case .youtubeDependencyMissing: "yt-dlp is missing and Homebrew was not found"
        case .cobaltResponseInvalid: "Cobalt returned an invalid response"
        case .cobaltDidNotReturnFile: "Cobalt did not return a downloadable file"
        case let .retryable(message): message
        case let .message(message): message
        }
    }
}
