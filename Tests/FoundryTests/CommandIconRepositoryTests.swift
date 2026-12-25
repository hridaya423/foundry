import AppKit
import Darwin
import Foundation
import os
import XCTest
@testable import Foundry

@MainActor
final class CommandIconRepositoryTests: XCTestCase {
    func testFileIconIsRasterizedToASingleRepresentation() async throws {
        let repository = CommandIconRepository()
        let path = "/System/Library/CoreServices/Finder.app"

        let icon = await repository.image(for: path)

        XCTAssertEqual(icon.size, NSSize(width: 32, height: 32))
        XCTAssertEqual(icon.representations.count, 1)
        let rep = try XCTUnwrap(icon.representations.first)
        XCTAssertEqual(rep.pixelsWide, CommandIconRepository.listIconPixels)
        XCTAssertEqual(rep.pixelsHigh, CommandIconRepository.listIconPixels)
        XCTAssertEqual(CommandIconRepository.listIconCost, 96 * 96 * 4)
        XCTAssertTrue(repository.cachedImage(for: path) === icon)
    }

    func testPreviewIconUsesSeparate192x192Cache() async throws {
        let repository = CommandIconRepository()
        let path = "/System/Library/CoreServices/Finder.app"

        let preview = await repository.previewImage(for: path)

        XCTAssertEqual(preview.size, NSSize(width: 96, height: 96))
        XCTAssertEqual(preview.representations.count, 1)
        let rep = try XCTUnwrap(preview.representations.first)
        XCTAssertEqual(rep.pixelsWide, CommandIconRepository.previewIconPixels)
        XCTAssertEqual(rep.pixelsHigh, CommandIconRepository.previewIconPixels)
        XCTAssertTrue(repository.cachedPreviewImage(for: path) === preview)
        XCTAssertNil(repository.cachedImage(for: path), "preview icons must not populate the 256-slot list cache")
    }

    func testRemoteFaviconIsDownscaledToASingleRep() async throws {
        let png256 = try makeSolidPNG(width: 256, height: 256)
        let server = try LocalIconHTTPServer { path in
            if path == "/big.png" {
                return .response(status: 200, contentType: "image/png", body: png256)
            }
            return .response(status: 404, contentType: "text/plain", body: Data())
        }
        defer { server.stop() }

        let config = URLSessionConfiguration.ephemeral
        let repository = CommandIconRepository(session: URLSession(configuration: config))
        let url = server.url(for: "/big.png")

        let icon = await repository.image(forRemoteURL: url)

        let image = try XCTUnwrap(icon)
        XCTAssertEqual(image.representations.count, 1)
        let rep = try XCTUnwrap(image.representations.first)
        XCTAssertLessThanOrEqual(rep.pixelsWide, CommandIconRepository.listIconPixels)
        XCTAssertLessThanOrEqual(rep.pixelsHigh, CommandIconRepository.listIconPixels)
        XCTAssertEqual(server.hits(for: "/big.png"), 1)
        XCTAssertTrue(repository.cachedImage(forRemoteURL: url) === image)
    }

    func testNegativeCacheSuppressesRepeated404NonImageInvalidAndOversizedFetches() async throws {
        let oversized = Data(repeating: 0x89, count: CommandIconRepository.maxRemoteIconBytes + 4096)
        let server = try LocalIconHTTPServer { path in
            switch path {
            case "/favicon-404.png":
                return .response(status: 404, contentType: "text/plain", body: Data("not found".utf8))
            case "/favicon-html.png":
                return .response(status: 200, contentType: "text/html", body: Data("<html>nope</html>".utf8))
            case "/favicon-corrupt.png":
                return .response(status: 200, contentType: "image/png", body: Data("not a png".utf8))
            case "/favicon-huge.png":
                return .response(status: 200, contentType: "image/png", body: oversized)
            default:
                return .response(status: 404, contentType: "text/plain", body: Data())
            }
        }
        defer { server.stop() }

        let clock = MutableTestClock(Date(timeIntervalSince1970: 1_000))
        let config = URLSessionConfiguration.ephemeral
        let repository = CommandIconRepository(session: URLSession(configuration: config), now: { clock.now })

        let paths = ["/favicon-404.png", "/favicon-html.png", "/favicon-corrupt.png", "/favicon-huge.png"]
        let urls = paths.map { server.url(for: $0) }

        for url in urls {
            for _ in 0..<10 {
                let image = await repository.image(forRemoteURL: url)
                XCTAssertNil(image)
            }
        }
        repository.prewarm(paths: [], remoteURLs: urls)
        try await Task.sleep(for: .milliseconds(50))

        for path in paths {
            XCTAssertEqual(server.hits(for: path), 1, "\(path) should hit server only once during 10-minute negative cache TTL")
        }

        // Still suppressed at +599s
        clock.advance(by: 599)
        for url in urls {
            let image = await repository.image(forRemoteURL: url)
            XCTAssertNil(image)
        }
        for path in paths {
            XCTAssertEqual(server.hits(for: path), 1)
        }

        // Expires at +601s
        clock.advance(by: 2)
        for url in urls {
            let image = await repository.image(forRemoteURL: url)
            XCTAssertNil(image)
        }
        for path in paths {
            XCTAssertEqual(server.hits(for: path), 2)
        }
    }

    func testNegativeCacheUses60SecondTTLFor5xxAndTimeout() async throws {
        let server = try LocalIconHTTPServer { path in
            switch path {
            case "/error-500.png":
                return .response(status: 500, contentType: "text/plain", body: Data("boom".utf8))
            case "/hang-icon.png":
                return .hang
            default:
                return .response(status: 404, contentType: "text/plain", body: Data())
            }
        }
        defer { server.stop() }

        let clock = MutableTestClock(Date(timeIntervalSince1970: 2_000))
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 0.25
        let repository = CommandIconRepository(session: URLSession(configuration: config), now: { clock.now })

        let errURL = server.url(for: "/error-500.png")
        let hangURL = server.url(for: "/hang-icon.png")

        let firstErr = await repository.image(forRemoteURL: errURL)
        XCTAssertNil(firstErr)
        let secondErr = await repository.image(forRemoteURL: errURL)
        XCTAssertNil(secondErr)
        XCTAssertEqual(server.hits(for: "/error-500.png"), 1)

        let startHang = ContinuousClock.now
        let firstHang = await repository.image(forRemoteURL: hangURL)
        let firstElapsed = startHang.duration(to: .now)
        XCTAssertNil(firstHang)
        XCTAssertGreaterThanOrEqual(firstElapsed, .milliseconds(200))

        let startSecondHang = ContinuousClock.now
        let secondHang = await repository.image(forRemoteURL: hangURL)
        let secondElapsed = startSecondHang.duration(to: .now)
        XCTAssertNil(secondHang)
        XCTAssertLessThan(secondElapsed, .milliseconds(100), "second fetch during negative cache must return immediately")
        XCTAssertEqual(server.hits(for: "/hang-icon.png"), 1)

        // Still cached at +59s, expires at +61s
        clock.advance(by: 59)
        let thirdErr = await repository.image(forRemoteURL: errURL)
        XCTAssertNil(thirdErr)
        XCTAssertEqual(server.hits(for: "/error-500.png"), 1)

        clock.advance(by: 2)
        let fourthErr = await repository.image(forRemoteURL: errURL)
        XCTAssertNil(fourthErr)
        XCTAssertEqual(server.hits(for: "/error-500.png"), 2)
    }

    private func makeSolidPNG(width: Int, height: Int) throws -> Data {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.systemBlue.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSGraphicsContext.restoreGraphicsState()
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }
}

private final class MutableTestClock: Sendable {
    private let current: OSAllocatedUnfairLock<Date>

    init(_ date: Date) {
        self.current = OSAllocatedUnfairLock(initialState: date)
    }

    var now: Date {
        current.withLock { $0 }
    }

    func advance(by seconds: TimeInterval) {
        current.withLock { $0 = $0.addingTimeInterval(seconds) }
    }
}

private final class LocalIconHTTPServer: Sendable {
    enum Behavior: Sendable {
        case response(status: Int, contentType: String, body: Data)
        case hang
    }

    private let listenFD: Int32
    let port: UInt16
    private let handler: @Sendable (String) -> Behavior
    private let state = OSAllocatedUnfairLock(initialState: (stopped: false, hits: [String: Int](), heldFDs: [Int32]()))

    init(handler: @escaping @Sendable (String) -> Behavior) throws {
        self.handler = handler
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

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
        guard bindResult == 0, listen(fd, 64) == 0 else {
            close(fd)
            throw POSIXError(.EADDRINUSE)
        }

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &addrLen)
            }
        }
        self.listenFD = fd
        self.port = UInt16(bigEndian: boundAddr.sin_port)

        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.acceptLoop()
        }
    }

    func url(for path: String) -> URL {
        URL(string: "http://127.0.0.1:\(port)\(path)")!
    }

    func hits(for path: String) -> Int {
        state.withLock { $0.hits[path] ?? 0 }
    }

    func stop() {
        let held = state.withLock { state -> [Int32] in
            state.stopped = true
            let fds = state.heldFDs
            state.heldFDs.removeAll()
            return fds
        }
        shutdown(listenFD, SHUT_RDWR)
        close(listenFD)
        for fd in held {
            shutdown(fd, SHUT_RDWR)
            close(fd)
        }
    }

    private func acceptLoop() {
        while state.withLock({ !$0.stopped }) {
            let clientFD = accept(listenFD, nil, nil)
            if clientFD < 0 { break }
            DispatchQueue.global(qos: .utility).async { [weak self] in
                self?.handle(clientFD: clientFD)
            }
        }
    }

    private func handle(clientFD: Int32) {
        var noSigPipe: Int32 = 1
        setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = recv(clientFD, &buffer, buffer.count, 0)
        guard count > 0 else {
            close(clientFD)
            return
        }
        let requestText = String(decoding: buffer.prefix(count), as: UTF8.self)
        let firstLine = requestText.split(separator: "\r\n", maxSplits: 1).first ?? ""
        let parts = firstLine.split(separator: " ")
        let path = parts.count >= 2 ? String(parts[1]) : "/"

        state.withLock { $0.hits[path, default: 0] += 1 }

        switch handler(path) {
        case .hang:
            let shouldClose = state.withLock { state -> Bool in
                if state.stopped { return true }
                state.heldFDs.append(clientFD)
                return false
            }
            if shouldClose { close(clientFD) }
        case let .response(status, contentType, body):
            let header = "HTTP/1.1 \(status) OK\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            var payload = Data(header.utf8)
            payload.append(body)
            payload.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < raw.count {
                    let sent = send(clientFD, base.advanced(by: written), raw.count - written, 0)
                    if sent <= 0 { break }
                    written += sent
                }
            }
            close(clientFD)
        }
    }
}
