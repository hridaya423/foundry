import Foundation
import FoundryDomain
import FoundryServices

enum MediaDownloadDestination {
    static var folder: URL {
        if let path = LocalStateStore.shared.get(\.mediaDownloadFolder), path.isEmpty == false {
            return URL(fileURLWithPath: path)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
    }

    static func setFolder(_ url: URL) {
        LocalStateStore.shared.set(\.mediaDownloadFolder, url.path)
    }
}

final class MediaDownloadProvider: CommandProvider {
    let id = "foundry.media-download"

    var searchPolicy: CommandProviderSearchPolicy { CommandProviderSearchPolicy(tier: .deferred) }

    func isActive(for query: String) -> Bool {
        Self.mediaURLs(in: query).isEmpty == false
    }

    func search(_ request: CommandSearchRequest) async -> [CommandResult] {
        let (urls, duplicates) = Self.mediaURLsWithStats(in: request.query)
        guard let url = urls.first else { return [] }
        let isYouTube = Self.isYouTube(url)
        let isDirectFile = Self.isDirectMediaFile(url)
        let isPlaylist = Self.isPlaylist(url)
        let isBatch = urls.count > 1
        let dedupeNote = duplicates > 0 ? " (\(duplicates) duplicate\(duplicates == 1 ? "" : "s") skipped)" : ""
        let title = isBatch ? "Download \(urls.count) Media Links\(dedupeNote)" : (isPlaylist ? "Download Playlist" : "Download Media")
        let detail = isBatch ? "add all links to the download queue" : (isPlaylist ? "all videos in this playlist" : url.lastPathComponent)
        let service = isBatch ? "parallel downloads" : (isYouTube ? "YouTube · yt-dlp (automatic setup)" : (
            isDirectFile ? "Direct link · stays on this Mac" : "supported media · yt-dlp"))
        let primaryBehavior: any ResultAction = isBatch
            ? DownloadMediaBatchAction(urls: urls.map(\.absoluteString))
            : DownloadMediaAction(url: url.absoluteString)
        let thumbnailURL = isYouTube ? Self.youtubeThumbnailURL(for: url) : nil
        return [
            CommandResult(
                id: "media.download.\(url.absoluteString)",
                title: title,
                subtitle: "\(url.absoluteString)\n\(detail) · save via \(service) to \(MediaDownloadDestination.folder.lastPathComponent)",
                icon: CommandIcon(fallback: "DL", systemName: "arrow.down.circle", thumbnailURL: thumbnailURL),
                route: .mediaDownload,
                payload: .command,
                primaryAction: CommandAction(id: "media.download.perform", title: isBatch ? "Download All" : "Download", behavior: primaryBehavior),
                secondaryActions: [
                    CommandAction(id: "media.download.open-manager", title: "View Downloads", behavior: OpenMediaDownloadsAction()),
                    CommandAction(id: "media.download.open-folder", title: "Open Download Folder",
                        behavior: OpenURLAction(MediaDownloadDestination.folder.absoluteString)),
                    CommandAction(id: "media.download.choose-folder", title: "Change Download Folder", behavior: ChooseMediaDownloadFolderAction()),
                    CommandAction(id: "media.download.copy-url", title: "Copy URL", behavior: CopyToClipboardAction(url.absoluteString))
                ]
            )
        ]
    }

    private static let linkDetector = try! NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    static func mediaURLs(in value: String) -> [URL] {
        mediaURLsWithStats(in: value).urls
    }

    static func mediaURLsWithStats(in value: String) -> (urls: [URL], duplicates: Int) {
        guard mayContainMediaURL(value) else { return ([], 0) }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else { return ([], 0) }
        let detector = linkDetector
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        var seen = Set<String>()
        var duplicates = 0
        let urls = detector.matches(in: trimmed, range: range).compactMap(\.url).filter { url in
            guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme), let host = url.host?.lowercased() else { return false }
            guard isDirectMediaFile(url) || mediaHosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) else { return false }
            if seen.insert(url.absoluteString).inserted { return true }
            duplicates += 1
            return false
        }
        return (urls, duplicates)
    }

    private static func mayContainMediaURL(_ value: String) -> Bool {
        var str = value
        return str.withUTF8 { buf -> Bool in
            let count = buf.count
            guard count >= 4 else { return false }
            var i = 1
            while i < count - 2 {
                if buf[i] == 0x2E { // '.'
                    let prev = buf[i - 1]
                    let prevOK = (prev >= 0x61 && prev <= 0x7A) || (prev >= 0x41 && prev <= 0x5A)
                        || (prev >= 0x30 && prev <= 0x39) || prev == 0x2D || prev == 0x5F
                    if prevOK {
                        let b0 = buf[i + 1] | 0x20
                        let b1 = buf[i + 2] | 0x20
                        // Match .be
                        if b0 == 0x62 && b1 == 0x65 { return true }
                        if i + 3 < count {
                            let b2 = buf[i + 3] | 0x20
                            // Match .com, .net, .app, .mp3, .mp4, .m4a, .wav, .aac, .ogg, .mov, .mkv
                            if (b0 == 0x63 && b1 == 0x6F && b2 == 0x6D)
                                || (b0 == 0x6E && b1 == 0x65 && b2 == 0x74)
                                || (b0 == 0x61 && b1 == 0x70 && b2 == 0x70)
                                || (b0 == 0x6D && b1 == 0x70 && (buf[i + 3] == 0x33 || buf[i + 3] == 0x34))
                                || (b0 == 0x6D && buf[i + 2] == 0x34 && b2 == 0x61)
                                || (b0 == 0x77 && b1 == 0x61 && b2 == 0x76)
                                || (b0 == 0x61 && b1 == 0x61 && b2 == 0x63)
                                || (b0 == 0x6F && b1 == 0x67 && b2 == 0x67)
                                || (b0 == 0x6D && b1 == 0x6F && b2 == 0x76)
                                || (b0 == 0x6D && b1 == 0x6B && b2 == 0x76) {
                                return true
                            }
                            if i + 4 < count {
                                let b3 = buf[i + 4] | 0x20
                                // Match .flac, .webm
                                if (b0 == 0x66 && b1 == 0x6C && b2 == 0x61 && b3 == 0x63)
                                    || (b0 == 0x77 && b1 == 0x65 && b2 == 0x62 && b3 == 0x6D) {
                                    return true
                                }
                            }
                        }
                    }
                }
                i += 1
            }
            return false
        }
    }

    static func remainingInput(after value: String) -> String {
        var remaining = value
        for url in mediaURLs(in: value) {
            remaining = remaining.replacingOccurrences(of: url.absoluteString, with: "")
        }
        return remaining.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isYouTube(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "youtu.be" || host.hasSuffix(".youtube.com") || host == "youtube.com"
    }

    private static func isPlaylist(_ url: URL) -> Bool {
        guard isYouTube(url), let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        if url.path == "/playlist" { return true }
        return components.queryItems?.contains { $0.name == "list" && ($0.value?.isEmpty == false) } == true
    }

    private static func youtubeThumbnailURL(for url: URL) -> URL? {
        let pathComponents = url.pathComponents.dropFirst()
        let videoID: String?
        if url.host?.lowercased() == "youtu.be" {
            videoID = pathComponents.first
        } else if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let queryID = components.queryItems?.first(where: { $0.name == "v" })?.value {
            videoID = queryID
        } else if let markerIndex = pathComponents.firstIndex(where: { ["shorts", "embed", "live"].contains($0.lowercased()) }),
                  pathComponents.index(after: markerIndex) < pathComponents.endIndex {
            videoID = pathComponents[pathComponents.index(after: markerIndex)]
        } else {
            videoID = nil
        }

        guard let videoID,
              videoID.isEmpty == false,
              videoID.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { return nil }
        return URL(string: "https://i.ytimg.com/vi/\(videoID)/hqdefault.jpg")
    }

    static func isDirectMediaFile(_ url: URL) -> Bool {
        directMediaExtensions.contains(url.pathExtension.lowercased())
    }

    private static let mediaHosts: Set<String> = [
        "youtube.com", "youtu.be",
        "instagram.com", "tiktok.com", "x.com", "twitter.com",
        "reddit.com", "pinterest.com", "soundcloud.com",
        "vimeo.com", "facebook.com", "threads.net", "bsky.app"
    ]

    private static let directMediaExtensions: Set<String> = ["mp3", "m4a", "wav", "aac", "flac", "ogg", "mp4", "mov", "webm", "mkv"]
}
