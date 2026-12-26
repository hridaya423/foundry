import Foundation
import os
import XCTest
@testable import Foundry

final class MediaNetworkPolicyTests: XCTestCase {
    func testAcceptsPublicHostnameResolvedToPublicAddress() throws {
        let policy = MediaNetworkPolicy(locator: StaticMediaNetworkLocator(addresses: ["142.250.117.136"]))

        XCTAssertNoThrow(try policy.validate(URL(string: "https://www.youtube.com/watch?v=video")!))
    }

    func testRejectsLocalNetworkAndNonHTTPURLs() throws {
        let policy = MediaNetworkPolicy(locator: StaticMediaNetworkLocator(addresses: ["127.0.0.1"]))

        for value in ["http://127.0.0.1/video.mp4", "http://localhost/video.mp4", "file:///tmp/video.mp4"] {
            XCTAssertThrowsError(try policy.validate(URL(string: value)!)) { error in
                XCTAssertEqual(error as? MediaNetworkPolicyFailure, .blockedDestination)
            }
        }
    }

    func testRejectsPrivateLinkLocalAndMulticastAddressesResolvedByLocator() throws {
        for address in ["10.0.0.1", "169.254.1.2", "224.0.0.1", "192.168.1.10", "::ffff:127.0.0.1", "::ffff:10.0.0.1"] {
            let policy = MediaNetworkPolicy(locator: StaticMediaNetworkLocator(addresses: [address]))
            XCTAssertThrowsError(try policy.validate(URL(string: "https://media.example/video.mp4")!)) { error in
                XCTAssertEqual(error as? MediaNetworkPolicyFailure, .blockedDestination)
            }
        }
    }

    func testRedirectsAreValidatedAndBounded() throws {
        let policy = MediaNetworkPolicy(locator: StaticMediaNetworkLocator(addresses: ["93.184.216.34"]), maxRedirects: 1)
        XCTAssertThrowsError(try policy.validateRedirect(to: URL(string: "http://127.0.0.1/file")!, count: 0))
        XCTAssertThrowsError(try policy.validateRedirect(to: URL(string: "https://media.example/two")!, count: 1)) { error in
            XCTAssertEqual(error as? MediaNetworkPolicyFailure, .tooManyRedirects)
        }
    }

    func testRejectsHTTPSRedirectToHTTPButAllowsSameSecurityPublicRedirects() throws {
        let policy = MediaNetworkPolicy(locator: StaticMediaNetworkLocator(addresses: ["93.184.216.34"]))
        let https = URL(string: "https://media.example/video")!
        let http = URL(string: "http://media.example/video")!

        XCTAssertThrowsError(try policy.validateRedirect(from: https, to: http, count: 0)) { error in
            XCTAssertEqual(error as? MediaNetworkPolicyFailure, .blockedDestination)
        }
        XCTAssertNoThrow(try policy.validateRedirect(from: https, to: URL(string: "https://cdn.example/video")!, count: 0))
        XCTAssertNoThrow(try policy.validateRedirect(from: http, to: URL(string: "http://cdn.example/video")!, count: 0))
    }

    func testValidatesStatusSizeMimeAndSignature() throws {
        let policy = MediaNetworkPolicy(locator: StaticMediaNetworkLocator(addresses: ["93.184.216.34"]), maxBytes: 10)
        let response = HTTPURLResponse(url: URL(string: "https://media.example/video.mp4")!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "video/mp4", "Content-Length": "8"])!
        XCTAssertNoThrow(try policy.validate(response: response, body: Data([0, 0, 0, 0, 0x66, 0x74, 0x79, 0x70])))
        XCTAssertThrowsError(try policy.validate(response: HTTPURLResponse(url: response.url!, statusCode: 404, httpVersion: nil, headerFields: nil)! , body: Data()))
        XCTAssertThrowsError(try policy.validate(response: response, body: Data(repeating: 0, count: 11)))
        XCTAssertThrowsError(try policy.validate(response: response, body: Data("not media".utf8)))
    }

    func testStagedMediaWithADotTitleIsFoundAndSavedAsAVisibleFile() throws {
        let files = FileManager.default
        let folder = try files.temporaryDirectory(prefix: "foundry-dot-title")
        defer { try? files.removeItem(at: folder) }
        let staging = folder.appendingPathComponent("staging")
        try files.createDirectory(at: staging)
        try Data([0, 0, 0, 16] + "ftypM4A ".utf8).write(to: staging.appendingPathComponent(".demo.m4a"))

        let policy = MediaNetworkPolicy()
        let output = try XCTUnwrap(files.regularFiles(in: staging).first)
        try policy.validateStagedMedia(at: output, fileSystem: files)
        let destination = try policy.reserveDestination(named: output.lastPathComponent, in: folder)
        defer { policy.releaseDestination(destination) }
        try files.moveItem(at: output, to: destination)
        XCTAssertEqual(destination.lastPathComponent, "demo.m4a")
        XCTAssertTrue(files.fileExists(at: destination))
    }

    func testLongAndHiddenNamesKeepAVisibleMediaExtensionAfterCollision() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let policy = MediaNetworkPolicy()
        let name = "." + String(repeating: "景🌳", count: 150) + ".mp4"
        let first = try policy.reserveDestination(named: name, in: folder)
        defer { policy.releaseDestination(first) }
        let second = try policy.reserveDestination(named: name, in: folder)
        defer { policy.releaseDestination(second) }
        XCTAssertFalse(first.lastPathComponent.hasPrefix("."))
        XCTAssertTrue(second.lastPathComponent.hasSuffix(" (1).mp4"))
        XCTAssertLessThanOrEqual(second.lastPathComponent.utf8.count, 255)
        try Data([1]).write(to: second)
    }

    func testRiffAVIAndAACAreIdentifiedFromTheirHeaders() throws {
        let policy = MediaNetworkPolicy()
        let url = URL(string: "https://media.example/video.avi")!
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "video/x-msvideo"])!
        let avi = Data("RIFF0000AVI ".utf8)
        XCTAssertNoThrow(try policy.validate(response: response, body: avi))
        XCTAssertEqual(policy.mediaFileName("movie.bin", prefix: avi), "movie.avi")
        XCTAssertEqual(policy.mediaFileName("audio.bin", prefix: Data([0xff, 0xf1, 0x50, 0x80])), "audio.aac")
    }

    func testSanitizesHostileNamesAndReservesDistinctDestinationsAtomically() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let policy = MediaNetworkPolicy(locator: StaticMediaNetworkLocator(addresses: ["93.184.216.34"]))
        let first = try policy.reserveDestination(named: "../../evil:/video?.mp4", in: folder)
        let second = try policy.reserveDestination(named: "../../evil:/video?.mp4", in: folder)
        XCTAssertEqual(first.lastPathComponent, "--evil--video-.mp4")
        XCTAssertNotEqual(first, second)
    }

    func testPinnedEndpointAndRedirectResolveDNSOncePerHop() throws {
        let locator = CountingMediaNetworkLocator(addresses: ["93.184.216.34"])
        let policy = MediaNetworkPolicy(locator: locator)
        let url = URL(string: "https://media.example/video.mp4")!

        let pinned = try policy.pinnedEndpoint(for: url)
        XCTAssertEqual(pinned.address, "93.184.216.34")
        XCTAssertEqual(pinned.url, url)
        XCTAssertEqual(locator.count, 1)

        let redirected = try policy.pinnedRedirect(from: url, to: URL(string: "https://cdn.example/video.mp4")!, count: 0)
        XCTAssertEqual(redirected.address, "93.184.216.34")
        XCTAssertEqual(redirected.url.host, "cdn.example")
        XCTAssertEqual(locator.count, 2)
    }

    func testRejectsMixedPublicAndPrivateAddressesAndIPv6PrivateRanges() throws {
        let mixed = MediaNetworkPolicy(locator: StaticMediaNetworkLocator(addresses: ["93.184.216.34", "127.0.0.1"]))
        XCTAssertThrowsError(try mixed.pinnedEndpoint(for: URL(string: "https://rebind.example/video.mp4")!)) { error in
            XCTAssertEqual(error as? MediaNetworkPolicyFailure, .blockedDestination)
        }
        for v6 in ["::1", "fc00::1", "fd12::1", "fe80::1", "ff02::1", "::ffff:192.168.1.1"] {
            let policy = MediaNetworkPolicy(locator: StaticMediaNetworkLocator(addresses: [v6]))
            XCTAssertThrowsError(try policy.pinnedEndpoint(for: URL(string: "https://ipv6.example/video.mp4")!)) { error in
                XCTAssertEqual(error as? MediaNetworkPolicyFailure, .blockedDestination)
            }
        }
    }

    func testAsyncDNSResolutionRunsOffMainThreadAndReturnsPinnedEndpoint() async throws {
        let locator = ThreadRecordingMediaNetworkLocator(addresses: ["93.184.216.34"])
        let policy = MediaNetworkPolicy(locator: locator)
        let url = URL(string: "https://media.example/video.mp4")!

        let pinned = try await policy.pinnedEndpointAsync(for: url)

        XCTAssertEqual(pinned.address, "93.184.216.34")
        XCTAssertEqual(pinned.url, url)
        XCTAssertEqual(locator.count, 1)
        XCTAssertFalse(locator.ranOnMainThread)
    }
}

private struct StaticMediaNetworkLocator: MediaNetworkAddressLocating {
    let addresses: [String]
    func addresses(for _: String) -> [String] { addresses }
}

private final class CountingMediaNetworkLocator: MediaNetworkAddressLocating {
    private let addressesList: [String]
    private let calls = OSAllocatedUnfairLock(initialState: 0)

    init(addresses: [String]) {
        self.addressesList = addresses
    }

    var count: Int { calls.withLock { $0 } }

    func addresses(for _: String) -> [String] {
        calls.withLock { $0 += 1 }
        return addressesList
    }
}

private final class ThreadRecordingMediaNetworkLocator: MediaNetworkAddressLocating {
    private let addressesList: [String]
    private let state = OSAllocatedUnfairLock(initialState: (count: 0, onMain: false))

    init(addresses: [String]) {
        self.addressesList = addresses
    }

    var count: Int { state.withLock { $0.count } }
    var ranOnMainThread: Bool { state.withLock { $0.onMain } }

    func addresses(for _: String) -> [String] {
        let isMain = Thread.isMainThread
        state.withLock {
            $0.count += 1
            if isMain { $0.onMain = true }
        }
        return addressesList
    }
}
