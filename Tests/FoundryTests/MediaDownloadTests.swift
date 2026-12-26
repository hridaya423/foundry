import Darwin
import os
import Foundation
import XCTest
@testable import Foundry
import FoundryDomain
import FoundryServices

final class MediaDownloadTests: XCTestCase {
    func testFaviconsFollowTheSiteIconsSetting() {
        XCTAssertNil(MediaDownloadsView.faviconURL(for: "https://www.youtube.com/watch?v=x", siteIcons: false),
            "no request to icons.duckduckgo.com when Site icons is off")
        XCTAssertEqual(MediaDownloadsView.faviconURL(for: "https://www.youtube.com/watch?v=x", siteIcons: true)?.host, "icons.duckduckgo.com")
    }

    func testSkippedLinksMessageCountsWhatWasLeft() {
        XCTAssertNil(MediaDownloadsView.skippedMessage(remaining: "  \n"))
        XCTAssertEqual(MediaDownloadsView.skippedMessage(remaining: "ftp://a"), "1 link isn’t supported and was left in the box.")
        XCTAssertEqual(MediaDownloadsView.skippedMessage(remaining: "ftp://a\nnot-a-link"), "2 links aren’t supported and were left in the box.")
    }

    func testProgressThrottleAlwaysPublishesSignificantUpdates() {
        let throttle = MediaProgressThrottle()
        let ordinary = MediaDownloadProgress(phase: .downloading, title: "Video", message: "Downloading", bytesReceived: 1, totalBytes: 10, fractionCompletedOverride: nil, speedBytesPerSecond: nil, estimatedTimeRemaining: nil, currentItem: nil, totalItems: nil)
        let significant = MediaDownloadProgress(phase: .downloading, title: "Video", message: "Finishing Video", bytesReceived: 10, totalBytes: 10, fractionCompletedOverride: nil, speedBytesPerSecond: nil, estimatedTimeRemaining: nil, currentItem: nil, totalItems: nil)

        XCTAssertTrue(throttle.shouldReport(ordinary))
        XCTAssertFalse(throttle.shouldReport(ordinary))
        XCTAssertTrue(throttle.shouldReport(significant))
    }

    func testYouTubeDownloadResultDoesNotWaitForOptionalMetadata() async {
        let provider = MediaDownloadProvider()

        let results = await provider.search(CommandSearchRequest(query: "https://www.youtube.com/watch?v=video"))

        XCTAssertEqual(results.first?.route, .mediaDownload)
        XCTAssertEqual(results.first?.subtitle, "https://www.youtube.com/watch?v=video\nwatch · save via YouTube · yt-dlp (automatic setup) to Downloads")
        XCTAssertEqual(results.first?.icon.thumbnailURL, URL(string: "https://i.ytimg.com/vi/video/hqdefault.jpg"))
    }

    func testNonHTTPYouTubeURLDoesNotReachYTDLP() async {
        let service = MediaDownloadService(dependencies: .init(
            executableLocator: ExecutableLocator(fileInfo: { _ in true }),
            processRunner: RejectingProcessRunner(),
            networkPolicy: MediaNetworkPolicy(locator: EmptyMediaNetworkLocator())
        ))

        do {
            _ = try await service.download(urlString: "ftp://youtube.com/watch?v=video")
            XCTFail("Expected the URL policy to reject FTP")
        } catch {
            XCTAssertEqual(error as? MediaNetworkPolicyFailure, .blockedDestination)
        }
    }

    func testYouTubeDownloadIsPassedToYTDLPWithoutFoundryDNSPreflight() async {
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: destination) }
        let service = MediaDownloadService(dependencies: .init(
            processRunner: RejectingProcessRunner(),
            destination: destination,
            networkPolicy: MediaNetworkPolicy(locator: EmptyMediaNetworkLocator())
        ))

        do {
            _ = try await service.download(urlString: "https://www.youtube.com/watch?v=video")
            XCTFail("Expected yt-dlp execution to stop the test")
        } catch {
            XCTAssertNotEqual(error as? MediaNetworkPolicyFailure, .blockedDestination)
        }
    }

    func testYouTubeDownloadReportsMissingDependencyWhenNeitherYTDLPNorHomebrewExists() async {
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: destination) }
        let service = MediaDownloadService(dependencies: .init(
            executableLocator: ExecutableLocator(fileInfo: { _ in false }),
            processRunner: RejectingProcessRunner(),
            destination: destination,
            networkPolicy: MediaNetworkPolicy(locator: EmptyMediaNetworkLocator())
        ))

        do {
            _ = try await service.download(urlString: "https://www.youtube.com/watch?v=video")
            XCTFail("Expected missing dependency")
        } catch {
            XCTAssertEqual(error as? MediaDownloadError, .youtubeDependencyMissing)
        }
    }

    func testYouTubeDownloadInstallsYTDLPWithHomebrewWhenMissing() async {
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: destination) }
        let availability = ExecutableAvailability()
        let runner = AutoInstallingProcessRunner(availability: availability)
        let service = MediaDownloadService(dependencies: .init(
            executableLocator: ExecutableLocator(fileInfo: availability.exists),
            processRunner: runner,
            destination: destination,
            networkPolicy: MediaNetworkPolicy(locator: EmptyMediaNetworkLocator())
        ))

        do {
            _ = try await service.download(urlString: "https://www.youtube.com/watch?v=video")
            XCTFail("Expected the fake yt-dlp execution to stop the test")
        } catch is CancellationError {
            XCTAssertEqual(runner.paths, ["/opt/homebrew/bin/brew", "/opt/homebrew/bin/yt-dlp"])
            XCTAssertFalse(runner.arguments[1].contains("--extractor-args"))
            XCTAssertTrue(runner.arguments[1].contains("--ignore-config"))
            XCTAssertTrue(runner.arguments[1].contains("--abort-on-error"))
            XCTAssertTrue(runner.arguments[1].contains("b[ext=mp4][height<=?1080]/b/bv+ba/ba/bv"))
            XCTAssertTrue(runner.searchPath.contains("/opt/homebrew/bin"))
            XCTAssertTrue(runner.searchPath.contains("/usr/local/bin"))
            XCTAssertTrue(runner.arguments[1].contains("--merge-output-format"))
            let limit = runner.arguments[1].firstIndex(of: "--max-filesize").map { runner.arguments[1][$0 + 1] }
            XCTAssertEqual(limit, String(512 * 1024 * 1024), "yt-dlp stops at the size limit instead of downloading first")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testYTDLPChoosesSeparateTracksOnlyWhenItCanMergeThem() async throws {
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: destination) }
        let runner = AutoInstallingProcessRunner(availability: ExecutableAvailability())
        let service = MediaDownloadService(dependencies: .init(
            executableLocator: ExecutableLocator(fileInfo: { ["/opt/homebrew/bin/yt-dlp", "/usr/local/bin/ffmpeg"].contains($0) }),
            processRunner: runner,
            destination: destination
        ))
        do {
            _ = try await service.download(urlString: "https://youtu.be/example")
            XCTFail("Expected the test process to stop")
        } catch is CancellationError {
            let args = try XCTUnwrap(runner.arguments.first)
            let index = try XCTUnwrap(args.firstIndex(of: "-f"))
            XCTAssertTrue(args[index + 1].hasPrefix("bv[vcodec^=avc1]"))
            XCTAssertTrue(args[index + 1].hasSuffix("/ba/bv"))
        }
    }

    func testConcurrentYouTubeDownloadsShareAutomaticYTDLPInstallation() async {
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: destination) }
        let availability = ExecutableAvailability()
        let runner = AutoInstallingProcessRunner(availability: availability, installDelay: .milliseconds(50))
        let service = MediaDownloadService(dependencies: .init(
            executableLocator: ExecutableLocator(fileInfo: availability.exists),
            processRunner: runner,
            destination: destination,
            networkPolicy: MediaNetworkPolicy(locator: EmptyMediaNetworkLocator())
        ))

        async let first = service.download(urlString: "https://www.youtube.com/watch?v=first")
        async let second = service.download(urlString: "https://www.youtube.com/watch?v=second")
        _ = await (try? first, try? second)

        XCTAssertEqual(runner.paths.filter { $0 == "/opt/homebrew/bin/brew" }.count, 1)
    }

    func testCancellingCobaltDownloadCancelsTheUnderlyingRequest() async throws {
        let started = expectation(description: "Cobalt request started")
        let stopped = expectation(description: "Cobalt request stopped")
        DelayedMediaURLProtocol.onStart = { started.fulfill() }
        DelayedMediaURLProtocol.onStop = { stopped.fulfill() }
        defer { DelayedMediaURLProtocol.reset() }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DelayedMediaURLProtocol.self]
        let service = MediaDownloadService(dependencies: .init(
            session: URLSession(configuration: configuration),
            cobaltEndpoint: URL(string: "https://cobalt.example/"),
            cobaltAuthorization: nil,
            networkPolicy: MediaNetworkPolicy(locator: StaticPublicMediaNetworkLocator()),
            cobaltTimeout: 60
        ))
        let operation = Task {
            try await service.download(urlString: "https://example.com/watch")
        }

        await fulfillment(of: [started], timeout: 1)
        operation.cancel()
        await fulfillment(of: [stopped], timeout: 1)

        do {
            _ = try await operation.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
        }
    }

    func testDirectHTTPSDownloadPreservesThePublicTLSHostname() async throws {
        guard ProcessInfo.processInfo.environment["FOUNDRY_LIVE_MEDIA_TESTS"] == "1" else {
            throw XCTSkip("Set FOUNDRY_LIVE_MEDIA_TESTS=1 to fetch the public MDN video")
        }
        let folder = try FileManager.default.temporaryDirectory(prefix: "foundry-live-media")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try XCTUnwrap(URL(string: "https://interactive-examples.mdn.mozilla.net/media/cc0-videos/flower.mp4"))
        let service = MediaDownloadService(dependencies: .init(destination: folder))
        _ = try await service.download(urlString: url.absoluteString)
        let file = folder.appendingPathComponent(url.lastPathComponent)
        let (reference, response) = try await URLSession(configuration: .ephemeral).data(from: url)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(try Data(contentsOf: file), reference)
    }

    func testCancellingDirectDownloadCancelsTheUnderlyingRequest() async throws {
        let started = expectation(description: "Server received the request")
        let server = try LocalMediaHTTPServer { _, _ in
            started.fulfill()
            return .hangAfterHeaders(declaredLength: 4096)
        }
        defer { server.stop() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = servedService(destination: folder)
        let download = Task { try await service.download(urlString: "http://media.test:\(server.port)/clip.mp4") }
        await fulfillment(of: [started], timeout: 3)
        download.cancel()
        do {
            _ = try await download.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(service.activeTransportTaskCount, 0)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    func testDirectDownloadTakesItsExtensionFromTheBytesNotTheServer() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-media-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let server = try LocalMediaHTTPServer { _, _ in
            .ok(contentType: "video/mp4", body: Data([0, 0, 0, 0x18]) + Data("ftypisom".utf8) + Data(count: 64),
                disposition: #"attachment; filename="clip.command""#)
        }
        defer { server.stop() }

        _ = try await servedService(destination: folder).download(urlString: "http://media.test:\(server.port)/other.mp4")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["clip.mp4"])
    }

    func testDirectDownloadThatFailsValidationLeavesNoTemporaryFile() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-media-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let server = try LocalMediaHTTPServer { _, _ in .ok(contentType: "video/mp4", body: Data("not a movie".utf8)) }
        defer { server.stop() }
        let fileSystem = StagingRecordingFileSystem()
        do {
            let service = servedService(destination: folder, fileSystem: fileSystem)
            _ = try await service.download(urlString: "http://media.test:\(server.port)/clip.mp4")
            XCTFail("Expected the file signature check to fail")
        } catch {
            XCTAssertEqual(error as? MediaNetworkPolicyFailure, .invalidSignature)
        }
        XCTAssertEqual(fileSystem.staged.count, 1)
        XCTAssertFalse(try FileManager.default.fileExists(at: XCTUnwrap(fileSystem.staged.first)))
    }

    func testRelativeRedirectKeepsTheOriginalHostnameAndHonorsTheExactHopLimit() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let server = try LocalMediaHTTPServer { path, _ in
            switch path {
            case "/ok.mp4": return .ok(contentType: "video/mp4", body: Data([0, 0, 0, 0x18]) + Data("ftypisom".utf8))
            case "/one.mp4": return .redirect(to: "/ok.mp4")
            default: return .redirect(to: "/one.mp4")
            }
        }
        defer { server.stop() }
        let service = MediaDownloadService(dependencies: .init(
            destination: folder, networkPolicy: MediaNetworkPolicy(locator: CountingLoopbackLocator(), maxRedirects: 1)
        ))
        let base = "http://media.test:\(server.port)"
        _ = try await service.download(urlString: base + "/one.mp4")
        do {
            _ = try await service.download(urlString: base + "/two.mp4")
            XCTFail("Expected a redirect limit error")
        } catch {
            XCTAssertEqual(error as? MediaNetworkPolicyFailure, .tooManyRedirects)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["ok.mp4"])
    }

    func testDirectTransferStopsAtSizeLimitWithAndWithoutContentLength() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let server = try LocalMediaHTTPServer { path, _ in
            let data = Data([0, 0, 0, 0x18]) + Data("ftypisom".utf8) + Data(count: 1024)
            return path == "/chunked.mp4" ? .chunked(data) : .ok(contentType: "video/mp4", body: data)
        }
        defer { server.stop() }
        let service = MediaDownloadService(dependencies: .init(
            destination: folder, networkPolicy: MediaNetworkPolicy(locator: CountingLoopbackLocator(), maxBytes: 512)
        ))
        for path in ["chunked", "known"] {
            do {
                _ = try await service.download(urlString: "http://media.test:\(server.port)/\(path).mp4")
                XCTFail("Expected file size limit")
            } catch {
                XCTAssertEqual(error as? MediaNetworkPolicyFailure, .responseTooLarge)
            }
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    func testDirectDownloadResolvesDNSOncePerHopAndSendsTheOriginalHost() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-media-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let mp4 = Data([0, 0, 0, 0x18]) + Data("ftypisom".utf8) + Data(count: 1024)
        let server = try LocalMediaHTTPServer { path, port in
            switch path {
            case "/direct.mp4":
                return .ok(contentType: "video/mp4", body: mp4)
            case "/hop0.mp4":
                return .redirect(to: "http://hop1.test:\(port)/hop1.mp4")
            case "/hop1.mp4":
                return .redirect(to: "http://hop2.test:\(port)/hop2.mp4")
            case "/hop2.mp4":
                return .redirect(to: "http://hop3.test:\(port)/direct.mp4")
            default:
                return .ok(contentType: "video/mp4", body: mp4)
            }
        }
        defer { server.stop() }

        let locator = CountingLoopbackLocator()
        let service = MediaDownloadService(dependencies: .init(
            destination: folder,
            networkPolicy: MediaNetworkPolicy(locator: locator)
        ))

        // 0 redirects -> exactly 1 DNS lookup
        _ = try await service.download(urlString: "http://direct.test:\(server.port)/direct.mp4")
        XCTAssertEqual(locator.count, 1)
        XCTAssertEqual(server.hosts, ["direct.test:\(server.port)"])
        XCTAssertEqual(service.activeTransportTaskCount, 0)

        // 3 redirects -> exactly 1 + 3 = 4 additional DNS lookups
        locator.reset()
        _ = try await service.download(urlString: "http://hop0.test:\(server.port)/hop0.mp4")
        XCTAssertEqual(locator.count, 4)
        XCTAssertEqual(server.hosts, ["direct", "hop0", "hop1", "hop2", "hop3"].map { "\($0).test:\(server.port)" })
        XCTAssertEqual(service.activeTransportTaskCount, 0)
    }

    func testMidStreamResetAndCancellationLeaveServiceHealthy() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-media-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let mp4 = Data([0, 0, 0, 0x18]) + Data("ftypisom".utf8) + Data(count: 1024)
        let server = try LocalMediaHTTPServer { path, _ in
            switch path {
            case "/reset.mp4":
                return .midStreamReset(declaredLength: 65_536, initialChunk: mp4)
            case "/hang.mp4":
                return .hangAfterHeaders(declaredLength: 65_536)
            case "/blocked-redirect.mp4":
                return .redirect(to: "http://127.0.0.1/secret.mp4")
            default:
                return .ok(contentType: "video/mp4", body: mp4)
            }
        }
        defer { server.stop() }

        let service = MediaDownloadService(dependencies: .init(
            destination: folder,
            networkPolicy: MediaNetworkPolicy(locator: CountingLoopbackLocator())
        ))

        // 1. Mid-stream TCP RST
        do {
            _ = try await service.download(urlString: "http://media.test:\(server.port)/reset.mp4")
            XCTFail("Expected mid-stream reset to fail")
        } catch {}
        XCTAssertEqual(service.activeTransportTaskCount, 0)

        // 2. Redirect to private IP is blocked cleanly
        do {
            _ = try await service.download(urlString: "http://media.test:\(server.port)/blocked-redirect.mp4")
            XCTFail("Expected redirect to 127.0.0.1 to fail")
        } catch {
            XCTAssertEqual(error as? MediaNetworkPolicyFailure, .blockedDestination)
        }
        XCTAssertEqual(service.activeTransportTaskCount, 0)

        // 3. Cancellation of a hung stream completes promptly
        let task = Task {
            try await service.download(urlString: "http://media.test:\(server.port)/hang.mp4")
        }
        try await Task.sleep(for: .milliseconds(50))
        let cancelStart = ContinuousClock.now
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertLessThan(cancelStart.duration(to: .now), .milliseconds(500))
        XCTAssertEqual(service.activeTransportTaskCount, 0)

        // 4. Subsequent download still succeeds
        _ = try await service.download(urlString: "http://media.test:\(server.port)/good.mp4")
        XCTAssertEqual(service.activeTransportTaskCount, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["good.mp4"])
    }

    private func servedService(destination: URL, fileSystem: any MediaArtifactFileSystem = FileManager.default) -> MediaDownloadService {
        MediaDownloadService(dependencies: .init(
            destination: destination,
            artifactFileSystem: fileSystem,
            networkPolicy: MediaNetworkPolicy(locator: CountingLoopbackLocator())
        ))
    }

    func testYTDLPProgressNeverExceedsTheReportedTotal() throws {
        let parser = YTDLPProgressParser()
        let update = try XCTUnwrap(parser.parse("[download] 120.0% of 2048B"))
        XCTAssertEqual(update.fractionCompleted, 1)
        XCTAssertEqual(update.bytesReceived, 2048)
    }

    func testYTDLPProgressIgnoresUnrepresentableSizesAndDurations() throws {
        let parser = YTDLPProgressParser()
        let large = String(repeating: "9", count: 36)
        let update = try XCTUnwrap(parser.parse("[download] 45% of \(large)TiB at \(large)GiB/s ETA \(large):00"))
        XCTAssertEqual(update.fractionCompleted, 0.45)
        XCTAssertEqual(update.bytesReceived, 0)
        XCTAssertNil(update.totalBytes)
        XCTAssertNil(update.speedBytesPerSecond)
        XCTAssertNil(update.estimatedTimeRemaining)
        XCTAssertNil(parser.parse("[download] " + String(repeating: "9", count: 400) + "%"))
    }

    func testYTDLPParserReportsPlaylistPositionAndByteProgress() {
        let parser = YTDLPProgressParser()

        XCTAssertEqual(parser.parse("[download] Downloading item 3 of 12")?.currentItem, 3)
        let progress = parser.parse("[download] 25.0% of 4.00MiB at 1.00MiB/s ETA 00:03")

        XCTAssertEqual(progress?.totalItems, 12)
        XCTAssertEqual(progress?.fractionCompleted ?? -1, 0.25, accuracy: 0.0001)
        XCTAssertEqual(progress?.totalBytes, 4 * 1_048_576)
        XCTAssertEqual(progress?.bytesReceived, 1 * 1_048_576)
        XCTAssertEqual(progress?.speedBytesPerSecond ?? -1, 1 * 1_048_576, accuracy: 0.0001)
        XCTAssertEqual(progress?.estimatedTimeRemaining ?? -1, 3, accuracy: 0.0001)
    }

    func testYTDLPParserExtractsProgressFieldsWhenOutputOrderVaries() {
        let parser = YTDLPProgressParser()

        let progress = parser.parse("[download] ETA 00:03 at 1.00MiB/s 25.0% of 4.00MiB")

        XCTAssertEqual(progress?.fractionCompleted ?? -1, 0.25, accuracy: 0.0001)
        XCTAssertEqual(progress?.totalBytes, 4 * 1_048_576)
        XCTAssertEqual(progress?.speedBytesPerSecond ?? -1, 1 * 1_048_576, accuracy: 0.0001)
        XCTAssertEqual(progress?.estimatedTimeRemaining ?? -1, 3, accuracy: 0.0001)
    }

    func testYTDLPParserHandlesLongOutputWorkload() {
        let line = "[download] 42.0% of ~ 10.0MiB at 2.0MiB/s ETA 00:03"
        var parsed = 0
        let parser = YTDLPProgressParser()

        measure {
            for _ in 0..<10_000 {
                if parser.parse(line) != nil { parsed += 1 }
            }
        }

        XCTAssertEqual(parsed, 100_000)
    }

    func testYTDLPParserUsesFilenameInsteadOfAbsoluteDestinationPath() {
        let parser = YTDLPProgressParser()

        let progress = parser.parse(#"[Merger] Merging formats into "/Users/person/Downloads/A useful video.webm""#)

        XCTAssertEqual(progress?.title, "A useful video.webm")
        XCTAssertEqual(progress?.message, "Finishing A useful video.webm")
    }

    func testMediaURLParserAcceptsMultipleLinksAndRemovesDuplicates() {
        let urls = MediaDownloadProvider.mediaURLs(in: """
        https://example.com/one.mp4
        https://example.com/two.mp3 https://example.com/one.mp4
        https://example.com/not-media.txt
        """)

        XCTAssertEqual(urls.map(\.lastPathComponent), ["one.mp4", "two.mp3"])
    }

    func testMediaURLParserPreservesRejectedBatchInput() {
        let remaining = MediaDownloadProvider.links(in: "https://example.com/one.mp4 not-a-link").remainingInput

        XCTAssertEqual(remaining, "not-a-link")
    }

    func testPastedLinksAreRemovedByRangeEvenWhenNormalizedOrOverlapping() {
        let input = "🌱 keep\nhttps://youtu.be/abc https://youtu.be/abcdef\nyoutu.be/example\nyoutu.be/example"
        XCTAssertEqual(MediaDownloadProvider.mediaURLs(in: input).count, 3)
        XCTAssertEqual(MediaDownloadProvider.links(in: input).remainingInput, "🌱 keep")
        let mixed = "https://example.org/song.mp3 https://example.org/song.mp3.txt"
        XCTAssertEqual(MediaDownloadProvider.links(in: mixed).remainingInput, "https://example.org/song.mp3.txt")
    }

    func testCommaSeparatedLinksPreserveSignedQueryParametersAndRejectedText() {
        let first = "https://example.com/audio.mp3?range=1,2&source=a%2Fb"
        let second = "https://youtu.be/test"
        let links = MediaDownloadProvider.links(in: "\(first),\(second), \(second)\nkeep, this")
        XCTAssertEqual(links.urls.map(\.absoluteString), [first, second])
        XCTAssertEqual(links.duplicates, 1)
        XCTAssertEqual(links.remainingInput, "keep, this")
    }

    func testMediaSearchCoversShortLinksAndSupportedContainersButLeavesHomePagesAlone() {
        for link in ["https://pin.it/12345", "https://redd.it/abc", "https://fb.watch/a1b", "https://threads.com/@abc/post/example"] {
            XCTAssertEqual(MediaDownloadProvider.mediaURLs(in: link).first?.absoluteString, link)
        }
        for ext in ["m4v", "opus", "avi", "aiff", "MP4"] {
            let link = "https://example.com/track.\(ext)?token=123"
            XCTAssertEqual(MediaDownloadProvider.mediaURLs(in: link).first?.absoluteString, link)
        }
        for link in ["https://youtube.com/", "https://x.com/home", "https://instagram.com", "https://example.com/notes.txt"] {
            XCTAssertTrue(MediaDownloadProvider.mediaURLs(in: link).isEmpty, link)
        }
    }

    func testMediaCapabilitiesReportInstalledYTDLPAsReady() {
        let service = MediaDownloadService(dependencies: .init(
            executableLocator: ExecutableLocator(fileInfo: { $0 == "/opt/homebrew/bin/yt-dlp" })
        ))

        XCTAssertEqual(service.mediaCapabilities().youtube, .ready(label: "YouTube · yt-dlp ready"))
    }

    func testMediaCapabilitiesReportAutomaticSetupWhenHomebrewIsAvailable() {
        let service = MediaDownloadService(dependencies: .init(
            executableLocator: ExecutableLocator(fileInfo: { $0 == "/opt/homebrew/bin/brew" })
        ))

        XCTAssertEqual(service.mediaCapabilities().youtube, .ready(label: "YouTube · yt-dlp installs automatically"))
    }

    func testMediaCapabilitiesReportHostedCobaltAsUnavailableWithoutAuthorization() {
        let service = MediaDownloadService(dependencies: .init(
            cobaltEndpoint: URL(string: "https://api.cobalt.tools/"),
            cobaltAuthorization: nil,
            executableLocator: ExecutableLocator(fileInfo: { $0 == "/opt/homebrew/bin/yt-dlp" })
        ))

        XCTAssertEqual(
            service.mediaCapabilities().cobalt,
            .unavailable(label: "Cobalt · unavailable", reason: "The hosted API requires authorization; yt-dlp is used instead")
        )
    }

    func testCobaltResponseParsesCurrentTunnelAndFilenameShape() throws {
        let response = try CobaltMediaResponse.parse(data: Data(#"{"status":"tunnel","url":"https://cdn.example/video.mp4","filename":"video.mp4"}"#.utf8))

        XCTAssertEqual(response.url, URL(string: "https://cdn.example/video.mp4"))
        XCTAssertEqual(response.filename, "video.mp4")
    }

    func testCobaltResponseParsesLocalProcessingTunnelArray() throws {
        let response = try CobaltMediaResponse.parse(data: Data(#"{"status":"local-processing","tunnel":["https://cdn.example/video.mp4"],"output":{"filename":"video.mp4"}}"#.utf8))

        XCTAssertEqual(response.url, URL(string: "https://cdn.example/video.mp4"))
        XCTAssertEqual(response.filename, "video.mp4")
    }

    func testCobaltResponseSurfacesStructuredErrors() {
        XCTAssertThrowsError(try CobaltMediaResponse.parse(data: Data(#"{"status":"error","error":{"code":"error.api.auth.jwt.missing"}}"#.utf8))) { error in
            XCTAssertEqual(error as? MediaDownloadError, .message("cobalt error: error.api.auth.jwt.missing"))
        }
    }

    @MainActor
    func testDownloadManagerKeepsActiveItemsUntilFinished() {
        let manager = MediaDownloadManager()
        let id = UUID()
        manager.start(id: id, sourceURL: "https://example.com/video.mp4")

        XCTAssertEqual(manager.activeCount, 1)
        manager.update(id: id, progress: MediaDownloadProgress(
            phase: .downloading,
            title: "video.mp4",
            message: "Downloading",
            bytesReceived: 50,
            totalBytes: 100,
            fractionCompletedOverride: nil,
            speedBytesPerSecond: 25,
            estimatedTimeRemaining: 2,
            currentItem: nil,
            totalItems: nil
        ))
        XCTAssertEqual(manager.items.first?.progress.fractionCompleted, 0.5)

        manager.complete(id: id, message: "Downloaded video.mp4")
        XCTAssertEqual(manager.activeCount, 0)
        XCTAssertEqual(manager.items.first?.status, .completed)
        manager.clearFinished()
        XCTAssertTrue(manager.items.isEmpty)
    }

    @MainActor
    func testDownloadManagerPreservesSavedFilesAfterCompletion() {
        let manager = MediaDownloadManager()
        let id = UUID()
        let savedFile = URL(fileURLWithPath: "/tmp/video.mp4")
        manager.start(id: id, sourceURL: "https://example.com/video.mp4")
        var completed = MediaDownloadProgress.starting(title: "video.mp4")
        completed.phase = .completed
        completed.outputURLs = [savedFile]
        manager.update(id: id, progress: completed)
        manager.complete(id: id, message: "Downloaded video.mp4")
        manager.update(id: id, progress: .starting(title: "stale progress"))

        XCTAssertEqual(manager.items.first?.progress.outputURLs, [savedFile])
        XCTAssertEqual(manager.items.first?.progress.title, "video.mp4")
    }

    @MainActor
    func testActionRunnerPublishesStructuredProgressToTheManager() async {
        let manager = MediaDownloadManager()
        let runner = ActionRunner.isolated(
            diagnostics: DiagnosticsService(),
            mediaDownloadService: ProgressMediaDownloadService(),
            mediaDownloadManager: manager
        )
        let request = CommandExecutionRequest(
            commandID: "test.media.progress",
            action: CommandAction(
                id: "test.media.progress.perform",
                title: "Download",
                behavior: DownloadMediaAction(url: "https://example.com/video.mp4")
            )
        )

        let outcome = await runner.execute(request) { _ in }

        guard case .stayOpen(message: "Downloaded video.mp4") = outcome else {
            return XCTFail("Expected the media download to complete")
        }
        XCTAssertEqual(manager.items.first?.status, .completed)
        XCTAssertEqual(manager.items.first?.progress.fractionCompleted, 1)
        XCTAssertEqual(manager.items.first?.progress.outputURLs, [URL(fileURLWithPath: "/tmp/video.mp4")])
    }

    @MainActor
    func testBatchActionStartsEveryLinkAsAnIndependentDownload() async throws {
        let service = RecordingMediaDownloadService()
        let manager = MediaDownloadManager()
        let runner = ActionRunner.isolated(
            diagnostics: DiagnosticsService(),
            mediaDownloadService: service,
            mediaDownloadManager: manager
        )
        let urls = ["https://example.com/one.mp4", "https://example.com/two.mp4"]
        let request = CommandExecutionRequest(
            commandID: "test.media.batch",
            action: CommandAction(id: "test.media.batch.perform", title: "Download All", behavior: DownloadMediaBatchAction(urls: urls))
        )

        let outcome = await runner.execute(request) { _ in }
        XCTAssertEqual(outcome, .open(route: .mediaDownloads))

        for _ in 0..<20 where await service.urls().count < urls.count {
            try await Task.sleep(for: .milliseconds(10))
        }
        let recordedURLs = await service.urls()
        XCTAssertEqual(Set(recordedURLs), Set(urls))
        XCTAssertEqual(manager.items.count, 2)
    }

    @MainActor
    func testCancellingBatchStopsActiveDownloadsAndDoesNotStartPendingLinks() async {
        let manager = MediaDownloadManager()
        let started = expectation(description: "All three download slots are busy")
        started.expectedFulfillmentCount = 3
        let service = SuspendingMediaDownloadService(started: started, suspendAll: true)
        let runner = ActionRunner.isolated(diagnostics: DiagnosticsService(), mediaDownloadService: service, mediaDownloadManager: manager)
        let urls = (0..<8).map { "https://example.com/\($0).mp4" }
        let request = CommandExecutionRequest(
            commandID: "test.media.batch",
            action: CommandAction(id: "batch", title: "Download All", behavior: DownloadMediaBatchAction(urls: urls))
        )
        let task = Task { await runner.execute(request) { _ in } }
        await fulfillment(of: [started], timeout: 3)
        XCTAssertEqual(manager.activeCount, 3)
        runner.cancel(request.invocation.cancellationID)
        let outcome = await task.value
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(manager.items.count, 3)
        XCTAssertTrue(manager.items.allSatisfy { $0.status == .cancelled })
        XCTAssertEqual(manager.activeCount, 0)
    }

    @MainActor
    func testCancellingOneSearchBatchRowLeavesOtherDownloadsRunning() async throws {
        let manager = MediaDownloadManager()
        let started = expectation(description: "First link is downloading")
        let service = SuspendingMediaDownloadService(started: started)
        let runner = ActionRunner.isolated(diagnostics: DiagnosticsService(), mediaDownloadService: service, mediaDownloadManager: manager)
        let urls = (0..<5).map { "https://example.com/\($0).mp4" }
        let request = CommandExecutionRequest(
            commandID: "test.media.batch",
            action: CommandAction(id: "batch", title: "Download All", behavior: DownloadMediaBatchAction(urls: urls))
        )
        let task = Task { await runner.execute(request) { _ in } }
        defer { task.cancel() }
        await fulfillment(of: [started], timeout: 3)
        let id = try XCTUnwrap(manager.items.first { $0.sourceURL == urls[0] }?.id)
        runner.cancel(id)
        let outcome = await task.value
        XCTAssertEqual(outcome, .open(route: .mediaDownloads))
        XCTAssertEqual(manager.item(for: id)?.status, .cancelled)
        XCTAssertEqual(manager.items.filter { $0.status == .completed }.count, 4)
        XCTAssertEqual(manager.activeCount, 0)
    }

    func testProcessRunnerPublishesCompleteOutputLinesWithoutDroppingResult() {
        let collector = OutputCollector()
        let result = ProcessRunner.runSynchronously(
            path: "/bin/sh",
            arguments: ["-c", "printf 'out-one\\nout-two\\n'; printf 'err-one\\n' >&2"],
            onOutput: { collector.append($0) }
        )

        XCTAssertEqual(result?.exitCode, 0)
        XCTAssertEqual(result?.stdout, "out-one\nout-two\n")
        XCTAssertEqual(result?.stderr, "err-one\n")
        XCTAssertEqual(collector.lines.count, 3)
        XCTAssertTrue(collector.lines.contains(ProcessOutputLine(stream: .stdout, line: "out-one")))
        XCTAssertTrue(collector.lines.contains(ProcessOutputLine(stream: .stdout, line: "out-two")))
        XCTAssertTrue(collector.lines.contains(ProcessOutputLine(stream: .stderr, line: "err-one")))
    }
}

private struct EmptyMediaNetworkLocator: MediaNetworkAddressLocating {
    func addresses(for _: String) -> [String] { [] }
}

private struct StaticPublicMediaNetworkLocator: MediaNetworkAddressLocating {
    func addresses(for _: String) -> [String] { ["93.184.216.34"] }
}

private final class CountingLoopbackLocator: MediaNetworkAddressLocating {
    private let calls = OSAllocatedUnfairLock(initialState: 0)
    var count: Int { calls.withLock { $0 } }
    func reset() { calls.withLock { $0 = 0 } }
    func addresses(for _: String) -> [String] {
        calls.withLock { $0 += 1 }
        return ["localhost"]
    }
}

private final class LocalMediaHTTPServer: Sendable {
    enum Behavior: Sendable {
        case ok(contentType: String, body: Data, disposition: String? = nil)
        case chunked(Data)
        case redirect(to: String)
        case midStreamReset(declaredLength: Int, initialChunk: Data)
        case hangAfterHeaders(declaredLength: Int)
    }

    private let receivedHosts = OSAllocatedUnfairLock(initialState: [String]())
    var hosts: [String] { receivedHosts.withLock { $0 } }
    private let listenFD: Int32
    let port: UInt16
    private let handler: @Sendable (String, UInt16) -> Behavior
    private let state = OSAllocatedUnfairLock(initialState: (stopped: false, heldFDs: [Int32]()))

    init(handler: @escaping @Sendable (String, UInt16) -> Behavior) throws {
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
        while state.withLock({ !$0.stopped }) {
            let count = recv(clientFD, &buffer, buffer.count, 0)
            guard count > 0 else { break }
            let requestText = String(decoding: buffer.prefix(count), as: UTF8.self)
            if let host = requestText.components(separatedBy: "\r\n").first(where: { $0.lowercased().hasPrefix("host: ") }) {
                receivedHosts.withLock { $0.append(String(host.dropFirst(6))) }
            }
            let firstLine = requestText.split(separator: "\r\n", maxSplits: 1).first ?? ""
            let parts = firstLine.split(separator: " ")
            let path = parts.count >= 2 ? String(parts[1]) : "/"

            switch handler(path, port) {
            case let .ok(contentType, body, disposition):
                let name = disposition.map { "Content-Disposition: \($0)\r\n" } ?? ""
                let header = "HTTP/1.1 200 OK\r\n\(name)Content-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: keep-alive\r\n\r\n"
                sendAll(Data(header.utf8) + body, to: clientFD)
            case let .chunked(body):
                let header = "HTTP/1.1 200 OK\r\nContent-Type: video/mp4\r\nTransfer-Encoding: chunked\r\n\r\n"
                sendAll(Data((header + String(body.count, radix: 16) + "\r\n").utf8) + body + Data("\r\n0\r\n\r\n".utf8), to: clientFD)
            case let .redirect(to):
                let header = "HTTP/1.1 302 Found\r\nLocation: \(to)\r\nContent-Length: 0\r\nConnection: keep-alive\r\n\r\n"
                sendAll(Data(header.utf8), to: clientFD)
            case let .midStreamReset(declaredLength, initialChunk):
                let header = "HTTP/1.1 200 OK\r\nContent-Type: video/mp4\r\nContent-Length: \(declaredLength)\r\nConnection: close\r\n\r\n"
                sendAll(Data(header.utf8) + initialChunk, to: clientFD)
                var lg = linger(l_onoff: 1, l_linger: 0)
                setsockopt(clientFD, SOL_SOCKET, SO_LINGER, &lg, socklen_t(MemoryLayout<linger>.size))
                close(clientFD)
                return
            case let .hangAfterHeaders(declaredLength):
                let header = "HTTP/1.1 200 OK\r\nContent-Type: video/mp4\r\nContent-Length: \(declaredLength)\r\n\r\n"
                sendAll(Data(header.utf8), to: clientFD)
                let shouldClose = state.withLock { state -> Bool in
                    if state.stopped { return true }
                    state.heldFDs.append(clientFD)
                    return false
                }
                if shouldClose { close(clientFD) }
                return
            }
        }
        close(clientFD)
    }

    private func sendAll(_ data: Data, to fd: Int32) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let sent = send(fd, base.advanced(by: written), raw.count - written, 0)
                if sent <= 0 { break }
                written += sent
            }
        }
    }
}

private final class StagingRecordingFileSystem: MediaArtifactFileSystem {
    private let moves = OSAllocatedUnfairLock(initialState: [URL]())
    var staged: [URL] { moves.withLock { $0 } }

    func createDirectory(at url: URL) throws { try FileManager.default.createDirectory(at: url) }
    func fileExists(at url: URL) -> Bool { FileManager.default.fileExists(at: url) }
    func readPrefix(at url: URL, length: Int) throws -> Data {
        moves.withLock { $0.append(url) }
        return try FileManager.default.readPrefix(at: url, length: length)
    }
    func moveItem(at source: URL, to destination: URL) throws {
        try FileManager.default.moveItem(at: source, to: destination)
    }
    func removeItem(at url: URL) throws { try FileManager.default.removeItem(at: url) }
    func temporaryDirectory(prefix: String) throws -> URL { try FileManager.default.temporaryDirectory(prefix: prefix) }
    func fileSize(at url: URL) throws -> Int64 { try FileManager.default.fileSize(at: url) }
    func regularFiles(in directory: URL) throws -> [URL] { try FileManager.default.regularFiles(in: directory) }
}

private final class DelayedMediaURLProtocol: URLProtocol {
    nonisolated(unsafe) static var onStart: (() -> Void)?
    nonisolated(unsafe) static var onStop: (() -> Void)?

    override class func canInit(with _: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.onStart?() }
    override func stopLoading() { Self.onStop?() }

    static func reset() {
        onStart = nil
        onStop = nil
    }
}

private struct RejectingProcessRunner: ProcessRunning {
    func run(path _: String, arguments _: [String], timeout _: TimeInterval, outputLimit _: Int, environment _: [String: String]?, currentDirectoryURL _: URL?, onOutput _: (@Sendable (ProcessOutputLine) -> Void)?) async throws -> ProcessResult {
        throw CancellationError()
    }
}

private final class ExecutableAvailability: Sendable {
    private let ytDLPInstalled = OSAllocatedUnfairLock(initialState: false)

    func exists(_ path: String) -> Bool {
        let installed = ytDLPInstalled.withLock { $0 }
        return path == "/opt/homebrew/bin/brew" || (path == "/opt/homebrew/bin/yt-dlp" && installed)
    }

    func installYTDLP() {
        ytDLPInstalled.withLock { $0 = true }
    }
}

private final class AutoInstallingProcessRunner: ProcessRunning, Sendable {
    private let availability: ExecutableAvailability
    private let installDelay: Duration
    private let recorded = OSAllocatedUnfairLock(uncheckedState: (paths: [String](), arguments: [[String]](), searchPath: ""))

    var searchPath: String { recorded.withLockUnchecked { $0.searchPath } }

    init(availability: ExecutableAvailability, installDelay: Duration = .zero) {
        self.availability = availability
        self.installDelay = installDelay
    }

    var paths: [String] {
        recorded.withLockUnchecked { $0.paths }
    }

    var arguments: [[String]] {
        recorded.withLockUnchecked { $0.arguments }
    }

    func run(path: String, arguments: [String], timeout _: TimeInterval, outputLimit _: Int, environment: [String: String]?,
             currentDirectoryURL _: URL?, onOutput _: (@Sendable (ProcessOutputLine) -> Void)?) async throws -> ProcessResult {
        recorded.withLockUnchecked { box in
            box.paths.append(path)
            box.arguments.append(arguments)
            box.searchPath = environment?["PATH"] ?? ""
        }
        guard path == "/opt/homebrew/bin/brew" else { throw CancellationError() }
        try await Task.sleep(for: installDelay)
        availability.installYTDLP()
        return try await ProcessRunner.run(path: "/usr/bin/true", arguments: [])
    }
}

private actor ProgressMediaDownloadService: MediaDownloading {

    func download(
        urlString: String,
        status: (@MainActor @Sendable (String) -> Void)?
    ) async throws -> String {
        try await download(urlString: urlString, status: status, progress: nil)
    }

    func download(
        urlString _: String,
        status: (@MainActor @Sendable (String) -> Void)?,
        progress: (@MainActor @Sendable (MediaDownloadProgress) -> Void)?
    ) async throws -> String {
        if let status { await status("Downloading video.mp4") }
        if let progress {
            await progress(MediaDownloadProgress(
                phase: .downloading,
                title: "video.mp4",
                message: "Downloading",
                bytesReceived: 100,
                totalBytes: 100,
                fractionCompletedOverride: nil,
                speedBytesPerSecond: 25,
                estimatedTimeRemaining: 0,
                currentItem: nil,
                totalItems: nil,
                outputURLs: [URL(fileURLWithPath: "/tmp/video.mp4")]
            ))
        }
        return "Downloaded video.mp4"
    }
}

private actor RecordingMediaDownloadService: MediaDownloading {
    private var recordedURLs: [String] = []

    func download(
        urlString: String,
        status _: (@MainActor @Sendable (String) -> Void)?
    ) async throws -> String {
        recordedURLs.append(urlString)
        return "Downloaded \(URL(string: urlString)?.lastPathComponent ?? "media")"
    }

    func urls() -> [String] { recordedURLs }
}

private struct SuspendingMediaDownloadService: MediaDownloading {
    let started: XCTestExpectation
    var suspendAll = false

    func download(urlString: String, status: (@MainActor @Sendable (String) -> Void)?) async throws -> String {
        if suspendAll || urlString.hasSuffix("/0.mp4") {
            started.fulfill()
            try await Task.sleep(for: .seconds(5))
        }
        return "Done"
    }
}

private final class OutputCollector: Sendable {
    private let storage = OSAllocatedUnfairLock<[ProcessOutputLine]>(initialState: [])

    var lines: [ProcessOutputLine] {
        storage.withLock { $0 }
    }

    func append(_ line: ProcessOutputLine) {
        storage.withLock { $0.append(line) }
    }
}

@MainActor
final class MediaDownloadSelectionTests: XCTestCase {
    func testArrowsWalkActiveThenRecentAndRemoveKeepsAPlace() {
        let manager = MediaDownloadManager()
        let done = UUID(), failed = UUID(), active = UUID()
        manager.start(id: done, sourceURL: "https://example.com/a.mp4")
        manager.complete(id: done, message: "")
        manager.start(id: failed, sourceURL: "https://example.com/b.mp4")
        manager.fail(id: failed, message: "nope")
        manager.start(id: active, sourceURL: "https://example.com/c.mp4")

        XCTAssertEqual(manager.listedItems.map(\.id), [active, failed, done])
        manager.moveSelection(offset: 1)
        XCTAssertEqual(manager.selectedID, active)
        manager.removeSelected()
        XCTAssertEqual(manager.listedItems.count, 3)
        manager.moveSelection(offset: 1)
        manager.removeSelected()
        XCTAssertEqual(manager.listedItems.map(\.id), [active, done])
        XCTAssertEqual(manager.selectedID, done)
        manager.moveSelection(offset: -5)
        XCTAssertEqual(manager.selectedID, active)
    }

    func testRemovingASelectedRowOrClearingFinishedKeepsSelectionValid() {
        let manager = MediaDownloadManager()
        let first = UUID(), second = UUID(), active = UUID()
        for id in [first, second, active] { manager.start(id: id, sourceURL: "https://example.org/clip.mp4") }
        manager.complete(id: first, message: "Saved")
        manager.fail(id: second, message: "Failed")
        manager.selectedID = second
        manager.remove(id: second)
        XCTAssertEqual(manager.selectedID, first)
        manager.clearFinished()
        XCTAssertEqual(manager.selectedID, active)
        XCTAssertNil(manager.lastCompletedID)
        manager.cancel(id: active)
        manager.remove(id: active)
        XCTAssertNil(manager.selectedID)
        XCTAssertFalse(manager.hasItems)
    }

    func testLateCompletionCannotReplaceACancelledRow() {
        let manager = MediaDownloadManager()
        let id = UUID()
        manager.start(id: id, sourceURL: "https://example.org/clip.mp4")
        manager.cancel(id: id)
        manager.complete(id: id, message: "Late response")
        manager.fail(id: id, message: "Late failure")
        XCTAssertEqual(manager.item(for: id)?.status, .cancelled)
        XCTAssertEqual(manager.recentIDs, [id])
        XCTAssertEqual(manager.completionSequence, 0)
    }

    func testPastedLinksAppendOnNewLines() {
        let manager = MediaDownloadManager()
        manager.composerMessage = "old"
        manager.pasteText("https://example.com/a.mp4")
        manager.pasteText("https://example.com/b.mp4")
        XCTAssertEqual(manager.composerText, "https://example.com/a.mp4\nhttps://example.com/b.mp4")
        XCTAssertNil(manager.composerMessage)
    }

    func testStart500ItemsPreservesNewestFirstOrderingAndCompletionTracking() {
        let manager = MediaDownloadManager()
        var ids: [UUID] = []
        ids.reserveCapacity(500)
        for i in 0..<500 {
            let id = UUID()
            ids.append(id)
            manager.start(id: id, sourceURL: "https://www.example.com/video-\(i).mp4")
        }
        XCTAssertEqual(manager.activeCount, 500)
        XCTAssertEqual(manager.items.count, 500)
        XCTAssertEqual(manager.items.first?.id, ids.last)
        XCTAssertEqual(manager.items.last?.id, ids.first)
        XCTAssertEqual(manager.items.first?.sourceHost, "example.com")

        // Complete an older item after a newer item — newest-started order must be preserved in recentIDs
        manager.complete(id: ids[400], message: "done 400")
        XCTAssertEqual(manager.lastCompletedID, ids[400])
        XCTAssertEqual(manager.completionSequence, 1)
        manager.complete(id: ids[100], message: "done 100")
        XCTAssertEqual(manager.lastCompletedID, ids[100])
        XCTAssertEqual(manager.completionSequence, 2)
        XCTAssertEqual(manager.activeCount, 498)
        XCTAssertEqual(manager.listedItems.suffix(2).map(\.id), [ids[400], ids[100]])

        manager.clearFinished()
        XCTAssertEqual(manager.items.count, 498)
    }

    func testMediaURLPreFilterRejectsLargePlainTextAndPreservesBareMediaLinks() {
        let plainText = String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 500)
        let links = MediaDownloadProvider.links(in: plainText)
        XCTAssertTrue(links.urls.isEmpty)
        XCTAssertEqual(links.duplicates, 0)

        let punctuated = MediaDownloadProvider.mediaURLs(in: "https://files.example.org/Song%20(Live).mp3")
        XCTAssertEqual(punctuated.count, 1)
        let bare = MediaDownloadProvider.mediaURLs(in: "youtube.com/watch?v=abc123")
        XCTAssertEqual(bare.count, 1)
        let shortYT = MediaDownloadProvider.mediaURLs(in: "https://youtu.be/abc123")
        XCTAssertEqual(shortYT.count, 1)
    }

    func testYTDLPParserHandlesStressAndNonMatchingLines() {
        let parser = YTDLPProgressParser()
        XCTAssertNil(parser.parse("[youtube] abc123: Downloading webpage"))
        let stress = "[download] 10% " + String(repeating: "x", count: 2_000)
        let parsed = parser.parse(stress)
        XCTAssertEqual(parsed?.fractionCompleted ?? -1, 0.10, accuracy: 0.0001)
    }
}
