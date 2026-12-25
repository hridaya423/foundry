import Darwin
import Foundation
import FoundryServices
import os
import SQLite3

enum AgentMonitorService {
    private static let recentSessionWindow: TimeInterval = 24 * 60 * 60
    private static let claudeHistoryWindow: TimeInterval = 7 * 24 * 60 * 60
    private static let workspaceDiffTTL: TimeInterval = 90
    private static let maxConcurrentWorkspaceDiffs = 12

    private static let displayKeyBytes = Array("display".utf8)
    private static let projectKeyBytes = Array("project".utf8)
    private static let sessionIdKeyBytes = Array("sessionId".utf8)
    private static let timestampKeyBytes = Array("timestamp".utf8)

    static func collect(using cache: inout AgentMonitorCache, processProvider: any ProcessSnapshotProviding) -> [AgentSessionCard] {
        let processes = processProvider.capture()
        let cards = (openCodeSessions(processes: processes, cache: &cache)
            + claudeSessions(processes: processes, cache: &cache)
            + cursorSessions(processes: processes, cache: &cache)
            + codexSessions(processes: processes, cache: &cache)
            + processAgentSessions(processes: processes))
            .deduped()
        return enrichWithWorkspaceDiffs(cards, cache: &cache)
            .sorted { lhs, rhs in
                if lhs.status.sortPriority != rhs.status.sortPriority { return lhs.status.sortPriority < rhs.status.sortPriority }
                return (lhs.updatedAt ?? lhs.startedAt ?? .distantPast) > (rhs.updatedAt ?? rhs.startedAt ?? .distantPast)
            }
    }

    static func openCodeRows(at databasePath: String) -> [[String]]? {
        sqlite(
            databasePath,
            "select id,title,directory,model,agent,time_created,time_updated,time_archived from session where time_archived is null order by " +
                "time_updated desc limit 16;"
        )
    }

    private static func openCodeSessions(processes: [ProcessInfoRow], cache: inout AgentMonitorCache) -> [AgentSessionCard] {
        let rows = openCodeDatabasePaths().flatMap { db in
            let stamp = sourceStamp(for: db)
            if let stamp, let cached = cache.openCode[db], cached.stamp == stamp {
                return cached.rows
            }
            guard let rows = openCodeRows(at: db) else {
                return cache.openCode[db]?.rows ?? []
            }
            if let stamp {
                cache.openCode[db] = AgentMonitorCachedRows(stamp: stamp, rows: rows)
            }
            return rows
        }
        .sorted {
            let lhsDate = date(milliseconds: $0.count > 6 ? $0[6] : "") ?? .distantPast
            let rhsDate = date(milliseconds: $1.count > 6 ? $1[6] : "") ?? .distantPast
            return lhsDate > rhsDate
        }
        .reduce(into: [[String]]()) { uniqueRows, row in
            guard let id = row.first, uniqueRows.contains(where: { $0.first == id }) == false else { return }
            uniqueRows.append(row)
        }
        .prefix(8)
        return rows.compactMap { row in
            guard row.count >= 7 else { return nil }
            let updatedAt = date(milliseconds: row[6])
            guard isRecent(updatedAt, within: recentSessionWindow) else { return nil }
            let title = row[1].isEmpty ? "OpenCode Session" : row[1]
            let directory = row[2]
            let model = openCodeModelLabel(row[3])
            let matchingProcess = processes.first { process in
                process.executableName == "opencode" && process.args.split(separator: " ").contains(Substring(row[0]))
            }
            return AgentSessionCard(
                id: "opencode.\(row[0])",
                provider: .opencode,
                title: title,
                subtitle: model ?? row[4].nilIfEmpty ?? "",
                project: directory.lastPathComponent,
                workingDirectory: directory.nilIfEmpty,
                model: model,
                status: openCodeCatalogStatus(sessionID: row[0], processes: processes),
                startedAt: matchingProcess?.startedAt,
                updatedAt: updatedAt,
                openTarget: .terminal(command: "opencode", cwd: directory.isEmpty ? nil : directory),
                key: AgentSessionKey(provider: .opencode, rawSessionID: row[0]),
                origin: .catalog,
                capabilities: [.observe, .jumpTerminal]
            )
        }
    }

    static func openCodeCatalogStatus(sessionID: String, processes: [ProcessInfoRow]) -> AgentSessionStatus {
        processes.contains { process in
            process.executableName == "opencode" && process.args.split(separator: " ").contains(Substring(sessionID))
        } ? .running : .recent
    }

    private static func claudeSessions(processes: [ProcessInfoRow], cache: inout AgentMonitorCache) -> [AgentSessionCard] {
        let running: [AgentSessionCard] = processes.compactMap { process in
            guard process.args.contains("--session-id"), process.args.contains("--resume") else { return nil }
            guard isRecent(process.startedAt, within: 60 * 60) else { return nil }
            guard let sessionID = value(after: "--session-id", in: process.args) else { return nil }
            let cwd = cwdFromClaudeArgs(process.args)
            let model = value(after: "--model", in: process.args)
            let title = cwd?.lastPathComponent ?? "Claude Session"
            let subtitle = [model, value(after: "--permission-mode", in: process.args)].compactMap { $0 }.joined(separator: " · ")
            return AgentSessionCard(
                id: "claude.\(sessionID)",
                provider: .claude,
                title: title,
                subtitle: subtitle,
                project: cwd?.lastPathComponent,
                workingDirectory: cwd,
                model: model,
                status: .working,
                startedAt: process.startedAt,
                updatedAt: process.startedAt,
                openTarget: .terminal(command: "claude --resume \(sessionID.shellQuoted)", cwd: cwd),
                capabilities: [.observe, .jumpTerminal]
            )
        }
        return running + claudeHistorySessions(cache: &cache)
    }

    private static func claudeHistorySessions(cache: inout AgentMonitorCache) -> [AgentSessionCard] {
        let historyURL = URL(fileURLWithPath: home(".claude/history.jsonl"))
        guard let stamp = sourceStamp(for: historyURL.path) else { return [] }
        if let cached = cache.claudeHistory, cached.stamp == stamp {
            return cached.cards.filter { isRecent($0.updatedAt, within: claudeHistoryWindow) }
        }
        let data = (BestEffort.attempt("read claude history") {
            try Data(contentsOf: historyURL)
        })
        guard let data else { return [] }
        let cards = claudeHistorySessions(from: data)
        cache.claudeHistory = AgentMonitorCachedCards(stamp: stamp, cards: cards)
        return cards
    }

    static func claudeHistorySessions(from text: String, now: Date = Date()) -> [AgentSessionCard] {
        var copy = text
        return copy.withUTF8 { buffer in
            claudeHistorySessions(utf8: buffer, now: now)
        }
    }

    static func claudeHistorySessions(from data: Data, now: Date = Date()) -> [AgentSessionCard] {
        data.withUnsafeBytes { rawBuffer in
            claudeHistorySessions(utf8: rawBuffer.bindMemory(to: UInt8.self), now: now)
        }
    }

    private static func claudeHistorySessions(utf8 bytes: UnsafeBufferPointer<UInt8>, now: Date) -> [AgentSessionCard] {
        guard let baseAddress = bytes.baseAddress, bytes.isEmpty == false else { return [] }
        let nowSeconds = now.timeIntervalSince1970
        let decoder = JSONDecoder()
        var latestBySession: [String: ClaudeHistoryEntry] = [:]
        var probeProjectCache: [String: Bool] = [:]

        var lineEnd = bytes.count
        while lineEnd > 0 {
            while lineEnd > 0 && isNewlineByte(bytes[lineEnd - 1]) {
                lineEnd -= 1
            }
            guard lineEnd > 0 else { break }
            var lineStart = lineEnd
            while lineStart > 0 && isNewlineByte(bytes[lineStart - 1]) == false {
                lineStart -= 1
            }

            switch parseFastClaudeHistoryLine(bytes: bytes, start: lineStart, end: lineEnd) {
            case .invalid:
                break
            case let .parsed(fields):
                guard fields.timestamp.isFinite,
                      nowSeconds - (fields.timestamp / 1_000) <= claudeHistoryWindow,
                      hasNonWhitespace(bytes: bytes, range: fields.sessionId),
                      let sessionId = utf8String(bytes: bytes, range: fields.sessionId) else {
                    break
                }
                if (latestBySession[sessionId]?.timestamp ?? 0) >= fields.timestamp {
                    break
                }
                guard let display = utf8String(bytes: bytes, range: fields.display),
                      let project = utf8String(bytes: bytes, range: fields.project) else {
                    break
                }
                let entry = ClaudeHistoryEntry(display: display, timestamp: fields.timestamp, project: project, sessionId: sessionId)
                if isClaudeProbe(entry, cache: &probeProjectCache) == false {
                    latestBySession[sessionId] = entry
                }
            case .fallback:
                let lineData = Data(
                    bytesNoCopy: UnsafeMutableRawPointer(mutating: baseAddress.advanced(by: lineStart)),
                    count: lineEnd - lineStart,
                    deallocator: .none
                )
                guard let entry = try? decoder.decode(ClaudeHistoryEntry.self, from: lineData),
                      entry.sessionId.nilIfEmpty != nil,
                      entry.timestamp.isFinite,
                      nowSeconds - (entry.timestamp / 1_000) <= claudeHistoryWindow,
                      (latestBySession[entry.sessionId]?.timestamp ?? 0) < entry.timestamp,
                      isClaudeProbe(entry, cache: &probeProjectCache) == false else {
                    break
                }
                latestBySession[entry.sessionId] = entry
            }

            lineEnd = lineStart
        }

        return latestBySession.values
            .sorted { $0.timestamp > $1.timestamp }
            .prefix(16)
            .compactMap { entry in
                let workingDirectory = entry.project.nilIfEmpty
                let project = workingDirectory?.lastPathComponent
                let title = claudeHistoryTitle(entry.display) ?? project ?? "Claude Session"
                let updatedAt = date(milliseconds: entry.timestamp)
                return AgentSessionCard(
                    id: "claude.\(entry.sessionId)",
                    provider: .claude,
                    title: title,
                    subtitle: project ?? "",
                    project: project,
                    workingDirectory: workingDirectory,
                    model: nil,
                    status: .recent,
                    startedAt: nil,
                    updatedAt: updatedAt,
                    openTarget: .terminal(command: "claude --resume \(entry.sessionId.shellQuoted)", cwd: workingDirectory),
                    key: AgentSessionKey(provider: .claude, rawSessionID: entry.sessionId),
                    origin: .catalog,
                    capabilities: [.observe, .jumpTerminal]
                )
            }
    }

    private static func isClaudeProbe(_ entry: ClaudeHistoryEntry, cache: inout [String: Bool]) -> Bool {
        let display = entry.display.trimmingCharacters(in: .whitespacesAndNewlines)
        guard display.hasPrefix("/") else { return false }
        if let cached = cache[entry.project] {
            return cached
        }
        let projectPath = URL(fileURLWithPath: entry.project)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
            .lowercased()
        let isCodexBarProbeProject = projectPath.hasSuffix("/library/application support/codexbar/claudeprobe")
        cache[entry.project] = isCodexBarProbeProject
        return isCodexBarProbeProject
    }

    private static func claudeHistoryTitle(_ display: String) -> String? {
        let title = display
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard title.isEmpty == false, title.hasPrefix("/") == false else { return nil }
        return String(title.prefix(80))
    }

    private static func cursorSessions(processes: [ProcessInfoRow], cache: inout AgentMonitorCache) -> [AgentSessionCard] {
        let cursorRunning = processes.contains { process in
            process.args.hasPrefix("/Applications/Cursor.app/Contents/MacOS/Cursor") || process.executableName == "cursor-agent"
        }
        let cursorDatabase = CursorComposerAdapter.defaultDatabaseURL().path
        let composers: [CursorComposerSnapshot]
        if let stamp = sourceStamp(for: cursorDatabase), let cached = cache.cursorComposers, cached.stamp == stamp {
            composers = cached.snapshots
        } else {
            let discovery = CursorComposerAdapter().discoverResult()
            composers = discovery.snapshots
            if discovery.isAvailable, let stamp = sourceStamp(for: cursorDatabase) {
                cache.cursorComposers = AgentMonitorCachedComposers(stamp: stamp, snapshots: composers)
            }
        }
        let workspaceRoot = home("Library/Application Support/Cursor/User/workspaceStorage")
        let workspaces: [String: String]
        if let stamp = sourceStamp(for: workspaceRoot), let cached = cache.cursorWorkspaces, cached.stamp == stamp {
            workspaces = cached.workspaces
        } else {
            workspaces = cursorWorkspaces(root: workspaceRoot)
            if let stamp = sourceStamp(for: workspaceRoot) {
                cache.cursorWorkspaces = AgentMonitorCachedWorkspaces(stamp: stamp, workspaces: workspaces)
            }
        }

        let cards = composers.prefix(8).compactMap { composer -> AgentSessionCard? in
            guard composer.isDraft == false else { return nil }
            let updatedAt = composer.updatedAt ?? composer.createdAt
            guard composer.hasBlockingPendingActions || isRecent(updatedAt, within: recentSessionWindow) else { return nil }
            let title = composer.title?.nilIfEmpty ?? "Cursor Agent"
            let folder = composer.workspaceID.flatMap { workspaces[$0] }
            let status: AgentSessionStatus
            if composer.hasBlockingPendingActions {
                status = .needsInput
            } else if composer.hasPendingPlan {
                status = .planning
            } else if composer.hasUnreadMessages || composer.filesChangedCount > 0 {
                status = .reviewReady
            } else {
                status = .recent
            }
            let activity = cursorActivitySummary(composer)
            let subtitle = activity ?? ""
            return AgentSessionCard(
                id: "cursor.\(composer.id)",
                provider: .cursor,
                title: title,
                subtitle: subtitle,
                project: folder?.lastPathComponent,
                workingDirectory: folder,
                model: nil,
                status: status,
                startedAt: composer.createdAt,
                updatedAt: updatedAt,
                openTarget: .application(name: "Cursor", path: "/Applications/Cursor.app", argument: folder),
                key: AgentSessionKey(provider: .cursor, rawSessionID: composer.id),
                origin: .catalog,
                capabilities: [.observe, .jumpApplication]
            )
        }
        return cards.isEmpty && cursorRunning ? cursorProcessCards(processes) : cards
    }

    private static func cursorActivitySummary(_ composer: CursorComposerSnapshot) -> String? {
        if composer.filesChangedCount > 0 || composer.totalLinesAdded > 0 || composer.totalLinesRemoved > 0 {
            let files = composer.filesChangedCount == 1 ? "1 file" : "\(composer.filesChangedCount) files"
            return "Edited \(files) · +\(composer.totalLinesAdded) −\(composer.totalLinesRemoved)"
        }
        if composer.hasPendingPlan { return "Plan available" }
        if let subtitle = composer.subtitle?.trimmingCharacters(in: .whitespacesAndNewlines), subtitle.lowercased().hasPrefix("read ") {
            let fileText = String(subtitle.dropFirst(5))
            let count = fileText.split(separator: ",").count
            return count == 1 ? "Inspected 1 file" : "Inspected \(count) files"
        }
        return composer.subtitle?.nilIfEmpty
    }

    static func enrichWithWorkspaceDiffs(
        _ cards: [AgentSessionCard],
        cache: inout AgentMonitorCache,
        now: Date = Date()
    ) -> [AgentSessionCard] {
        cache.pruneExpiredWorkspaceDiffs(now: now, ttl: workspaceDiffTTL)

        var directoriesToFetch: [String] = []
        var queuedDirectories: Set<String> = []
        for card in cards where card.provider != .cursor {
            guard let directory = card.workingDirectory else { continue }
            if cache.workspaceDiffs[directory] == nil, queuedDirectories.insert(directory).inserted {
                directoriesToFetch.append(directory)
            }
        }

        if directoriesToFetch.count == 1 {
            let directory = directoriesToFetch[0]
            let summary = workspaceDiffSummary(directory: directory)
            cache.workspaceDiffs[directory] = AgentMonitorCachedDiff(checkedAt: now, summary: summary)
        } else if directoriesToFetch.count > 1 {
            let directories = directoriesToFetch
            let workerCount = min(directories.count, maxConcurrentWorkspaceDiffs)
            let nextIndex = OSAllocatedUnfairLock<Int>(initialState: 0)
            let fetched = OSAllocatedUnfairLock<[String: String?]>(initialState: [:])
            DispatchQueue.concurrentPerform(iterations: workerCount) { _ in
                while true {
                    let index = nextIndex.withLock { current -> Int in
                        let assigned = current
                        current += 1
                        return assigned
                    }
                    guard index < directories.count else { break }
                    let directory = directories[index]
                    let summary = workspaceDiffSummary(directory: directory)
                    fetched.withLock { $0[directory] = summary }
                }
            }
            for (directory, summary) in fetched.withLock({ $0 }) {
                cache.workspaceDiffs[directory] = AgentMonitorCachedDiff(checkedAt: now, summary: summary)
            }
        }

        return cards.map { card in
            guard card.provider != .cursor,
                  let directory = card.workingDirectory,
                  let summary = cache.workspaceDiffs[directory]?.summary else {
                return card
            }
            var enriched = card
            enriched.subtitle = summary
            return enriched
        }
    }

    static func workspaceDiffSummary(directory: String) -> String? {
        guard FileManager.default.fileExists(atPath: directory) else { return nil }
        let gitTimeout: TimeInterval = 10
        let status = run("/usr/bin/git", ["--no-optional-locks", "-C", directory, "status", "--porcelain=v1", "--untracked-files=all"], timeout: gitTimeout)
        let statusLines = status.split(whereSeparator: \.isNewline)
        let files = statusLines.count
        guard files > 0 else { return nil }
        let untrackedFiles = statusLines.count { $0.hasPrefix("?? ") }

        let additions: Int
        let removals: Int
        if untrackedFiles == files {
            additions = 0
            removals = 0
        } else {
            let readOnlyDiff = ["--no-optional-locks", "-c", "diff.autoRefreshIndex=false", "-C", directory, "diff"]
            if let headResult = ProcessRunner.runSynchronously(
                path: "/usr/bin/git",
                arguments: readOnlyDiff + ["HEAD", "--shortstat"],
                timeout: gitTimeout
            ), headResult.succeeded {
                let parsed = parseShortstat(headResult.stdout)
                additions = parsed.additions
                removals = parsed.removals
            } else {
                let unstaged = parseShortstat(run("/usr/bin/git", readOnlyDiff + ["--shortstat"], timeout: gitTimeout))
                let staged = parseShortstat(run("/usr/bin/git", readOnlyDiff + ["--cached", "--shortstat"], timeout: gitTimeout))
                additions = unstaged.additions + staged.additions
                removals = unstaged.removals + staged.removals
            }
        }
        let fileLabel = files == 1 ? "1 file" : "\(files) files"
        let untrackedLabel = untrackedFiles == 0 ? "" : " · \(untrackedFiles) untracked"
        return "Workspace diff · \(fileLabel) · +\(additions) −\(removals)\(untrackedLabel)"
    }

    private static func parseShortstat(_ value: String) -> (additions: Int, removals: Int) {
        guard value.isEmpty == false else { return (0, 0) }
        var additions = 0
        var removals = 0
        for part in value.split(separator: ",") {
            if part.contains("insertion") {
                additions = leadingInteger(in: part) ?? 0
            } else if part.contains("deletion") {
                removals = leadingInteger(in: part) ?? 0
            }
        }
        return (additions, removals)
    }

    private static func leadingInteger(in value: Substring) -> Int? {
        var result = 0
        var sawDigit = false
        for byte in value.utf8 {
            if byte >= 0x30 && byte <= 0x39 {
                sawDigit = true
                result = result * 10 + Int(byte - 0x30)
            } else if sawDigit {
                break
            }
        }
        return sawDigit ? result : nil
    }

    private static func codexSessions(processes: [ProcessInfoRow], cache: inout AgentMonitorCache) -> [AgentSessionCard] {
        let app = processes.first { $0.args.hasPrefix("/Applications/Codex.app/Contents/MacOS/Codex") }
        let server = processes.first { $0.args.contains("/codex app-server") || $0.args.contains("/Codex.app/Contents/Resources/codex app-server") }
        let computerUse = processes.first { $0.args.contains("Codex Computer Use.app") || $0.args.contains("SkyComputerUse")
            || $0.args.contains("Codex for Chrome") }
        let process = app ?? server ?? computerUse
        let databasePath = CodexDesktopThreadAdapter.latestDatabaseURL()?.path
        let discovery: CodexDesktopDiscoveryResult
        if let databasePath,
           let stamp = sourceStamp(for: databasePath),
           let cached = cache.codexDiscovery,
           cached.stamp == stamp {
            discovery = cached.discovery
        } else {
            discovery = CodexDesktopThreadAdapter().discoverResult()
            if let databasePath, let stamp = sourceStamp(for: databasePath) {
                cache.codexDiscovery = AgentMonitorCachedCodex(stamp: stamp, discovery: discovery)
            }
        }
        let now = Date()
        var activeRolloutPaths: Set<String> = []
        let snapshots = discovery.snapshots.map { thread -> CodexDesktopThreadSnapshot in
            guard thread.isProcessing || now.timeIntervalSince(thread.updatedAt) <= CodexDesktopThreadAdapter.liveActivityWindow else { return thread }
            activeRolloutPaths.insert(thread.rolloutPath)
            let processing: Bool
            let age = now.timeIntervalSince(thread.updatedAt)
            if age >= -5, age <= CodexDesktopThreadAdapter.liveActivityWindow, let stamp = fileStamp(for: thread.rolloutPath) {
                if let cached = cache.codexRolloutActivity[thread.rolloutPath], cached.stamp == stamp {
                    processing = cached.isProcessing
                } else {
                    let computed = CodexDesktopThreadAdapter.isRolloutProcessing(
                        rolloutPath: thread.rolloutPath,
                        updatedAt: thread.updatedAt,
                        now: now
                    )
                    cache.codexRolloutActivity[thread.rolloutPath] = AgentMonitorCachedRollout(stamp: stamp, isProcessing: computed)
                    processing = computed
                }
            } else {
                processing = CodexDesktopThreadAdapter.isRolloutProcessing(rolloutPath: thread.rolloutPath, updatedAt: thread.updatedAt, now: now)
            }
            guard processing != thread.isProcessing else { return thread }
            return CodexDesktopThreadSnapshot(
                id: thread.id,
                title: thread.title,
                preview: thread.preview,
                cwd: thread.cwd,
                rolloutPath: thread.rolloutPath,
                createdAt: thread.createdAt,
                updatedAt: thread.updatedAt,
                modelProvider: thread.modelProvider,
                model: thread.model,
                gitBranch: thread.gitBranch,
                threadSource: thread.threadSource,
                isProcessing: processing,
                titleIsPrompt: thread.titleIsPrompt
            )
        }
        if cache.codexRolloutActivity.isEmpty == false {
            cache.codexRolloutActivity = cache.codexRolloutActivity.filter { activeRolloutPaths.contains($0.key) }
        }
        guard snapshots.isEmpty == false else {
            guard let process else { return [] }
            return [AgentSessionCard(
                id: "codex.app",
                provider: .codex,
                title: "Codex",
                subtitle: "",
                project: nil,
                model: nil,
                status: .running,
                startedAt: process.startedAt,
                updatedAt: process.startedAt,
                openTarget: .application(name: "Codex", path: "/Applications/Codex.app"),
                capabilities: [.observe, .jumpApplication]
            )]
        }

        return snapshots.filter { thread in
            thread.isProcessing || now.timeIntervalSince(thread.updatedAt) <= recentSessionWindow
        }.map { thread in
            let target: AgentOpenTarget = if let url = URL(string: "codex://threads/\(thread.id)") {
                .deepLink(url)
            } else {
                .application(name: "Codex", path: "/Applications/Codex.app")
            }
            let model = [thread.modelProvider, thread.model].compactMap { $0?.nilIfEmpty }.joined(separator: " · ").nilIfEmpty
            let project = thread.cwd.lastPathComponent
            let detail = [model, thread.gitBranch].compactMap { $0?.nilIfEmpty }.joined(separator: " · ")
            return AgentSessionCard(
                id: "codex.\(thread.id)",
                provider: .codex,
                title: thread.title,
                subtitle: detail,
                project: project,
                workingDirectory: thread.cwd,
                model: model,
                status: thread.isProcessing ? .working : .recent,
                startedAt: thread.createdAt,
                updatedAt: thread.updatedAt,
                openTarget: target,
                key: AgentSessionKey(provider: .codex, rawSessionID: thread.id),
                origin: .catalog,
                capabilities: [.observe, .jumpTask],
                needsTitleGeneration: thread.titleIsPrompt
            )
        }
    }

    private static func cursorProcessCards(_ processes: [ProcessInfoRow]) -> [AgentSessionCard] {
        processes.filter { $0.args.hasPrefix("/Applications/Cursor.app/Contents/MacOS/Cursor") || $0.executableName
            == "cursor-agent" }.prefix(1).map { process in
            AgentSessionCard(
                id: "cursor.process",
                provider: .cursor,
                title: "Cursor",
                subtitle: "running",
                project: nil,
                model: nil,
                status: .running,
                startedAt: process.startedAt,
                updatedAt: process.startedAt,
                openTarget: .application(name: "Cursor", path: "/Applications/Cursor.app"),
                capabilities: [.observe, .jumpApplication]
            )
        }
    }

    private static func processAgentSessions(processes: [ProcessInfoRow]) -> [AgentSessionCard] {
        processAgentDescriptors.compactMap { descriptor in
            guard let process = processes.first(where: { descriptor.matches($0) }) else { return nil }
            let capabilities: AgentSessionCapabilities
            switch descriptor.openTarget {
            case .application:
                capabilities = [.observe, .jumpApplication]
            case .terminal:
                capabilities = [.observe, .jumpTerminal]
            case .deepLink:
                capabilities = [.observe, .jumpTask]
            }
            return AgentSessionCard(
                id: "process.\(descriptor.provider.rawValue.replacingOccurrences(of: " ", with: "-").lowercased())",
                provider: descriptor.provider,
                title: descriptor.title,
                subtitle: process.executableName,
                project: nil,
                model: nil,
                status: .running,
                startedAt: process.startedAt,
                updatedAt: process.startedAt,
                openTarget: descriptor.openTarget,
                capabilities: capabilities
            )
        }
    }

    private static func openCodeModelLabel(_ json: String) -> String? {
        guard let data = json.data(using: .utf8),
              let object = (BestEffort.attempt("Claude session JSON") { try JSONSerialization.jsonObject(with: data) }) as? [String: Any]
            else { return json.nilIfEmpty }
        let id = object["id"] as? String
        let variant = object["variant"] as? String
        return [id, variant == "none" ? nil : variant].compactMap { $0?.nilIfEmpty }.joined(separator: " ").nilIfEmpty
    }

    private static func cursorWorkspaces(root: String) -> [String: String] {
        let root = URL(fileURLWithPath: root)
        guard let entries = FileManager.default.contentsOfDirectoryIfPresent(at: root) else { return [:] }
        var result: [String: String] = [:]
        for entry in entries {
            let file = entry.appendingPathComponent("workspace.json")
            let raw = (BestEffort.attempt("read cursor workspace \(entry.lastPathComponent)") {
                try JSONSerialization.jsonObject(with: Data(contentsOf: file))
            })
            guard let json = raw as? [String: Any],
                  let folder = json["folder"] as? String,
                  let url = URL(string: folder) else { continue }
            result[entry.lastPathComponent] = url.path.removingPercentEncoding ?? url.path
        }
        return result
    }

    private static func sqlite(_ db: String, _ sql: String) -> [[String]]? {
        ReadOnlySQLite.query(at: db, sql: sql) { statement in
            let columnCount = sqlite3_column_count(statement)
            guard columnCount > 0 else { return nil }
            var row: [String] = []
            row.reserveCapacity(Int(columnCount))
            for index in 0..<columnCount {
                row.append(ReadOnlySQLite.text(statement, column: index) ?? "")
            }
            return row
        }
    }

    private static func openCodeDatabasePaths() -> [String] {
        [
            home(".local/share/opencode/opencode-local.db"),
            home(".local/share/opencode/opencode.db"),
            home(".local/share/opencode/opencode-ghost-del.db")
        ].filter { FileManager.default.fileExists(atPath: $0) }
    }

    private static func fileStamp(for path: String) -> AgentSourceStamp? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        let seconds = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000
        return AgentSourceStamp(modificationDate: Date(timeIntervalSince1970: seconds), size: UInt64(max(info.st_size, 0)))
    }

    private static func sourceStamp(for path: String) -> AgentSourceStamp? {
        let candidatePaths = [path, "\(path)-wal", "\(path)-shm"]
        let attributes = candidatePaths.compactMap { candidate in
            FileManager.default.attributesIfPresent(atPath: candidate)
        }
        guard attributes.isEmpty == false,
              let modificationDate = attributes.compactMap({ $0[.modificationDate] as? Date }).max() else { return nil }
        let size = attributes.reduce(UInt64(0)) { total, values in
            total + ((values[.size] as? NSNumber)?.uint64Value ?? 0)
        }
        return AgentSourceStamp(modificationDate: modificationDate, size: size)
    }

    private static func run(_ path: String, _ args: [String], timeout: TimeInterval = 2) -> String {
        guard let result = ProcessRunner.runSynchronously(path: path, arguments: args, timeout: timeout), result.succeeded else { return "" }
        return result.stdout
    }

    private static func home(_ path: String) -> String {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(path).path
    }

    private static func date(milliseconds value: Double) -> Date? {
        Date(timeIntervalSince1970: value / 1000)
    }

    private static func date(milliseconds value: String) -> Date? {
        guard let number = Double(value), number > 0 else { return nil }
        return Date(timeIntervalSince1970: number / 1000)
    }

    private static func isRecent(_ date: Date?, within seconds: TimeInterval, now: Date = Date()) -> Bool {
        guard let date else { return false }
        return now.timeIntervalSince(date) <= seconds
    }

    private static func value(after flag: String, in args: String) -> String? {
        let parts = args.split(separator: " ").map(String.init)
        guard let index = parts.firstIndex(of: flag), index + 1 < parts.count else { return nil }
        return parts[index + 1]
    }

    private static func cwdFromClaudeArgs(_ args: String) -> String? {
        guard let resume = value(after: "--resume", in: args) else { return nil }
        let marker = "/.claude/projects/"
        guard let range = resume.range(of: marker) else { return nil }
        let suffix = resume[range.upperBound...].split(separator: "/").first.map(String.init) ?? ""
        guard suffix.isEmpty == false else { return nil }
        return "/" + suffix.replacingOccurrences(of: "-", with: "/").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    // MARK: - Fast UTF-8 JSONL parser for Claude history

    private struct FastClaudeHistoryFields {
        let display: Range<Int>
        let project: Range<Int>
        let sessionId: Range<Int>
        let timestamp: Double
    }

    private enum FastClaudeHistoryLineResult {
        case invalid
        case fallback
        case parsed(FastClaudeHistoryFields)
    }

    private static func parseFastClaudeHistoryLine(
        bytes: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int
    ) -> FastClaudeHistoryLineResult {
        var index = skipWhitespace(bytes: bytes, from: start, end: end)
        guard index < end else { return .invalid }
        guard bytes[index] == 0x7B else { return .invalid } // '{'
        index += 1

        var displayRange: Range<Int>?
        var projectRange: Range<Int>?
        var sessionIdRange: Range<Int>?
        var timestampValue: Double?

        index = skipWhitespace(bytes: bytes, from: index, end: end)
        if index < end && bytes[index] == 0x7D {
            return .invalid
        }

        while index < end {
            guard bytes[index] == 0x22 else { return .fallback } // '"'
            guard let keyRange = scanPlainJSONString(bytes: bytes, quoteIndex: index, end: end) else {
                return .fallback
            }
            index = skipWhitespace(bytes: bytes, from: keyRange.upperBound + 1, end: end)
            guard index < end, bytes[index] == 0x3A else { return .fallback } // ':'
            index = skipWhitespace(bytes: bytes, from: index + 1, end: end)
            guard index < end else { return .fallback }

            if matchesBytes(bytes: bytes, range: keyRange, target: displayKeyBytes) {
                guard displayRange == nil, bytes[index] == 0x22,
                      let valueRange = scanPlainJSONString(bytes: bytes, quoteIndex: index, end: end) else {
                    return .fallback
                }
                displayRange = valueRange
                index = valueRange.upperBound + 1
            } else if matchesBytes(bytes: bytes, range: keyRange, target: projectKeyBytes) {
                guard projectRange == nil, bytes[index] == 0x22,
                      let valueRange = scanPlainJSONString(bytes: bytes, quoteIndex: index, end: end) else {
                    return .fallback
                }
                projectRange = valueRange
                index = valueRange.upperBound + 1
            } else if matchesBytes(bytes: bytes, range: keyRange, target: sessionIdKeyBytes) {
                guard sessionIdRange == nil, bytes[index] == 0x22,
                      let valueRange = scanPlainJSONString(bytes: bytes, quoteIndex: index, end: end) else {
                    return .fallback
                }
                sessionIdRange = valueRange
                index = valueRange.upperBound + 1
            } else if matchesBytes(bytes: bytes, range: keyRange, target: timestampKeyBytes) {
                guard timestampValue == nil,
                      let parsed = parseSimpleJSONNumber(bytes: bytes, from: index, end: end) else {
                    return .fallback
                }
                timestampValue = parsed.value
                index = parsed.nextIndex
            } else {
                guard let next = skipJSONValue(bytes: bytes, from: index, end: end) else {
                    return .fallback
                }
                index = next
            }

            index = skipWhitespace(bytes: bytes, from: index, end: end)
            guard index < end else { return .fallback }
            if bytes[index] == 0x2C { // ','
                index = skipWhitespace(bytes: bytes, from: index + 1, end: end)
                guard index < end, bytes[index] != 0x7D else { return .fallback }
                continue
            }
            if bytes[index] == 0x7D { // '}'
                index = skipWhitespace(bytes: bytes, from: index + 1, end: end)
                guard index == end else { return .fallback }
                guard let displayRange, let projectRange, let sessionIdRange, let timestampValue else {
                    return .invalid
                }
                return .parsed(FastClaudeHistoryFields(
                    display: displayRange,
                    project: projectRange,
                    sessionId: sessionIdRange,
                    timestamp: timestampValue
                ))
            }
            return .fallback
        }
        return .fallback
    }

    private static func scanPlainJSONString(bytes: UnsafeBufferPointer<UInt8>, quoteIndex: Int, end: Int) -> Range<Int>? {
        var index = quoteIndex + 1
        while index < end {
            let byte = bytes[index]
            if byte == 0x22 { // '"'
                return (quoteIndex + 1)..<index
            }
            if byte == 0x5C || byte < 0x20 { // '\\' or control char
                return nil
            }
            index += 1
        }
        return nil
    }

    private static func parseSimpleJSONNumber(bytes: UnsafeBufferPointer<UInt8>, from start: Int, end: Int) -> (value: Double, nextIndex: Int)? {
        var index = start
        var negative = false
        if index < end && bytes[index] == 0x2D { // '-'
            negative = true
            index += 1
        }
        var intPart: UInt64 = 0
        var digits = 0
        while index < end {
            let byte = bytes[index]
            if byte >= 0x30 && byte <= 0x39 {
                if digits >= 18 { return nil }
                intPart = intPart * 10 + UInt64(byte - 0x30)
                digits += 1
                index += 1
            } else {
                break
            }
        }
        guard digits > 0 else { return nil }
        var result = Double(intPart)
        if index < end && bytes[index] == 0x2E { // '.'
            index += 1
            var fracDivisor = 10.0
            var fracDigits = 0
            while index < end {
                let byte = bytes[index]
                if byte >= 0x30 && byte <= 0x39 {
                    result += Double(byte - 0x30) / fracDivisor
                    fracDivisor *= 10.0
                    fracDigits += 1
                    index += 1
                } else {
                    break
                }
            }
            guard fracDigits > 0 else { return nil }
        }
        if index < end && (bytes[index] == 0x65 || bytes[index] == 0x45) { // 'e' / 'E'
            return nil
        }
        return (negative ? -result : result, index)
    }

    private static func skipJSONValue(bytes: UnsafeBufferPointer<UInt8>, from start: Int, end: Int) -> Int? {
        guard start < end else { return nil }
        let first = bytes[start]
        if first == 0x22 { // '"'
            return skipJSONString(bytes: bytes, quoteIndex: start, end: end)
        }
        if first == 0x7B || first == 0x5B { // '{' or '['
            var depth = 0
            var index = start
            while index < end {
                let byte = bytes[index]
                if byte == 0x22 {
                    guard let next = skipJSONString(bytes: bytes, quoteIndex: index, end: end) else { return nil }
                    index = next
                    continue
                }
                if byte == 0x7B || byte == 0x5B {
                    depth += 1
                } else if byte == 0x7D || byte == 0x5D {
                    depth -= 1
                    if depth == 0 { return index + 1 }
                }
                index += 1
            }
            return nil
        }
        var index = start
        while index < end {
            let byte = bytes[index]
            if byte == 0x2C || byte == 0x7D || byte == 0x5D || byte == 0x20 || byte == 0x09 || byte == 0x0D || byte == 0x0A {
                break
            }
            index += 1
        }
        return index > start ? index : nil
    }

    private static func skipJSONString(bytes: UnsafeBufferPointer<UInt8>, quoteIndex: Int, end: Int) -> Int? {
        var index = quoteIndex + 1
        while index < end {
            let byte = bytes[index]
            if byte == 0x5C { // '\\'
                index += 2
                continue
            }
            if byte == 0x22 { // '"'
                return index + 1
            }
            index += 1
        }
        return nil
    }

    private static func matchesBytes(bytes: UnsafeBufferPointer<UInt8>, range: Range<Int>, target: [UInt8]) -> Bool {
        guard range.count == target.count else { return false }
        var offset = 0
        while offset < target.count {
            if bytes[range.lowerBound + offset] != target[offset] { return false }
            offset += 1
        }
        return true
    }

    private static func skipWhitespace(bytes: UnsafeBufferPointer<UInt8>, from start: Int, end: Int) -> Int {
        var index = start
        while index < end {
            let byte = bytes[index]
            if byte == 0x20 || byte == 0x09 || byte == 0x0D {
                index += 1
            } else {
                break
            }
        }
        return index
    }

    private static func isNewlineByte(_ byte: UInt8) -> Bool {
        byte == 0x0A || byte == 0x0D
    }

    private static func hasNonWhitespace(bytes: UnsafeBufferPointer<UInt8>, range: Range<Int>) -> Bool {
        var index = range.lowerBound
        while index < range.upperBound {
            let byte = bytes[index]
            if byte != 0x20 && byte != 0x09 && byte != 0x0A && byte != 0x0D {
                return true
            }
            index += 1
        }
        return false
    }

    private static func utf8String(bytes: UnsafeBufferPointer<UInt8>, range: Range<Int>) -> String? {
        guard let base = bytes.baseAddress else { return nil }
        let slice = UnsafeBufferPointer(start: base.advanced(by: range.lowerBound), count: range.count)
        return String(bytes: slice, encoding: .utf8)
    }
}

private struct ClaudeHistoryEntry: Decodable {
    let display: String
    let timestamp: Double
    let project: String
    let sessionId: String
}

private struct ProcessAgentDescriptor {
    let provider: AgentProviderKind
    let title: String
    let commandNames: Set<String>
    let appPrefixes: [String]
    let openTarget: AgentOpenTarget

    func matches(_ process: ProcessInfoRow) -> Bool {
        commandNames.contains(process.executableName) || appPrefixes.contains { process.args.hasPrefix($0) }
    }
}

private let processAgentDescriptors: [ProcessAgentDescriptor] = [
    ProcessAgentDescriptor(provider: .gemini, title: "Gemini", commandNames: ["gemini"], appPrefixes: [], openTarget: .terminal(command: "gemini")),
    ProcessAgentDescriptor(provider: .aider, title: "Aider", commandNames: ["aider"], appPrefixes: [], openTarget: .terminal(command: "aider")),
    ProcessAgentDescriptor(provider: .goose, title: "Goose", commandNames: ["goose"], appPrefixes: ["/Applications/Goose.app/Contents/MacOS/Goose"],
        openTarget: .application(name: "Goose", path: "/Applications/Goose.app")),
    ProcessAgentDescriptor(provider: .amp, title: "Amp", commandNames: ["amp"], appPrefixes: ["/Applications/Amp.app/Contents/MacOS/Amp"],
        openTarget: .terminal(command: "amp")),
    ProcessAgentDescriptor(provider: .qwen, title: "Qwen", commandNames: ["qwen", "qwen-code"], appPrefixes: [], openTarget: .terminal(command: "qwen")),
    ProcessAgentDescriptor(
        provider: .t3code, title: "T3 Code", commandNames: ["t3", "t3code"],
        appPrefixes: ["/Applications/T3 Code.app/Contents/MacOS/T3 Code"],
        openTarget: .application(name: "T3 Code", path: "/Applications/T3 Code.app")
    ),
    ProcessAgentDescriptor(provider: .synara, title: "Synara", commandNames: ["synara"],
        appPrefixes: ["/Applications/Synara.app/Contents/MacOS/Synara"], openTarget: .application(name: "Synara", path: "/Applications/Synara.app")),
    ProcessAgentDescriptor(provider: .devin, title: "Devin", commandNames: ["devin"], appPrefixes: ["/Applications/Devin.app/Contents/MacOS/Devin"],
        openTarget: .terminal(command: "devin")),
    ProcessAgentDescriptor(provider: .factory, title: "Factory Droid", commandNames: ["droid"],
        appPrefixes: ["/Applications/Factory.app/Contents/MacOS/Factory"], openTarget: .terminal(command: "droid")),
]

protocol AgentMonitorCollecting: Sendable {
    func collect() -> [AgentSessionCard]
}

final class AgentMonitorCollector: Sendable, AgentMonitorCollecting {
    private let processProvider: any ProcessSnapshotProviding
    private let cache = OSAllocatedUnfairLock<AgentMonitorCache>(initialState: AgentMonitorCache())

    init(processProvider: any ProcessSnapshotProviding = NativeProcessSnapshotProvider()) {
        self.processProvider = processProvider
    }

    func collect() -> [AgentSessionCard] {
        var snapshot = cache.withLock { $0 }
        let cards = AgentMonitorService.collect(using: &snapshot, processProvider: processProvider)
        let updated = snapshot
        cache.withLock { current in
            current.merge(from: updated)
        }
        return cards
    }
}

struct AgentMonitorCache: Sendable {
    var openCode: [String: AgentMonitorCachedRows] = [:]
    var claudeHistory: AgentMonitorCachedCards?
    var cursorComposers: AgentMonitorCachedComposers?
    var cursorWorkspaces: AgentMonitorCachedWorkspaces?
    var codexDiscovery: AgentMonitorCachedCodex?
    var codexRolloutActivity: [String: AgentMonitorCachedRollout] = [:]
    var workspaceDiffs: [String: AgentMonitorCachedDiff] = [:]

    mutating func pruneExpiredWorkspaceDiffs(now: Date = Date(), ttl: TimeInterval = 90) {
        guard workspaceDiffs.isEmpty == false else { return }
        workspaceDiffs = workspaceDiffs.filter { now.timeIntervalSince($0.value.checkedAt) < ttl }
    }

    mutating func merge(from updated: AgentMonitorCache, now: Date = Date(), diffTTL: TimeInterval = 90) {
        for (path, entry) in updated.openCode {
            if let existing = openCode[path], existing.stamp.modificationDate > entry.stamp.modificationDate {
                continue
            }
            openCode[path] = entry
        }
        if let updatedHistory = updated.claudeHistory,
           claudeHistory == nil || updatedHistory.stamp.modificationDate >= claudeHistory!.stamp.modificationDate {
            claudeHistory = updatedHistory
        }
        if let updatedComposers = updated.cursorComposers,
           cursorComposers == nil || updatedComposers.stamp.modificationDate >= cursorComposers!.stamp.modificationDate {
            cursorComposers = updatedComposers
        }
        if let updatedWorkspaces = updated.cursorWorkspaces,
           cursorWorkspaces == nil || updatedWorkspaces.stamp.modificationDate >= cursorWorkspaces!.stamp.modificationDate {
            cursorWorkspaces = updatedWorkspaces
        }
        if let updatedCodex = updated.codexDiscovery,
           codexDiscovery == nil || updatedCodex.stamp.modificationDate >= codexDiscovery!.stamp.modificationDate {
            codexDiscovery = updatedCodex
        }
        codexRolloutActivity = updated.codexRolloutActivity
        for (directory, entry) in updated.workspaceDiffs {
            if let existing = workspaceDiffs[directory], existing.checkedAt > entry.checkedAt {
                continue
            }
            workspaceDiffs[directory] = entry
        }
        pruneExpiredWorkspaceDiffs(now: now, ttl: diffTTL)
    }
}

struct AgentSourceStamp: Equatable, Sendable {
    let modificationDate: Date
    let size: UInt64
}

struct AgentMonitorCachedRows: Sendable {
    let stamp: AgentSourceStamp
    let rows: [[String]]
}

struct AgentMonitorCachedCards: Sendable {
    let stamp: AgentSourceStamp
    let cards: [AgentSessionCard]
}

struct AgentMonitorCachedComposers: Sendable {
    let stamp: AgentSourceStamp
    let snapshots: [CursorComposerSnapshot]
}

struct AgentMonitorCachedWorkspaces: Sendable {
    let stamp: AgentSourceStamp
    let workspaces: [String: String]
}

struct AgentMonitorCachedCodex: Sendable {
    let stamp: AgentSourceStamp
    let discovery: CodexDesktopDiscoveryResult
}

struct AgentMonitorCachedRollout: Sendable {
    let stamp: AgentSourceStamp
    let isProcessing: Bool
}

struct AgentMonitorCachedDiff: Sendable {
    let checkedAt: Date
    let summary: String?
}

private extension Array where Element == AgentSessionCard {
    func deduped() -> [AgentSessionCard] {
        var seen = Set<String>()
        return filter { seen.insert($0.id).inserted }
    }
}

private extension String {
    var nilIfEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var lastPathComponent: String? {
        guard isEmpty == false else { return nil }
        return ProcessInfoRow.lastPathComponent(of: self).nilIfEmpty
    }
}
