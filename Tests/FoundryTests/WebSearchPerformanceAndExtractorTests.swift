import Darwin
import Foundation
import os
import XCTest
@testable import Foundry

final class WebSearchPerformanceAndExtractorTests: XCTestCase {
    func testExtractorStripsSkipBlocksCommentsAndEntities() {
        let html = """
        <!DOCTYPE html>
        <html>
          <head>
            <SCRIPT type="text/javascript">const x = 1 < 2 && "hidden";</SCRIPT>
            <StYlE>.hero { content: "ignored"; }</StYlE>
            <NoScript>Enable JS</NoScript>
          </head>
          <body>
            <!-- secret comment -- still hidden -->
            <svg width="16" height="16"><svg><path d="M0 0"/></svg>svgtext</svg>
            <svg width="8"/>
            <article>
              <h1>Hello &amp; Welcome &lt;World&gt;</h1>
              <p>&quot;Quoted&quot; &#39;single&#39; &apos;apos&apos; &#x27;hex&apos;&nbsp;&nbsp;gap&#160;here &#x1F680; &#65; &hellip;</p>
              <p>Keep literal &amp;lt; and AT&T and &unknown; and 1 < 2 > 0</p>
            </article>
          </body>
        </html>
        """
        let expected = #"Hello & Welcome <World> "Quoted" 'single' 'apos' 'hex' gap here 🚀 A … Keep literal &lt; and AT&T and &unknown; and 1 < 2 > 0"#
        XCTAssertEqual(WebPageTextExtractor.extract(data: Data(html.utf8), limit: 500), expected)
        XCTAssertEqual(WebPageTextExtractor.extract(from: html, limit: 500), expected)
    }

    func testExtractorHandlesMalformedAndUnclosedTagsGracefully() {
        XCTAssertEqual(WebPageTextExtractor.extract(from: "<p>Visible</p><script>never closed", limit: 100), "Visible")
        XCTAssertEqual(WebPageTextExtractor.extract(from: "<p>Visible</p><style>.a{color:red}", limit: 100), "Visible")
        XCTAssertEqual(WebPageTextExtractor.extract(from: "<p>Visible</p><noscript>fallback", limit: 100), "Visible")
        XCTAssertEqual(WebPageTextExtractor.extract(from: "<p>Visible</p><svg><g>broken", limit: 100), "Visible")
        XCTAssertEqual(WebPageTextExtractor.extract(from: "<p>Visible</p><!-- unclosed comment", limit: 100), "Visible")
        XCTAssertEqual(WebPageTextExtractor.extract(from: "<p>Visible</p><div class=\"truncated", limit: 100), "Visible")
        XCTAssertEqual(WebPageTextExtractor.extract(from: "<script>only script</script><style>only style</style>", limit: 100), "")
        XCTAssertEqual(WebPageTextExtractor.extract(data: Data(), limit: 100), "")
        XCTAssertEqual(WebPageTextExtractor.extract(from: "<p>Hello</p>", limit: 0), "")
        XCTAssertEqual(WebPageTextExtractor.extract(from: "<p>Hello</p>", limit: -5), "")
    }

    func testExtractorRespectsExactGraphemeLimitAndWhitespaceParity() {
        XCTAssertEqual(WebPageTextExtractor.extract(from: "   Hello   world   ", limit: 5), "Hello")
        XCTAssertEqual(WebPageTextExtractor.extract(from: "   Hello   world   ", limit: 6), "Hello ")
        XCTAssertEqual(WebPageTextExtractor.extract(from: "   Hello   ", limit: 6), "Hello")

        let combining = "<p>e\u{0301}a\u{0301}bc</p>"
        XCTAssertEqual(WebPageTextExtractor.extract(from: combining, limit: 1), "e\u{0301}")
        XCTAssertEqual(WebPageTextExtractor.extract(from: combining, limit: 2), "e\u{0301}a\u{0301}")

        let emoji = "<p>👨‍👩‍👧‍👦🇺🇸🎉hello</p>"
        XCTAssertEqual(WebPageTextExtractor.extract(from: emoji, limit: 1), "👨‍👩‍👧‍👦")
        XCTAssertEqual(WebPageTextExtractor.extract(from: emoji, limit: 2), "👨‍👩‍👧‍👦🇺🇸")
        XCTAssertEqual(WebPageTextExtractor.extract(from: emoji, limit: 3), "👨‍👩‍👧‍👦🇺🇸🎉")

        let nbsp = "<p>alpha\u{00A0}\u{00A0}beta</p>"
        XCTAssertEqual(WebPageTextExtractor.extract(from: nbsp, limit: 20), "alpha beta")
    }

    func testExtractorHandlesOneMegabyteHTMLNearStartAndNearEnd() {
        let filler = String(repeating: "<script>var payload = '0123456789abcdef';</script>", count: 20_000)
        let nearStart = "<main><p>Headline near start of page</p></main>" + filler
        XCTAssertEqual(WebPageTextExtractor.extract(data: Data(nearStart.utf8), limit: 2400), "Headline near start of page")

        let nearEnd = filler + "<main><p>Headline near end of page</p></main>"
        XCTAssertEqual(WebPageTextExtractor.extract(data: Data(nearEnd.utf8), limit: 2400), "Headline near end of page")
    }

    func testWebSearchHTMLParserHandlesMixedCaseDivSnippetsAndAdAlignment() {
        let html = """
        <nav><a href="/home">Home</a><a href="/about">About</a></nav>
        <div class="result">
          <a class="result__a" href="https://duckduckgo.com/y.js?ad_domain=ads.example">Sponsored Ad</a>
          <div class="result__snippet">Ad snippet that must align with ad index.</div>
        </div>
        <div class="result">
          <A rel="nofollow" CLASS="RESULT__A" HREF="//duckduckgo.com/l/?uddg=https%3A%2F%2Fswift.org%2Fblog&amp;rut=1">
            <b>Swift</b>.org &mdash; Blog &#x27;26
          </A>
          <DIV class="result__snippet">Official <b>Swift</b>, compiler &amp; runtime news&hellip;</DIV>
        </div>
        <div class="result">
          <a class="result__a" href="https://example.com/guide">Guide &quot;Alpha&quot;</a>
          <a class="result__snippet" href="https://example.com/guide">Concise   guide   text.</a>
        </div>
        """
        let parsed = WebSearchHTMLParser.parse(Data(html.utf8))
        XCTAssertEqual(parsed, [
            WebSearchResult(
                title: "Swift.org &mdash; Blog '26",
                url: "https://swift.org/blog",
                summary: "Official Swift, compiler & runtime news…"
            ),
            WebSearchResult(
                title: #"Guide "Alpha""#,
                url: "https://example.com/guide",
                summary: "Concise guide text."
            )
        ])
    }

    func testBraveSearchHTMLParserHandlesEscapedAndUnescapedResults() {
        let html = #"""
        <script>
        results:[
          {title:"Plain Title &amp; More",url:"https://example.com/one",full_title:void 0,description:"First <b>result</b>, clean."},
          {title:"Escaped \"Quote\" Title",url:"https://example.com/two",full_title:"Full",description:"Second&nbsp;&nbsp;item &#x27;ok&#x27;"},
          {title:"Duplicate URL",url:"https://example.com/one",full_title:void 0,description:"Ignored duplicate"},
          {title:"Blocked Loopback",url:"http://127.0.0.1/secret",full_title:void 0,description:"Ignored private host"}
        ]
        </script>
        """#
        let parsed = BraveSearchHTMLParser.parse(Data(html.utf8))
        XCTAssertEqual(parsed, [
            WebSearchResult(title: "Plain Title & More", url: "https://example.com/one", summary: "First result, clean."),
            WebSearchResult(title: #"Escaped "Quote" Title"#, url: "https://example.com/two", summary: "Second item 'ok'")
        ])
    }

    func testBoundedDataNormalExactLimitAndRedirectBlocked() async throws {
        let server = try LoopbackHTTPServer()
        defer { server.stop() }

        let exactPayload = Data(repeating: 0x61, count: 65_536)
        var exactReq = URLRequest(url: server.url("/exact-64k"))
        exactReq.timeoutInterval = 5
        let (data, response) = try await WebSearch.boundedData(for: exactReq, maxBytes: 65_536)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(data, exactPayload)

        var oneOverReq = URLRequest(url: server.url("/exact-64k"))
        oneOverReq.timeoutInterval = 5
        do {
            _ = try await WebSearch.boundedData(for: oneOverReq, maxBytes: 65_535)
            XCTFail("Expected responseTooLarge when response exceeds maxBytes by 1 byte")
        } catch let error as WebSearchError {
            XCTAssertEqual(error, .responseTooLarge)
        }

        var redirectReq = URLRequest(url: server.url("/redirect"))
        redirectReq.timeoutInterval = 5
        let (_, redirectResponse) = try await WebSearch.boundedData(for: redirectReq, maxBytes: 1024)
        XCTAssertEqual((redirectResponse as? HTTPURLResponse)?.statusCode, 302)
    }

    func testBoundedDataAbortsOversizedChunkedStreamEarly() async throws {
        let server = try LoopbackHTTPServer()
        defer { server.stop() }

        var request = URLRequest(url: server.url("/oversized-chunked"))
        request.timeoutInterval = 5
        do {
            _ = try await WebSearch.boundedData(for: request, maxBytes: 1_048_576)
            XCTFail("Expected responseTooLarge on oversized 10 MB chunked stream")
        } catch let error as WebSearchError {
            XCTAssertEqual(error, .responseTooLarge)
        }

        let deadline = Date().addingTimeInterval(1.0)
        while server.oversizedBytesSent < 1 && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertLessThan(server.oversizedBytesSent, 6 * 1024 * 1024, "Should abort stream well before sending full 10 MB")
    }

    func testBoundedDataHandlesSlowTrickleTimeoutDropAndCancellation() async throws {
        let server = try LoopbackHTTPServer()
        defer { server.stop() }

        var trickleReq = URLRequest(url: server.url("/trickle"))
        trickleReq.timeoutInterval = 5
        let (trickleData, _) = try await WebSearch.boundedData(for: trickleReq, maxBytes: 1024)
        XCTAssertEqual(String(decoding: trickleData, as: UTF8.self), "chunk1-chunk2-chunk3")

        var hangReq = URLRequest(url: server.url("/hang"))
        hangReq.timeoutInterval = 0.4
        let hangStart = ContinuousClock.now
        do {
            _ = try await WebSearch.boundedData(for: hangReq, maxBytes: 1024)
            XCTFail("Expected timeout on hung socket")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }
        let hangElapsed = hangStart.duration(to: ContinuousClock.now)
        XCTAssertLessThan(hangElapsed, .seconds(3))

        var dropReq = URLRequest(url: server.url("/drop-midstream"))
        dropReq.timeoutInterval = 5
        do {
            _ = try await WebSearch.boundedData(for: dropReq, maxBytes: 1024)
            XCTFail("Expected network error on mid-stream TCP drop")
        } catch {
            XCTAssertFalse(error is WebSearchError)
        }

        var cancelReq = URLRequest(url: server.url("/hang"))
        cancelReq.timeoutInterval = 15
        let cancelStart = ContinuousClock.now
        let task = Task {
            try await WebSearch.boundedData(for: cancelReq, maxBytes: 1024)
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected CancellationError when task is cancelled")
        } catch is CancellationError {
            // Expected
        } catch let error as URLError where error.code == .cancelled {
            // Also acceptable
        }
        let cancelElapsed = cancelStart.duration(to: ContinuousClock.now)
        XCTAssertLessThan(cancelElapsed, .seconds(2))
    }

    func testCombiningMarkFloodAndUTF16PagesStayBounded() {
        let start = ContinuousClock.now
        let flood = String(repeating: "a", count: 2_400) + String(repeating: "\u{0301}", count: 500_000)
        _ = WebPageTextExtractor.extract(data: Data(flood.utf8), limit: 2_400)
        XCTAssertLessThan(start.duration(to: .now), .seconds(5))
        XCTAssertEqual(WebPageTextExtractor.extract(data: "<p>hi</p>".data(using: .utf16)!, limit: 100), "")
    }

    func testBoundedDataConcurrentRequestsOnSharedSession() async throws {
        let server = try LoopbackHTTPServer()
        defer { server.stop() }

        let counts = try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    var req = URLRequest(url: server.url("/exact-64k"))
                    req.timeoutInterval = 5
                    let (data, response) = try await WebSearch.boundedData(for: req, maxBytes: 1_048_576)
                    XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
                    return data.count
                }
            }
            var out: [Int] = []
            for try await count in group { out.append(count) }
            return out
        }
        XCTAssertEqual(counts, Array(repeating: 65_536, count: 8))
    }
}

private final class LoopbackHTTPServer: @unchecked Sendable {
    private let listenFD: Int32
    let port: UInt16
    private let stopped = OSAllocatedUnfairLock(initialState: false)
    private let sentOversized = OSAllocatedUnfairLock(initialState: 0)
    private let openSockets = OSAllocatedUnfairLock(initialState: [Int32]())

    var oversizedBytesSent: Int {
        sentOversized.withLock { $0 }
    }

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0, listen(fd, 32) == 0 else {
            close(fd)
            throw POSIXError(.EADDRINUSE)
        }

        var assigned = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &assigned) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        self.listenFD = fd
        self.port = UInt16(bigEndian: assigned.sin_port)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.acceptLoop()
        }
    }

    func url(_ path: String) -> URL {
        URL(string: "http://127.0.0.1:\(port)\(path)")!
    }

    func stop() {
        stopped.withLock { $0 = true }
        shutdown(listenFD, SHUT_RDWR)
        close(listenFD)
        // Each handler closes its own socket. Closing here too would hit a reused descriptor.
        openSockets.withLock { $0.forEach { _ = shutdown($0, SHUT_RDWR) } }
    }

    private func acceptLoop() {
        while !stopped.withLock({ $0 }) {
            let client = accept(listenFD, nil, nil)
            if client < 0 { break }
            var noSigPipe: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            openSockets.withLock { $0.append(client) }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleClient(client)
            }
        }
    }

    private func handleClient(_ client: Int32) {
        defer {
            openSockets.withLock { $0.removeAll { $0 == client } }
            close(client)
        }
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = recv(client, &buf, buf.count, 0)
        guard n > 0 else { return }
        let requestLine = String(decoding: buf.prefix(n), as: UTF8.self).split(separator: "\r\n").first ?? ""
        let path = requestLine.split(separator: " ").dropFirst().first.map(String.init) ?? "/"

        switch path {
        case "/exact-64k":
            let body = [UInt8](repeating: 0x61, count: 65_536)
            let header = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            _ = sendAll(client, Array(header.utf8))
            _ = sendAll(client, body)
        case "/redirect":
            let header = "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:\(port)/exact-64k\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            _ = sendAll(client, Array(header.utf8))
        case "/oversized-chunked":
            let header = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
            guard sendAll(client, Array(header.utf8)) else { return }
            let chunkBody = [UInt8](repeating: 0x78, count: 65_536)
            let chunkHeader = Array(String(format: "%x\r\n", chunkBody.count).utf8)
            let crlf: [UInt8] = [0x0D, 0x0A]
            for _ in 0..<160 {
                guard sendAll(client, chunkHeader), sendAll(client, chunkBody), sendAll(client, crlf) else { break }
                sentOversized.withLock { $0 += chunkBody.count }
                usleep(2_000)
            }
            _ = sendAll(client, Array("0\r\n\r\n".utf8))
        case "/trickle":
            let parts = ["chunk1-", "chunk2-", "chunk3"]
            let totalLen = parts.reduce(0) { $0 + $1.utf8.count }
            let header = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: \(totalLen)\r\nConnection: close\r\n\r\n"
            guard sendAll(client, Array(header.utf8)) else { return }
            for part in parts {
                usleep(25_000)
                guard sendAll(client, Array(part.utf8)) else { return }
            }
        case "/hang":
            var idle = [UInt8](repeating: 0, count: 16)
            _ = recv(client, &idle, idle.count, 0)
        case "/drop-midstream":
            let header = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: 500\r\nConnection: close\r\n\r\npartial"
            _ = sendAll(client, Array(header.utf8))
            var lingerOpt = linger(l_onoff: 1, l_linger: 0)
            setsockopt(client, SOL_SOCKET, SO_LINGER, &lingerOpt, socklen_t(MemoryLayout<linger>.size))
        default:
            let header = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            _ = sendAll(client, Array(header.utf8))
        }
    }

    private func sendAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
        var offset = 0
        return bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            while offset < bytes.count {
                let written = send(fd, base.advanced(by: offset), bytes.count - offset, 0)
                if written <= 0 { return false }
                offset += written
            }
            return true
        }
    }
}
