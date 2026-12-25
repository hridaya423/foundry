import Foundation
import FoundryDomain
import FoundryServices
import os

final class UsageRankingStore: Sendable {
    private struct StoredUsage: Codable {
        var records: [String: UsageRecord] = [:]
        var queryRecords: [String: [String: UsageRecord]] = [:]

        private enum CodingKeys: String, CodingKey {
            case records
            case queryRecords
        }

        init(records: [String: UsageRecord] = [:], queryRecords: [String: [String: UsageRecord]] = [:]) {
            self.records = records
            self.queryRecords = queryRecords
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            records = try container.decodeIfPresent([String: UsageRecord].self, forKey: .records) ?? [:]
            queryRecords = try container.decodeIfPresent([String: [String: UsageRecord]].self, forKey: .queryRecords) ?? [:]
        }
    }

    private struct UsageRecord: Codable {
        var openCount: Int
        var lastOpenedAt: Date
    }

    private let diagnostics: DiagnosticsService
    private let storageURL: URL
    private struct State {
        var usage: StoredUsage
        var revision = 0
        var pendingPersist: DispatchWorkItem?
        var pendingSnapshot: (usage: StoredUsage, revision: Int)?
    }

    private let state: OSAllocatedUnfairLock<State>
    private let persistedRevision = OSAllocatedUnfairLock(initialState: 0)
    private let persistDebounce: TimeInterval
    private let persistQueue = DispatchQueue(label: "foundry.usage.persist", qos: .utility)

    init(diagnostics: DiagnosticsService, url: URL, persistDebounce: TimeInterval = 0.2) {
        self.diagnostics = diagnostics
        self.storageURL = url
        self.persistDebounce = persistDebounce
        let usage = Self.load(from: url) ?? StoredUsage()
        self.state = OSAllocatedUnfairLock(uncheckedState: State(usage: usage))
        diagnostics.log("Loaded usage ranking for \(usage.records.count) results")
    }

    deinit {
        let pending = state.withLockUnchecked { state -> (StoredUsage, Int)? in
            state.pendingPersist?.cancel()
            state.pendingPersist = nil
            let snapshot = state.pendingSnapshot
            state.pendingSnapshot = nil
            return snapshot
        }
        if let pending {
            save(pending.0, revision: pending.1)
        }
    }

    static var usageURL: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent(".local/share/foundry/usage.json")
    }

    func recordExecution(resultID: String, query: String? = nil) {
        let now = Date()
        let keys = queryKeys(for: query)
        state.withLockUnchecked { state in
            var record = state.usage.records[resultID] ?? UsageRecord(openCount: 0, lastOpenedAt: now)
            record.openCount += 1
            record.lastOpenedAt = now
            state.usage.records[resultID] = record
            for entry in keys {
                var queryRecords = state.usage.queryRecords[entry.key] ?? [:]
                var queryRecord = queryRecords[resultID] ?? UsageRecord(openCount: 0, lastOpenedAt: now)
                queryRecord.openCount += 1
                queryRecord.lastOpenedAt = now
                queryRecords[resultID] = queryRecord
                if queryRecords.count > 16 {
                    if let oldestKey = queryRecords.min(by: { $0.value.lastOpenedAt < $1.value.lastOpenedAt })?.key {
                        queryRecords.removeValue(forKey: oldestKey)
                    }
                }
                state.usage.queryRecords[entry.key] = queryRecords
            }
            if keys.isEmpty == false {
                trimQueryRecords(&state)
            }
            state.revision += 1
            schedulePersist(in: &state)
        }
    }

    func usageBoost(for resultID: String, query: String? = nil) -> Double {
        let keys = queryKeys(for: query)
        let now = Date()
        let (globalRecord, queryBoost) = state.withLockUnchecked { state -> (UsageRecord?, Double) in
            var bestQueryBoost: Double = 0
            for (key, weight) in keys {
                guard let record = state.usage.queryRecords[key]?[resultID] else { continue }
                let value = boost(
                    for: record,
                    now: now,
                    frequencyScale: 0.7,
                    frequencyCap: 2.0,
                    recencyCap: 1.2,
                    recencyDecay: 0.05
                ) * weight
                if value > bestQueryBoost { bestQueryBoost = value }
            }
            return (state.usage.records[resultID], bestQueryBoost)
        }

        let globalBoost = boost(
            for: globalRecord,
            now: now,
            frequencyScale: 0.16,
            frequencyCap: 0.5,
            recencyCap: 0.35,
            recencyDecay: 0.05
        )
        return globalBoost + queryBoost
    }

    func usageBoosts(for resultIDs: [String], query: String?) -> [String: Double] {
        let keys = queryKeys(for: query)
        let now = Date()
        return state.withLockUnchecked { state in
            var queryBoostByID: [String: Double] = [:]
            if keys.isEmpty == false {
                queryBoostByID.reserveCapacity(min(keys.count * 16, 176))
                for (key, weight) in keys {
                    guard let bucket = state.usage.queryRecords[key] else { continue }
                    for (resultID, record) in bucket {
                        let candidate = boost(
                            for: record,
                            now: now,
                            frequencyScale: 0.7,
                            frequencyCap: 2.0,
                            recencyCap: 1.2,
                            recencyDecay: 0.05
                        ) * weight
                        if let existing = queryBoostByID[resultID] {
                            if candidate > existing { queryBoostByID[resultID] = candidate }
                        } else {
                            queryBoostByID[resultID] = candidate
                        }
                    }
                }
            }
            var boosts: [String: Double] = [:]
            let records = state.usage.records
            if records.isEmpty && queryBoostByID.isEmpty {
                return boosts
            }
            boosts.reserveCapacity(min(resultIDs.count, records.count + queryBoostByID.count))
            for resultID in resultIDs {
                let globalBoost = boost(
                    for: records[resultID],
                    now: now,
                    frequencyScale: 0.16,
                    frequencyCap: 0.5,
                    recencyCap: 0.35,
                    recencyDecay: 0.05
                )
                let queryBoost = queryBoostByID[resultID] ?? 0
                let total = globalBoost + queryBoost
                if total > 0 {
                    boosts[resultID] = total
                }
            }
            return boosts
        }
    }

    func hasUsage(for resultID: String) -> Bool {
        state.withLockUnchecked { $0.usage.records[resultID] != nil }
    }

    /// Writes any pending debounced snapshot synchronously to disk.
    func flush() {
        state.withLockUnchecked { state in
            state.pendingPersist?.cancel()
            state.pendingPersist = nil
        }
        persistQueue.sync { persistPending() }
    }

    /// Re-reads the on-disk snapshot — called after a backup restore
    /// replaces the file underneath the running process.
    func reload() {
        state.withLockUnchecked { state in
            state.pendingPersist?.cancel()
            state.pendingPersist = nil
            state.pendingSnapshot = nil
        }
        let loaded = Self.load(from: storageURL) ?? StoredUsage()
        state.withLockUnchecked { state in
            state.usage = loaded
            state.revision += 1
        }
    }

    func resetRanking(for resultID: String) {
        state.withLockUnchecked { state in
            state.usage.records.removeValue(forKey: resultID)
            for key in state.usage.queryRecords.keys {
                state.usage.queryRecords[key]?.removeValue(forKey: resultID)
                if state.usage.queryRecords[key]?.isEmpty == true {
                    state.usage.queryRecords.removeValue(forKey: key)
                }
            }
            state.revision += 1
            schedulePersist(in: &state)
        }
    }

    private func boost(for record: UsageRecord?, now: Date, frequencyScale: Double, frequencyCap: Double, recencyCap: Double, recencyDecay: Double) -> Double {
        guard let record else { return 0 }

        let frequencyBoost = min(log(Double(record.openCount) + 1) * frequencyScale, frequencyCap)
        let hoursSinceOpen = max(now.timeIntervalSince(record.lastOpenedAt) / 3600, 0)
        let recencyBoost = max(recencyCap - hoursSinceOpen * recencyDecay, 0)
        return frequencyBoost + recencyBoost
    }

    private func trimQueryRecords(_ state: inout State) {
        guard state.usage.queryRecords.count > 256 else { return }
        let ranked = state.usage.queryRecords.map { (key: $0.key, latest: latestDate(for: $0.value)) }
        let retainedKeys = Set(
            ranked
                .sorted { $0.latest > $1.latest }
                .prefix(256)
                .map(\.key)
        )
        state.usage.queryRecords = state.usage.queryRecords.filter { retainedKeys.contains($0.key) }
    }

    private func latestDate(for records: [String: UsageRecord]) -> Date {
        var latest = Date.distantPast
        for record in records.values where record.lastOpenedAt > latest {
            latest = record.lastOpenedAt
        }
        return latest
    }

    private func schedulePersist(in state: inout State) {
        state.pendingSnapshot = (state.usage, state.revision)
        state.pendingPersist?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.persistPending() }
        state.pendingPersist = work
        persistQueue.asyncAfter(deadline: .now() + persistDebounce, execute: work)
    }

    private func persistPending() {
        let pending = state.withLockUnchecked { state -> (StoredUsage, Int)? in
            let snapshot = state.pendingSnapshot
            state.pendingSnapshot = nil
            if state.pendingPersist?.isCancelled == false { state.pendingPersist = nil }
            return snapshot
        }
        guard let pending else { return }
        save(pending.0, revision: pending.1)
    }

    private func save(_ snapshot: StoredUsage, revision: Int) {
        persistedRevision.withLock { persistedRevision in
            guard revision > persistedRevision else { return }
            do {
                let url = storageURL
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let data = try JSONEncoder().encode(snapshot)
                try data.write(to: url, options: .atomic)
                persistedRevision = revision
            } catch {
                diagnostics.log("Failed to save usage ranking: \(error.localizedDescription)")
            }
        }
    }

    private static func load(from url: URL) -> StoredUsage? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return BestEffort.attempt("load usage ranking") {
            try JSONDecoder().decode(StoredUsage.self, from: Data(contentsOf: url))
        }
    }

    private func queryKeys(for query: String?) -> [(key: String, weight: Double)] {
        guard let query else { return [] }
        let normalized = SearchScoring.normalize(query)
        guard normalized.isEmpty == false else { return [] }

        var values: [(key: String, weight: Double)] = []
        let maximumPrefixLength = min(normalized.count, 12)
        values.reserveCapacity(max(1, maximumPrefixLength - 1))
        values.append((hash(normalized), 1))
        if maximumPrefixLength >= 2 {
            for length in stride(from: maximumPrefixLength - 1, through: 2, by: -1) {
                let prefix = normalized.prefix(length)
                let weight = max(0.25, Double(length) / Double(maximumPrefixLength) * 0.65)
                values.append((hash(prefix), weight))
            }
        }
        return values
    }

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    private func hash<S: StringProtocol>(_ normalized: S) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in normalized.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(unsafeUninitializedCapacity: 16) { buffer in
            var value = hash
            for index in stride(from: 15, through: 0, by: -1) {
                buffer[index] = Self.hexDigits[Int(value & 0xF)]
                value >>= 4
            }
            return 16
        }
    }
}
