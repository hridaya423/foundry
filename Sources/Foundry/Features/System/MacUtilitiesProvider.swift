import AppKit
import CoreAudio
import Foundation
import FoundryDomain
import FoundryServices
import os

final class MacUtilitiesProvider: CommandProvider {
    let id = "foundry.mac-utilities"

    private struct NormalizedPrefix: Sendable {
        let exact: String
        let withSpace: String
        let scalarCount: Int

        init(_ value: String) {
            let normalized = SearchScoring.normalize(value)
            self.exact = normalized
            self.withSpace = normalized + " "
            self.scalarCount = normalized.unicodeScalars.count
        }
    }

    private struct RunningAppEntry: Sendable {
        let pid: pid_t
        let name: String
        let normalizedName: String
        let bundleIdentifier: String?
        let bundlePath: String?
        let isRegular: Bool
        let isProhibited: Bool
    }

    private static let searchLocale = Locale(identifier: "en_US_POSIX")
    private static let alphanumerics = CharacterSet.alphanumerics
    private static let killPrefixes = ["kill", "terminate", "kill process", "stop process"].map(NormalizedPrefix.init)
    private static let forceQuitPrefixes = ["force quit", "force close", "kill"].map(NormalizedPrefix.init)
    private static let quitPrefixes = ["quit application", "quit app", "close app", "quit"].map(NormalizedPrefix.init)
    private static let runningPrefixes = ["running", "running apps", "open apps"].map(NormalizedPrefix.init)
    private static let volumePrefixes = ["set volume to", "set volume", "volume", "vol"].map(NormalizedPrefix.init)
    private static let portPrefixes = ["port", "kill port", "stop port"].map(NormalizedPrefix.init)
    private static let addressQueries: Set<String> = [
        "ip", "my ip", "ip address", "my ip address", "local ip", "what is my ip", "what s my ip", "whats my ip"
    ]
    private static let keepAwakeAliases = ["coffee", "caffeinate", "awake", "sleep off", "keep awake"]
    private static let keepAwakeNormalizedTitle = SearchScoring.normalize("Keep Awake")
    private static let keepAwakeNormalizedAliases = keepAwakeAliases.map(SearchScoring.normalize)
    private static let quitAllAliases = ["close all apps", "quit everything", "quit all"]
    private static let quitAllNormalizedTitle = SearchScoring.normalize("Quit All Apps")
    private static let quitAllNormalizedAliases = quitAllAliases.map(SearchScoring.normalize)

    private let processSnapshotProvider: any ProcessSnapshotProviding
    private let processSnapshotTTL: TimeInterval
    private let runningAppsTTL: TimeInterval
    private let processSnapshotCache = OSAllocatedUnfairLock<(rows: [ProcessInfoRow], at: Date)?>(initialState: nil)
    private let runningAppsCache = OSAllocatedUnfairLock<(entries: [RunningAppEntry], at: Date)?>(initialState: nil)

    init(
        processSnapshotProvider: any ProcessSnapshotProviding = NativeProcessSnapshotProvider(),
        processSnapshotTTL: TimeInterval? = nil,
        runningAppsTTL: TimeInterval = 1.5
    ) {
        self.processSnapshotProvider = processSnapshotProvider
        self.processSnapshotTTL = processSnapshotTTL ?? (processSnapshotProvider is NativeProcessSnapshotProvider ? 1.5 : 0)
        self.runningAppsTTL = runningAppsTTL
    }

    func search(_ request: CommandSearchRequest) async -> [CommandResult] {
        let trimmed = request.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else { return [] }

        let prepared = SearchScoring.PreparedQuery(query: trimmed)
        let normalized = prepared.normalized
        var results: [CommandResult] = []
        results.append(contentsOf: keepAwakeResults(query: prepared, sensitivity: request.sensitivity))
        results.append(contentsOf: killProcessResults(query: trimmed, normalizedQuery: normalized))
        results.append(contentsOf: quitAppResults(query: trimmed, normalizedQuery: normalized))
        results.append(contentsOf: runningAppResults(query: trimmed, normalizedQuery: normalized))
        results.append(contentsOf: quitAllResults(query: prepared, sensitivity: request.sensitivity))
        results.append(contentsOf: volumeResults(query: trimmed, normalizedQuery: normalized))
        results.append(contentsOf: addressResults(normalizedQuery: normalized))
        if let port = Self.portNumber(in: trimmed, normalizedQuery: normalized) {
            results.append(contentsOf: await portResults(for: port))
        }
        results.append(contentsOf: audioDeviceResults(prepared: prepared, sensitivity: request.sensitivity))

        return results
    }

    func defaultResults() async -> [CommandResult] {
        [
            makeResult(
                id: "mac.keepawake",
                title: KeepAwakeController.isActive() ? "Disable Keep Awake" : "Enable Keep Awake",
                subtitle: "Prevent the Mac from sleeping",
                icon: "cup.and.saucer.fill",
                fallback: "ZZ",
                primary: ToggleKeepAwakeAction()
            ),
            makeResult(id: "mac.audio.output", title: "Switch Audio Output", subtitle: "Choose a playback device", icon: "speaker.wave.2.fill",
                fallback: "AU", primary: LogAction("Search for an output device by name")),
            makeResult(id: "mac.port", title: "Kill Port", subtitle: "Stop the process listening on a TCP port", icon: "network", fallback: "PT",
                primary: LogAction("Search with a port number, e.g. port 3000"))
        ]
    }

    private func keepAwakeResults(query: SearchScoring.PreparedQuery, sensitivity: SearchSensitivity) -> [CommandResult] {
        guard SearchScoring.matchPrepared(
            query: query,
            normalizedTitle: Self.keepAwakeNormalizedTitle,
            normalizedSubtitle: nil,
            normalizedKeywords: [],
            normalizedAliases: Self.keepAwakeNormalizedAliases,
            sensitivity: sensitivity
        ) != nil else { return [] }
        let active = KeepAwakeController.isActive()
        return [makeResult(
            id: "mac.keepawake.toggle",
            title: active ? "Disable Keep Awake" : "Enable Keep Awake",
            subtitle: active ? "caffeinate is currently running" : "Prevent the Mac from sleeping",
            icon: "cup.and.saucer.fill",
            fallback: "ZZ",
            route: .macUtility,
            aliases: Self.keepAwakeAliases,
            primary: ToggleKeepAwakeAction()
        )]
    }

    private func killProcessResults(query: String, normalizedQuery: String) -> [CommandResult] {
        guard let needle = Self.payload(in: query, normalizedQuery: normalizedQuery, prefixes: Self.killPrefixes),
              needle.isEmpty == false else { return [] }
        let normalizedNeedle = SearchScoring.normalize(needle)
        guard normalizedNeedle.isEmpty == false else { return [] }
        let asciiNeedle = Self.asciiTokenBytes(normalizedNeedle)
        let snapshot = processSnapshot()

        var matchedRows: [ProcessInfoRow] = []
        matchedRows.reserveCapacity(8)
        for process in snapshot {
            if Self.processMatches(process, normalizedNeedle: normalizedNeedle, asciiNeedle: asciiNeedle) {
                matchedRows.append(process)
                if matchedRows.count == 8 { break }
            }
        }
        return matchedRows.compactMap { process in
            guard let pid = Int32(process.pid), pid > 0 else { return nil }
            let name = process.executableName.isEmpty ? process.args : process.executableName
            return makeResult(
                id: "mac.kill.\(process.pid)",
                title: "Kill \(name)",
                subtitle: "PID \(process.pid)",
                icon: "xmark.app.fill",
                fallback: "KP",
                route: .macUtility,
                primary: TerminateProcessAction(pid: pid)
            )
        }
    }

    static func quitRequest(in query: String) -> (needle: String, force: Bool)? {
        quitRequest(in: query, normalizedQuery: SearchScoring.normalize(query))
    }

    private static func quitRequest(in query: String, normalizedQuery: String) -> (needle: String, force: Bool)? {
        if let needle = payload(in: query, normalizedQuery: normalizedQuery, prefixes: forceQuitPrefixes) { return (needle, true) }
        if let needle = payload(in: query, normalizedQuery: normalizedQuery, prefixes: quitPrefixes) { return (needle, false) }
        return nil
    }

    static func appName(_ name: String, matches needle: String) -> Bool {
        normalizedAppName(SearchScoring.normalize(name), matchesNormalizedNeedle: SearchScoring.normalize(needle))
    }

    private static func normalizedAppName(_ normalizedName: String, matchesNormalizedNeedle needle: String) -> Bool {
        needle.isEmpty || normalizedName.hasPrefix(needle) || normalizedName.split(separator: " ").contains { $0.hasPrefix(needle) }
    }

    private func quitAppResults(query: String, normalizedQuery: String) -> [CommandResult] {
        guard let request = Self.quitRequest(in: query, normalizedQuery: normalizedQuery) else { return [] }
        let normalizedNeedle = SearchScoring.normalize(request.needle)
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var matched: [RunningAppEntry] = []
        matched.reserveCapacity(8)
        for app in runningApps() {
            guard app.pid != ownPID,
                  request.needle.isEmpty ? app.isRegular : !app.isProhibited,
                  Self.normalizedAppName(app.normalizedName, matchesNormalizedNeedle: normalizedNeedle) else { continue }
            matched.append(app)
            if matched.count == 8 { break }
        }
        return matched.map { app in
            let action: any ResultAction = request.force ? ForceQuitApplicationAction(bundleID: app.bundleIdentifier, name: app.name)
                : QuitApplicationAction(bundleID: app.bundleIdentifier, name: app.name)
            let id = "mac.\(request.force ? "force-quit" : "quit").\(app.pid)"
            return CommandResult(
                id: id,
                title: request.force ? "Force Quit \(app.name)" : "Quit \(app.name)",
                subtitle: app.bundleIdentifier ?? "Running application",
                icon: CommandIcon(fallback: "QA", filePath: app.bundlePath, systemName: "xmark.app"),
                route: .macUtility,
                payload: .command,
                primaryAction: CommandAction(id: id + ".primary", title: request.force ? "Force Quit" : "Quit", behavior: action),
                secondaryActions: []
            )
        }
    }

    static func volumeLevel(in query: String) -> Int? {
        volumeLevel(in: query, normalizedQuery: SearchScoring.normalize(query))
    }

    private static func volumeLevel(in query: String, normalizedQuery: String) -> Int? {
        guard let payload = payload(in: query, normalizedQuery: normalizedQuery, prefixes: volumePrefixes),
              let level = Int(payload.trimmingCharacters(in: CharacterSet(charactersIn: " %"))), (0...100).contains(level) else { return nil }
        return level
    }

    private func volumeResults(query: String, normalizedQuery: String) -> [CommandResult] {
        guard let level = Self.volumeLevel(in: query, normalizedQuery: normalizedQuery) else { return [] }
        return [makeResult(id: "mac.volume.\(level)", title: "Set Volume to \(level)%", subtitle: "Change the output volume",
            icon: "speaker.wave.2.fill", fallback: "VO", route: .macUtility, aliases: [query],
            primary: RunProcessAction(path: "/usr/bin/osascript", arguments: ["-e", "set volume output volume \(level)"]))]
    }

    static func asksForAddress(_ query: String) -> Bool {
        addressQueries.contains(SearchScoring.normalize(query))
    }

    private func addressResults(normalizedQuery: String) -> [CommandResult] {
        guard Self.addressQueries.contains(normalizedQuery), let address = SystemMetricsSampler.localIPAddress() else { return [] }
        return [CommandResult(
            id: "mac.address.\(address)",
            title: address,
            subtitle: "Local IP",
            icon: CommandIcon(fallback: "IP", systemName: "network"),
            route: .macUtility,
            payload: .value(label: "Local IP"),
            primaryAction: CommandAction(id: "mac.address.copy", title: "Copy", behavior: CopyToClipboardAction(address)),
            secondaryActions: []
        )]
    }

    private func runningAppResults(query: String, normalizedQuery: String) -> [CommandResult] {
        guard let needle = Self.payload(in: query, normalizedQuery: normalizedQuery, prefixes: Self.runningPrefixes) else { return [] }
        let normalizedNeedle = SearchScoring.normalize(needle)
        var matched: [RunningAppEntry] = []
        matched.reserveCapacity(20)
        for app in runningApps() {
            guard app.isRegular,
                  normalizedNeedle.isEmpty || app.normalizedName.contains(normalizedNeedle) else { continue }
            matched.append(app)
            if matched.count == 20 { break }
        }
        return matched.map { app in
            let bundleID = app.bundleIdentifier ?? ""
            let path = app.bundlePath ?? ""
            return CommandResult(
                id: "mac.running.\(app.pid)",
                title: app.name,
                subtitle: "Running",
                icon: path.isEmpty ? CommandIcon(fallback: "AP", systemName: "app") : CommandIcon(fallback: "AP", filePath: path),
                route: .macUtility,
                payload: .command,
                primaryAction: CommandAction(id: "mac.running.\(app.pid).open", title: "Switch To",
                    behavior: OpenAppAction(path: path, name: app.name)),
                secondaryActions: AppSearchProvider.actions(identity: bundleID, name: app.name, path: path, bundleID: bundleID, isRunning: true)
            )
        }
    }

    private func quitAllResults(query: SearchScoring.PreparedQuery, sensitivity: SearchSensitivity) -> [CommandResult] {
        guard SearchScoring.matchPrepared(
            query: query,
            normalizedTitle: Self.quitAllNormalizedTitle,
            normalizedSubtitle: nil,
            normalizedKeywords: [],
            normalizedAliases: Self.quitAllNormalizedAliases,
            sensitivity: sensitivity
        ) != nil else { return [] }
        return [makeResult(id: "mac.quit-all", title: "Quit All Apps", subtitle: "Quit every open app except Finder and Foundry",
            icon: "xmark.rectangle.portrait", fallback: "QA", route: .macUtility, aliases: Self.quitAllAliases,
            primary: QuitAllApplicationsAction())]
    }

    private static func portNumber(in query: String, normalizedQuery: String) -> Int? {
        guard let needle = payload(in: query, normalizedQuery: normalizedQuery, prefixes: portPrefixes),
              let candidate = needle.split(whereSeparator: { !$0.isNumber }).first,
              let port = Int(candidate), (1...65535).contains(port) else { return nil }
        return port
    }

    private func portResults(for port: Int) async -> [CommandResult] {
        let usage = await PortUtility.lookup(port: port)
        return [
            makeResult(
                id: "mac.port.\(port)",
                title: "Kill Port \(port)",
                subtitle: usage ?? "Terminate the process listening on tcp:\(port)",
                icon: "network",
                fallback: "PT",
                route: .macUtility,
                primary: TerminatePortAction(port)
            )
        ]
    }

    private func audioDeviceResults(prepared: SearchScoring.PreparedQuery, sensitivity: SearchSensitivity) -> [CommandResult] {
        let normalized = prepared.normalized
        guard Self.audioKind(query: normalized, hasInput: true, hasOutput: true) != nil else { return [] }

        let devices = AudioDevicesUtility.devices()
        return devices.compactMap { device in
            guard let kind = Self.audioKind(query: normalized, hasInput: device.hasInput, hasOutput: device.hasOutput) else { return nil }
            let deviceAliases = [
                device.hasOutput ? "output audio" : "",
                device.hasInput ? "input audio" : "",
            ].filter { $0.isEmpty == false }
            guard SearchScoring.match(
                query: prepared,
                title: device.name,
                subtitle: nil,
                keywords: [],
                aliases: deviceAliases,
                sensitivity: sensitivity
            ) != nil else { return nil }
            return makeResult(
                id: "mac.audio.\(device.id).\(kind == .output ? "out" : "in")",
                title: "Use \(device.name)",
                subtitle: kind == .output ? "Set as output device" : "Set as input device",
                icon: kind == .output ? "speaker.wave.2.fill" : "mic.fill",
                fallback: "AU",
                route: .macUtility,
                aliases: deviceAliases,
                primary: SetAudioDeviceAction(id: device.id, kind: kind)
            )
        }
    }

    /// "Audio" and "sound" mean output unless the query also names the input side.
    static func audioKind(query normalized: String, hasInput: Bool, hasOutput: Bool) -> AudioDeviceKind? {
        let wantsInput = containsASCIIExact(normalized, Self.micBytes) || containsASCIIExact(normalized, Self.inputBytes)
        let wantsOutput = containsASCIIExact(normalized, Self.speakerBytes) || containsASCIIExact(normalized, Self.outputBytes)
            || (wantsInput == false && (containsASCIIExact(normalized, Self.audioBytes) || containsASCIIExact(normalized, Self.soundBytes)))
        if wantsOutput && hasOutput { return .output }
        if wantsInput && hasInput { return .input }
        return nil
    }

    private static let micBytes: [UInt8] = Array("mic".utf8)
    private static let inputBytes: [UInt8] = Array("input".utf8)
    private static let speakerBytes: [UInt8] = Array("speaker".utf8)
    private static let outputBytes: [UInt8] = Array("output".utf8)
    private static let audioBytes: [UInt8] = Array("audio".utf8)
    private static let soundBytes: [UInt8] = Array("sound".utf8)

    private static func containsASCIIExact(_ haystack: String, _ needle: [UInt8]) -> Bool {
        let needleCount = needle.count
        guard needleCount > 0 else { return false }
        let fast = haystack.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            let count = buf.count
            guard count >= needleCount, let base = buf.baseAddress else { return false }
            let first = needle[0]
            let limit = count - needleCount
            var i = 0
            while i <= limit {
                if base[i] == first {
                    var j = 1
                    while j < needleCount, base[i &+ j] == needle[j] { j &+= 1 }
                    if j == needleCount { return true }
                }
                i &+= 1
            }
            return false
        }
        if let fast { return fast }
        return haystack.contains(String(decoding: needle, as: UTF8.self))
    }

    private func processSnapshot() -> [ProcessInfoRow] {
        guard processSnapshotTTL > 0 else {
            return processSnapshotProvider.capture()
        }
        let now = Date()
        if let cached = processSnapshotCache.withLock({ state -> [ProcessInfoRow]? in
            guard let state, now.timeIntervalSince(state.at) < processSnapshotTTL else { return nil }
            return state.rows
        }) {
            return cached
        }
        let rows = processSnapshotProvider.capture()
        let capturedAt = Date()
        processSnapshotCache.withLock { $0 = (rows, capturedAt) }
        return rows
    }

    private func runningApps() -> [RunningAppEntry] {
        if runningAppsTTL > 0 {
            let now = Date()
            if let cached = runningAppsCache.withLock({ state -> [RunningAppEntry]? in
                guard let state, now.timeIntervalSince(state.at) < runningAppsTTL else { return nil }
                return state.entries
            }) {
                return cached
            }
        }
        let entries = NSWorkspace.shared.runningApplications.compactMap { app -> RunningAppEntry? in
            let policy = app.activationPolicy
            guard policy != .prohibited, let name = app.localizedName else { return nil }
            return RunningAppEntry(
                pid: app.processIdentifier,
                name: name,
                normalizedName: SearchScoring.normalize(name),
                bundleIdentifier: app.bundleIdentifier,
                bundlePath: app.bundleURL?.path,
                isRegular: policy == .regular,
                isProhibited: false
            )
        }
        if runningAppsTTL > 0 {
            let capturedAt = Date()
            runningAppsCache.withLock { $0 = (entries, capturedAt) }
        }
        return entries
    }

    private static func payload(in query: String, normalizedQuery: String, prefixes: [NormalizedPrefix]) -> String? {
        for prefix in prefixes {
            if normalizedQuery == prefix.exact { return "" }
            guard normalizedQuery.hasPrefix(prefix.withSpace) else { continue }
            return extractPayload(from: query, prefixLength: prefix.scalarCount)
        }
        return nil
    }

    private static func extractPayload(from query: String, prefixLength: Int) -> String {
        let source = query.utf8.allSatisfy { (1...127).contains($0) }
            ? query
            : query.folding(options: [.diacriticInsensitive], locale: searchLocale)
        var emitted = 0
        var needsSeparator = false
        var payloadStart = source.endIndex
        let scalars = source.unicodeScalars
        for index in scalars.indices {
            guard alphanumerics.contains(scalars[index]) else {
                if emitted > 0 { needsSeparator = true }
                continue
            }
            if emitted == prefixLength { payloadStart = index; break }
            if needsSeparator { emitted += 1; needsSeparator = false }
            emitted += 1
        }
        return String(source[payloadStart...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func asciiTokenBytes(_ normalized: String) -> [UInt8]? {
        guard normalized.isEmpty == false else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(normalized.utf8.count)
        for byte in normalized.utf8 {
            if (byte >= 97 && byte <= 122) || (byte >= 48 && byte <= 57) {
                bytes.append(byte)
            } else {
                return nil
            }
        }
        return bytes
    }

    private static func processMatches(
        _ process: ProcessInfoRow,
        normalizedNeedle: String,
        asciiNeedle: [UInt8]?
    ) -> Bool {
        if let asciiNeedle {
            if matchesField(process.pid[...], normalizedNeedle: normalizedNeedle, asciiNeedle: asciiNeedle) { return true }
            if matchesField(process.args[...], normalizedNeedle: normalizedNeedle, asciiNeedle: asciiNeedle) { return true }
            if let path = process.executablePath, process.args.hasPrefix(path) == false {
                let nameSlice = lastPathComponentSlice(of: path[...])
                if matchesField(nameSlice, normalizedNeedle: normalizedNeedle, asciiNeedle: asciiNeedle) { return true }
            }
            return false
        }
        if SearchScoring.normalize(process.pid).contains(normalizedNeedle) { return true }
        if SearchScoring.normalize(process.args).contains(normalizedNeedle) { return true }
        let nameSlice = executableNameSlice(of: process)
        return SearchScoring.normalize(String(nameSlice)).contains(normalizedNeedle)
    }

    private static func matchesField(_ field: Substring, normalizedNeedle: String, asciiNeedle: [UInt8]) -> Bool {
        if let asciiResult = containsASCIICaseInsensitive(field, needleUTF8: asciiNeedle) {
            return asciiResult
        }
        return SearchScoring.normalize(String(field)).contains(normalizedNeedle)
    }

    private static func containsASCIICaseInsensitive(_ haystack: Substring, needleUTF8: [UInt8]) -> Bool? {
        let needleCount = needleUTF8.count
        guard needleCount > 0 else { return false }
        let firstLower = needleUTF8[0]
        let firstUpper: UInt8 = (firstLower >= 97 && firstLower <= 122) ? firstLower &- 32 : firstLower
        return haystack.utf8.withContiguousStorageIfAvailable { buf -> Bool? in
            let count = buf.count
            guard let base = buf.baseAddress else { return false }
            var hasNonASCII = false
            var i = 0
            while i < count {
                let raw = base[i]
                if raw == 0 || raw >= 128 {
                    hasNonASCII = true
                    i &+= 1
                    continue
                }
                if (raw == firstLower || raw == firstUpper), i &+ needleCount <= count {
                    var matched = true
                    var j = 1
                    while j < needleCount {
                        let byte = base[i &+ j]
                        if byte == 0 || byte >= 128 {
                            hasNonASCII = true
                            matched = false
                            break
                        }
                        let lowered = (byte >= 65 && byte <= 90) ? byte &+ 32 : byte
                        if lowered != needleUTF8[j] {
                            matched = false
                            break
                        }
                        j &+= 1
                    }
                    if matched { return true }
                }
                i &+= 1
            }
            return hasNonASCII ? nil : false
        } ?? nil
    }

    private static func executableNameSlice(of process: ProcessInfoRow) -> Substring {
        if let path = process.executablePath {
            return lastPathComponentSlice(of: path[...])
        }
        guard let firstToken = process.args.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true).first else {
            return ""[...]
        }
        return lastPathComponentSlice(of: firstToken)
    }

    private static func lastPathComponentSlice(of path: Substring) -> Substring {
        let utf8 = path.utf8
        var end = utf8.endIndex
        while end > utf8.startIndex {
            let prev = utf8.index(before: end)
            if utf8[prev] != 47 { break }
            end = prev
        }
        guard end > utf8.startIndex else { return path.isEmpty ? ""[...] : "/"[...] }
        var scan = end
        while scan > utf8.startIndex {
            let prev = utf8.index(before: scan)
            if utf8[prev] == 47 {
                return path[scan..<end]
            }
            scan = prev
        }
        return path[utf8.startIndex..<end]
    }

    private func makeResult(id: String, title: String, subtitle: String, icon: String, fallback: String, route: SearchRoute? = nil,
        aliases: [String] = [], primary: any ResultAction) -> CommandResult {
        CommandResult(
            id: id,
            title: title,
            subtitle: subtitle,
            icon: CommandIcon(fallback: fallback, systemName: icon),
            searchAliases: aliases,
            route: route,
            payload: .command,
            primaryAction: CommandAction(id: id + ".primary", title: "Run", behavior: primary),
            secondaryActions: []
        )
    }
}

private actor PortUtility {
    private var cache: [Int: (result: String?, at: Date)] = [:]
    private var inFlight: [Int: Task<String?, Never>] = [:]

    static let shared = PortUtility()

    /// Async so a slow lsof never pins a cooperative pool thread while the
    /// provider race is already past its deadline. Concurrent same-port
    /// lookups share one process.
    static func lookup(port: Int) async -> String? {
        await shared.performLookup(port: port)
    }

    private func performLookup(port: Int) async -> String? {
        if let cached = cache[port], Date().timeIntervalSince(cached.at) < 0.5 {
            return cached.result
        }
        if let task = inFlight[port] {
            return await task.value
        }
        let task = Task.detached(priority: .utility) {
            await Self.runLookup(port: port)
        }
        inFlight[port] = task
        let result = await task.value
        inFlight[port] = nil
        cache[port] = (result, Date())
        return result
    }

    private static func runLookup(port: Int) async -> String? {
        let result = await BestEffort.attempt("lookup tcp:\(port)") {
            try await ProcessRunner.run(
                path: "/usr/sbin/lsof",
                arguments: ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN"],
                timeout: 2,
                outputLimit: 256 * 1024
            )
        }
        guard let result, result.succeeded else { return nil }
        let text = result.stdout
        let lines = text.split(separator: "\n")
        guard lines.count > 1 else { return nil }
        let columns = lines[1].split(whereSeparator: { $0.isWhitespace })
        guard columns.count >= 2 else { return nil }
        return "\(columns[0]) PID \(columns[1]) is listening on tcp:\(port)"
    }
}

private enum AudioDevicesUtility {
    struct Device: Sendable {
        let id: AudioDeviceID
        let name: String
        let hasOutput: Bool
        let hasInput: Bool
    }

    static func devices() -> [Device] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap(device)
    }

    private static func device(id: AudioDeviceID) -> Device? {
        guard let name = name(id: id) else { return nil }
        return Device(id: id, name: name, hasOutput: hasStreams(id: id, scope: kAudioDevicePropertyScopeOutput), hasInput: hasStreams(id: id,
            scope: kAudioDevicePropertyScopeInput))
    }

    private static func name(id: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var cfName: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &cfName) == noErr else { return nil }
        return cfName?.takeUnretainedValue() as String?
    }

    private static func hasStreams(id: AudioDeviceID, scope: AudioObjectPropertyScope) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr else { return false }
        return size > 0
    }
}
