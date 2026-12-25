import Foundation
import os

struct AlfredSnippetImporter {
    let preferencesRoot: URL?

    private static let workerCount = 8
    private static let parallelThreshold = 32

    private struct File: Decodable {
        struct Snippet: Decodable {
            let name: String?
            let snippet: String
            let keyword: String?
        }
        let alfredsnippet: Snippet
    }

    func snippets() -> [StoredSnippet] {
        guard let root = preferencesRoot?.appendingPathComponent("snippets"),
              let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return [] }
        let sortedPaths = files.compactMap { $0 as? URL }.filter { $0.pathExtension == "json" }.map(\.path).sorted()
        if sortedPaths.count < Self.parallelThreshold {
            return Self.decodeChunk(sortedPaths[...])
        }

        let workers = min(Self.workerCount, sortedPaths.count)
        let chunkSize = (sortedPaths.count + workers - 1) / workers
        let buckets = OSAllocatedUnfairLock<[[StoredSnippet]]>(initialState: Array(repeating: [], count: workers))

        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            let start = worker * chunkSize
            guard start < sortedPaths.count else { return }
            let end = min(start + chunkSize, sortedPaths.count)
            let decoded = Self.decodeChunk(sortedPaths[start..<end])
            buckets.withLock { $0[worker] = decoded }
        }

        return buckets.withLock { $0.flatMap { $0 } }
    }

    private static func decodeChunk(_ slice: ArraySlice<String>) -> [StoredSnippet] {
        let decoder = JSONDecoder()
        return slice.compactMap { path in
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                  let file = try? decoder.decode(File.self, from: data) else { return nil }
            let content = file.alfredsnippet.snippet
            guard content.isEmpty == false else { return nil }
            let title = file.alfredsnippet.name.flatMap { $0.isEmpty ? nil : $0 } ?? String(content.prefix(40))
            return StoredSnippet(title: title, content: content, keyword: file.alfredsnippet.keyword ?? "", tags: ["Alfred"])
        }
    }
}
