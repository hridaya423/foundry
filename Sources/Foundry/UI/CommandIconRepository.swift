import AppKit
import FoundryServices
import ImageIO
import os

@MainActor
final class CommandIconRepository {
    static let shared = CommandIconRepository()

    nonisolated static let listIconPixels = 96
    nonisolated static let listIconCost = listIconPixels * listIconPixels * 4
    nonisolated static let previewIconPixels = 192
    nonisolated static let previewIconCost = previewIconPixels * previewIconPixels * 4
    nonisolated static let maxRemoteIconBytes = 512 * 1024
    nonisolated static let maxFailedRemoteEntries = 256
    nonisolated static let permanentFailureTTL: TimeInterval = 600
    nonisolated static let transientFailureTTL: TimeInterval = 60

    private let cache = NSCache<NSString, NSImage>()
    private let previewCache = NSCache<NSString, NSImage>()
    private var inFlight: [String: Task<IconBox, Never>] = [:]
    private var inFlightPreview: [String: Task<IconBox, Never>] = [:]
    private var inFlightRemote: [String: Task<RemoteFetchOutcome, Never>] = [:]
    private var failedRemoteURLs: [String: Date] = [:]
    private let session: URLSession
    private let now: @Sendable () -> Date

    // NSImage is Sendable via SendableBackports (< 6.2) or the SDK (6.2+).
    private struct IconBox: Sendable { let image: NSImage }

    private enum RemoteFetchOutcome: Sendable {
        case image(NSImage, cost: Int)
        case failed(ttl: TimeInterval)
        case cancelled
    }

    init(
        session: URLSession? = nil,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        cache.countLimit = 256
        cache.totalCostLimit = 256 * Self.listIconCost
        previewCache.countLimit = 4
        previewCache.totalCostLimit = 4 * Self.previewIconCost
        self.now = now
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.default
            configuration.timeoutIntervalForRequest = 5
            configuration.urlCache = URLCache(memoryCapacity: 2 * 1024 * 1024, diskCapacity: 16 * 1024 * 1024)
            self.session = URLSession(configuration: configuration)
        }
    }

    /// Already-loaded icon — the row can render it without a placeholder
    /// flash. Misses return nil; callers then go through the async path.
    func cachedImage(for path: String) -> NSImage? {
        cache.object(forKey: path as NSString)
    }

    func cachedPreviewImage(for path: String) -> NSImage? {
        previewCache.object(forKey: path as NSString)
    }

    func cachedImage(forRemoteURL url: URL) -> NSImage? {
        cache.object(forKey: url.absoluteString as NSString)
    }

    /// Fetch icons the panel is about to show so the async path is already
    /// warm — cheap: cache hits, in-flight dedup, and negative cache do the work.
    func prewarm(paths: [String], remoteURLs: [URL]) {
        for path in paths where cache.object(forKey: path as NSString) == nil && inFlight[path] == nil {
            Task { _ = await image(for: path) }
        }
        for url in remoteURLs {
            let key = url.absoluteString
            guard cache.object(forKey: key as NSString) == nil,
                  inFlightRemote[key] == nil,
                  !isNegativelyCached(key) else { continue }
            Task { _ = await image(forRemoteURL: url) }
        }
    }

    func image(for path: String) async -> NSImage {
        if let cached = cache.object(forKey: path as NSString) {
            return cached
        }

        if let task = inFlight[path] {
            return await task.value.image
        }

        let task = Task.detached(priority: .utility) {
            IconBox(image: Self.rasterizeFileIcon(at: path, pixelDimension: Self.listIconPixels, pointDimension: 32))
        }
        inFlight[path] = task
        let image = await task.value.image
        inFlight[path] = nil
        cache.setObject(image, forKey: path as NSString, cost: Self.listIconCost)
        return image
    }

    func previewImage(for path: String) async -> NSImage {
        if let cached = previewCache.object(forKey: path as NSString) {
            return cached
        }

        if let task = inFlightPreview[path] {
            return await task.value.image
        }

        let task = Task.detached(priority: .utility) {
            IconBox(image: Self.rasterizeFileIcon(at: path, pixelDimension: Self.previewIconPixels, pointDimension: 96))
        }
        inFlightPreview[path] = task
        let image = await task.value.image
        inFlightPreview[path] = nil
        previewCache.setObject(image, forKey: path as NSString, cost: Self.previewIconCost)
        return image
    }

    func image(forRemoteURL url: URL) async -> NSImage? {
        let key = url.absoluteString
        if let cached = cache.object(forKey: key as NSString) {
            return cached
        }
        if isNegativelyCached(key) {
            return nil
        }
        if let task = inFlightRemote[key] {
            if case let .image(image, _) = await task.value {
                return image
            }
            return nil
        }
        let task = Task.detached(priority: .utility) { [session] () -> RemoteFetchOutcome in
            await Self.fetchRemoteIcon(url: url, session: session)
        }
        inFlightRemote[key] = task
        let outcome = await task.value
        inFlightRemote[key] = nil
        switch outcome {
        case let .image(image, cost):
            failedRemoteURLs.removeValue(forKey: key)
            cache.setObject(image, forKey: key as NSString, cost: cost)
            return image
        case let .failed(ttl):
            recordRemoteFailure(for: key, ttl: ttl)
            return nil
        case .cancelled:
            return nil
        }
    }

    private func isNegativelyCached(_ key: String) -> Bool {
        guard let expiresAt = failedRemoteURLs[key] else { return false }
        if now() < expiresAt {
            return true
        }
        failedRemoteURLs.removeValue(forKey: key)
        return false
    }

    private func recordRemoteFailure(for key: String, ttl: TimeInterval) {
        let currentTime = now()
        if failedRemoteURLs.count >= Self.maxFailedRemoteEntries {
            failedRemoteURLs = failedRemoteURLs.filter { $0.value > currentTime }
            if failedRemoteURLs.count >= Self.maxFailedRemoteEntries,
               let oldestKey = failedRemoteURLs.min(by: { $0.value < $1.value })?.key {
                failedRemoteURLs.removeValue(forKey: oldestKey)
            }
        }
        failedRemoteURLs[key] = currentTime.addingTimeInterval(ttl)
    }

    private nonisolated static func fetchRemoteIcon(url: URL, session: URLSession) async -> RemoteFetchOutcome {
        let collector = RemoteIconCollector(
            maxBytes: maxRemoteIconBytes,
            permanentTTL: permanentFailureTTL,
            transientTTL: transientFailureTTL
        )
        let result = await collector.fetch(url: url, session: session)
        switch result {
        case let .data(data):
            guard let rasterized = rasterizeRemoteIcon(data: data, maxPixelDimension: listIconPixels) else {
                return .failed(ttl: permanentFailureTTL)
            }
            return .image(rasterized.image, cost: rasterized.cost)
        case let .failed(ttl, error):
            if let error {
                BestEffort.log("fetch icon \(url.host ?? url.lastPathComponent)", error)
            }
            return .failed(ttl: ttl)
        case .cancelled:
            return .cancelled
        }
    }

    private nonisolated static func rasterizeFileIcon(
        at path: String,
        pixelDimension: Int,
        pointDimension: CGFloat
    ) -> NSImage {
        autoreleasepool {
            let source = NSWorkspace.shared.icon(forFile: path)
            return rasterize(
                source,
                pixelWidth: pixelDimension,
                pixelHeight: pixelDimension,
                pointSize: NSSize(width: pointDimension, height: pointDimension)
            ) ?? source
        }
    }

    private nonisolated static func rasterize(
        _ source: NSImage,
        pixelWidth: Int,
        pixelHeight: Int,
        pointSize: NSSize
    ) -> NSImage? {
        let width = max(1, pixelWidth)
        let height = max(1, pixelHeight)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        context.interpolationQuality = .high
        let graphicsContext = NSGraphicsContext(cgContext: context, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphicsContext
        source.draw(
            in: NSRect(x: 0, y: 0, width: width, height: height),
            from: .zero,
            operation: .copy,
            fraction: 1.0
        )
        NSGraphicsContext.restoreGraphicsState()
        guard let cgImage = context.makeImage() else { return nil }
        return makeSingleRepImage(cgImage: cgImage, pointSize: pointSize)
    }

    private nonisolated static func makeSingleRepImage(cgImage: CGImage, pointSize: NSSize) -> NSImage {
        let rep = NSBitmapImageRep(cgImage: cgImage)
        rep.size = pointSize
        let image = NSImage(size: pointSize)
        image.addRepresentation(rep)
        return image
    }

    private nonisolated static func rasterizeRemoteIcon(
        data: Data,
        maxPixelDimension: Int
    ) -> (image: NSImage, cost: Int)? {
        autoreleasepool {
            if let source = CGImageSourceCreateWithData(data as CFData, nil) {
                let count = CGImageSourceGetCount(source)
                if count > 0 {
                    let index = bestImageSourceIndex(in: source, count: count, targetPixels: maxPixelDimension)
                    let options: [CFString: Any] = [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceShouldCacheImmediately: true,
                        kCGImageSourceThumbnailMaxPixelSize: maxPixelDimension,
                    ]
                    if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary),
                       cgImage.width > 0, cgImage.height > 0 {
                        let pointSize = NSSize(
                            width: max(CGFloat(cgImage.width) / 2, 1),
                            height: max(CGFloat(cgImage.height) / 2, 1)
                        )
                        return (
                            makeSingleRepImage(cgImage: cgImage, pointSize: pointSize),
                            max(cgImage.width * cgImage.height * 4, 1)
                        )
                    }
                }
            }
            guard let fallback = NSImage(data: data),
                  fallback.size.width > 0, fallback.size.height > 0 else {
                return nil
            }
            let maxEdge = max(fallback.size.width, fallback.size.height)
            let scale = min(CGFloat(maxPixelDimension) / maxEdge, 1.0)
            let pixelWidth = max(1, Int((fallback.size.width * scale).rounded()))
            let pixelHeight = max(1, Int((fallback.size.height * scale).rounded()))
            let pointSize = NSSize(
                width: max(CGFloat(pixelWidth) / 2, 1),
                height: max(CGFloat(pixelHeight) / 2, 1)
            )
            guard let image = rasterize(fallback, pixelWidth: pixelWidth, pixelHeight: pixelHeight, pointSize: pointSize) else {
                return nil
            }
            return (image, max(pixelWidth * pixelHeight * 4, 1))
        }
    }

    private nonisolated static func bestImageSourceIndex(in source: CGImageSource, count: Int, targetPixels: Int) -> Int {
        guard count > 1 else { return 0 }
        var bestAbove: (index: Int, edge: Int)?
        var bestBelow: (index: Int, edge: Int)?
        for index in 0..<count {
            guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] else { continue }
            let width = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
            let height = properties[kCGImagePropertyPixelHeight] as? Int ?? 0
            let edge = max(width, height)
            guard edge > 0 else { continue }
            if edge >= targetPixels {
                if bestAbove == nil || edge < bestAbove!.edge {
                    bestAbove = (index, edge)
                }
            } else if bestBelow == nil || edge > bestBelow!.edge {
                bestBelow = (index, edge)
            }
        }
        return bestAbove?.index ?? bestBelow?.index ?? 0
    }
}

private final class RemoteIconCollector: NSObject, URLSessionDataDelegate, Sendable {
    enum Result: Sendable {
        case data(Data)
        case failed(ttl: TimeInterval, error: (any Error)?)
        case cancelled
    }

    private struct State {
        var continuation: CheckedContinuation<Result, Never>?
        var task: URLSessionDataTask?
        var body = Data()
        var earlyFailureTTL: TimeInterval?
        var cancelledByCaller = false
        var finished = false
    }

    private let state = OSAllocatedUnfairLock<State>(uncheckedState: State())
    private let maxBytes: Int
    private let permanentTTL: TimeInterval
    private let transientTTL: TimeInterval

    init(maxBytes: Int, permanentTTL: TimeInterval, transientTTL: TimeInterval) {
        self.maxBytes = maxBytes
        self.permanentTTL = permanentTTL
        self.transientTTL = transientTTL
    }

    func fetch(url: URL, session: URLSession) async -> Result {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let task = state.withLockUnchecked { state -> URLSessionDataTask? in
                    guard !state.cancelledByCaller, !state.finished else { return nil }
                    state.continuation = continuation
                    let dataTask = session.dataTask(with: url)
                    dataTask.delegate = self
                    state.task = dataTask
                    return dataTask
                }
                guard let task else {
                    continuation.resume(returning: .cancelled)
                    return
                }
                task.resume()
            }
        } onCancel: {
            self.cancelByCaller()
        }
    }

    private func cancelByCaller() {
        let (continuation, task) = state.withLockUnchecked { state -> (CheckedContinuation<Result, Never>?, URLSessionDataTask?) in
            state.cancelledByCaller = true
            guard !state.finished else { return (nil, nil) }
            state.finished = true
            let continuation = state.continuation
            state.continuation = nil
            let task = state.task
            state.task = nil
            return (continuation, task)
        }
        task?.cancel()
        continuation?.resume(returning: .cancelled)
    }

    func urlSession(
        _: URLSession,
        dataTask _: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            state.withLockUnchecked { $0.earlyFailureTTL = transientTTL }
            completionHandler(.cancel)
            return
        }
        guard http.statusCode == 200 else {
            let ttl = (400..<500).contains(http.statusCode) ? permanentTTL : transientTTL
            state.withLockUnchecked { $0.earlyFailureTTL = ttl }
            completionHandler(.cancel)
            return
        }
        let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard contentType.hasPrefix("image/") else {
            state.withLockUnchecked { $0.earlyFailureTTL = permanentTTL }
            completionHandler(.cancel)
            return
        }
        if http.expectedContentLength > Int64(maxBytes) {
            state.withLockUnchecked { $0.earlyFailureTTL = permanentTTL }
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let exceeded = state.withLockUnchecked { state -> Bool in
            guard !state.finished, state.earlyFailureTTL == nil else { return false }
            if state.body.count + data.count > maxBytes {
                state.earlyFailureTTL = permanentTTL
                state.body.removeAll(keepingCapacity: false)
                return true
            }
            state.body.append(data)
            return false
        }
        if exceeded {
            dataTask.cancel()
        }
    }

    func urlSession(_: URLSession, task _: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let outcome = state.withLockUnchecked { state -> (CheckedContinuation<Result, Never>?, Result) in
            guard !state.finished else { return (nil, .cancelled) }
            state.finished = true
            let continuation = state.continuation
            state.continuation = nil
            state.task = nil
            if let ttl = state.earlyFailureTTL {
                return (continuation, .failed(ttl: ttl, error: nil))
            }
            if state.cancelledByCaller {
                return (continuation, .cancelled)
            }
            if let error {
                return (continuation, .failed(ttl: transientTTL, error: error))
            }
            guard !state.body.isEmpty else {
                return (continuation, .failed(ttl: permanentTTL, error: nil))
            }
            return (continuation, .data(state.body))
        }
        outcome.0?.resume(returning: outcome.1)
    }
}
