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
        !Self.links(in: query, firstOnly: true).urls.isEmpty
    }

    func search(_ request: CommandSearchRequest) async -> [CommandResult] {
        results(for: Self.links(in: request.query))
    }

    func results(for links: Links) -> [CommandResult] {
        let urls = links.urls
        let duplicates = links.duplicates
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
    private static let linkSeparator = try! NSRegularExpression(pattern: #"(?i),(?=https?://)"#)

    struct Links {
        fileprivate let original: String
        var urls: [URL] = []
        var duplicates = 0
        fileprivate var ranges: [NSRange] = []

        var remainingInput: String {
            let original = self.original as NSString
            var start = 0
            var result = ""
            for range in ranges {
                let gap = original.substring(with: NSRange(location: start, length: range.location - start))
                if start == 0 || !gap.contains(",") || gap.trimmingCharacters(in: .whitespacesAndNewlines) != "," {
                    result += gap
                }
                start = NSMaxRange(range)
            }
            result += original.substring(from: start)
            return result.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    static func mediaURLs(in value: String) -> [URL] {
        links(in: value).urls
    }

    static func needsSeparator(after existing: String, before paste: String) -> Bool {
        guard existing.last?.isWhitespace == false, paste.first?.isWhitespace == false,
              links(in: paste, firstOnly: true).ranges.first?.location == 0,
              let last = links(in: existing).ranges.last else { return false }
        return NSMaxRange(last) == existing.utf16.count
    }

    static func links(in value: String, firstOnly: Bool = false) -> Links {
        guard value.utf8.contains(UInt8(ascii: ".")), value.utf8.contains(UInt8(ascii: "/")) else { return Links(original: value) }
        let range = NSRange(value.startIndex..., in: value)
        // NSDataDetector treats adjacent URLs separated by a comma as one link. Keep UTF-16 offsets intact.
        let input = value.utf8.contains(UInt8(ascii: ",")) ? linkSeparator.stringByReplacingMatches(in: value, range: range, withTemplate: " ") : value
        var seen = Set<String>()
        var links = Links(original: value)
        linkDetector.enumerateMatches(in: input, range: range) { match, _, stop in
            guard let match, let url = match.url, let host = url.host?.lowercased(), let scheme = url.scheme?.lowercased(),
                  scheme == "https" || scheme == "http",
                  isDirectMediaFile(url) || isMediaPage(url, host: host) else { return }
            links.ranges.append(match.range)
            if seen.insert(url.absoluteString).inserted {
                links.urls.append(url)
                if firstOnly { stop.pointee = true }
            } else {
                links.duplicates += 1
            }
        }
        return links
    }

    private static func isMediaPage(_ url: URL, host: String) -> Bool {
        let path = url.path
        guard !path.isEmpty, path != "/", path != "/home" else { return false }
        return mediaHosts.contains(host) || mediaHosts.contains { host.hasSuffix("." + $0) }
    }

    static func isYouTube(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host?.lowercased() else { return false }
        return host == "youtu.be" || host.hasSuffix(".youtube.com") || host == "youtube.com"
    }

    static func isPlaylist(_ url: URL) -> Bool {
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
        MediaNetworkPolicy.supports(url)
    }

    private static let mediaHosts: Set<String> = [
        "youtube.com", "youtu.be",
        "instagram.com", "tiktok.com", "x.com", "twitter.com",
        "reddit.com", "redd.it", "pinterest.com", "pin.it", "soundcloud.com",
        "vimeo.com", "facebook.com", "fb.watch", "threads.net", "threads.com", "bsky.app"
    ]
}
