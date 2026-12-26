import AppKit
import Foundation
import SwiftUI
import FoundryDomain
import FoundryServices

// Media-download orchestration: retry, destination, and the bounded
// parallel batch that queues downloads from a pasted list.
extension CommandPanelState {

    func cancelDownload(_ id: UUID) {
        actionRunner.cancel(id)
    }

    func retryDownload(_ item: MediaDownloadItem) {
        guard item.status != .active else { return }
        startMediaDownloads([item.sourceURL])
    }

    func changeMediaDownloadFolder() {
        let action = CommandAction(
            id: "media.download.choose-folder.\(UUID().uuidString)",
            title: "Change Download Folder",
            behavior: ChooseMediaDownloadFolderAction()
        )
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await execute(action, commandID: "media.download.choose-folder")
        }
    }

    func mediaFooterActions(dismiss: @escaping @MainActor @Sendable () -> Void) -> [FooterActionSpec] {
        let actions = FooterActionSpec(label: "Actions", keys: "⌘K", perform: { [weak self] in self?.toggleActions(dismiss: dismiss) })
        let label: LocalizedStringResource
        if !mediaDownloads.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            label = "Download"
        } else if let item = mediaDownloads.selectedItem {
            switch item.status {
            case .completed: label = "Open"
            case .failed, .cancelled: label = "Retry"
            case .active:
                return [.init(label: "Cancel", keys: "⌘.", perform: { [weak self] in self?.cancelDownload(item.id) }), actions]
            }
        } else {
            return [actions]
        }
        return [.init(label: label, keys: "↵", emphasized: true, perform: { [weak self] in self?.submitMediaLinks() }), actions]
    }

    func submitMediaLinks() {
        let manager = mediaDownloads
        guard manager.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            if let item = manager.selectedItem { openMediaDownload(item) }
            return
        }
        let links = MediaDownloadProvider.links(in: manager.composerText)
        guard !links.urls.isEmpty else {
            manager.composerMessage = String(localized: "Paste a full video or audio URL, starting with https://.")
            return
        }
        startMediaDownloads(links.urls.map(\.absoluteString))
        manager.composerText = links.remainingInput
        manager.composerMessage = MediaDownloadsView.skippedMessage(remaining: manager.composerText)
    }

    func openMediaDownload(_ item: MediaDownloadItem) {
        switch item.status {
        case .completed:
            let files = item.progress.outputURLs.filter { FileManager.default.fileExists(atPath: $0.path) }
            if files.count == 1, let file = files.first {
                NSWorkspace.shared.open(file)
            } else if files.isEmpty == false {
                NSWorkspace.shared.activateFileViewerSelecting(files)
            } else {
                showActionFeedback(.failure(String(localized: "The saved files have been moved or deleted.")))
            }
        case .failed, .cancelled:
            retryDownload(item)
        case .active:
            break
        }
    }

    private func startMediaDownloads(_ urls: [String]) {
        guard let first = urls.first else { return }
        let behavior: any ResultAction = urls.count == 1 ? DownloadMediaAction(url: first) : DownloadMediaBatchAction(urls: urls)
        let action = CommandAction(id: "media.download.perform", title: "Download", behavior: behavior)
        let request = CommandExecutionRequest(commandID: "media.download", action: action)
        Task { [actionRunner] in
            _ = await actionRunner.execute(request) { _ in }
        }
    }
}
