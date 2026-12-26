import Foundation
import Darwin
import FoundryServices
import os

protocol MediaArtifactFileSystem: Sendable {
    func createDirectory(at url: URL) throws
    func fileExists(at url: URL) -> Bool
    func readPrefix(at url: URL, length: Int) throws -> Data
    func moveItem(at source: URL, to destination: URL) throws
    func removeItem(at url: URL) throws
    func temporaryDirectory(prefix: String) throws -> URL
    func fileSize(at url: URL) throws -> Int64
    func regularFiles(in directory: URL) throws -> [URL]
}

// FileManager's Sendable backport lives in FoundryServices
// (SendableBackports.swift) so ArtifactStore can be checked Sendable too.

extension FileManager: MediaArtifactFileSystem {
    func createDirectory(at url: URL) throws {
        try createDirectory(at: url, withIntermediateDirectories: true)
    }

    func fileExists(at url: URL) -> Bool { fileExists(atPath: url.path) }
    func readPrefix(at url: URL, length: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try handle.read(upToCount: length) ?? Data()
    }
    func temporaryDirectory(prefix: String) throws -> URL {
        let url = temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try createDirectory(at: url)
        return url
    }
    func fileSize(at url: URL) throws -> Int64 {
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values.fileSize ?? 0)
    }
    func regularFiles(in directory: URL) throws -> [URL] {
        try contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey])
            .filter { $0.fileResourceValues([.isRegularFileKey])?.isRegularFile == true }
    }
}

protocol MediaNetworkAddressLocating: Sendable {
    func addresses(for host: String) -> [String]
}

struct SystemMediaNetworkAddressLocator: MediaNetworkAddressLocating {
    func addresses(for host: String) -> [String] {
        var hints = addrinfo(ai_flags: AI_ADDRCONFIG, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM, ai_protocol: IPPROTO_TCP, ai_addrlen: 0,
            ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let result else { return [] }
        defer { freeaddrinfo(result) }
        var addresses: [String] = []
        for pointer in sequence(first: result, next: { $0.pointee.ai_next }) {
            var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(pointer.pointee.ai_addr, pointer.pointee.ai_addrlen, &hostBuffer, socklen_t(hostBuffer.count), nil, 0,
                NI_NUMERICHOST) == 0 else { continue }
            let bytes = hostBuffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            addresses.append(String(decoding: bytes, as: UTF8.self))
        }
        return addresses
    }
}

enum MediaNetworkPolicyFailure: Error, Equatable, LocalizedError {
    case unsupportedScheme
    case blockedDestination
    case tooManyRedirects
    case invalidStatus(Int)
    case responseTooLarge
    case truncatedBody
    case mimeMismatch
    case invalidSignature
    case destinationUnavailable

    var errorDescription: String? {
        switch self {
        case .unsupportedScheme: return "Only HTTP and HTTPS media URLs are allowed"
        case .blockedDestination: return "The media destination is not publicly reachable"
        case .tooManyRedirects: return "Too many media redirects"
        case let .invalidStatus(status): return "Media server returned HTTP \(status)"
        case .responseTooLarge: return "Media response exceeds the size limit"
        case .truncatedBody: return "Media response was truncated"
        case .mimeMismatch: return "Media response has an unexpected MIME type"
        case .invalidSignature: return "Media response is not a recognized media file"
        case .destinationUnavailable: return "A destination filename could not be reserved"
        }
    }
}

struct MediaEndpoint: Sendable {
    let url: URL
    let address: String
}

struct MediaNetworkPolicy: Sendable {
    private static let reservations = DestinationReservations()
    private static let dnsQueue = DispatchQueue(label: "app.foundry.media.dns", qos: .utility, attributes: .concurrent)

    let locator: any MediaNetworkAddressLocating
    let maxRedirects: Int
    let maxBytes: Int64

    init(locator: any MediaNetworkAddressLocating = SystemMediaNetworkAddressLocator(), maxRedirects: Int = 5, maxBytes: Int64 = 512 * 1024 * 1024) {
        self.locator = locator
        self.maxRedirects = max(0, maxRedirects)
        self.maxBytes = max(1, maxBytes)
    }

    func validate(_ url: URL) throws {
        _ = try resolvePublicAddresses(for: url)
    }

    func validateAsync(_ url: URL) async throws {
        try await runDNS {
            try self.validate(url)
        }
    }

    func pinnedEndpoint(for url: URL) throws -> MediaEndpoint {
        let addresses = try resolvePublicAddresses(for: url)
        guard let address = addresses.first else { throw MediaNetworkPolicyFailure.blockedDestination }
        return MediaEndpoint(url: url, address: address)
    }

    func pinnedEndpointAsync(for url: URL) async throws -> MediaEndpoint {
        try await runDNS { try self.pinnedEndpoint(for: url) }
    }

    func validateRedirect(from sourceURL: URL? = nil, to url: URL, count: Int) throws {
        try validateRedirectRules(from: sourceURL, to: url, count: count)
        try validate(url)
    }

    func pinnedRedirect(from sourceURL: URL? = nil, to url: URL, count: Int) throws -> MediaEndpoint {
        try validateRedirectRules(from: sourceURL, to: url, count: count)
        return try pinnedEndpoint(for: url)
    }

    func validateRedirectOffQueue(
        from sourceURL: URL? = nil,
        to url: URL,
        count: Int,
        completion: @escaping @Sendable (Result<Void, Error>) -> Void
    ) {
        Self.dnsQueue.async {
            do {
                try self.validateRedirect(from: sourceURL, to: url, count: count)
                completion(.success(()))
            } catch {
                completion(.failure(error))
            }
        }
    }

    private func validateRedirectRules(from sourceURL: URL?, to url: URL, count: Int) throws {
        guard count < maxRedirects else { throw MediaNetworkPolicyFailure.tooManyRedirects }
        if sourceURL?.scheme?.lowercased() == "https", url.scheme?.lowercased() == "http" {
            throw MediaNetworkPolicyFailure.blockedDestination
        }
    }

    private func resolvePublicAddresses(for url: URL) throws -> [String] {
        guard ["http", "https"].contains(url.scheme?.lowercased()) else { throw MediaNetworkPolicyFailure.blockedDestination }
        guard let host = url.host, host.isEmpty == false else { throw MediaNetworkPolicyFailure.blockedDestination }
        let lowerHost = host.lowercased()
        if lowerHost == "localhost" || lowerHost.hasSuffix(".localhost") { throw MediaNetworkPolicyFailure.blockedDestination }
        if Self.isBlockedIP(host) { throw MediaNetworkPolicyFailure.blockedDestination }
        let addresses = locator.addresses(for: host)
        guard addresses.isEmpty == false, addresses.allSatisfy({ !Self.isBlockedIP($0) }) else {
            throw MediaNetworkPolicyFailure.blockedDestination
        }
        return addresses
    }

    private func runDNS<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            Self.dnsQueue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func validate(response: HTTPURLResponse, prefix: Data, receivedBytes: Int64) throws {
        guard (200..<300).contains(response.statusCode) else { throw MediaNetworkPolicyFailure.invalidStatus(response.statusCode) }
        if let length = response.value(forHTTPHeaderField: "Content-Length"), let length = Int64(length),
            length > maxBytes { throw MediaNetworkPolicyFailure.responseTooLarge }
        guard receivedBytes <= maxBytes else { throw MediaNetworkPolicyFailure.responseTooLarge }
        guard let mime = response.mimeType?.lowercased(), isMediaMIME(mime) else { throw MediaNetworkPolicyFailure.mimeMismatch }
        guard Self.mediaType(prefix) != nil else { throw MediaNetworkPolicyFailure.invalidSignature }
    }

    func validate(response: HTTPURLResponse, body: Data) throws {
        try validate(response: response, prefix: body.prefix(4096), receivedBytes: Int64(body.count))
        if let length = response.value(forHTTPHeaderField: "Content-Length"), let length = Int64(length),
            length > Int64(body.count) { throw MediaNetworkPolicyFailure.truncatedBody }
    }

    func validateStagedMedia(at url: URL, fileSystem: any MediaArtifactFileSystem) throws {
        let size = try fileSystem.fileSize(at: url)
        guard size > 0, size <= maxBytes else { throw MediaNetworkPolicyFailure.responseTooLarge }
        let extensionName = url.pathExtension.lowercased()
        guard let type = Self.mediaTypes[extensionName] else { throw MediaNetworkPolicyFailure.mimeMismatch }
        let data = try fileSystem.readPrefix(at: url, length: 12)
        guard Self.mediaType(data) == type else { throw MediaNetworkPolicyFailure.invalidSignature }
    }

    /// Keep a server-supplied extension only when it agrees with the file header.
    func mediaFileName(_ name: String, prefix: Data) -> String {
        let source = URL(fileURLWithPath: name)
        let type = Self.mediaType(prefix)
        if let type, Self.mediaTypes[source.pathExtension.lowercased()] == type { return name }
        return source.deletingPathExtension().lastPathComponent + "." + (type ?? "media")
    }

    func reserveDestination(named name: String, in folder: URL, fileSystem: any MediaArtifactFileSystem = FileManager.default) throws -> URL {
        try fileSystem.createDirectory(at: folder)
        let cleaned = sanitize(name)
        let source = URL(fileURLWithPath: cleaned)
        let stem = source.deletingPathExtension().lastPathComponent
        let ext = source.pathExtension
        for index in 0...10_000 {
            let candidateName = index == 0 ? cleaned : (ext.isEmpty ? "\(stem) (\(index))" : "\(stem) (\(index)).\(ext)")
            let candidate = folder.appendingPathComponent(candidateName)
            let key = candidate.standardizedFileURL.path
            let reserved = Self.reservations.reserve(key) {
                fileSystem.fileExists(at: candidate) == false
            }
            if reserved { return candidate }
        }
        throw MediaNetworkPolicyFailure.destinationUnavailable
    }

    func releaseDestination(_ destination: URL) {
        Self.reservations.release(destination.standardizedFileURL.path)
    }

    private static func isBlockedIP(_ value: String) -> Bool {
        var v4 = in_addr()
        if value.withCString({ inet_pton(AF_INET, $0, &v4) }) == 1 {
            let hostOrder = UInt32(bigEndian: v4.s_addr)
            return IPv4Address(UInt8((hostOrder >> 24) & 255), UInt8((hostOrder >> 16) & 255), UInt8((hostOrder >> 8) & 255),
                UInt8(hostOrder & 255)).isPublic == false
        }
        var v6 = in6_addr()
        if value.withCString({ inet_pton(AF_INET6, $0, &v6) }) == 1 {
            let bytes = withUnsafeBytes(of: v6) { Array($0) }
            if bytes.prefix(10).allSatisfy({ $0 == 0 }) && bytes[10] == 255 && bytes[11] == 255 {
                return IPv4Address(bytes[12], bytes[13], bytes[14], bytes[15]).isPublic == false
            }
            return bytes.allSatisfy { $0 == 0 } || (bytes.dropLast().allSatisfy { $0 == 0 } && bytes.last == 1) || (bytes[0] & 0xfe) == 0xfc
                || (bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80) || (bytes[0] & 0xff) == 0xff
        }
        return false
    }

    private func isMediaMIME(_ mime: String) -> Bool {
        mime.hasPrefix("video/") || mime.hasPrefix("audio/") || mime == "application/ogg" || mime == "application/octet-stream"
    }

    private static let mediaTypes = [
        "mp4": "mp4", "mov": "mp4", "m4v": "mp4", "m4a": "mp4",
        "webm": "webm", "mkv": "webm", "ogg": "ogg", "opus": "ogg",
        "flac": "flac", "wav": "wav", "avi": "avi", "aiff": "aiff", "mp3": "mp3", "aac": "aac"
    ]

    static func supports(_ url: URL) -> Bool {
        mediaTypes[url.pathExtension.lowercased()] != nil
    }

    private static func mediaType(_ data: Data) -> String? {
        guard data.count >= 4 else { return nil }
        if data.dropFirst(4).starts(with: "ftyp".utf8) { return "mp4" }
        if data.starts(with: [0x1a, 0x45, 0xdf, 0xa3]) { return "webm" }
        if data.starts(with: "OggS".utf8) { return "ogg" }
        if data.starts(with: "fLaC".utf8) { return "flac" }
        if data.starts(with: "RIFF".utf8) {
            let format = data.dropFirst(8)
            if format.starts(with: "WAVE".utf8) { return "wav" }
            if format.starts(with: "AVI ".utf8) { return "avi" }
        }
        if data.starts(with: "FORM".utf8) {
            let format = data.dropFirst(8)
            if format.starts(with: "AIFF".utf8) || format.starts(with: "AIFC".utf8) { return "aiff" }
        }
        if data.starts(with: [0xff, 0xf1]) || data.starts(with: [0xff, 0xf9]) { return "aac" }
        if data.starts(with: "ID3".utf8) || (data.first == 0xff && data[data.startIndex + 1] & 0xe0 == 0xe0) { return "mp3" }
        return nil
    }

    private func sanitize(_ name: String) -> String {
        let components = name.split(separator: "/", omittingEmptySubsequences: false).map { component in
            component == ".." || component == "." ? "" : component
        }
        let forbidden = CharacterSet(charactersIn: ":\\?*\"<>|").union(.controlCharacters)
        let replaced = components.map { String($0).components(separatedBy: forbidden).joined(separator: "-") }.joined(separator: "-")
        let trimmed = replaced.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        guard !trimmed.isEmpty else { return "media" }
        guard trimmed.utf8.count > 240 else { return trimmed }
        let ext = URL(fileURLWithPath: trimmed).pathExtension
        let suffix = ext.isEmpty || ext.utf8.count > 16 ? "" : "." + ext
        var budget = 240 - suffix.utf8.count
        let stem = trimmed.prefix { character in
            budget -= character.utf8.count
            return budget >= 0
        }
        return (stem.isEmpty ? "media" : String(stem)) + suffix
    }
}

private final class DestinationReservations: Sendable {
    private let paths = OSAllocatedUnfairLock(initialState: Set<String>())

    func reserve(_ path: String, ifAvailable: @Sendable () -> Bool) -> Bool {
        paths.withLock { paths in
            guard ifAvailable() else { return false }
            return paths.insert(path).inserted
        }
    }

    func release(_ path: String) {
        _ = paths.withLock { $0.remove(path) }
    }
}
