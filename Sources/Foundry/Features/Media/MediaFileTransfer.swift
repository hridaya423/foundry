import Foundation
import MediaHTTP
import os

struct MediaFileTransfer: Sendable {
    private static let queue = DispatchQueue(label: "app.foundry.media.transfer", qos: .utility, attributes: .concurrent)

    let policy: MediaNetworkPolicy
    let fileSystem: any MediaArtifactFileSystem
    let title: String
    let progress: (@MainActor @Sendable (MediaDownloadProgress) -> Void)?
    private let cancelled = OSAllocatedUnfairLock(initialState: false)

    func download(from source: MediaEndpoint) async throws -> (URL, HTTPURLResponse) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Self.queue.async {
                    continuation.resume(with: Result { try transfer(from: source) })
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    private func transfer(from source: MediaEndpoint) throws -> (URL, HTTPURLResponse) {
        var endpoint = source
        var redirects = 0
        while true {
            guard !cancelled.withLock({ $0 }) else { throw CancellationError() }
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("foundry-download-\(UUID().uuidString)")
            var keep = false
            defer { if !keep { try? fileSystem.removeItem(at: temporary) } }
            let (response, location) = try request(endpoint, to: temporary)
            guard let location, [301, 302, 303, 307, 308].contains(response.statusCode) else {
                keep = true
                return (temporary, response)
            }
            endpoint = try policy.pinnedRedirect(from: endpoint.url, to: location, count: redirects)
            redirects += 1
        }
    }

    private func request(_ endpoint: MediaEndpoint, to temporary: URL) throws -> (HTTPURLResponse, URL?) {
        let url = endpoint.url
        let start = Date()
        var lastUpdate = Date.distantPast
        var response: HTTPURLResponse?
        var redirect: URL?
        let result = MediaHTTPDownload(url.absoluteString, endpoint.address, temporary.path, policy.maxBytes) { received, total in
            guard !cancelled.withLock({ $0 }) else { return false }
            guard let progress, received > 0 else { return true }
            let now = Date()
            guard now.timeIntervalSince(lastUpdate) >= 0.1 || received == total else { return true }
            lastUpdate = now
            let speed = Double(received) / max(now.timeIntervalSince(start), 0.001)
            let update = MediaDownloadProgress(
                phase: .downloading, title: title, message: "Downloading",
                bytesReceived: received, totalBytes: total > 0 ? total : nil, fractionCompletedOverride: nil,
                speedBytesPerSecond: speed, estimatedTimeRemaining: total > 0 ? Double(max(total - received, 0)) / speed : nil,
                currentItem: nil, totalItems: nil
            )
            Task { @MainActor in progress(update) }
            return true
        } _: { status, mime, disposition, location in
            var fields: [String: String] = [:]
            fields["Content-Type"] = mime.map(String.init(cString:))
            fields["Content-Disposition"] = disposition.map(String.init(cString:))
            response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: fields)
            redirect = location.flatMap { URL(string: String(cString: $0)) }
        }
        switch result {
        case MediaHTTPCancelled: throw CancellationError()
        case MediaHTTPTooLarge: throw MediaNetworkPolicyFailure.responseTooLarge
        case MediaHTTPTruncated: throw MediaNetworkPolicyFailure.truncatedBody
        case MediaHTTPWriteFailed: throw CocoaError(.fileWriteUnknown)
        case MediaHTTPTimedOut: throw URLError(.timedOut)
        case MediaHTTPTLSFailed: throw URLError(.secureConnectionFailed)
        case MediaHTTPComplete:
            guard let response else { throw URLError(.badServerResponse) }
            return (response, redirect)
        default: throw URLError(.cannotConnectToHost)
        }
    }
}
