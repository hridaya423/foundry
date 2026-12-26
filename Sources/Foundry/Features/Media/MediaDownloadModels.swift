import Foundation
import FoundryServices
import Observation

enum MediaDownloadPhase: String, Sendable, Equatable {
    case preparing
    case resolving
    case downloading
    case completed
    case failed
    case cancelled
}

enum MediaDownloadCapability: Equatable, Sendable {
    case ready(label: String)
    case unavailable(label: String, reason: String)
}

extension MediaDownloadCapability {
    var label: String {
        switch self {
        case let .ready(label), let .unavailable(label, _): label
        }
    }
}

struct MediaDownloadCapabilities: Equatable, Sendable {
    let direct: MediaDownloadCapability
    let cobalt: MediaDownloadCapability
    let youtube: MediaDownloadCapability
}

struct MediaDownloadProgress: Sendable, Equatable {
    var phase: MediaDownloadPhase
    var title: String
    var message: String
    var bytesReceived: Int64
    var totalBytes: Int64?
    var fractionCompletedOverride: Double?
    var speedBytesPerSecond: Double?
    var estimatedTimeRemaining: TimeInterval?
    var currentItem: Int?
    var totalItems: Int?
    var outputURLs: [URL] = []

    var fractionCompleted: Double? {
        if let fractionCompletedOverride {
            return min(max(fractionCompletedOverride, 0), 1)
        }
        guard let totalBytes, totalBytes > 0 else { return nil }
        return min(max(Double(bytesReceived) / Double(totalBytes), 0), 1)
    }

    static func starting(title: String) -> MediaDownloadProgress {
        MediaDownloadProgress(
            phase: .preparing,
            title: title,
            message: "Preparing download",
            bytesReceived: 0,
            totalBytes: nil,
            fractionCompletedOverride: nil,
            speedBytesPerSecond: nil,
            estimatedTimeRemaining: nil,
            currentItem: nil,
            totalItems: nil
        )
    }
}

enum MediaDownloadStatus: String, Sendable, Equatable {
    case active
    case completed
    case failed
    case cancelled
}

struct MediaDownloadItem: Identifiable, Sendable, Equatable {
    let id: UUID
    let sourceURL: String
    let sourceHost: String
    let sourcePageURL: URL?
    let faviconURL: URL?
    var status: MediaDownloadStatus
    var progress: MediaDownloadProgress
    var detailText: String
    var failure: OperationFailure?

    @MainActor
    private static let fileByteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    @MainActor
    static func makeDetailText(status: MediaDownloadStatus, sourceHost: String, progress: MediaDownloadProgress) -> String {
        if status == .completed {
            return "\(sourceHost)  ·  Saved to \(progress.outputURLs.first?.deletingLastPathComponent().lastPathComponent ?? "download folder")"
        }
        if status == .cancelled { return "\(sourceHost)  ·  Download cancelled" }
        if status == .failed { return progress.message }

        var parts: [String] = []
        if progress.totalBytes != nil || progress.bytesReceived > 0 {
            let received = formatBytes(progress.bytesReceived)
            parts.append(progress.totalBytes.map { "\(received) of \(formatBytes($0))" } ?? received)
        }
        if let speed = progress.speedBytesPerSecond, speed > 0, speed < Double(Int64.max) {
            parts.append("\(formatBytes(Int64(speed)))/s")
        }
        if let eta = progress.estimatedTimeRemaining, eta >= 0, eta < Double(Int.max) {
            parts.append("\(formatDuration(eta)) remaining")
        }
        return parts.isEmpty ? progress.message : parts.joined(separator: "  ·  ")
    }

    @MainActor
    private static func formatBytes(_ bytes: Int64) -> String {
        fileByteFormatter.string(fromByteCount: max(bytes, 0))
    }

    private static func formatDuration(_ duration: TimeInterval) -> String {
        let seconds = max(Int(duration.rounded()), 0)
        if seconds >= 3_600 {
            return String(format: "%d:%02d:%02d", seconds / 3_600, (seconds / 60) % 60, seconds % 60)
        }
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

@MainActor
@Observable
final class MediaDownloadEntry {
    var item: MediaDownloadItem
    @ObservationIgnored let sequence: Int

    init(item: MediaDownloadItem, sequence: Int) {
        self.item = item
        self.sequence = sequence
    }
}

@MainActor
@Observable
final class MediaDownloadManager {
    private(set) var activeIDs: [UUID] = []
    private(set) var recentIDs: [UUID] = []
    private(set) var lastCompletedID: UUID?
    private(set) var completionSequence = 0
    private var itemsRevision = 0
    @ObservationIgnored private var order: [UUID] = []
    @ObservationIgnored private var entries: [UUID: MediaDownloadEntry] = [:]
    @ObservationIgnored private var nextSequence = 0
    private(set) var capabilities = MediaDownloadCapabilities(
        direct: .ready(label: "Direct links · ready"),
        cobalt: .unavailable(label: "Cobalt · unavailable", reason: "The hosted API requires authorization; yt-dlp is used instead"),
        youtube: .ready(label: "YouTube · yt-dlp automatic setup")
    )
    var selectedID: UUID?
    var composerText = ""
    var composerMessage: String?

    var hasItems: Bool {
        activeIDs.isEmpty == false || recentIDs.isEmpty == false
    }

    var items: [MediaDownloadItem] {
        _ = itemsRevision
        return order.reversed().compactMap { entries[$0]?.item }
    }

    var listedItems: [MediaDownloadItem] {
        activeIDs.reversed().compactMap { entries[$0]?.item } + recentIDs.reversed().compactMap { entries[$0]?.item }
    }

    var selectedItem: MediaDownloadItem? {
        _ = itemsRevision
        return selectedID.flatMap { entries[$0]?.item }
    }

    func entry(for id: UUID) -> MediaDownloadEntry? {
        entries[id]
    }

    func item(for id: UUID) -> MediaDownloadItem? {
        entries[id]?.item
    }

    private func listedIndex(of id: UUID) -> Int? {
        if let index = activeIDs.lastIndex(of: id) { return activeIDs.count - index - 1 }
        if let index = recentIDs.lastIndex(of: id) { return activeIDs.count + recentIDs.count - index - 1 }
        return nil
    }

    private func listedID(at index: Int) -> UUID? {
        let count = activeIDs.count + recentIDs.count
        guard count > 0 else { return nil }
        let clamped = min(max(index, 0), count - 1)
        if clamped < activeIDs.count { return activeIDs[activeIDs.count - clamped - 1] }
        return recentIDs[count - clamped - 1]
    }

    func moveSelection(offset: Int) {
        if let index = selectedID.flatMap(listedIndex) {
            selectedID = listedID(at: index + min(offset, order.count))
        } else {
            selectedID = listedID(at: offset > 0 ? 0 : order.count - 1)
        }
    }

    func removeSelected() {
        if let selectedID { remove(id: selectedID) }
    }

    var activeCount: Int {
        activeIDs.count
    }

    func setCapabilities(_ capabilities: MediaDownloadCapabilities) {
        self.capabilities = capabilities
    }

    func start(id: UUID, sourceURL: String) {
        let parsedURL = URL(string: sourceURL)
        let title: String
        if let candidate = parsedURL?.lastPathComponent, candidate.isEmpty == false {
            title = candidate
        } else {
            title = "Media download"
        }
        let rawHost = parsedURL?.host
        let sourceHost: String
        let faviconURL: URL?
        if let rawHost, rawHost.isEmpty == false {
            sourceHost = rawHost.hasPrefix("www.") ? String(rawHost.dropFirst(4)) : rawHost
            faviconURL = URL(string: "https://icons.duckduckgo.com/ip3/\(rawHost).ico")
        } else {
            sourceHost = "Media"
            faviconURL = nil
        }
        let starting = MediaDownloadProgress.starting(title: title)
        let item = MediaDownloadItem(
            id: id,
            sourceURL: sourceURL,
            sourceHost: sourceHost,
            sourcePageURL: parsedURL,
            faviconURL: faviconURL,
            status: .active,
            progress: starting,
            detailText: starting.message,
            failure: nil
        )
        if entries[id] != nil {
            order.removeAll { $0 == id }
            activeIDs.removeAll { $0 == id }
            recentIDs.removeAll { $0 == id }
        }
        nextSequence += 1
        entries[id] = MediaDownloadEntry(item: item, sequence: nextSequence)
        order.append(id)
        activeIDs.append(id)
        itemsRevision &+= 1
    }

    func update(id: UUID, progress: MediaDownloadProgress) {
        guard let entry = entries[id], entry.item.status == .active else { return }
        var displayProgress = progress
        if progress.title.hasPrefix("/") {
            displayProgress.title = URL(fileURLWithPath: progress.title).lastPathComponent
        }
        var updated = entry.item
        updated.progress = displayProgress
        updated.detailText = MediaDownloadItem.makeDetailText(status: .active, sourceHost: updated.sourceHost, progress: displayProgress)
        updated.failure = nil
        entry.item = updated
    }

    func complete(id: UUID, message: String) {
        guard let entry = entries[id], entry.item.status == .active else { return }
        var updated = entry.item
        updated.status = .completed
        updated.progress.phase = .completed
        updated.progress.message = message
        updated.detailText = MediaDownloadItem.makeDetailText(status: .completed, sourceHost: updated.sourceHost, progress: updated.progress)
        updated.failure = nil
        entry.item = updated
        moveActiveToRecent(id: id, sequence: entry.sequence)
        lastCompletedID = id
        completionSequence &+= 1
    }

    func fail(id: UUID, message: String) {
        guard let entry = entries[id], entry.item.status == .active else { return }
        var updated = entry.item
        updated.status = .failed
        updated.progress.phase = .failed
        updated.progress.message = message
        updated.detailText = MediaDownloadItem.makeDetailText(status: .failed, sourceHost: updated.sourceHost, progress: updated.progress)
        updated.failure = OperationFailure(message: message)
        entry.item = updated
        moveActiveToRecent(id: id, sequence: entry.sequence)
    }

    func cancel(id: UUID) {
        guard let entry = entries[id], entry.item.status == .active else { return }
        var updated = entry.item
        updated.status = .cancelled
        updated.progress.phase = .cancelled
        updated.progress.message = String(localized: "Download cancelled")
        updated.detailText = MediaDownloadItem.makeDetailText(status: .cancelled, sourceHost: updated.sourceHost, progress: updated.progress)
        updated.failure = OperationFailure(message: "Download cancelled")
        entry.item = updated
        moveActiveToRecent(id: id, sequence: entry.sequence)
    }

    func clearFinished() {
        guard recentIDs.isEmpty == false else { return }
        let removed = Set(recentIDs)
        for id in recentIDs { entries.removeValue(forKey: id) }
        recentIDs.removeAll()
        order.removeAll { removed.contains($0) }
        if let selectedID, removed.contains(selectedID) { self.selectedID = activeIDs.first }
        lastCompletedID = nil
        itemsRevision &+= 1
    }

    func remove(id: UUID) {
        guard let entry = entries[id], entry.item.status != .active else { return }
        let selectedIndex = selectedID == id ? listedIndex(of: id) : nil
        entries.removeValue(forKey: id)
        recentIDs.removeAll { $0 == id }
        order.removeAll { $0 == id }
        if let selectedIndex { selectedID = listedID(at: selectedIndex) }
        if lastCompletedID == id { lastCompletedID = nil }
        itemsRevision &+= 1
    }

    private func moveActiveToRecent(id: UUID, sequence: Int) {
        activeIDs.removeAll { $0 == id }
        if let lastID = recentIDs.last, let lastSeq = entries[lastID]?.sequence, lastSeq > sequence {
            var low = 0
            var high = recentIDs.count
            while low < high {
                let mid = (low + high) / 2
                if (entries[recentIDs[mid]]?.sequence ?? 0) < sequence {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            recentIDs.insert(id, at: low)
        } else {
            recentIDs.append(id)
        }
    }
}
