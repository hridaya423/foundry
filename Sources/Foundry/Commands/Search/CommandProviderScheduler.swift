import Foundation
import FoundryDomain
import FoundryServices
import os

final class CommandProviderScheduler: Sendable {
    private struct AliasKeyCache {
        var aliases: [String: [String]] = [:]
        var key: String = ""
    }

    private let diagnostics: DiagnosticsService
    private let providerGates = OSAllocatedUnfairLock(initialState: [String: ProviderExecutionGate]())
    private let aliasKeyCache = OSAllocatedUnfairLock(initialState: AliasKeyCache())

    init(diagnostics: DiagnosticsService) {
        self.diagnostics = diagnostics
    }

    static func makeAliasKey(for aliases: [String: [String]]) -> String {
        guard aliases.isEmpty == false else { return "" }
        return aliases
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value.joined(separator: ","))" }
            .joined(separator: "|")
    }

    func search(
        query: String,
        providers: [CommandProvider],
        aliases: [String: [String]],
        aliasKey precomputedAliasKey: String? = nil,
        sensitivity: SearchSensitivity,
        snippetInsertAsPrimary: Bool = true,
        timeout: Duration,
        priority: TaskPriority = .userInitiated
    ) async -> ([RankCandidate], [ProviderSearchTiming]) {
        let aliasKey: String
        if let precomputedAliasKey {
            aliasKey = precomputedAliasKey
        } else if aliases.isEmpty {
            aliasKey = ""
        } else {
            aliasKey = aliasKeyCache.withLock { cache in
                if cache.aliases == aliases {
                    return cache.key
                }
                let computed = Self.makeAliasKey(for: aliases)
                cache.aliases = aliases
                cache.key = computed
                return computed
            }
        }

        return await withTaskGroup(of: ProviderSearchResult.self, returning: ([RankCandidate], [ProviderSearchTiming]).self) { group in
            for provider in providers {
                group.addTask(priority: priority) { [diagnostics] in
                    let span = diagnostics.startSpan("search.provider.\(provider.id)")
                    defer { diagnostics.endSpan(span) }
                    let startedAt = Date().timeIntervalSinceReferenceDate
                    let deadline = ContinuousClock().now.advanced(by: provider.searchTimeout ?? timeout)
                    let outcome = await self.results(
                        from: provider,
                        query: query,
                        aliases: aliases,
                        sensitivity: sensitivity,
                        snippetInsertAsPrimary: snippetInsertAsPrimary,
                        aliasKey: aliasKey,
                        deadline: deadline,
                        priority: priority
                    )
                    let elapsedMilliseconds = (Date().timeIntervalSinceReferenceDate - startedAt) * 1_000
                    return ProviderSearchResult(
                        providerID: provider.id,
                        results: outcome.value ?? [],
                        elapsedMilliseconds: elapsedMilliseconds,
                        status: outcome.status
                    )
                }
            }

            var candidates: [RankCandidate] = []
            var timings: [ProviderSearchTiming] = []
            for await providerResult in group {
                guard Task.isCancelled == false else {
                    group.cancelAll()
                    return ([], [])
                }
                candidates.append(contentsOf: providerResult.results.enumerated().map { index, result in
                    RankCandidate(result: result, providerID: providerResult.providerID, sourceOrder: index)
                })
                timings.append(ProviderSearchTiming(
                    providerID: providerResult.providerID,
                    elapsedMilliseconds: providerResult.elapsedMilliseconds,
                    status: providerResult.status
                ))
            }
            return (candidates, timings)
        }
    }

    func defaults(for provider: CommandProvider, deadline: ContinuousClock.Instant) async -> ProviderOperationResult<[CommandResult]> {
        await race(providerID: provider.id, operationKey: "defaults", {
            try await provider.defaultResults()
        }, until: deadline, priority: .userInitiated)
    }

    private func results(
        from provider: CommandProvider,
        query: String,
        aliases: [String: [String]],
        sensitivity: SearchSensitivity,
        snippetInsertAsPrimary: Bool,
        aliasKey: String,
        deadline: ContinuousClock.Instant,
        priority: TaskPriority
    ) async -> ProviderOperationResult<[CommandResult]> {
        let operationKey = "search:\(query)|\(sensitivity.rawValue)|\(snippetInsertAsPrimary)|\(aliasKey)"
        return await race(providerID: provider.id, operationKey: operationKey, {
            try await provider.search(CommandSearchRequest(
                query: query,
                customAliases: aliases,
                sensitivity: sensitivity,
                snippetInsertAsPrimary: snippetInsertAsPrimary
            ))
        }, until: deadline, priority: priority)
    }

    private func race(
        providerID: String,
        operationKey: String,
        _ work: @escaping @Sendable () async throws -> [CommandResult],
        until deadline: ContinuousClock.Instant,
        priority: TaskPriority
    ) async -> ProviderOperationResult<[CommandResult]> {
        let gate = executionGate(for: providerID)
        guard let operationTask = await gate.task(for: operationKey, work: {
            do {
                return .success(try await work())
            } catch is CancellationError {
                return .cancelled
            } catch {
                return .failed(error.localizedDescription)
            }
        }, until: deadline, priority: priority) else {
            return .busy
        }

        let race = FirstResultRace<ProviderOperationResult<[CommandResult]>>()
        let watcher = Task {
            race.finish(await operationTask.value)
        }
        let timeout = Task {
            let remaining = ContinuousClock().now.duration(to: deadline)
            if remaining > .zero {
                try? await Task.sleep(for: remaining)
            }
            race.finish(.timedOut)
        }
        let result = await withTaskCancellationHandler {
            await race.wait()
        } onCancel: {
            race.finish(.cancelled)
        }
        watcher.cancel()
        timeout.cancel()
        return result ?? .cancelled
    }

    private func executionGate(for providerID: String) -> ProviderExecutionGate {
        providerGates.withLock {
            if let gate = $0[providerID] {
                return gate
            }
            let gate = ProviderExecutionGate()
            $0[providerID] = gate
            return gate
        }
    }
}

struct RankCandidate {
    let result: CommandResult
    let providerID: String
    let sourceOrder: Int
}

enum ProviderCallStatus: Sendable, Equatable {
    case success
    case timedOut
    case cancelled
    case busy
    case failed(String)
}

struct ProviderOperationResult<Value: Sendable>: Sendable {
    let value: Value?
    let status: ProviderCallStatus

    static func success(_ value: Value) -> Self {
        Self(value: value, status: .success)
    }

    static var timedOut: Self { Self(value: nil, status: .timedOut) }
    static var cancelled: Self { Self(value: nil, status: .cancelled) }
    static var busy: Self { Self(value: nil, status: .busy) }

    static func failed(_ message: String) -> Self {
        Self(value: nil, status: .failed(message))
    }
}

struct ProviderSearchResult: Sendable {
    let providerID: String
    let results: [CommandResult]
    let elapsedMilliseconds: Double
    let status: ProviderCallStatus
}

struct ProviderSearchTiming: Sendable {
    let providerID: String
    let elapsedMilliseconds: Double
    let status: ProviderCallStatus
}

final class FirstResultRace<Value: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Value?, Never>?
        var finished = false
        var finishedValue: Value?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func wait() async -> Value? {
        await withCheckedContinuation { continuation in
            let resolved = state.withLock { state -> (shouldResume: Bool, value: Value?) in
                if state.finished { return (true, state.finishedValue) }
                state.continuation = continuation
                return (false, nil)
            }
            if resolved.shouldResume {
                continuation.resume(returning: resolved.value)
            }
        }
    }

    func finish(_ value: Value?) {
        let continuation = state.withLock { state -> CheckedContinuation<Value?, Never>? in
            guard state.finished == false else { return nil }
            state.finished = true
            state.finishedValue = value
            let continuation = state.continuation
            state.continuation = nil
            return continuation
        }
        continuation?.resume(returning: value)
    }
}

private actor ProviderExecutionGate {
    private struct ActiveOperation {
        let id: UInt64
        let key: String
        let task: Task<ProviderOperationResult<[CommandResult]>, Never>
    }

    private var current: ActiveOperation?
    private var orphaned: [UInt64: Task<ProviderOperationResult<[CommandResult]>, Never>] = [:]
    private var latestGeneration: UInt64 = 0
    private var nextOperationID: UInt64 = 0

    private static let cancelGracePeriod: Duration = .milliseconds(25)
    private static let maxOrphanedTasks = 2

    func task(
        for key: String,
        work: @escaping @Sendable () async -> ProviderOperationResult<[CommandResult]>,
        until deadline: ContinuousClock.Instant,
        priority: TaskPriority
    ) async -> Task<ProviderOperationResult<[CommandResult]>, Never>? {
        guard Task.isCancelled == false else { return nil }
        if let current, current.key == key {
            return current.task
        }

        latestGeneration &+= 1
        let generation = latestGeneration

        if let existing = current {
            existing.task.cancel()
            let graceDeadline = min(deadline, ContinuousClock().now.advanced(by: Self.cancelGracePeriod))
            _ = await waitForCompletion(of: existing.task, until: graceDeadline)
            guard Task.isCancelled == false, generation == latestGeneration else { return nil }
            if let stillCurrent = current, stillCurrent.id == existing.id {
                while orphaned.count >= Self.maxOrphanedTasks {
                    guard let oldest = oldestRunningTask() else { break }
                    let completed = await waitForCompletion(of: oldest, until: deadline)
                    guard Task.isCancelled == false, generation == latestGeneration else { return nil }
                    if completed == false && orphaned.count >= Self.maxOrphanedTasks {
                        return nil
                    }
                }
                if let stillActive = current, stillActive.id == existing.id {
                    orphaned[stillActive.id] = stillActive.task
                    current = nil
                }
            }
        }

        while orphaned.count >= Self.maxOrphanedTasks {
            guard let oldest = oldestRunningTask() else { break }
            let completed = await waitForCompletion(of: oldest, until: deadline)
            guard Task.isCancelled == false, generation == latestGeneration else { return nil }
            if completed == false && orphaned.count >= Self.maxOrphanedTasks {
                return nil
            }
        }

        guard Task.isCancelled == false, generation == latestGeneration else { return nil }
        if let current, current.key == key {
            return current.task
        }

        nextOperationID &+= 1
        let operationID = nextOperationID
        let task = Task.detached(priority: priority) { [self] in
            let result = await work()
            await self.finish(id: operationID)
            return result
        }
        current = ActiveOperation(id: operationID, key: key, task: task)
        return task
    }

    private func oldestRunningTask() -> Task<ProviderOperationResult<[CommandResult]>, Never>? {
        if let oldestOrphan = orphaned.min(by: { $0.key < $1.key })?.value {
            return oldestOrphan
        }
        return current?.task
    }

    private func waitForCompletion(
        of task: Task<ProviderOperationResult<[CommandResult]>, Never>,
        until deadline: ContinuousClock.Instant
    ) async -> Bool {
        let race = FirstResultRace<Bool>()
        let watcher = Task {
            _ = await task.value
            race.finish(true)
        }
        let timeout = Task {
            let remaining = ContinuousClock().now.duration(to: deadline)
            if remaining > .zero { try? await Task.sleep(for: remaining) }
            race.finish(false)
        }
        let completed = await withTaskCancellationHandler {
            await race.wait() ?? false
        } onCancel: {
            race.finish(false)
        }
        watcher.cancel()
        timeout.cancel()
        return completed
    }

    private func finish(id: UInt64) {
        if current?.id == id {
            current = nil
        }
        orphaned.removeValue(forKey: id)
    }
}
