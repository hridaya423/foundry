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
            XCTAssertTrue(runner.arguments[1].contains("youtube:player_client=android,web"))
            XCTAssertTrue(runner.arguments[1].contains("bv*[vcodec^=avc1][height<=1080]+ba[ext=m4a]/b[ext=mp4]/b"))
            XCTAssertTrue(runner.arguments[1].contains("--merge-output-format"))
            let limit = runner.arguments[1].firstIndex(of: "--max-filesize").map { runner.arguments[1][$0 + 1] }
            XCTAssertEqual(limit, String(512 * 1024 * 1024), "yt-dlp stops at the size limit instead of downloading first")
        } catch {
            XCTFail("Unexpected error: \(error)")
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

    func testCancellingDirectDownloadCancelsTheUnderlyingRequest() async throws {
        let started = expectation(description: "Direct request started")
        let stopped = expectation(description: "Direct request stopped")
        DelayedMediaURLProtocol.onStart = { started.fulfill() }
        DelayedMediaURLProtocol.onStop = { stopped.fulfill() }
        defer { DelayedMediaURLProtocol.reset() }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DelayedMediaURLProtocol.self]
        let service = MediaDownloadService(dependencies: .init(
            session: URLSession(configuration: configuration),
            networkPolicy: MediaNetworkPolicy(locator: StaticPublicMediaNetworkLocator())
        ))
        let operation = Task {
            try await service.download(urlString: "https://example.com/video.mp4")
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

    func testDirectDownloadTakesItsExtensionFromTheBytesNotTheServer() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-media-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        ServedMediaURLProtocol.serve(Data([0, 0, 0, 0x18]) + Data("ftypisom".utf8) + Data(count: 64),
            headers: ["Content-Type": "video/mp4", "Content-Disposition": #"attachment; filename="clip.command""#])
        defer { ServedMediaURLProtocol.serve(Data(), headers: [:]) }

        _ = try await servedService(destination: folder).download(urlString: "https://example.com/clip.mp4")

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["clip.mp4"])
    }

    func testDirectDownloadThatFailsValidationLeavesNoTemporaryFile() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-media-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        ServedMediaURLProtocol.serve(Data("#!/bin/sh\necho hi\n".utf8), headers: ["Content-Type": "video/mp4"])
        defer { ServedMediaURLProtocol.serve(Data(), headers: [:]) }
        let fileSystem = StagingRecordingFileSystem()

        do {
            _ = try await servedService(destination: folder, fileSystem: fileSystem).download(urlString: "https://example.com/clip.mp4")
            XCTFail("a script is not media")
        } catch {}

        let staged = fileSystem.staged
        XCTAssertEqual(staged.count, 1)
        XCTAssertEqual(staged.filter { FileManager.default.fileExists(atPath: $0.path) }, [])
    }

    private func servedService(destination: URL, fileSystem: any MediaArtifactFileSystem = FileManager.default) -> MediaDownloadService {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ServedMediaURLProtocol.self]
        return MediaDownloadService(dependencies: .init(
            session: URLSession(configuration: configuration),
            destination: destination,
            artifactFileSystem: fileSystem,
            networkPolicy: MediaNetworkPolicy(locator: StaticPublicMediaNetworkLocator())
        ))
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
        let remaining = MediaDownloadProvider.remainingInput(after: "https://example.com/one.mp4 not-a-link")

        XCTAssertEqual(remaining, "not-a-link")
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

private final class ServedMediaURLProtocol: URLProtocol {
    private static let served = OSAllocatedUnfairLock(initialState: (body: Data(), headers: [String: String]()))

    static func serve(_ body: Data, headers: [String: String]) {
        served.withLock { $0 = (body, headers) }
    }

    override class func canInit(with _: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (body, headers) = Self.served.withLock { $0 }
        guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class StagingRecordingFileSystem: MediaArtifactFileSystem {
    private let moves = OSAllocatedUnfairLock(initialState: [URL]())
    var staged: [URL] { moves.withLock { $0 } }

    func createDirectory(at url: URL) throws { try FileManager.default.createDirectory(at: url) }
    func fileExists(at url: URL) -> Bool { FileManager.default.fileExists(at: url) }
    func readPrefix(at url: URL, length: Int) throws -> Data { try FileManager.default.readPrefix(at: url, length: length) }
    func moveItem(at source: URL, to destination: URL) throws {
        if destination.lastPathComponent.hasPrefix("foundry-download-") { moves.withLock { $0.append(destination) } }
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
    private let recorded = OSAllocatedUnfairLock(uncheckedState: (paths: [String](), arguments: [[String]]()))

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

    func run(path: String, arguments: [String], timeout _: TimeInterval, outputLimit _: Int, environment _: [String: String]?, currentDirectoryURL _: URL?, onOutput _: (@Sendable (ProcessOutputLine) -> Void)?) async throws -> ProcessResult {
        record(path, arguments: arguments)
        guard path == "/opt/homebrew/bin/brew" else { throw CancellationError() }
        try await Task.sleep(for: installDelay)
        availability.installYTDLP()
        return try await ProcessRunner.run(path: "/usr/bin/true", arguments: [])
    }

    private func record(_ path: String, arguments: [String]) {
        recorded.withLockUnchecked { box in
            box.paths.append(path)
            box.arguments.append(arguments)
        }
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
        let (none, dupes) = MediaDownloadProvider.mediaURLsWithStats(in: plainText)
        XCTAssertTrue(none.isEmpty)
        XCTAssertEqual(dupes, 0)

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
