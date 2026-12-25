import Foundation

struct AIConnectionTestResult: Equatable, Sendable {
    let message: String
    var isFailure = false

    static func success(_ message: String) -> AIConnectionTestResult {
        AIConnectionTestResult(message: message)
    }

    static func failure(_ message: String) -> AIConnectionTestResult {
        AIConnectionTestResult(message: message, isFailure: true)
    }
}

enum AIModelListResult: Equatable, Sendable {
    case loaded([AIModel])
    case failed(String)
}

enum AITransportError: Error, Equatable, Sendable {
    case configuration(String)
    case authentication
    case rateLimited
    case quotaExhausted
    case unavailable
    case timeout
    case interruptedStream
    case invalidResponse
    case unsupported
    case transient(String)

    var failureKind: AgentFailureKind {
        switch self {
        case .configuration: return .configuration
        case .authentication: return .configuration
        case .rateLimited: return .rateLimited
        case .quotaExhausted: return .rateLimited
        case .unavailable: return .unavailable
        case .timeout: return .transient
        case .interruptedStream: return .transient
        case .invalidResponse: return .transient
        case .unsupported: return .unsupported
        case .transient: return .transient
        }
    }

    var message: String {
        switch self {
        case let .configuration(message): return message
        case .authentication: return "The AI provider rejected the sign-in. Check the API key or account in Settings › AI."
        case .rateLimited: return "The AI provider is rate limiting requests. Try again in a minute."
        case .quotaExhausted: return "This AI account is out of quota. Check billing, or pick another model in Settings › AI."
        case .unavailable: return "Couldn't reach the AI provider. Check your connection or the endpoint in Settings › AI."
        case .timeout: return "The AI provider took too long to answer. Try again."
        case .interruptedStream: return "The AI provider disconnected before finishing the response. Try again."
        case .invalidResponse: return "The AI provider sent a reply Foundry couldn't read. Try again or pick another model."
        case .unsupported: return "This model can't do that. Pick another model in Settings › AI."
        case let .transient(message): return message
        }
    }
}

struct LiveTextStreamEmitter {
    private let onTextDelta: (@Sendable (String) -> Void)?
    private var pendingPrefix = ""
    private var mode: Mode = .undecided

    private enum Mode {
        case undecided
        case streaming
        case buffered
    }

    init(onTextDelta: (@Sendable (String) -> Void)?) {
        self.onTextDelta = onTextDelta
    }

    var didEmit: Bool { mode == .streaming }

    mutating func disableLiveEmission() {
        if mode == .undecided {
            mode = .buffered
            pendingPrefix = ""
        }
    }

    mutating func append(_ delta: String) {
        guard delta.isEmpty == false, let onTextDelta else { return }
        switch mode {
        case .streaming:
            onTextDelta(delta)
        case .buffered:
            return
        case .undecided:
            pendingPrefix += delta
            let trimmed = pendingPrefix.drop(while: { $0.isWhitespace || $0.isNewline })
            guard let first = trimmed.first else { return }
            if first == "{" || first == "[" {
                mode = .buffered
                pendingPrefix = ""
                return
            }
            if first == "`" {
                let marker = "```json"
                if trimmed.count < marker.count {
                    if marker.hasPrefix(trimmed) { return }
                } else if trimmed.hasPrefix(marker) {
                    mode = .buffered
                    pendingPrefix = ""
                    return
                }
            }
            mode = .streaming
            let toEmit = String(trimmed)
            pendingPrefix = ""
            if toEmit.isEmpty == false {
                onTextDelta(toEmit)
            }
        }
    }
}

enum AITransportSupport {
    private static let dataPrefixBytes: [UInt8] = Array("data:".utf8)
    private static let eventPrefixBytes: [UInt8] = Array("event:".utf8)
    private static let doneMarkerBytes: [UInt8] = Array("[DONE]".utf8)

    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 300
        return URLSession(configuration: configuration, delegate: AIProviderSessionDelegate(), delegateQueue: nil)
    }()

    static func endpoint(_ profile: AIProviderProfile, path: String) -> URL? {
        guard let rawEndpoint = profile.endpoint, let normalized = AIEndpointPolicy.normalized(rawEndpoint),
            var base = URL(string: normalized) else { return nil }
        if profile.kind == .openAI || profile.kind == .openAICompatible {
            let path = base.path.lowercased()
            if path.contains("/v1") == false { base.appendPathComponent("v1") }
        }
        return base.appendingPathComponent(path)
    }

    static func credential(_ profile: AIProviderProfile, store: AICredentialStore) throws -> AICredential? {
        try store.credential(for: profile.id)
    }

    static func apiKey(_ profile: AIProviderProfile, store: AICredentialStore) throws -> String? {
        guard profile.authentication == .apiKey || profile.authentication == .optionalAPIKey else { return nil }
        guard case let .apiKey(value)? = try credential(profile, store: store), value.isEmpty == false else { return nil }
        guard AIEndpointPolicy.allowsCredentials(profile.endpoint ?? "") else {
            throw AITransportError.configuration(
                "\(profile.name) uses plain HTTP, so Foundry won't send its API key. Use an HTTPS endpoint in Settings › AI.")
        }
        return value
    }

    static func requestData(_ request: URLRequest, timeout: Double) async throws -> (Data, HTTPURLResponse) {
        var request = request
        request.timeoutInterval = timeout
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw AITransportError.invalidResponse }
        return (data, http)
    }

    static func classify(_ response: HTTPURLResponse) -> AITransportError? {
        switch response.statusCode {
        case 200...299: return nil
        case 401, 403: return .authentication
        case 408, 504: return .timeout
        case 429: return .rateLimited
        case 402: return .quotaExhausted
        case 404: return .unsupported
        case 500...599: return .unavailable
        default: return .transient("Provider returned HTTP \(response.statusCode).")
        }
    }

    static func makeFailure(_ error: Error) -> AgentModelResponse {
        if let error = error as? AITransportError { return .failure(error.message, error.failureKind) }
        if error is CancellationError { return .failure("Cancelled", .cancelled) }
        if let urlError = error as? URLError {
            if urlError.code == .cancelled { return .failure("Cancelled", .cancelled) }
            if urlError.code == .timedOut { return .failure(AITransportError.timeout.message, .transient) }
        }
        return .failure("Provider request failed: \(error.localizedDescription)", .transient)
    }

    static func failureMessage(_ error: Error) -> String {
        if let error = error as? AITransportError { return error.message }
        if error is CancellationError { return "Cancelled" }
        if let urlError = error as? URLError {
            if urlError.code == .cancelled { return "Cancelled" }
            if urlError.code == .timedOut { return AITransportError.timeout.message }
        }
        return "Provider request failed: \(error.localizedDescription)"
    }

    static func toolDefinitions(_ tools: [AgentTool]) -> [[String: Any]] {
        tools.map { ["type": "function", "function": ["name": $0.name, "description": $0.description, "parameters": $0.parameters]] }
    }

    static func trimASCIIWhitespace<C: BidirectionalCollection>(_ slice: C) -> C.SubSequence where C.Element == UInt8 {
        var start = slice.startIndex
        var end = slice.endIndex
        while start < end, isASCIIWhitespace(slice[start]) {
            slice.formIndex(after: &start)
        }
        while end > start {
            let previous = slice.index(before: end)
            guard isASCIIWhitespace(slice[previous]) else { break }
            end = previous
        }
        return slice[start..<end]
    }

    static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0D || byte == 0x0A
    }

    static func hasPrefix<C: Collection>(_ slice: C, _ prefix: [UInt8]) -> Bool where C.Element == UInt8 {
        var sliceIndex = slice.startIndex
        for byte in prefix {
            guard sliceIndex < slice.endIndex, slice[sliceIndex] == byte else { return false }
            slice.formIndex(after: &sliceIndex)
        }
        return true
    }

    static func stripDataPrefix<C: BidirectionalCollection>(_ slice: C) -> C.SubSequence where C.Element == UInt8 {
        if hasPrefix(slice, dataPrefixBytes) {
            return trimASCIIWhitespace(slice.dropFirst(dataPrefixBytes.count))
        }
        return trimASCIIWhitespace(slice)
    }

    static func stripEventPrefix<C: BidirectionalCollection>(_ slice: C) -> C.SubSequence? where C.Element == UInt8 {
        guard hasPrefix(slice, eventPrefixBytes) else { return nil }
        return trimASCIIWhitespace(slice.dropFirst(eventPrefixBytes.count))
    }

    static func isDoneMarker<C: Collection>(_ slice: C) -> Bool where C.Element == UInt8 {
        slice.elementsEqual(doneMarkerBytes)
    }

    static func parseJSONObject<C: Collection>(utf8Bytes slice: C) -> [String: Any]? where C.Element == UInt8 {
        guard let first = slice.first, first == 0x7B else { return nil }
        if let result = slice.withContiguousStorageIfAvailable({ buffer -> [String: Any]? in
            guard let base = buffer.baseAddress, buffer.isEmpty == false else { return nil }
            let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: buffer.count, deallocator: .none)
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }) {
            return result
        }
        return try? JSONSerialization.jsonObject(with: Data(slice)) as? [String: Any]
    }

    static func forEachUTF8Line(in bytes: URLSession.AsyncBytes, body: (ArraySlice<UInt8>) -> Bool) async throws {
        var buffer: [UInt8] = []
        buffer.reserveCapacity(4096)
        for try await byte in bytes {
            if byte == 0x0A {
                let end = buffer.last == 0x0D ? buffer.count - 1 : buffer.count
                let shouldContinue = body(buffer[0..<end])
                buffer.removeAll(keepingCapacity: true)
                if shouldContinue == false { return }
            } else {
                buffer.append(byte)
            }
        }
        if buffer.isEmpty == false {
            let end = buffer.last == 0x0D ? buffer.count - 1 : buffer.count
            _ = body(buffer[0..<end])
        }
    }
}
