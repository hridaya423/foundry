import Darwin
import Foundation
import os

struct AlfredSnippetImporter {
    let preferencesRoot: URL?

    private static let fastReadLimit = 65_536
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
        var paths: [String] = []
        for case let url as URL in files {
            let path = url.path
            guard Self.isJSONSnippetPath(path) else { continue }
            paths.append(path)
        }
        guard paths.isEmpty == false else { return [] }
        paths.sort()
        let sortedPaths = paths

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

        let orderedBuckets = buckets.withLock { $0 }
        var totalCount = 0
        for bucket in orderedBuckets { totalCount += bucket.count }
        var result: [StoredSnippet] = []
        result.reserveCapacity(totalCount)
        for bucket in orderedBuckets {
            result.append(contentsOf: bucket)
        }
        return result
    }

    private static func isJSONSnippetPath(_ path: String) -> Bool {
        let utf8 = path.utf8
        guard utf8.count > 5 else { return false }
        guard path.hasSuffix(".json") else { return false }
        let beforeDot = utf8.index(utf8.endIndex, offsetBy: -6)
        return utf8[beforeDot] != 0x2F
    }

    private static func decodeChunk(_ slice: ArraySlice<String>) -> [StoredSnippet] {
        let decoder = JSONDecoder()
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: fastReadLimit)
        defer { buffer.deallocate() }

        var results: [StoredSnippet] = []
        results.reserveCapacity(slice.count)
        for path in slice {
            guard let file = readAndDecode(path: path, buffer: buffer, decoder: decoder) else { continue }
            let content = file.alfredsnippet.snippet
            guard content.isEmpty == false else { continue }
            let title = file.alfredsnippet.name.flatMap { $0.isEmpty ? nil : $0 } ?? String(content.prefix(40))
            results.append(StoredSnippet(title: title, content: content, keyword: file.alfredsnippet.keyword ?? "", tags: ["Alfred"]))
        }
        return results
    }

    private static func readAndDecode(path: String, buffer: UnsafeMutablePointer<UInt8>, decoder: JSONDecoder) -> File? {
        let fd = Darwin.open(path, O_RDONLY)
        guard fd >= 0 else { return nil }
        var total = 0
        var overflow = false
        while true {
            let remaining = fastReadLimit - total
            if remaining == 0 {
                var probe: UInt8 = 0
                let extra = Darwin.read(fd, &probe, 1)
                if extra > 0 {
                    overflow = true
                } else if extra < 0 && errno == EINTR {
                    continue
                } else if extra < 0 {
                    Darwin.close(fd)
                    return nil
                }
                break
            }
            let n = Darwin.read(fd, buffer.advanced(by: total), remaining)
            if n > 0 {
                total += n
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                Darwin.close(fd)
                return nil
            }
        }
        Darwin.close(fd)

        if overflow {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
            return try? decoder.decode(File.self, from: data)
        }
        let data = Data(bytesNoCopy: buffer, count: total, deallocator: .none)
        return try? decoder.decode(File.self, from: data)
    }
}
