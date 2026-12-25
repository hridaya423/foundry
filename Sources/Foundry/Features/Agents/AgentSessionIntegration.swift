import Foundation

enum AgentTimestampParser {
    private final class LockedISO8601Formatter: @unchecked Sendable {
        private let lock = NSLock()
        private let formatter = ISO8601DateFormatter()

        func date(from string: String) -> Date? {
            lock.withLock { formatter.date(from: string) }
        }
    }

    private static let fallbackFormatter = LockedISO8601Formatter()

    static func parseISO8601(_ string: String) -> Date? {
        if let fast = parseRFC3339ASCII(string) {
            return fast
        }
        return fallbackFormatter.date(from: string)
    }

    private static func parseRFC3339ASCII(_ string: String) -> Date? {
        let parsed: Date? = string.utf8.withContiguousStorageIfAvailable { bytes in
            parseRFC3339Bytes(bytes)
        } ?? {
            let array = Array(string.utf8)
            return array.withUnsafeBufferPointer { parseRFC3339Bytes($0) }
        }()
        return parsed
    }

    private static func parseRFC3339Bytes(_ b: UnsafeBufferPointer<UInt8>) -> Date? {
        let count = b.count
        guard count == 20 || count == 24 || count == 25 else { return nil }
        guard b[4] == 0x2D, b[7] == 0x2D, b[10] == 0x54, b[13] == 0x3A, b[16] == 0x3A else { return nil }

        guard let year = parseDigits4(b[0], b[1], b[2], b[3]),
              let month = parseDigits2(b[5], b[6]),
              let day = parseDigits2(b[8], b[9]),
              let hour = parseDigits2(b[11], b[12]),
              let minute = parseDigits2(b[14], b[15]),
              let second = parseDigits2(b[17], b[18]) else {
            return nil
        }

        guard (1...12).contains(month),
              (1...daysInMonth(year: year, month: month)).contains(day),
              hour <= 23, minute <= 59, second <= 59 else {
            return nil
        }

        let offsetSeconds: Int
        let tzMarker = b[19]
        if count == 20 && (tzMarker == 0x5A || tzMarker == 0x7A) {
            offsetSeconds = 0
        } else if tzMarker == 0x2B || tzMarker == 0x2D {
            let sign = tzMarker == 0x2B ? 1 : -1
            let tzHour: Int
            let tzMinute: Int
            if count == 25, b[22] == 0x3A,
               let h = parseDigits2(b[20], b[21]),
               let m = parseDigits2(b[23], b[24]) {
                tzHour = h
                tzMinute = m
            } else if count == 24,
                      let h = parseDigits2(b[20], b[21]),
                      let m = parseDigits2(b[22], b[23]) {
                tzHour = h
                tzMinute = m
            } else {
                return nil
            }
            guard tzHour <= 23, tzMinute <= 59 else { return nil }
            offsetSeconds = sign * (tzHour * 3_600 + tzMinute * 60)
        } else {
            return nil
        }

        let days = daysFromCivil(year: year, month: month, day: day)
        let seconds = days * 86_400 + hour * 3_600 + minute * 60 + second - offsetSeconds
        return Date(timeIntervalSince1970: TimeInterval(seconds))
    }

    @inline(__always)
    private static func parseDigits2(_ d0: UInt8, _ d1: UInt8) -> Int? {
        guard d0 >= 0x30, d0 <= 0x39, d1 >= 0x30, d1 <= 0x39 else { return nil }
        return Int(d0 - 0x30) * 10 + Int(d1 - 0x30)
    }

    @inline(__always)
    private static func parseDigits4(_ d0: UInt8, _ d1: UInt8, _ d2: UInt8, _ d3: UInt8) -> Int? {
        guard let hi = parseDigits2(d0, d1), let lo = parseDigits2(d2, d3) else { return nil }
        return hi * 100 + lo
    }

    private static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2:
            let leap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            return leap ? 29 : 28
        default:
            return 0
        }
    }

    private static func daysFromCivil(year y0: Int, month m: Int, day d: Int) -> Int {
        let y = m <= 2 ? y0 - 1 : y0
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }
}

struct AgentSessionKey: Codable, Equatable, Hashable, Sendable {
    let provider: AgentProviderKind
    let rawSessionID: String
}

enum AgentSessionOrigin: String, Codable, Hashable, Sendable {
    case managed
    case hook
    case plugin
    case catalog
    case transcript
    case processFallback

    var priority: Int {
        switch self {
        case .managed: 6
        case .hook, .plugin: 5
        case .catalog: 4
        case .transcript: 3
        case .processFallback: 1
        }
    }
}

struct AgentSessionCapabilities: OptionSet, Codable, Equatable, Hashable, Sendable {
    let rawValue: Int

    static let observe = Self(rawValue: 1 << 0)
    static let liveText = Self(rawValue: 1 << 1)
    static let approve = Self(rawValue: 1 << 2)
    static let questions = Self(rawValue: 1 << 3)
    static let reply = Self(rawValue: 1 << 4)
    static let jumpApplication = Self(rawValue: 1 << 6)
    static let jumpTerminal = Self(rawValue: 1 << 7)
    static let jumpTask = Self(rawValue: 1 << 8)

    init(rawValue: Int) {
        self.rawValue = rawValue
    }

    init(from decoder: Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(Int.self))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

enum AgentAttentionReason: String, Codable, Hashable, Sendable {
    case permission
    case question
    case review
    case failure
    case disconnected
}

struct AgentSessionMetadata: Codable, Equatable, Sendable {
    let title: String?
    let workingDirectory: String?
    let project: String?
    let model: String?
    let resumeSessionID: String?

    init(
        title: String? = nil,
        workingDirectory: String? = nil,
        project: String? = nil,
        model: String? = nil,
        resumeSessionID: String? = nil
    ) {
        self.title = title
        self.workingDirectory = workingDirectory
        self.project = project
        self.model = model
        self.resumeSessionID = resumeSessionID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        workingDirectory = try container.decodeIfPresent(String.self, forKey: .workingDirectory)
        project = try container.decodeIfPresent(String.self, forKey: .project)
        model = try container.decodeIfPresent(String.self, forKey: .model)
        resumeSessionID = try container.decodeIfPresent(String.self, forKey: .resumeSessionID)
    }
}

enum AgentEvent: Codable, Equatable, Sendable {
    case sessionStart(metadata: AgentSessionMetadata?)
    case sessionEnd
    case status(AgentSessionStatus)
    case userPrompt(String)
    case assistantMessage(String)
    case toolActivity(name: String, detail: String?, running: Bool)
    case attention(reason: AgentAttentionReason, prompt: String?)
    case completion(success: Bool)
    case metadata(AgentSessionMetadata)
}

struct AgentEventEnvelope: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let requestID: String
    let provider: AgentProviderKind
    let sessionID: String
    let parentSessionID: String?
    let eventID: String?
    let timestamp: Date?
    let deadline: Date?
    let origin: AgentSessionOrigin
    let capabilities: AgentSessionCapabilities
    let metadata: AgentSessionMetadata?
    let event: AgentEvent

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case requestID
        case provider
        case sessionID
        case parentSessionID
        case eventID
        case timestamp
        case deadline
        case origin
        case capabilities
        case metadata
        case event
    }

    init(
        schemaVersion: Int = Self.currentSchemaVersion,
        requestID: String,
        provider: AgentProviderKind,
        sessionID: String,
        parentSessionID: String? = nil,
        eventID: String? = nil,
        timestamp: Date? = Date(),
        deadline: Date? = nil,
        origin: AgentSessionOrigin = .hook,
        capabilities: AgentSessionCapabilities = [.observe],
        metadata: AgentSessionMetadata? = nil,
        event: AgentEvent
    ) {
        self.schemaVersion = schemaVersion
        self.requestID = requestID
        self.provider = provider
        self.sessionID = sessionID
        self.parentSessionID = parentSessionID
        self.eventID = eventID
        self.timestamp = timestamp
        self.deadline = deadline
        self.origin = origin
        self.capabilities = capabilities
        self.metadata = metadata
        self.event = event
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? Self.currentSchemaVersion
        requestID = try container.decode(String.self, forKey: .requestID)
        provider = try container.decode(AgentProviderKind.self, forKey: .provider)
        sessionID = try container.decode(String.self, forKey: .sessionID)
        parentSessionID = try container.decodeIfPresent(String.self, forKey: .parentSessionID)
        eventID = try container.decodeIfPresent(String.self, forKey: .eventID)
        timestamp = try Self.decodeDate(container, forKey: .timestamp)
        deadline = try Self.decodeDate(container, forKey: .deadline)
        origin = try container.decodeIfPresent(AgentSessionOrigin.self, forKey: .origin) ?? .hook
        capabilities = try container.decodeIfPresent(AgentSessionCapabilities.self, forKey: .capabilities) ?? [.observe]
        metadata = try container.decodeIfPresent(AgentSessionMetadata.self, forKey: .metadata)
        event = try container.decode(AgentEvent.self, forKey: .event)
    }

    private static func decodeDate(_ container: KeyedDecodingContainer<CodingKeys>, forKey key: CodingKeys) throws -> Date? {
        guard container.contains(key) else { return nil }
        if let date = try? container.decode(Date.self, forKey: key) { return date }
        if let seconds = try? container.decode(Double.self, forKey: key) { return Date(timeIntervalSince1970: seconds) }
        if let string = try? container.decode(String.self, forKey: key),
           let date = AgentTimestampParser.parseISO8601(string) {
            return date
        }
        throw DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "Expected an ISO 8601 date or Unix timestamp")
    }

    func validated(now: Date = Date()) throws -> AgentEventEnvelope {
        guard schemaVersion == Self.currentSchemaVersion else { throw AgentEventValidationError.unsupportedSchema }
        guard requestID.count > 0, requestID.count <= 128 else { throw AgentEventValidationError.invalidRequestID }
        guard sessionID.count > 0, sessionID.count <= 256 else { throw AgentEventValidationError.invalidSessionID }
        if let parentSessionID, parentSessionID.count > 256 { throw AgentEventValidationError.invalidParentSessionID }
        if let eventID, eventID.count > 256 { throw AgentEventValidationError.invalidEventID }
        if let deadline {
            guard deadline >= now, deadline <= now.addingTimeInterval(300) else { throw AgentEventValidationError.invalidDeadline }
        }
        if let timestamp, timestamp > now.addingTimeInterval(300) { throw AgentEventValidationError.invalidTimestamp }
        switch event {
        case let .userPrompt(text), let .assistantMessage(text):
            guard text.count <= 32_768 else { throw AgentEventValidationError.payloadTooLarge }
        case let .toolActivity(name, detail, _):
            guard name.count <= 256, detail?.count ?? 0 <= 8_192 else { throw AgentEventValidationError.payloadTooLarge }
        case let .attention(_, prompt):
            guard prompt?.count ?? 0 <= 8_192 else { throw AgentEventValidationError.payloadTooLarge }
        default:
            break
        }
        return self
    }
}

enum AgentEventValidationError: LocalizedError, Equatable, Sendable {
    case unsupportedSchema
    case invalidRequestID
    case invalidSessionID
    case invalidParentSessionID
    case invalidEventID
    case invalidDeadline
    case invalidTimestamp
    case payloadTooLarge

    var errorDescription: String? {
        switch self {
        case .unsupportedSchema: "Unsupported agent event schema"
        case .invalidRequestID: "Invalid agent request ID"
        case .invalidSessionID: "Invalid agent session ID"
        case .invalidParentSessionID: "Invalid parent session ID"
        case .invalidEventID: "Invalid agent event ID"
        case .invalidDeadline: "Invalid agent event deadline"
        case .invalidTimestamp: "Invalid agent event timestamp"
        case .payloadTooLarge: "Agent event payload is too large"
        }
    }
}

struct AgentEventAck: Codable, Equatable, Sendable {
    let requestID: String?
    let accepted: Bool
    let error: String?

    static func accepted(requestID: String) -> AgentEventAck {
        AgentEventAck(requestID: requestID, accepted: true, error: nil)
    }

    static func rejected(requestID: String? = nil, error: String) -> AgentEventAck {
        AgentEventAck(requestID: requestID, accepted: false, error: error)
    }
}

struct AgentStoreUpdate: Sendable {
    let cards: [AgentSessionCard]
    let accepted: Bool
    let error: String?
    let revision: UInt64

    init(cards: [AgentSessionCard], accepted: Bool, error: String?, revision: UInt64 = 0) {
        self.cards = cards
        self.accepted = accepted
        self.error = error
        self.revision = revision
    }
}

actor AgentSessionStore {
    private static let replayLimit = 2_048

    private var sessions: [AgentSessionKey: AgentSessionCard] = [:]
    private var observedKeys: Set<AgentSessionKey> = []
    private var recentEventIDs: Set<String> = []
    private var recentEventRing: [String?] = Array(repeating: nil, count: replayLimit)
    private var recentEventHead = 0
    private var cachedSortedCards: [AgentSessionCard] = []
    private var cardsDirty = false
    private var revision: UInt64 = 0

    func reconcileObserved(_ cards: [AgentSessionCard]) -> [AgentSessionCard] {
        let nextObservedKeys = Set(cards.map { key(for: $0) })
        for key in observedKeys.subtracting(nextObservedKeys) {
            if let origin = sessions[key]?.origin, origin == .catalog || origin == .processFallback {
                sessions.removeValue(forKey: key)
            }
        }

        for card in cards {
            let key = key(for: card)
            guard let existing = sessions[key] else {
                var observedCard = card
                observedCard.key = key
                sessions[key] = observedCard
                continue
            }
            guard existing.origin.priority <= card.origin.priority else { continue }
            var observedCard = card
            observedCard.key = key
            if existing.isGeneratedTitle, card.needsTitleGeneration {
                observedCard.title = existing.title
                observedCard.needsTitleGeneration = false
                observedCard.isGeneratedTitle = true
            }
            sessions[key] = observedCard
        }

        observedKeys = nextObservedKeys
        markMutated()
        return currentSortedCards()
    }

    func apply(_ envelope: AgentEventEnvelope) -> AgentStoreUpdate {
        do {
            _ = try envelope.validated()
        } catch {
            return AgentStoreUpdate(cards: currentSortedCards(), accepted: false, error: error.localizedDescription, revision: revision)
        }

        let replayID = "\(envelope.provider.rawValue):\(envelope.sessionID):\(envelope.eventID ?? envelope.requestID)"
        guard recentEventIDs.insert(replayID).inserted else {
            return AgentStoreUpdate(cards: currentSortedCards(), accepted: false, error: "Duplicate agent event", revision: revision)
        }
        if let evicted = recentEventRing[recentEventHead] {
            recentEventIDs.remove(evicted)
        }
        recentEventRing[recentEventHead] = replayID
        recentEventHead += 1
        if recentEventHead == Self.replayLimit { recentEventHead = 0 }

        let key = AgentSessionKey(provider: envelope.provider, rawSessionID: envelope.sessionID)
        if let existing = sessions[key],
           let timestamp = envelope.timestamp,
           let updatedAt = existing.updatedAt,
           timestamp < updatedAt {
            return AgentStoreUpdate(cards: currentSortedCards(), accepted: false, error: "Out-of-order agent event", revision: revision)
        }

        var card = sessions[key] ?? makeCard(for: envelope, key: key)
        let sourceCanReplace = envelope.origin.priority >= card.origin.priority
        if sourceCanReplace {
            card.key = key
            card.origin = envelope.origin
            card.capabilities = envelope.capabilities
            if let parentSessionID = envelope.parentSessionID { card.parentSessionID = parentSessionID }
        }
        if sourceCanReplace {
            card = apply(envelope.event, to: card, metadata: envelope.metadata, eventDate: envelope.timestamp ?? Date())
        } else {
            card = applyMetadata(envelope.metadata, to: card)
        }
        if case .sessionEnd = envelope.event {
            removeSessionTree(key)
            observedKeys.remove(key)
            markMutated()
            return AgentStoreUpdate(cards: currentSortedCards(), accepted: true, error: nil, revision: revision)
        }
        sessions[key] = card
        observedKeys.remove(key)
        markMutated()
        return AgentStoreUpdate(cards: currentSortedCards(), accepted: true, error: nil, revision: revision)
    }

    func snapshot() -> [AgentSessionCard] {
        currentSortedCards()
    }

    func updateTitle(_ title: String, for key: AgentSessionKey) {
        guard var card = sessions[key] else { return }
        card.title = title
        card.needsTitleGeneration = false
        card.isGeneratedTitle = true
        sessions[key] = card
        markMutated()
    }

    private func markMutated() {
        cardsDirty = true
        revision &+= 1
    }

    private func currentSortedCards() -> [AgentSessionCard] {
        if cardsDirty {
            cachedSortedCards = sessions.values.sorted { lhs, rhs in
                if lhs.status.sortPriority != rhs.status.sortPriority { return lhs.status.sortPriority < rhs.status.sortPriority }
                return (lhs.updatedAt ?? lhs.startedAt ?? .distantPast) > (rhs.updatedAt ?? rhs.startedAt ?? .distantPast)
            }
            cardsDirty = false
        }
        return cachedSortedCards
    }

    private func key(for card: AgentSessionCard) -> AgentSessionKey {
        if let key = card.key { return key }
        let prefix = "\(card.provider.rawValue.lowercased())."
        let rawID = card.id.hasPrefix(prefix) ? String(card.id.dropFirst(prefix.count)) : card.id
        return AgentSessionKey(provider: card.provider, rawSessionID: rawID)
    }

    private func makeCard(for envelope: AgentEventEnvelope, key: AgentSessionKey) -> AgentSessionCard {
        let metadata = envelope.metadata
        let openTarget: AgentOpenTarget
        switch (envelope.provider, metadata?.resumeSessionID) {
        case let (.claude, sessionID?):
            openTarget = .terminal(command: "claude --resume \(sessionID.shellQuoted)", cwd: metadata?.workingDirectory)
        case let (.codex, sessionID?):
            openTarget = .terminal(command: "codex resume \(sessionID.shellQuoted)", cwd: metadata?.workingDirectory)
        default:
            openTarget = .application(name: envelope.provider.rawValue)
        }
        return AgentSessionCard(
            id: displayID(for: key),
            provider: envelope.provider,
            title: bounded(metadata?.title ?? "\(envelope.provider.rawValue) Session", limit: 160),
            subtitle: bounded(metadata?.model ?? metadata?.project ?? "", limit: 240),
            project: boundedOptional(metadata?.project, limit: 160),
            workingDirectory: boundedOptional(metadata?.workingDirectory, limit: 4_096),
            model: boundedOptional(metadata?.model, limit: 160),
            status: .running,
            startedAt: envelope.timestamp,
            updatedAt: envelope.timestamp,
            openTarget: openTarget,
            key: key,
            origin: envelope.origin,
            capabilities: envelope.capabilities,
            parentSessionID: envelope.parentSessionID
        )
    }

    private func apply(_ event: AgentEvent, to card: AgentSessionCard, metadata: AgentSessionMetadata?, eventDate: Date) -> AgentSessionCard {
        var next = card
        switch event {
        case let .sessionStart(eventMetadata):
            next = applyMetadata(eventMetadata ?? metadata, to: next)
            next.status = .running
            next.updatedAt = eventDate
        case .sessionEnd:
            next.updatedAt = eventDate
        case let .status(status):
            next.status = status
            next.updatedAt = eventDate
        case .userPrompt:
            next.status = .working
            next.updatedAt = eventDate
        case .assistantMessage:
            next.status = .reviewReady
            next.updatedAt = eventDate
        case .toolActivity:
            next.status = .working
            next.updatedAt = eventDate
        case .attention:
            next.status = .needsInput
            next.updatedAt = eventDate
        case let .completion(success):
            next.status = success ? .completed : .failed
            next.updatedAt = eventDate
        case let .metadata(eventMetadata):
            next = applyMetadata(eventMetadata, to: next)
            next.updatedAt = eventDate
        }
        if case .sessionEnd = event { return next }
        return applyMetadata(metadata, to: next)
    }

    private func applyMetadata(_ metadata: AgentSessionMetadata?, to input: AgentSessionCard) -> AgentSessionCard {
        var card = input
        guard let metadata else { return card }
        card.title = bounded(metadata.title ?? card.title, limit: 160)
        card.subtitle = bounded(metadata.model ?? metadata.project ?? card.subtitle, limit: 240)
        card.project = boundedOptional(metadata.project ?? card.project, limit: 160)
        card.workingDirectory = boundedOptional(metadata.workingDirectory ?? card.workingDirectory, limit: 4_096)
        card.model = boundedOptional(metadata.model ?? card.model, limit: 160)
        return card
    }

    private func removeSessionTree(_ key: AgentSessionKey) {
        var childrenByParent: [String: [AgentSessionKey]] = [:]
        for (candidateKey, candidate) in sessions where candidateKey.provider == key.provider {
            if let parentID = candidate.parentSessionID {
                childrenByParent[parentID, default: []].append(candidateKey)
            }
        }
        var pending = [key]
        var removedKeys: Set<AgentSessionKey> = []
        while let currentKey = pending.popLast() {
            guard removedKeys.insert(currentKey).inserted else { continue }
            sessions.removeValue(forKey: currentKey)
            observedKeys.remove(currentKey)
            if let children = childrenByParent[currentKey.rawSessionID] {
                pending.append(contentsOf: children)
            }
        }
    }

    private func displayID(for key: AgentSessionKey) -> String {
        "\(key.provider.rawValue.lowercased()).\(key.rawSessionID)"
    }

    private func bounded(_ value: String, limit: Int) -> String {
        String(value.prefix(limit))
    }

    private func boundedOptional(_ value: String?, limit: Int) -> String? {
        value.map { bounded($0, limit: limit) }
    }
}
