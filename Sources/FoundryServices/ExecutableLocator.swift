import Foundation
import Darwin
import os
public struct LocatedExecutable: Equatable, Sendable {
    public let path: String
    public init(path: String) { self.path = path }
}
public struct ExecutableLocator: Sendable {
    public typealias FileInfo = @Sendable (String) -> Bool

    private struct CacheKey: Hashable {
        let name: String
        let candidates: [String]
        let pathEnv: String
    }

    private struct CacheEntry {
        let path: String?
        let expiresAt: ContinuousClock.Instant
    }

    private static let cacheTTL: Duration = .seconds(15)
    private static let cache = OSAllocatedUnfairLock(initialState: [CacheKey: CacheEntry]())
    private static let defaultFileInfo: FileInfo = { path in
        path.withCString { cPath in
            var info = Darwin.stat()
            guard Darwin.lstat(cPath, &info) == 0 else { return false }
            let type = info.st_mode & S_IFMT
            guard type == S_IFREG || type == S_IFLNK else { return false }
            return Darwin.access(cPath, X_OK) == 0
        }
    }

    private let fileInfo: FileInfo
    private let usesSystemCache: Bool

    public init() {
        self.fileInfo = Self.defaultFileInfo
        self.usesSystemCache = true
    }

    public init(fileInfo: @escaping FileInfo) {
        self.fileInfo = fileInfo
        self.usesSystemCache = false
    }

    public static func invalidateCache() {
        cache.withLock { $0.removeAll() }
    }

    public func locate(name: String, candidates: [String], environment: [String: String]) throws -> LocatedExecutable? {
        let pathEnv = environment["PATH"] ?? ""
        guard usesSystemCache else {
            return scan(name: name, candidates: candidates, pathEnv: pathEnv)
        }
        let key = CacheKey(name: name, candidates: candidates, pathEnv: pathEnv)
        let now = ContinuousClock.now
        if let entry = Self.cache.withLock({ $0[key] }), entry.expiresAt > now {
            if let cachedPath = entry.path {
                if cachedPath.withCString({ Darwin.access($0, X_OK) == 0 }) {
                    return LocatedExecutable(path: cachedPath)
                }
            } else {
                return nil
            }
        }
        let located = scan(name: name, candidates: candidates, pathEnv: pathEnv)
        Self.cache.withLock { state in
            if state.count >= 256 { state.removeAll(keepingCapacity: true) }
            state[key] = CacheEntry(path: located?.path, expiresAt: now + Self.cacheTTL)
        }
        return located
    }

    private func scan(name: String, candidates: [String], pathEnv: String) -> LocatedExecutable? {
        for path in candidates where fileInfo(path) { return LocatedExecutable(path: path) }
        for directory in pathEnv.split(separator: ":", omittingEmptySubsequences: true) {
            let path = String(directory) + "/" + name
            if fileInfo(path) { return LocatedExecutable(path: path) }
        }
        return nil
    }
}
public struct VersionProbe: Sendable {
    public let run: @Sendable (String, [String]) async throws -> ProcessResult
    public init(run: @escaping @Sendable (String, [String]) async throws -> ProcessResult = { try await ProcessRunner.run(path: $0, arguments: $1) }) {
        self.run = run
    }
}
public struct CapabilityAssessor: Sendable {
    let locator: ExecutableLocator
    let versionProbe: VersionProbe
    private let environment: [String: String]
    public init(
        locator: ExecutableLocator,
        versionProbe: VersionProbe,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.locator = locator
        self.versionProbe = versionProbe
        self.environment = environment
    }
    public func assess(_ requirement: CapabilityRequirement) async throws -> CapabilityState {
        let path = requirement.pathDirectories.isEmpty
            ? (environment["PATH"] ?? "")
            : requirement.pathDirectories.joined(separator: ":")
        guard let executable = try locator.locate(
            name: requirement.executableName,
            candidates: requirement.explicitPaths,
            environment: ["PATH": path]
        ) else {
            return .setupRequired(SetupPlan(
                commands: [],
                artifacts: [],
                mutationScope: "none",
                cleanupOwnership: "none",
                disclosure: "missing executable"
            ))
        }
        if requirement.minimumVersion != nil && requirement.versionArguments.isEmpty {
            return .unavailable("verification not configured: no version probe arguments")
        }
        guard requirement.versionArguments.isEmpty == false else { return .ready }
        do {
            let result = try await versionProbe.run(executable.path, requirement.versionArguments)
            guard result.succeeded else { return .unavailable(result.stderr) }
            guard let version = CapabilityRequirement.parseVersion(result.stdout) else {
                return .unavailable("malformed version output")
            }
            if let minimum = requirement.minimumVersion,
               let minimumVersion = CapabilityRequirement.parseVersion(minimum, minimum: true) {
                let width = max(version.count, minimumVersion.count)
                let actual = version + Array(repeating: 0, count: width - version.count)
                let expected = minimumVersion + Array(repeating: 0, count: width - minimumVersion.count)
                if actual.lexicographicallyPrecedes(expected) { return .degraded("version incompatible") }
            }
            return .ready
        } catch {
            if error is CancellationError || (error as? ProcessRunnerError) == .cancelled { throw error }
            return .unavailable(String(describing: error))
        }
    }
}
