import Darwin
import Foundation
import os
import XCTest
@testable import Foundry
import FoundryServices

final class AIStreamingAndStoreTests: XCTestCase {
    // MARK: - Local Loopback TCP/HTTP Mock Server

    private final class LoopbackHTTPServer: @unchecked Sendable {
        typealias Handler = @Sendable (Int32, String) -> Void

        let port: UInt16
        private let listenFD: Int32
        private let stopFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
        private let activeFDs = OSAllocatedUnfairLock<Set<Int32>>(initialState: [])
        private let queue = DispatchQueue(label: "com.hridya.foundry.test-sse-server", attributes: .concurrent)

        init(handler: @escaping Handler) throws {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

            let bindResult = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindResult == 0 else {
                Darwin.close(fd)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            guard Darwin.listen(fd, 16) == 0 else {
                Darwin.close(fd)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }

            var boundAddr = sockaddr_in()
            var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &boundAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.getsockname(fd, $0, &boundLen)
                }
            }
            self.port = UInt16(bigEndian: boundAddr.sin_port)
            self.listenFD = fd

            queue.async { [weak self] in
                while let self, self.stopFlag.withLock({ $0 }) == false {
                    var clientAddr = sockaddr_in()
                    var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                    let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            Darwin.accept(fd, $0, &clientLen)
                        }
                    }
                    guard clientFD >= 0 else { continue }
                    var noDelay: Int32 = 1
                    setsockopt(clientFD, IPPROTO_TCP, TCP_NODELAY, &noDelay, socklen_t(MemoryLayout<Int32>.size))
                    var noSigPipe: Int32 = 1
                    setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                    self.activeFDs.withLock { _ = $0.insert(clientFD) }
                    self.queue.async {
                        defer {
                            self.activeFDs.withLock { _ = $0.remove(clientFD) }
                            Darwin.close(clientFD)
                        }
                        let request = Self.readRequest(fd: clientFD)
                        handler(clientFD, request)
                    }
                }
            }
        }

        func stop() {
            stopFlag.withLock { $0 = true }
            Darwin.shutdown(listenFD, SHUT_RDWR)
            Darwin.close(listenFD)
            let fds = activeFDs.withLock { set -> [Int32] in
                let copy = Array(set)
                set.removeAll()
                return copy
            }
            for fd in fds {
                Darwin.shutdown(fd, SHUT_RDWR)
                Darwin.close(fd)
            }
        }

        static func sendAll(fd: Int32, text: String) {
            let bytes = Array(text.utf8)
            var sent = 0
            while sent < bytes.count {
                let n = bytes.withUnsafeBytes { ptr in
                    Darwin.send(fd, ptr.baseAddress!.advanced(by: sent), bytes.count - sent, 0)
                }
                if n <= 0 { break }
                sent += n
            }
        }

        static func sendChunk(fd: Int32, text: String) {
            let hex = String(text.utf8.count, radix: 16)
            sendAll(fd: fd, text: "\(hex)\r\n\(text)\r\n")
        }

        static func sendFinalChunk(fd: Int32) {
            sendAll(fd: fd, text: "0\r\n\r\n")
        }

        static func sendReset(fd: Int32) {
            var lingerOpt = linger(l_onoff: 1, l_linger: 0)
            setsockopt(fd, SOL_SOCKET, SO_LINGER, &lingerOpt, socklen_t(MemoryLayout<linger>.size))
            Darwin.close(fd)
        }

        private static func readRequest(fd: Int32) -> String {
            var buffer = [UInt8](repeating: 0, count: 4096)
            var collected = Data()
            var headerEnd: Int?
            var contentLength = 0
            while true {
                let n = Darwin.recv(fd, &buffer, buffer.count, 0)
                if n <= 0 { break }
                collected.append(contentsOf: buffer[0..<n])
                if headerEnd == nil, let range = collected.range(of: Data("\r\n\r\n".utf8)) {
                    headerEnd = range.upperBound
                    if let header = String(data: collected[..<range.lowerBound], encoding: .utf8) {
                        for line in header.split(separator: "\r\n") where line.lowercased().hasPrefix("content-length:") {
                            contentLength = Int(line.dropFirst(15).trimmingCharacters(in: .whitespaces)) ?? 0
                        }
                    }
                }
                if let end = headerEnd, collected.count >= end + contentLength { break }
            }
            return String(decoding: collected, as: UTF8.self)
        }
    }

    private struct StaticCredentialStore: AICredentialStore {
        let key: String
        func credential(for profileID: UUID) throws -> AICredential? { .apiKey(key) }
        func save(_ credential: AICredential, for profileID: UUID) throws {}
        func delete(for profileID: UUID) throws {}
    }

    // MARK: - Live Streaming & TTFT Tests

    func testOpenAILiveStreamingEmitsDeltasBeforeStreamEnds() async throws {
        let server = try LoopbackHTTPServer { fd, _ in
            LoopbackHTTPServer.sendAll(
                fd: fd,
                text: "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
            )
            for idx in 0..<10 {
                LoopbackHTTPServer.sendChunk(
                    fd: fd,
                    text: "data: {\"choices\":[{\"delta\":{\"content\":\"tok\(idx) \"}}]}\n\n"
                )
                usleep(25_000)
            }
            LoopbackHTTPServer.sendChunk(fd: fd, text: "data: [DONE]\n\n")
            LoopbackHTTPServer.sendFinalChunk(fd: fd)
        }
        defer { server.stop() }

        let profile = AIProviderProfile(
            name: "Local OpenAI",
            kind: .openAICompatible,
            authentication: .none,
            endpoint: "http://127.0.0.1:\(server.port)/v1",
            model: "test-model"
        )
        let start = ContinuousClock.now
        let metrics = OSAllocatedUnfairLock<(firstDelta: Duration?, deltas: [String])>(initialState: (nil, []))

        let response = await OpenAICompatibleTransport.respond(
            profile: profile,
            messages: [["role": "user", "content": "hi"]],
            tools: [],
            credentials: StaticCredentialStore(key: "k")
        ) { delta in
            let elapsed = start.duration(to: .now)
            metrics.withLock { state in
                if state.firstDelta == nil { state.firstDelta = elapsed }
                state.deltas.append(delta)
            }
        }
        let total = start.duration(to: .now)
        let recorded = metrics.withLock { $0 }

        guard case let .final(text) = response else { return XCTFail("Expected .final, got \(response)") }
        XCTAssertEqual(recorded.deltas.count, 10)
        XCTAssertEqual(recorded.deltas.joined().trimmingCharacters(in: .whitespaces), text)
        let ttft = try XCTUnwrap(recorded.firstDelta)
        XCTAssertLessThan(ttft, total / 2, "First delta (\(ttft)) should arrive well before EOF (\(total))")
    }

    func testAIProviderStreamStreamsLiveWithoutDuplicatingFinalText() async throws {
        let server = try LoopbackHTTPServer { fd, _ in
            LoopbackHTTPServer.sendAll(
                fd: fd,
                text: "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
            )
            for word in ["Hello", " ", "live", " ", "world"] {
                LoopbackHTTPServer.sendChunk(
                    fd: fd,
                    text: "data: {\"choices\":[{\"delta\":{\"content\":\"\(word)\"}}]}\n\n"
                )
                usleep(15_000)
            }
            LoopbackHTTPServer.sendChunk(fd: fd, text: "data: [DONE]\n\n")
            LoopbackHTTPServer.sendFinalChunk(fd: fd)
        }
        defer { server.stop() }

        let configURL = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-live-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: configURL) }
        let config = ConfigService(diagnostics: DiagnosticsService(), url: configURL)
        let profile = AIProviderProfile(
            name: "Local",
            kind: .openAICompatible,
            authentication: .none,
            endpoint: "http://127.0.0.1:\(server.port)/v1",
            model: "test-model"
        )
        var ai = config.current.ai
        ai.profiles = [profile]
        ai.defaultProfileID = profile.id
        ai.fallbackProfileIDs = []
        try config.updateAIConfig(ai)

        let provider = AIProvider(config: config, diagnostics: DiagnosticsService())
        var deltas: [String] = []
        var completed = false
        for await event in provider.stream(prompt: "say hi", profileID: profile.id) {
            switch event {
            case let .textDelta(chunk): deltas.append(chunk)
            case .completed: completed = true
            case let .failed(message): XCTFail("Unexpected failure: \(message)")
            default: break
            }
        }
        XCTAssertTrue(completed)
        XCTAssertEqual(deltas.count, 5)
        XCTAssertEqual(deltas.joined(), "Hello live world")
    }

    func testStructuredJSONProtocolTurnStaysBufferedForDecoder() async throws {
        let emitted = OSAllocatedUnfairLock<[String]>(initialState: [])
        let response = try await OpenAICompatibleTransport.decodeStream(lines: Self.asyncLines([
            #"data: {"choices":[{"delta":{"content":"{\"type\":\"final\","}}]}"#,
            #"data: {"choices":[{"delta":{"content":"\"content\":\"42\"}"}}]}"#,
            "data: [DONE]"
        ])) { delta in
            emitted.withLock { $0.append(delta) }
        }

        XCTAssertTrue(emitted.withLock { $0.isEmpty }, "Structured JSON should remain buffered")
        guard case let .final(text) = response else { return XCTFail("Expected .final, got \(response)") }
        XCTAssertEqual(text, "42")
    }

    func testAnthropicLiveStreamingAndMidStreamDropDetection() async throws {
        let liveServer = try LoopbackHTTPServer { fd, _ in
            LoopbackHTTPServer.sendAll(
                fd: fd,
                text: "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
            )
            for idx in 0..<5 {
                LoopbackHTTPServer.sendChunk(
                    fd: fd,
                    text: "event: content_block_delta\ndata: {\"index\":0,\"delta\":{\"text\":\"a\(idx)\"}}\n\n"
                )
                usleep(15_000)
            }
            LoopbackHTTPServer.sendChunk(fd: fd, text: "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n")
            LoopbackHTTPServer.sendFinalChunk(fd: fd)
        }
        defer { liveServer.stop() }

        let profile = AIProviderProfile(
            name: "Anthropic Local",
            kind: .anthropic,
            authentication: .apiKey,
            endpoint: "http://127.0.0.1:\(liveServer.port)/v1",
            model: "claude"
        )
        let deltas = OSAllocatedUnfairLock<[String]>(initialState: [])
        let ok = await AnthropicTransport.respond(
            profile: profile,
            messages: [["role": "user", "content": "hi"]],
            tools: [],
            credentials: StaticCredentialStore(key: "sk-ant")
        ) { delta in
            deltas.withLock { $0.append(delta) }
        }
        guard case let .final(text) = ok else { return XCTFail("Expected .final, got \(ok)") }
        XCTAssertEqual(deltas.withLock { $0 }, ["a0", "a1", "a2", "a3", "a4"])
        XCTAssertEqual(text, "a0a1a2a3a4")

        // Truncated stream (FIN without message_stop or stop_reason)
        let dropServer = try LoopbackHTTPServer { fd, _ in
            LoopbackHTTPServer.sendAll(
                fd: fd,
                text: "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"
            )
            LoopbackHTTPServer.sendAll(
                fd: fd,
                text: "event: content_block_delta\ndata: {\"index\":0,\"delta\":{\"text\":\"partial\"}}\n\n"
            )
        }
        defer { dropServer.stop() }

        let dropProfile = AIProviderProfile(
            name: "Anthropic Drop",
            kind: .anthropic,
            authentication: .apiKey,
            endpoint: "http://127.0.0.1:\(dropServer.port)/v1",
            model: "claude"
        )
        let truncated = await AnthropicTransport.respond(
            profile: dropProfile,
            messages: [["role": "user", "content": "hi"]],
            tools: [],
            credentials: StaticCredentialStore(key: "sk-ant")
        )
        guard case let .failure(_, kind) = truncated else { return XCTFail("Expected failure on truncated stream, got \(truncated)") }
        XCTAssertEqual(kind, .transient)
    }

    func testGeminiLiveStreamingAndMidStreamDropDetection() async throws {
        let liveServer = try LoopbackHTTPServer { fd, _ in
            LoopbackHTTPServer.sendAll(
                fd: fd,
                text: "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
            )
            for idx in 0..<4 {
                let finish = idx == 3 ? ",\"finishReason\":\"STOP\"" : ""
                LoopbackHTTPServer.sendChunk(
                    fd: fd,
                    text: "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"g\(idx)\"}]}\(finish)}]}\n\n"
                )
                usleep(15_000)
            }
            LoopbackHTTPServer.sendFinalChunk(fd: fd)
        }
        defer { liveServer.stop() }

        let profile = AIProviderProfile(
            name: "Gemini Local",
            kind: .gemini,
            authentication: .apiKey,
            endpoint: "http://127.0.0.1:\(liveServer.port)/v1beta",
            model: "gemini-2.0-flash"
        )
        let deltas = OSAllocatedUnfairLock<[String]>(initialState: [])
        let ok = await GeminiTransport.respond(
            profile: profile,
            messages: [["role": "user", "content": "hi"]],
            tools: [],
            credentials: StaticCredentialStore(key: "gem-key")
        ) { delta in
            deltas.withLock { $0.append(delta) }
        }
        guard case let .final(text) = ok else { return XCTFail("Expected .final, got \(ok)") }
        XCTAssertEqual(deltas.withLock { $0 }, ["g0", "g1", "g2", "g3"])
        XCTAssertEqual(text, "g0g1g2g3")

        let dropServer = try LoopbackHTTPServer { fd, _ in
            LoopbackHTTPServer.sendAll(
                fd: fd,
                text: "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"
            )
            LoopbackHTTPServer.sendAll(
                fd: fd,
                text: "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"partial\"}]}}]}\n\n"
            )
        }
        defer { dropServer.stop() }

        let dropProfile = AIProviderProfile(
            name: "Gemini Drop",
            kind: .gemini,
            authentication: .apiKey,
            endpoint: "http://127.0.0.1:\(dropServer.port)/v1beta",
            model: "gemini-2.0-flash"
        )
        let truncated = await GeminiTransport.respond(
            profile: dropProfile,
            messages: [["role": "user", "content": "hi"]],
            tools: [],
            credentials: StaticCredentialStore(key: "gem-key")
        )
        guard case let .failure(_, kind) = truncated else { return XCTFail("Expected failure on truncated stream, got \(truncated)") }
        XCTAssertEqual(kind, .transient)
    }

    func testOllamaLiveStreamingAndMidStreamDropDetection() async throws {
        let liveServer = try LoopbackHTTPServer { fd, _ in
            LoopbackHTTPServer.sendAll(
                fd: fd,
                text: "HTTP/1.1 200 OK\r\nContent-Type: application/x-ndjson\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
            )
            for idx in 0..<4 {
                LoopbackHTTPServer.sendChunk(fd: fd, text: "{\"message\":{\"content\":\"o\(idx)\"},\"done\":false}\n")
                usleep(15_000)
            }
            LoopbackHTTPServer.sendChunk(fd: fd, text: "{\"message\":{\"content\":\"\"},\"done\":true}\n")
            LoopbackHTTPServer.sendFinalChunk(fd: fd)
        }
        defer { liveServer.stop() }

        let deltas = OSAllocatedUnfairLock<[String]>(initialState: [])
        let ok = await OllamaAgentClient.respond(
            host: "http://127.0.0.1:\(liveServer.port)",
            model: "llama3.1",
            messages: [["role": "user", "content": "hi"]],
            tools: [],
            timeoutSeconds: 5
        ) { delta in
            deltas.withLock { $0.append(delta) }
        }
        guard case let .final(text) = ok else { return XCTFail("Expected .final, got \(ok)") }
        XCTAssertEqual(deltas.withLock { $0 }, ["o0", "o1", "o2", "o3"])
        XCTAssertEqual(text, "o0o1o2o3")

        let dropServer = try LoopbackHTTPServer { fd, _ in
            LoopbackHTTPServer.sendAll(
                fd: fd,
                text: "HTTP/1.1 200 OK\r\nContent-Type: application/x-ndjson\r\nConnection: close\r\n\r\n"
            )
            LoopbackHTTPServer.sendAll(fd: fd, text: "{\"message\":{\"content\":\"half\"},\"done\":false}\n")
        }
        defer { dropServer.stop() }

        let truncated = await OllamaAgentClient.respond(
            host: "http://127.0.0.1:\(dropServer.port)",
            model: "llama3.1",
            messages: [["role": "user", "content": "hi"]],
            tools: [],
            timeoutSeconds: 5
        )
        guard case let .failure(_, kind) = truncated else { return XCTFail("Expected failure on truncated stream, got \(truncated)") }
        XCTAssertEqual(kind, .transient)
    }

    func testCodexStreamEmitsLiveDeltasAndDetectsTruncation() async throws {
        let deltas = OSAllocatedUnfairLock<[String]>(initialState: [])
        let ok = try await OpenAICodexTransport.decodeStream(lines: Self.asyncLines([
            #"data: {"type":"response.output_text.delta","delta":"Hello "}"#,
            #"data: {"type":"response.output_text.delta","delta":"Codex"}"#,
            #"data: {"type":"response.completed"}"#
        ])) { delta in
            deltas.withLock { $0.append(delta) }
        }
        guard case let .final(text) = ok else { return XCTFail("Expected .final, got \(ok)") }
        XCTAssertEqual(deltas.withLock { $0 }, ["Hello ", "Codex"])
        XCTAssertEqual(text, "Hello Codex")

        let truncated = try await OpenAICodexTransport.decodeStream(lines: Self.asyncLines([
            #"data: {"type":"response.output_text.delta","delta":"Partial"}"#
        ]))
        guard case let .failure(_, kind) = truncated else { return XCTFail("Expected failure on truncated Codex stream, got \(truncated)") }
        XCTAssertEqual(kind, .transient)
    }

    // MARK: - Bad Network: Hung Socket, FIN/RST Drops, Cancellation

    func testHungSocketHonorsProfileTimeoutSeconds() async throws {
        let release = DispatchSemaphore(value: 0)
        let server = try LoopbackHTTPServer { _, _ in
            _ = release.wait(timeout: .now() + 10)
        }
        defer {
            release.signal()
            server.stop()
        }

        let profile = AIProviderProfile(
            name: "Hung OpenAI",
            kind: .openAICompatible,
            authentication: .none,
            endpoint: "http://127.0.0.1:\(server.port)/v1",
            model: "m",
            requestOptions: AIRequestOptions(timeoutSeconds: 0.5, temperature: nil, maxOutputTokens: nil, reasoningEffort: nil)
        )
        let start = ContinuousClock.now
        let response = await OpenAICompatibleTransport.respond(
            profile: profile,
            messages: [["role": "user", "content": "hi"]],
            tools: [],
            credentials: StaticCredentialStore(key: "k")
        )
        let elapsed = start.duration(to: .now)
        guard case let .failure(_, kind) = response else { return XCTFail("Expected timeout failure, got \(response)") }
        XCTAssertEqual(kind, .transient)
        XCTAssertLessThan(elapsed, .seconds(3), "Hung socket should honor timeoutSeconds (elapsed: \(elapsed))")
    }

    func testMidStreamFINAndRSTSurfaceTransientFailures() async throws {
        // Silent FIN without [DONE] or finish_reason
        let finServer = try LoopbackHTTPServer { fd, _ in
            LoopbackHTTPServer.sendAll(
                fd: fd,
                text: "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"
            )
            LoopbackHTTPServer.sendAll(fd: fd, text: "data: {\"choices\":[{\"delta\":{\"content\":\"cut off\"}}]}\n\n")
        }
        defer { finServer.stop() }

        let finProfile = AIProviderProfile(
            name: "FIN",
            kind: .openAI,
            authentication: .none,
            endpoint: "http://127.0.0.1:\(finServer.port)/v1",
            model: "m"
        )
        let finResponse = await OpenAICompatibleTransport.respond(
            profile: finProfile,
            messages: [["role": "user", "content": "hi"]],
            tools: [],
            credentials: StaticCredentialStore(key: "k")
        )
        guard case let .failure(_, finKind) = finResponse else { return XCTFail("Expected failure on FIN truncation, got \(finResponse)") }
        XCTAssertEqual(finKind, .transient)

        // Many compatible servers close a finished stream without any marker.
        var unmarkedProfile = finProfile
        unmarkedProfile.kind = .openAICompatible
        let unmarked = await OpenAICompatibleTransport.respond(
            profile: unmarkedProfile,
            messages: [["role": "user", "content": "hi"]],
            tools: [],
            credentials: StaticCredentialStore(key: "k")
        )
        guard case .final("cut off") = unmarked else { return XCTFail("Expected the text, got \(unmarked)") }

        // Mid-stream TCP RST
        let rstServer = try LoopbackHTTPServer { fd, _ in
            LoopbackHTTPServer.sendAll(
                fd: fd,
                text: "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n"
            )
            LoopbackHTTPServer.sendChunk(fd: fd, text: "data: {\"choices\":[{\"delta\":{\"content\":\"boom\"}}]}\n\n")
            usleep(10_000)
            LoopbackHTTPServer.sendReset(fd: fd)
        }
        defer { rstServer.stop() }

        let rstProfile = AIProviderProfile(
            name: "RST",
            kind: .openAICompatible,
            authentication: .none,
            endpoint: "http://127.0.0.1:\(rstServer.port)/v1",
            model: "m"
        )
        let rstResponse = await OpenAICompatibleTransport.respond(
            profile: rstProfile,
            messages: [["role": "user", "content": "hi"]],
            tools: [],
            credentials: StaticCredentialStore(key: "k")
        )
        guard case let .failure(_, rstKind) = rstResponse else { return XCTFail("Expected failure on RST drop, got \(rstResponse)") }
        XCTAssertEqual(rstKind, .transient)
    }

    func testTaskCancellationAndURLErrorCancelledMapToCancelled() async throws {
        guard case let .failure(_, kind) = AITransportSupport.makeFailure(URLError(.cancelled)) else {
            return XCTFail("Expected failure")
        }
        XCTAssertEqual(kind, .cancelled)
        XCTAssertEqual(AITransportSupport.session.configuration.timeoutIntervalForRequest, 60)
        XCTAssertGreaterThan(AITransportSupport.session.configuration.timeoutIntervalForResource, 86_400, "long answers must not be cut off")
        XCTAssertEqual(CodexOAuthHTTP.session.configuration.timeoutIntervalForRequest, 60)
        XCTAssertGreaterThan(CodexOAuthHTTP.session.configuration.timeoutIntervalForResource, 86_400, "long answers must not be cut off")

        let release = DispatchSemaphore(value: 0)
        let server = try LoopbackHTTPServer { _, _ in
            _ = release.wait(timeout: .now() + 10)
        }
        defer {
            release.signal()
            server.stop()
        }

        let profile = AIProviderProfile(
            name: "Cancelable",
            kind: .openAICompatible,
            authentication: .none,
            endpoint: "http://127.0.0.1:\(server.port)/v1",
            model: "m"
        )
        let start = ContinuousClock.now
        let task = Task {
            await OpenAICompatibleTransport.respond(
                profile: profile,
                messages: [["role": "user", "content": "hi"]],
                tools: [],
                credentials: StaticCredentialStore(key: "k")
            )
        }
        try await Task.sleep(for: .milliseconds(80))
        task.cancel()
        let response = await task.value
        let elapsed = start.duration(to: .now)
        guard case let .failure(_, cancelKind) = response else { return XCTFail("Expected cancelled failure, got \(response)") }
        XCTAssertEqual(cancelKind, .cancelled)
        XCTAssertLessThan(elapsed, .seconds(2))
    }

    // MARK: - Block-Split Markdown & Lazy Load Tests

    func testMarkdownBlocksSplitParagraphsWithoutBreakingFencedCodeBlocks() {
        let closed = """
        First paragraph.

        ```swift
        func a() {}

        func b() {}
        ```

        Final paragraph.
        """
        XCTAssertEqual(
            AIMarkdownBlocks.split(closed),
            [
                "First paragraph.",
                "```swift\nfunc a() {}\n\nfunc b() {}\n```",
                "Final paragraph."
            ]
        )

        let openStreaming = """
        Intro line.

        ```python
        def one():
            pass

        def two():
        """
        XCTAssertEqual(
            AIMarkdownBlocks.split(openStreaming),
            [
                "Intro line.",
                "```python\ndef one():\n    pass\n\ndef two():"
            ]
        )

        let inlineCode = "Use ```inline``` here.\n\nNext paragraph."
        XCTAssertEqual(AIMarkdownBlocks.split(inlineCode), ["Use ```inline``` here.", "Next paragraph."])
    }

    @MainActor
    func testStreamingMarkdownDoesNotPolluteParsedCache() {
        AIFormattedText.releaseCachedMarkdown()
        let transientTail = "Streaming tail \(UUID().uuidString) **bold**"
        let completedBlock = "Completed block \(UUID().uuidString) **bold**"

        _ = AIFormattedText.attributed(transientTail, cache: false)
        XCTAssertNil(AIFormattedText.parsedCache.object(forKey: transientTail as NSString))

        _ = AIFormattedText.attributed(completedBlock, cache: true)
        XCTAssertNotNil(AIFormattedText.parsedCache.object(forKey: completedBlock as NSString))
    }

    @MainActor
    func testQuickAIStateDefersStoreLoadUntilFirstAccess() async throws {
        final class CountingStore: Sendable, AIChatStoring {
            let loads = OSAllocatedUnfairLock<Int>(initialState: 0)
            func load() -> [AIChatThread] { loads.withLock { $0 += 1 }; return [] }
            func loadAsync() async -> [AIChatThread] { loads.withLock { $0 += 1 }; return [] }
            func save(_ threads: [AIChatThread]) {}
        }

        let store = CountingStore()
        let configURL = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-lazy-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: configURL) }
        let config = ConfigService(diagnostics: DiagnosticsService(), url: configURL)
        let state = QuickAIState(aiProvider: AIProvider(config: config, diagnostics: DiagnosticsService()), chatStore: store)

        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(store.loads.withLock { $0 }, 0, "QuickAIState.init should not eagerly load chat store")

        state.startNewThread(selectedAIProfileID: nil)
        await waitUntil { store.loads.withLock { $0 } >= 1 }
        XCTAssertEqual(store.loads.withLock { $0 }, 1)
        state.shutdown()
    }

    // MARK: - SQLite AIChatStore Migration & 500x50 Persistence Tests

    func testAppendingAfterRelaunchKeepsAnswersThatFollowDroppedToolRows() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-chat-tool-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("ai-chats.json")
        var thread = AIChatThread(title: "T", messages: [
            AIChatMessage(role: .user, content: "u1"),
            AIChatMessage(role: .tool, content: "complete:open_app\nSafari"),
            AIChatMessage(role: .assistant, content: "a1")
        ])
        AIChatStore(url: url).save([thread])

        let relaunched = AIChatStore(url: url)
        thread = try XCTUnwrap(relaunched.load().first)
        XCTAssertEqual(thread.messages.map(\.content), ["u1", "a1"])
        thread.messages.append(AIChatMessage(role: .user, content: "u2"))
        relaunched.save([thread])

        XCTAssertEqual(AIChatStore(url: url).load().first?.messages.map(\.content), ["u1", "a1", "u2"])
    }

    func testInterruptedMigrationRunsAgain() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-chat-mig-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("ai-chats.json")
        _ = AIChatStore(url: url).save([])
        XCTAssertTrue(FileManager.default.fileExists(atPath: AIChatStore.databaseURL(for: url).path))
        let legacy = AIChatThread(title: "Old", messages: [AIChatMessage(role: .user, content: "hello")])
        try JSONEncoder().encode([legacy]).write(to: url)

        XCTAssertEqual(AIChatStore(url: url).load().map(\.title), ["Old"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testDeletedChatTextLeavesTheDisk() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-chat-del-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AIChatStore(url: dir.appendingPathComponent("ai-chats.json"))
        store.save([AIChatThread(title: "T", messages: [AIChatMessage(role: .user, content: "UNIQUE-SECRET-TEXT")])])
        store.save([])
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) {
            let data = try Data(contentsOf: dir.appendingPathComponent(name))
            XCTAssertNil(data.range(of: Data("UNIQUE-SECRET-TEXT".utf8)), name)
        }
    }

    func testAIChatStoreMigratesLegacyJSONAndPersistsLargeHistoryIncrementally() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-chat-sql-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let jsonURL = dir.appendingPathComponent("ai-chats.json")
        let legacyThread = AIChatThread(
            title: "Migrated Chat",
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            providerProfileID: UUID(),
            messages: [
                AIChatMessage(role: .user, content: "Hello legacy"),
                AIChatMessage(role: .tool, content: "complete:web_search\nResult"),
                AIChatMessage(role: .tool, content: "complete:unknown_tool\nDrop me"),
                AIChatMessage(role: .assistant, content: "Migrated reply")
            ]
        )
        let legacyData = try JSONEncoder().encode([legacyThread])
        try legacyData.write(to: jsonURL)

        let migratingStore = AIChatStore(url: jsonURL)
        let migrated = migratingStore.load()
        XCTAssertEqual(migrated.count, 1)
        XCTAssertEqual(migrated[0].title, "Migrated Chat")
        XCTAssertEqual(migrated[0].providerProfileID, legacyThread.providerProfileID)
        XCTAssertEqual(migrated[0].messages.map(\.content), ["Hello legacy", "complete:web_search\nResult", "Migrated reply"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: migratingStore.databaseURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: jsonURL.path))

        // Build 500 threads x 50 messages and verify incremental save + reload
        let bulkURL = dir.appendingPathComponent("bulk-chats.json")
        let store = AIChatStore(url: bulkURL)
        let payload = String(repeating: "Swift concurrency and SQLite WAL streaming text. ", count: 10)
        var threads: [AIChatThread] = (0..<500).map { tIndex in
            let messages = (0..<50).map { mIndex in
                AIChatMessage(
                    role: mIndex % 2 == 0 ? .user : .assistant,
                    content: "T\(tIndex)M\(mIndex): \(payload)",
                    createdAt: Date(timeIntervalSince1970: Double(1_700_000_000 + tIndex * 100 + mIndex))
                )
            }
            return AIChatThread(
                title: "Thread \(tIndex)",
                updatedAt: Date(timeIntervalSince1970: Double(1_700_100_000 - tIndex)),
                messages: messages
            )
        }
        store.save(threads)

        // Append 1 message to thread 0, edit a message in thread 1, prepend a new thread, and delete last thread
        threads[0].messages.append(AIChatMessage(role: .assistant, content: "Appended live message"))
        threads[0].updatedAt = Date(timeIntervalSince1970: 1_700_200_000)
        threads[1].messages[49].content = "Updated tail message"
        let brandNew = AIChatThread(title: "Brand New", messages: [AIChatMessage(role: .user, content: "First!")])
        threads.insert(brandNew, at: 0)
        let removedID = threads.removeLast().id
        store.save(threads)

        // Reload from a fresh store instance to prove durability
        let reloadedStore = AIChatStore(url: bulkURL)
        let reloaded = reloadedStore.load()
        XCTAssertEqual(reloaded.count, 500)
        XCTAssertEqual(reloaded[0].id, brandNew.id)
        XCTAssertEqual(reloaded[1].messages.count, 51)
        XCTAssertEqual(reloaded[1].messages.last?.content, "Appended live message")
        XCTAssertEqual(reloaded[2].messages[49].content, "Updated tail message")
        XCTAssertFalse(reloaded.contains { $0.id == removedID })

        let summaries = reloadedStore.loadThreadSummaries()
        XCTAssertEqual(summaries.count, 500)
        XCTAssertEqual(summaries[0].title, "Brand New")
        let loadedMessages = reloadedStore.loadMessages(for: reloaded[1].id)
        XCTAssertEqual(loadedMessages.count, 51)
        XCTAssertEqual(loadedMessages.last?.content, "Appended live message")
    }

    private static func asyncLines(_ values: [String]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            values.forEach { continuation.yield($0) }
            continuation.finish()
        }
    }
}
