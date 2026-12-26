import AppKit
import Foundation
import FoundryDomain
import FoundryServices

struct DownloadMediaAction: ResultAction, Equatable {
    let url: String

    let isBatchItem: Bool

    init(url: String, isBatchItem: Bool = false) {
        self.url = url
        self.isBatchItem = isBatchItem
    }

    var icon: String? { "arrow.down.circle" }

    func perform(_ ctx: ActionContext) async -> CommandOutcome {
        if !isBatchItem {
            ctx.panel.presentMediaDownloads()
            ctx.mediaDownloadManager.setCapabilities(ctx.mediaDownloadService.mediaCapabilities())
        }
        ctx.diagnostics.log("Starting media download")
        let downloadID = ctx.invocation.cancellationID
        ctx.mediaDownloadManager.start(id: downloadID, sourceURL: url)
        let result: String
        do {
            result = try await ctx.mediaDownloadService.download(
                urlString: url,
                status: { status in ctx.emit(.status(status)) },
                progress: { progress in
                    ctx.mediaDownloadManager.update(id: downloadID, progress: progress)
                    ctx.emit(.downloadProgress(progress))
                }
            )
        } catch {
            if isExecutionCancellation(error) {
                ctx.mediaDownloadManager.cancel(id: downloadID)
                return .cancelled
            }
            let message = error.localizedDescription
            ctx.mediaDownloadManager.fail(id: downloadID, message: message)
            ctx.diagnostics.log(message)
            return ctx.finish(.failure(message: message, retryable: true), feedback: isBatchItem ? nil : .failure(message))
        }
        guard Task.isCancelled == false else {
            ctx.mediaDownloadManager.cancel(id: downloadID)
            return .cancelled
        }
        ctx.emit(.status(result))
        ctx.diagnostics.log(result)
        ctx.mediaDownloadManager.complete(id: downloadID, message: result)
        return .stayOpen(message: result)
    }
}

struct DownloadMediaBatchAction: ResultAction, Equatable {
    let urls: [String]

    var icon: String? { "arrow.down.circle" }

    func perform(_ ctx: ActionContext) async -> CommandOutcome {
        ctx.panel.presentMediaDownloads()
        ctx.mediaDownloadManager.setCapabilities(ctx.mediaDownloadService.mediaCapabilities())
        let execute = ctx.executeChild
        var completed = 0
        var failures: [(Int, String)] = []
        await withTaskGroup(of: (Int, CommandOutcome).self) { group in
            var next = 0
            var running = 0
            while !Task.isCancelled {
                while running < 3, next < urls.count {
                    let index = next
                    let action = CommandAction(id: "media.download.batch.\(index)", title: "Download",
                        behavior: DownloadMediaAction(url: urls[index], isBatchItem: true))
                    group.addTask { (index, await execute(action)) }
                    next += 1
                    running += 1
                }
                guard let (index, outcome) = await group.next() else { break }
                running -= 1
                switch outcome {
                case .stayOpen: completed += 1
                case let .failure(message, _), let .denied(message):
                    let name = URL(string: urls[index])?.lastPathComponent ?? urls[index]
                    failures.append((index, "\(name): \(message)"))
                default: break
                }
            }
        }
        guard !Task.isCancelled else { return .cancelled }
        let details = failures.sorted { $0.0 < $1.0 }.map(\.1).joined(separator: "; ")
        let message = failures.isEmpty
            ? "Downloaded \(completed) of \(urls.count) media links"
            : "Downloaded \(completed) of \(urls.count); failed: \(details)"
        ctx.emit(.status(message))
        return .open(route: .mediaDownloads)
    }
}

struct ChooseMediaDownloadFolderAction: ResultAction, Equatable {
    var icon: String? { "folder.badge.gearshape" }

    func perform(_ ctx: ActionContext) async -> CommandOutcome {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = MediaDownloadDestination.folder
        guard panel.runModal() == .OK, let url = panel.url else { return .cancelled }
        MediaDownloadDestination.setFolder(url)
        ctx.emit(.status("Downloads will save to \(url.lastPathComponent)"))
        ctx.diagnostics.log("Media download folder changed: \(url.path)")
        return ctx.finish(
            .refreshResults(message: String(localized: "Download folder changed")),
             feedback: .success(String(localized: "Download folder changed")))
    }
}
