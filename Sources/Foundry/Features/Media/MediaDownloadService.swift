import Foundation
import Security
import FoundryServices
import os

protocol MediaDownloading: Sendable {

    func mediaCapabilities() -> MediaDownloadCapabilities

    func download(
        urlString: String,
        status: (@MainActor @Sendable (String) -> Void)?
    ) async throws -> String

    func download(
        urlString: String,
        status: (@MainActor @Sendable (String) -> Void)?,
        progress: (@MainActor @Sendable (MediaDownloadProgress) -> Void)?
    ) async throws -> String
}

extension MediaDownloading {
    func mediaCapabilities() -> MediaDownloadCapabilities {
        MediaDownloadCapabilities(
            direct: .ready(label: "Direct links · ready"),
            cobalt: .unavailable(label: "Cobalt · unavailable", reason: "The hosted API requires authorization; yt-dlp is used instead"),
            youtube: .ready(label: "YouTube · yt-dlp automatic setup")
        )
    }

    func download(
        urlString: String,
        status: (@MainActor @Sendable (String) -> Void)?,
        progress _: (@MainActor @Sendable (MediaDownloadProgress) -> Void)?
    ) async throws -> String {
        try await download(urlString: urlString, status: status)
    }
}

final class MediaDownloadService: MediaDownloading, Sendable {
    struct Dependencies: Sendable {
        private static let defaultSession = URLSession(configuration: .ephemeral)

        let session: URLSession
        let cobaltEndpoint: URL
        let cobaltAuthorization: String?
        let executableLocator: ExecutableLocator
        let processRunner: any ProcessRunning
        let destination: URL?
        let artifactFileSystem: any MediaArtifactFileSystem
        let networkPolicy: MediaNetworkPolicy
        let cobaltResponseMaxBytes: Int64
        let cobaltTimeout: TimeInterval
        let trustEvaluator: @Sendable (SecTrust) -> Bool

        init(
            session: URLSession = Dependencies.defaultSession,
            cobaltEndpoint: URL? = nil,
            cobaltAuthorization: String? = nil,
            executableLocator: ExecutableLocator = ExecutableLocator(),
            processRunner: any ProcessRunning = SystemProcessRunner(),
            destination: URL? = nil,
            artifactFileSystem: any MediaArtifactFileSystem = FileManager.default,
            networkPolicy: MediaNetworkPolicy = MediaNetworkPolicy(),
            cobaltResponseMaxBytes: Int64 = 1_048_576,
            cobaltTimeout: TimeInterval = 20,
            trustEvaluator: @escaping @Sendable (SecTrust) -> Bool = { trust in var error: CFError?; return SecTrustEvaluateWithError(trust, &error) }
        ) {
            self.session = session
            self.cobaltEndpoint = cobaltEndpoint
                ?? ProcessInfo.processInfo.environment["FOUNDRY_COBALT_ENDPOINT"].flatMap(URL.init)
                ?? URL(string: "https://api.cobalt.tools/")!
            self.cobaltAuthorization = cobaltAuthorization
                ?? ProcessInfo.processInfo.environment["FOUNDRY_COBALT_AUTHORIZATION"]
            self.executableLocator = executableLocator
            self.processRunner = processRunner
            self.destination = destination
            self.artifactFileSystem = artifactFileSystem
            self.networkPolicy = networkPolicy
            self.cobaltResponseMaxBytes = cobaltResponseMaxBytes
            self.cobaltTimeout = cobaltTimeout
            self.trustEvaluator = trustEvaluator
        }
    }

    private let dependencies: Dependencies
    private let transport: MediaSessionTransport
    private let ytDLPInstallGate = YTDLPInstallGate()

    init(dependencies: Dependencies = Dependencies()) {
        self.dependencies = dependencies
        self.transport = MediaSessionTransport(
            baseSession: dependencies.session,
            trustEvaluator: dependencies.trustEvaluator
        )
    }

    var downloadFolder: URL {
        dependencies.destination ?? MediaDownloadDestination.folder
    }

    var activeTransportTaskCount: Int {
        transport.activeTaskCount
    }

    var transportSessionCreationCount: Int {
        transport.sessionCreationCount
    }

    func download(
        urlString: String,
        status: (@MainActor @Sendable (String) -> Void)? = nil
    ) async throws -> String {
        try await download(urlString: urlString, status: status, progress: nil)
    }

    func download(
        urlString: String,
        status: (@MainActor @Sendable (String) -> Void)? = nil,
        progress: (@MainActor @Sendable (MediaDownloadProgress) -> Void)? = nil
    ) async throws -> String {
        guard let url = URL(string: urlString) else { throw MediaDownloadError.invalidURL }
        let initialTitle = url.lastPathComponent.isEmpty ? "Media download" : url.lastPathComponent

        do {
            let folder = downloadFolder
            try dependencies.artifactFileSystem.createDirectory(at: folder)
            emit(.starting(title: initialTitle), progress)
            let files: [URL]
            let message: String

            if MediaDownloadProvider.isDirectMediaFile(url) {
                let pinned = try await dependencies.networkPolicy.pinnedURLAsync(for: url)
                let file = try await downloadDirectFile(url, pinned: pinned, downloadFolder: folder, status: status, progress: progress)
                files = [file]
                message = String(localized: "Downloaded \(file.lastPathComponent)")
            } else if isYouTube(url) {
                report("Preparing yt-dlp", status)
                let executable = try await installYTDLPIfNeeded()
                report(isPlaylist(url) ? "Downloading playlist" : "Downloading media", status)
                files = try await runYTDLP(executable, url: url, downloadFolder: folder, progress: progress)
                message = String(localized: "Downloaded YouTube media to \(folder.path)")
            } else {
                try await dependencies.networkPolicy.validateAsync(url)
                if cobaltIsConfigured {
                    do {
                        let file = try await downloadWithCobalt(url, downloadFolder: folder, status: status, progress: progress)
                        files = [file]
                        message = String(localized: "Downloaded \(file.lastPathComponent)")
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        report("Cobalt unavailable, trying yt-dlp", status)
                        let executable = try await installYTDLPIfNeeded()
                        report("Downloading media", status)
                        files = try await runYTDLP(executable, url: url, downloadFolder: folder, progress: progress)
                        message = String(localized: "Downloaded media with yt-dlp")
                    }
                } else {
                    report("Preparing yt-dlp", status)
                    let executable = try await installYTDLPIfNeeded()
                    report("Downloading media", status)
                    files = try await runYTDLP(executable, url: url, downloadFolder: folder, progress: progress)
                    message = String(localized: "Downloaded media with yt-dlp")
                }
            }
            var completed = MediaDownloadProgress.starting(title: files.count == 1 ? files[0].lastPathComponent : "\(files.count) media files")
            completed.phase = .completed
            completed.message = message
            completed.outputURLs = files
            await MainActor.run { [completed] in progress?(completed) }
            return message
        } catch {
            if Task.isCancelled {
                emit(MediaDownloadProgress(
                    phase: .cancelled,
                    title: initialTitle,
                    message: "Download cancelled",
                    bytesReceived: 0,
                    totalBytes: nil,
                    fractionCompletedOverride: nil,
                    speedBytesPerSecond: nil,
                    estimatedTimeRemaining: nil,
                    currentItem: nil,
                    totalItems: nil
                ), progress)
                throw CancellationError()
            }
            let message = String(localized: "Media download failed: \(error.localizedDescription)")
            emit(MediaDownloadProgress(
                phase: .failed,
                title: initialTitle,
                message: message,
                bytesReceived: 0,
                totalBytes: nil,
                fractionCompletedOverride: nil,
                speedBytesPerSecond: nil,
                estimatedTimeRemaining: nil,
                currentItem: nil,
                totalItems: nil
            ), progress)
            throw error
        }
    }

    private func downloadDirectFile(
        _ sourceURL: URL,
        pinned: (url: URL, host: String),
        downloadFolder: URL,
        status: (@MainActor @Sendable (String) -> Void)?,
        progress: (@MainActor @Sendable (MediaDownloadProgress) -> Void)?
    ) async throws -> URL {
        report("Downloading \(sourceURL.lastPathComponent)", status)
        emit(MediaDownloadProgress(
            phase: .downloading,
            title: sourceURL.lastPathComponent,
            message: "Downloading",
            bytesReceived: 0,
            totalBytes: nil,
            fractionCompletedOverride: nil,
            speedBytesPerSecond: nil,
            estimatedTimeRemaining: nil,
            currentItem: nil,
            totalItems: nil
        ), progress)
        let (temporaryURL, response, prefix) = try await downloadFile(
            from: sourceURL,
            pinned: pinned,
            title: sourceURL.lastPathComponent,
            progress: progress
        )
        var shouldRemoveTemporary = true
        defer {
            if shouldRemoveTemporary { try? dependencies.artifactFileSystem.removeItem(at: temporaryURL) }
        }
        let fallbackName = response.suggestedFilename ?? sourceURL.lastPathComponent
        let name = dependencies.networkPolicy.mediaFileName(fallbackName.isEmpty ? "media-\(Int(Date().timeIntervalSince1970))" : fallbackName, prefix: prefix)
        let destination = try dependencies.networkPolicy.reserveDestination(named: name, in: downloadFolder, fileSystem: dependencies.artifactFileSystem)
        defer { dependencies.networkPolicy.releaseDestination(destination) }
        try dependencies.artifactFileSystem.moveItem(at: temporaryURL, to: destination)
        shouldRemoveTemporary = false
        return destination
    }

    private func isYouTube(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host?.lowercased() else { return false }
        return host == "youtu.be" || host == "youtube.com" || host.hasSuffix(".youtube.com")
    }

    private func isPlaylist(_ url: URL) -> Bool {
        guard isYouTube(url), let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        if url.path == "/playlist" { return true }
        return components.queryItems?.contains { $0.name == "list" && ($0.value?.isEmpty == false) } == true
    }

    private func existingYTDLP() throws -> String {
        if let existing = try dependencies.executableLocator.locate(name: "yt-dlp", candidates: ["/opt/homebrew/bin/yt-dlp",
            "/usr/local/bin/yt-dlp"], environment: ProcessInfo.processInfo.environment) { return existing.path }
        throw MediaDownloadError.youtubeDependencyMissing
    }

    func mediaCapabilities() -> MediaDownloadCapabilities {
        let youtube: MediaDownloadCapability
        if (try? existingYTDLP()) != nil {
            youtube = .ready(label: "YouTube · yt-dlp ready")
        } else if firstExistingPath(["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]) != nil {
            youtube = .ready(label: "YouTube · yt-dlp installs automatically")
        } else {
            youtube = .unavailable(label: "YouTube · yt-dlp", reason: "Homebrew is required for automatic setup")
        }
        return MediaDownloadCapabilities(
            direct: .ready(label: "Direct links · ready"),
            cobalt: cobaltIsConfigured
                ? .ready(label: "Cobalt · configured")
                : .unavailable(label: "Cobalt · unavailable", reason: "The hosted API requires authorization; yt-dlp is used instead"),
            youtube: youtube
        )
    }

    private var cobaltIsConfigured: Bool {
        if let authorization = dependencies.cobaltAuthorization?.trimmingCharacters(in: .whitespacesAndNewlines), authorization.isEmpty == false {
            return true
        }
        return dependencies.cobaltEndpoint.host?.lowercased() != "api.cobalt.tools"
    }

    private func installYTDLPIfNeeded() async throws -> String {
        if let executable = try? existingYTDLP() { return executable }
        guard let brew = firstExistingPath(["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]) else { throw MediaDownloadError.youtubeDependencyMissing }
        return try await ytDLPInstallGate.install {
            try Task.checkCancellation()
            let result = try await self.dependencies.processRunner.run(path: brew, arguments: ["install", "yt-dlp"], timeout: 30 * 60,
                outputLimit: 2 * 1024 * 1024, environment: nil, currentDirectoryURL: nil, onOutput: nil)
            guard result.succeeded else { throw MediaDownloadError.message(result.stderr.isEmpty ? "Homebrew could not install yt-dlp" : result.stderr) }
            try Task.checkCancellation()
            return try self.existingYTDLP()
        }
    }

    private func downloadWithCobalt(
        _ sourceURL: URL,
        downloadFolder: URL,
        status: (@MainActor @Sendable (String) -> Void)?,
        progress: (@MainActor @Sendable (MediaDownloadProgress) -> Void)?
    ) async throws -> URL {
        report("Requesting media link from cobalt", status)
        emit(MediaDownloadProgress(
            phase: .resolving,
            title: sourceURL.host ?? "Media download",
            message: "Requesting media link",
            bytesReceived: 0,
            totalBytes: nil,
            fractionCompletedOverride: nil,
            speedBytesPerSecond: nil,
            estimatedTimeRemaining: nil,
            currentItem: nil,
            totalItems: nil
        ), progress)
        var request = URLRequest(url: dependencies.cobaltEndpoint)
        try await dependencies.networkPolicy.validateAsync(dependencies.cobaltEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let authorization = dependencies.cobaltAuthorization?.trimmingCharacters(in: .whitespacesAndNewlines), authorization.isEmpty == false {
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: ["url": sourceURL.absoluteString])

        let (data, cobaltResponse) = try await cobaltResponseData(request)
        if let cobaltResponse = cobaltResponse as? HTTPURLResponse, !(200..<300).contains(cobaltResponse.statusCode) {
            throw MediaNetworkPolicyFailure.invalidStatus(cobaltResponse.statusCode)
        }
        let response = try CobaltMediaResponse.parse(data: data)
        let downloadURL = response.url
        let pinnedDownload = try await dependencies.networkPolicy.pinnedURLAsync(for: downloadURL)

        report("Downloading media", status)
        emit(MediaDownloadProgress(
            phase: .downloading,
            title: sourceURL.host ?? "Media download",
            message: "Downloading media",
            bytesReceived: 0,
            totalBytes: nil,
            fractionCompletedOverride: nil,
            speedBytesPerSecond: nil,
            estimatedTimeRemaining: nil,
            currentItem: nil,
            totalItems: nil
        ), progress)
        let (temporaryURL, fileResponse, prefix) = try await downloadFile(
            from: downloadURL,
            pinned: pinnedDownload,
            title: sourceURL.host ?? "Media download",
            progress: progress
        )
        var shouldRemoveTemporary = true
        defer {
            if shouldRemoveTemporary { try? dependencies.artifactFileSystem.removeItem(at: temporaryURL) }
        }
        let fallbackName = fileResponse.suggestedFilename ?? response.filename ?? "media-\(Int(Date().timeIntervalSince1970))"
        let destination = try dependencies.networkPolicy.reserveDestination(named: dependencies.networkPolicy.mediaFileName(fallbackName, prefix: prefix),
            in: downloadFolder,
            fileSystem: dependencies.artifactFileSystem)
        defer { dependencies.networkPolicy.releaseDestination(destination) }
        try dependencies.artifactFileSystem.moveItem(at: temporaryURL, to: destination)
        shouldRemoveTemporary = false
        return destination
    }

    private func runYTDLP(
        _ path: String,
        url: URL,
        downloadFolder: URL,
        progress: (@MainActor @Sendable (MediaDownloadProgress) -> Void)?
    ) async throws -> [URL] {
        let parser = YTDLPProgressParser()
        let progressThrottle = MediaProgressThrottle()
        let staging = try dependencies.artifactFileSystem.temporaryDirectory(prefix: "foundry-ytdlp")
        defer { try? dependencies.artifactFileSystem.removeItem(at: staging) }
        let result = try await dependencies.processRunner.run(
            path: path,
            arguments: [
                "--newline",
                "--extractor-args", "youtube:player_client=android,web",
                "-f", "bv*[vcodec^=avc1][height<=1080]+ba[ext=m4a]/b[ext=mp4]/b",
                "--merge-output-format", "mp4",
                "--max-filesize", String(dependencies.networkPolicy.maxBytes),
                "-P", staging.path,
                "-o", "%(title).200B [%(id)s].%(ext)s",
                url.absoluteString,
            ],
            timeout: 30 * 60,
            outputLimit: 8 * 1024 * 1024,
            environment: nil,
            currentDirectoryURL: nil,
            onOutput: { output in
                guard let update = parser.parse(output.line) else { return }
                guard progressThrottle.shouldReport(update) else { return }
                Task { @MainActor in progress?(update) }
            }
        )
        guard result.succeeded else {
            throw MediaDownloadError.message(result.stderr.isEmpty ? result.stdout.trimmingCharacters(
                in: .whitespacesAndNewlines) : result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let outputs = try dependencies.artifactFileSystem.regularFiles(in: staging)
        guard outputs.isEmpty == false else { throw MediaDownloadError.message("yt-dlp produced no media file") }
        for output in outputs {
            try dependencies.networkPolicy.validateStagedMedia(at: output, fileSystem: dependencies.artifactFileSystem)
        }
        var files: [URL] = []
        for output in outputs {
            let destination = try dependencies.networkPolicy.reserveDestination(named: output.lastPathComponent, in: downloadFolder,
                fileSystem: dependencies.artifactFileSystem)
            defer { dependencies.networkPolicy.releaseDestination(destination) }
            try dependencies.artifactFileSystem.moveItem(at: output, to: destination)
            files.append(destination)
        }
        return files
    }

    private func downloadFile(
        from sourceURL: URL,
        pinned: (url: URL, host: String),
        title: String,
        progress: (@MainActor @Sendable (MediaDownloadProgress) -> Void)?
    ) async throws -> (URL, HTTPURLResponse, Data) {
        let result = try await transport.download(
            sourceURL: sourceURL,
            pinned: pinned,
            title: title,
            progress: progress,
            policy: dependencies.networkPolicy,
            fileSystem: dependencies.artifactFileSystem
        )
        do {
            guard let response = result.1 as? HTTPURLResponse else { throw MediaNetworkPolicyFailure.invalidStatus(0) }
            let prefix = try dependencies.artifactFileSystem.readPrefix(at: result.0, length: 4096)
            let bytes = try dependencies.artifactFileSystem.fileSize(at: result.0)
            try dependencies.networkPolicy.validate(response: response, prefix: prefix, receivedBytes: bytes)
            return (result.0, response, prefix)
        } catch {
            try? dependencies.artifactFileSystem.removeItem(at: result.0)
            throw error
        }
    }

    private func cobaltResponseData(_ request: URLRequest) async throws -> (Data, URLResponse) {
        try await withThrowingTaskGroup(of: (Data, URLResponse).self) { group in
            group.addTask {
                try await self.transport.data(
                    for: request,
                    policy: self.dependencies.networkPolicy,
                    maxBytes: self.dependencies.cobaltResponseMaxBytes
                )
            }
            group.addTask {
                try await Task.sleep(for: .seconds(self.dependencies.cobaltTimeout))
                throw MediaNetworkPolicyFailure.truncatedBody
            }
            guard let result = try await group.next() else { throw MediaDownloadError.cobaltResponseInvalid }
            group.cancelAll()
            return result
        }
    }

    private func emit(
        _ value: MediaDownloadProgress,
        _ progress: (@MainActor @Sendable (MediaDownloadProgress) -> Void)?
    ) {
        guard let progress else { return }
        Task { @MainActor in progress(value) }
    }

    private func report(_ message: String, _ status: (@MainActor @Sendable (String) -> Void)?) {
        guard let status else { return }
        Task { @MainActor in status(message) }
    }

    private func firstExistingPath(_ paths: [String]) -> String? {
        paths.first { (try? dependencies.executableLocator.locate(name: URL(fileURLWithPath: $0).lastPathComponent, candidates: [$0],
            environment: [:])) != nil }
    }

}

struct CobaltMediaResponse: Equatable, Sendable {
    let url: URL
    let filename: String?

    static func parse(data: Data) throws -> CobaltMediaResponse {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MediaDownloadError.cobaltResponseInvalid
        }

        if let status = json["status"] as? String, status == "error" {
            let code = (json["error"] as? [String: Any])?["code"] as? String ?? "unknown"
            throw MediaDownloadError.message("cobalt error: \(code)")
        }

        let pickerURL = (json["picker"] as? [[String: Any]])?.compactMap { item in
            item["url"] as? String ?? item["tunnel"] as? String
        }.first
        let tunnelURL = (json["tunnel"] as? [String])?.first
        let urlString = json["url"] as? String
            ?? json["tunnel"] as? String
            ?? tunnelURL
            ?? pickerURL
        guard let urlString, let url = URL(string: urlString) else {
            throw MediaDownloadError.cobaltDidNotReturnFile
        }

        let outputFilename = (json["output"] as? [String: Any])?["filename"] as? String
        return CobaltMediaResponse(
            url: url,
            filename: json["filename"] as? String ?? outputFilename
        )
    }
}

private final class MediaSessionTransport: Sendable {
    private let baseSession: URLSession
    private let delegate: MediaSessionDelegate
    private let createdSessions = OSAllocatedUnfairLock(initialState: 0)

    init(baseSession: URLSession, trustEvaluator: @escaping @Sendable (SecTrust) -> Bool) {
        self.baseSession = baseSession
        self.delegate = MediaSessionDelegate(trustEvaluator: trustEvaluator)
    }

    var activeTaskCount: Int {
        delegate.activeTaskCount
    }

    var sessionCreationCount: Int {
        createdSessions.withLock { $0 }
    }

    /// One session per transfer. Downloads connect to pinned IP addresses, so a shared pool would reuse
    /// a TLS connection verified for one host to reach another host on the same address.
    private func makeSession() -> URLSession {
        createdSessions.withLock { $0 += 1 }
        return URLSession(configuration: baseSession.configuration, delegate: delegate, delegateQueue: nil)
    }

    func download(
        sourceURL: URL,
        pinned: (url: URL, host: String),
        title: String,
        progress: (@MainActor @Sendable (MediaDownloadProgress) -> Void)?,
        policy: MediaNetworkPolicy,
        fileSystem: any MediaArtifactFileSystem
    ) async throws -> (URL, URLResponse?) {
        let handle = DownloadTaskHandle(
            title: title,
            progress: progress,
            policy: policy,
            fileSystem: fileSystem,
            certificateHost: sourceURL.host
        )
        var request = URLRequest(url: pinned.url)
        request.setValue(pinned.host, forHTTPHeaderField: "Host")
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let session = makeSession()
                defer { session.finishTasksAndInvalidate() }
                let task = session.downloadTask(with: request)
                let taskID = ObjectIdentifier(task)
                delegate.register(download: handle, for: taskID)
                guard handle.attach(task: task, taskID: taskID, continuation: continuation) else {
                    delegate.removeDownload(for: taskID)
                    task.cancel()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                task.resume()
            }
        } onCancel: {
            self.delegate.cancelDownload(handle, with: CancellationError())
        }
    }

    func data(
        for request: URLRequest,
        policy: MediaNetworkPolicy,
        maxBytes: Int64
    ) async throws -> (Data, URLResponse) {
        let handle = CobaltTaskHandle(policy: policy, maxBytes: maxBytes, certificateHost: request.url?.host)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let session = makeSession()
                defer { session.finishTasksAndInvalidate() }
                let task = session.dataTask(with: request)
                let taskID = ObjectIdentifier(task)
                delegate.register(dataTask: handle, for: taskID)
                guard handle.attach(task: task, taskID: taskID, continuation: continuation) else {
                    delegate.removeDataTask(for: taskID)
                    task.cancel()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                task.resume()
            }
        } onCancel: {
            self.delegate.cancelDataTask(handle, with: CancellationError())
        }
    }
}

private final class MediaSessionDelegate: NSObject, URLSessionDownloadDelegate, URLSessionDataDelegate, URLSessionTaskDelegate, Sendable {
    private struct Registry {
        var downloads: [ObjectIdentifier: DownloadTaskHandle] = [:]
        var dataTasks: [ObjectIdentifier: CobaltTaskHandle] = [:]
    }

    private let registry = OSAllocatedUnfairLock<Registry>(uncheckedState: Registry())
    private let trustEvaluator: @Sendable (SecTrust) -> Bool

    init(trustEvaluator: @escaping @Sendable (SecTrust) -> Bool) {
        self.trustEvaluator = trustEvaluator
    }

    var activeTaskCount: Int {
        registry.withLockUnchecked { $0.downloads.count + $0.dataTasks.count }
    }

    func register(download handle: DownloadTaskHandle, for taskID: ObjectIdentifier) {
        registry.withLockUnchecked { $0.downloads[taskID] = handle }
    }

    func removeDownload(for taskID: ObjectIdentifier) {
        _ = registry.withLockUnchecked { $0.downloads.removeValue(forKey: taskID) }
    }

    func register(dataTask handle: CobaltTaskHandle, for taskID: ObjectIdentifier) {
        registry.withLockUnchecked { $0.dataTasks[taskID] = handle }
    }

    func removeDataTask(for taskID: ObjectIdentifier) {
        _ = registry.withLockUnchecked { $0.dataTasks.removeValue(forKey: taskID) }
    }

    func cancelDownload(_ handle: DownloadTaskHandle, with error: Error) {
        if let taskID = handle.cancel(with: error) {
            removeDownload(for: taskID)
        }
    }

    func cancelDataTask(_ handle: CobaltTaskHandle, with error: Error) {
        if let taskID = handle.cancel(with: error) {
            removeDataTask(for: taskID)
        }
    }

    private func lookupDownload(for taskID: ObjectIdentifier) -> DownloadTaskHandle? {
        registry.withLockUnchecked { $0.downloads[taskID] }
    }

    private func lookupDataTask(for taskID: ObjectIdentifier) -> CobaltTaskHandle? {
        registry.withLockUnchecked { $0.dataTasks[taskID] }
    }

    func urlSession(
        _: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @Sendable @escaping (URLRequest?) -> Void
    ) {
        let taskID = ObjectIdentifier(task)
        if let download = lookupDownload(for: taskID) {
            guard let url = request.url else {
                completionHandler(nil)
                cancelDownload(download, with: MediaNetworkPolicyFailure.blockedDestination)
                return
            }
            guard let count = download.incrementRedirectCount() else {
                completionHandler(nil)
                return
            }
            download.policy.pinnedRedirectURLOffQueue(from: response.url, to: url, count: count) { result in
                switch result {
                case let .success(pinned):
                    guard download.updateCertificateHost(url.host) else {
                        completionHandler(nil)
                        return
                    }
                    var pinnedRequest = request
                    pinnedRequest.url = pinned.url
                    pinnedRequest.setValue(pinned.host, forHTTPHeaderField: "Host")
                    completionHandler(pinnedRequest)
                case let .failure(error):
                    download.setPendingError(error)
                    completionHandler(nil)
                    self.cancelDownload(download, with: error)
                }
            }
            return
        }
        if let dataTask = lookupDataTask(for: taskID) {
            guard let url = request.url else {
                dataTask.setPendingError(MediaNetworkPolicyFailure.blockedDestination)
                completionHandler(nil)
                return
            }
            guard let count = dataTask.incrementRedirectCount() else {
                completionHandler(nil)
                return
            }
            dataTask.policy.validateRedirectOffQueue(from: response.url, to: url, count: count) { result in
                switch result {
                case .success:
                    guard dataTask.updateCertificateHost(url.host) else {
                        completionHandler(nil)
                        return
                    }
                    completionHandler(request)
                case let .failure(error):
                    dataTask.setPendingError(error)
                    completionHandler(nil)
                }
            }
            return
        }
        completionHandler(nil)
    }

    func urlSession(
        _: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @Sendable @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              let host = challenge.protectionSpace.host.isEmpty ? nil : challenge.protectionSpace.host else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        let taskID = ObjectIdentifier(task)
        let download = lookupDownload(for: taskID)
        let dataTask = download == nil ? lookupDataTask(for: taskID) : nil
        let expectedHost = download?.certificateHost ?? dataTask?.certificateHost ?? host
        SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, expectedHost as CFString))
        guard trustEvaluator(trust) else {
            download?.setPendingError(MediaNetworkPolicyFailure.blockedDestination)
            dataTask?.setPendingError(MediaNetworkPolicyFailure.blockedDestination)
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(
        _: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @Sendable @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let handle = lookupDataTask(for: ObjectIdentifier(dataTask)) else {
            completionHandler(.cancel)
            return
        }
        handle.setResponse(response)
        completionHandler(.allow)
    }

    func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let handle = lookupDataTask(for: ObjectIdentifier(dataTask)) else { return }
        if handle.append(data) == false {
            dataTask.cancel()
        }
    }

    func urlSession(
        _: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData _: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite totalBytesExpected: Int64
    ) {
        guard let handle = lookupDownload(for: ObjectIdentifier(downloadTask)) else { return }
        handle.didWrite(
            totalBytesWritten: totalBytesWritten,
            totalBytesExpected: totalBytesExpected,
            response: downloadTask.response,
            task: downloadTask
        )
    }

    func urlSession(_: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let handle = lookupDownload(for: ObjectIdentifier(downloadTask)) else {
            try? FileManager.default.removeItem(at: location)
            return
        }
        handle.didFinishDownloading(to: location, response: downloadTask.response)
    }

    func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let taskID = ObjectIdentifier(task)
        let (download, dataTask) = registry.withLockUnchecked { reg -> (DownloadTaskHandle?, CobaltTaskHandle?) in
            (reg.downloads.removeValue(forKey: taskID), reg.dataTasks.removeValue(forKey: taskID))
        }
        download?.complete(error: error)
        dataTask?.complete(error: error)
    }
}

private final class CobaltTaskHandle: Sendable {
    private struct State {
        var body = Data()
        var continuation: CheckedContinuation<(Data, URLResponse), Error>?
        var response: URLResponse?
        var pendingError: Error?
        var redirectCount = 0
        var task: URLSessionDataTask?
        var taskID: ObjectIdentifier?
        var certificateHost: String?
        var didFinish = false
    }

    private let state: OSAllocatedUnfairLock<State>
    let policy: MediaNetworkPolicy
    private let maxBytes: Int64

    init(policy: MediaNetworkPolicy, maxBytes: Int64, certificateHost: String?) {
        self.policy = policy
        self.maxBytes = maxBytes
        self.state = OSAllocatedUnfairLock<State>(uncheckedState: State(certificateHost: certificateHost))
    }

    var certificateHost: String? {
        state.withLockUnchecked { $0.certificateHost }
    }

    func attach(task: URLSessionDataTask, taskID: ObjectIdentifier, continuation: CheckedContinuation<(Data, URLResponse), Error>) -> Bool {
        state.withLockUnchecked { state in
            guard !state.didFinish else { return false }
            state.task = task
            state.taskID = taskID
            state.continuation = continuation
            return true
        }
    }

    func incrementRedirectCount() -> Int? {
        state.withLockUnchecked { state in
            guard !state.didFinish else { return nil }
            state.redirectCount += 1
            return state.redirectCount
        }
    }

    func updateCertificateHost(_ host: String?) -> Bool {
        state.withLockUnchecked { state in
            guard !state.didFinish else { return false }
            state.certificateHost = host
            return true
        }
    }

    func setPendingError(_ error: Error) {
        state.withLockUnchecked { $0.pendingError = error }
    }

    func setResponse(_ response: URLResponse) {
        state.withLockUnchecked { $0.response = response }
    }

    func append(_ data: Data) -> Bool {
        state.withLockUnchecked { state in
            guard !state.didFinish else { return false }
            state.body.append(data)
            if Int64(state.body.count) > maxBytes {
                state.pendingError = MediaNetworkPolicyFailure.responseTooLarge
                return false
            }
            return true
        }
    }

    func cancel(with error: Error) -> ObjectIdentifier? {
        let gathered = state.withLockUnchecked { state -> (CheckedContinuation<(Data, URLResponse), Error>?, URLSessionDataTask?, ObjectIdentifier?) in
            guard !state.didFinish else { return (nil, nil, nil) }
            state.didFinish = true
            state.pendingError = error
            let continuation = state.continuation
            state.continuation = nil
            let task = state.task
            state.task = nil
            let taskID = state.taskID
            state.taskID = nil
            return (continuation, task, taskID)
        }
        gathered.1?.cancel()
        gathered.0?.resume(throwing: error)
        return gathered.2
    }

    func complete(error: Error?) {
        let result = state.withLockUnchecked { state -> (CheckedContinuation<(Data, URLResponse), Error>?, Data, URLResponse?, Error?)? in
            guard !state.didFinish else { return nil }
            state.didFinish = true
            let continuation = state.continuation
            state.continuation = nil
            state.task = nil
            state.taskID = nil
            return (continuation, state.body, state.response, state.pendingError ?? error)
        }
        guard let result else { return }
        if let error = result.3 {
            result.0?.resume(throwing: error)
        } else if let response = result.2 {
            result.0?.resume(returning: (result.1, response))
        } else {
            result.0?.resume(throwing: MediaDownloadError.cobaltResponseInvalid)
        }
    }
}

private final class DownloadTaskHandle: Sendable {
    private struct State {
        var task: URLSessionDownloadTask?
        var taskID: ObjectIdentifier?
        var continuation: CheckedContinuation<(URL, URLResponse?), Error>?
        var temporaryURL: URL?
        var response: URLResponse?
        var pendingError: Error?
        var startedAt = Date()
        var lastReportedAt = Date.distantPast
        var didFinish = false
        var redirectCount = 0
        var certificateHost: String?
    }

    private let state: OSAllocatedUnfairLock<State>
    private let title: String
    private let progress: (@MainActor @Sendable (MediaDownloadProgress) -> Void)?
    let policy: MediaNetworkPolicy
    private let fileSystem: any MediaArtifactFileSystem

    init(
        title: String,
        progress: (@MainActor @Sendable (MediaDownloadProgress) -> Void)?,
        policy: MediaNetworkPolicy,
        fileSystem: any MediaArtifactFileSystem,
        certificateHost: String?
    ) {
        self.title = title
        self.progress = progress
        self.policy = policy
        self.fileSystem = fileSystem
        self.state = OSAllocatedUnfairLock<State>(uncheckedState: State(certificateHost: certificateHost))
    }

    var certificateHost: String? {
        state.withLockUnchecked { $0.certificateHost }
    }

    func attach(task: URLSessionDownloadTask, taskID: ObjectIdentifier, continuation: CheckedContinuation<(URL, URLResponse?), Error>) -> Bool {
        state.withLockUnchecked { state in
            guard !state.didFinish else { return false }
            state.task = task
            state.taskID = taskID
            state.continuation = continuation
            state.startedAt = Date()
            return true
        }
    }

    func incrementRedirectCount() -> Int? {
        state.withLockUnchecked { state in
            guard !state.didFinish else { return nil }
            state.redirectCount += 1
            return state.redirectCount
        }
    }

    func updateCertificateHost(_ host: String?) -> Bool {
        state.withLockUnchecked { state in
            guard !state.didFinish else { return false }
            state.certificateHost = host
            return true
        }
    }

    func setPendingError(_ error: Error) {
        state.withLockUnchecked { $0.pendingError = error }
    }

    func cancel(with error: Error) -> ObjectIdentifier? {
        let gathered = state.withLockUnchecked { state
            -> (CheckedContinuation<(URL, URLResponse?), Error>?, URLSessionDownloadTask?, ObjectIdentifier?, URL?) in
            guard !state.didFinish else { return (nil, nil, nil, nil) }
            state.didFinish = true
            state.pendingError = error
            let continuation = state.continuation
            state.continuation = nil
            let task = state.task
            state.task = nil
            let taskID = state.taskID
            state.taskID = nil
            let temporaryURL = state.temporaryURL
            state.temporaryURL = nil
            return (continuation, task, taskID, temporaryURL)
        }
        gathered.1?.cancel()
        if let temporaryURL = gathered.3 { try? fileSystem.removeItem(at: temporaryURL) }
        gathered.0?.resume(throwing: error)
        return gathered.2
    }

    func didWrite(totalBytesWritten: Int64, totalBytesExpected: Int64, response: URLResponse?, task: URLSessionDownloadTask) {
        if totalBytesWritten > policy.maxBytes {
            state.withLockUnchecked { $0.pendingError = MediaNetworkPolicyFailure.responseTooLarge }
            task.cancel()
            return
        }
        let now = Date()
        let (shouldReport, elapsed) = state.withLockUnchecked { state -> (Bool, TimeInterval) in
            state.response = response
            let shouldReport = now.timeIntervalSince(state.lastReportedAt) >= 0.1 || totalBytesExpected == totalBytesWritten
            if shouldReport { state.lastReportedAt = now }
            return (shouldReport, max(now.timeIntervalSince(state.startedAt), 0.001))
        }
        guard shouldReport else { return }

        let total = totalBytesExpected > 0 ? totalBytesExpected : nil
        let speed = Double(totalBytesWritten) / elapsed
        let remaining = total.map { max(Double($0 - totalBytesWritten), 0) / max(speed, 0.001) }
        emit(MediaDownloadProgress(
            phase: .downloading,
            title: title,
            message: "Downloading",
            bytesReceived: totalBytesWritten,
            totalBytes: total,
            fractionCompletedOverride: nil,
            speedBytesPerSecond: speed,
            estimatedTimeRemaining: remaining,
            currentItem: nil,
            totalItems: nil
        ))
    }

    func didFinishDownloading(to location: URL, response: URLResponse?) {
        let stagingURL = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-download-\(UUID().uuidString)")
        do {
            try fileSystem.moveItem(at: location, to: stagingURL)
            let shouldRemove = state.withLockUnchecked { state -> Bool in
                if state.didFinish { return true }
                state.temporaryURL = stagingURL
                state.response = response
                return false
            }
            if shouldRemove {
                try? fileSystem.removeItem(at: stagingURL)
            }
        } catch {
            state.withLockUnchecked { $0.pendingError = error }
        }
    }

    func complete(error: Error?) {
        let gathered = state.withLockUnchecked { state -> (CheckedContinuation<(URL, URLResponse?), Error>?, URL?, URLResponse?, Error?)? in
            guard !state.didFinish else { return nil }
            state.didFinish = true
            let continuation = state.continuation
            state.continuation = nil
            state.task = nil
            state.taskID = nil
            let temporaryURL = state.temporaryURL
            state.temporaryURL = nil
            return (continuation, temporaryURL, state.response, state.pendingError ?? error)
        }
        guard let gathered else { return }
        if let resultError = gathered.3 {
            if let temporaryURL = gathered.1 { try? fileSystem.removeItem(at: temporaryURL) }
            gathered.0?.resume(throwing: resultError)
        } else if let temporaryURL = gathered.1 {
            gathered.0?.resume(returning: (temporaryURL, gathered.2))
        } else {
            gathered.0?.resume(throwing: MediaDownloadError.message("download completed without a file"))
        }
    }

    private func emit(_ value: MediaDownloadProgress) {
        guard let progress else { return }
        Task { @MainActor in progress(value) }
    }
}
