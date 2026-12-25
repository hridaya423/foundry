import AppKit
import Foundation
import FoundryServices

@MainActor
final class FirefoxConnectorInstaller {
    nonisolated static let extensionID = "firefox-connector@foundry.local"
    private let diagnostics: DiagnosticsService
    private let localState: LocalStateStore
    /// In-panel prompt seam — defaults to decline so modal UI never runs
    /// under tests.
    private let requestPrompt: @MainActor (PanelPromptSpec) async -> PanelPromptResult

    init(
        diagnostics: DiagnosticsService,
        localState: LocalStateStore = .shared,
        requestPrompt: @escaping @MainActor (PanelPromptSpec) async -> PanelPromptResult = { _ in .cancelled }
    ) {
        self.diagnostics = diagnostics
        self.localState = localState
        self.requestPrompt = requestPrompt
    }

    func requestFirefoxConnector() {
        guard localState.get(\.firefoxConnectorPromptShown) == false else { return }
        localState.set(\.firefoxConnectorPromptShown, true)
        Task { @MainActor in
            let prompt = await requestPrompt(PanelPromptSpec(
                title: "Connect Foundry to Firefox?",
                message: """
                    Foundry can connect to your open Firefox tabs. Firefox will open its Add-ons Debugging page \
                    and Finder will show the local connector package for you to load. Foundry only receives tab titles and URLs.
                    """,
                confirmLabel: "Install Connector",
                cancelLabel: "Not Now"
            ))
            guard prompt.confirmed else { return }
            do {
                try install()
                diagnostics.log("Opened Firefox connector for approval")
            } catch {
                diagnostics.log("Could not prepare Firefox connector: \(error.localizedDescription)")
                _ = await requestPrompt(PanelPromptSpec(
                    title: "Couldn't set up the Firefox connector",
                    message: "\(error.localizedDescription) Firefox tabs stay searchable through your other browsers.",
                    confirmLabel: "OK",
                    cancelLabel: nil
                ))
            }
        }
    }

    private func install() throws {
        let hostDirectory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Mozilla/NativeMessagingHosts", isDirectory: true)
        try FileManager.default.createDirectory(at: hostDirectory, withIntermediateDirectories: true)

        guard let executable = Bundle.main.executableURL else { throw InstallerError.executableUnavailable }
        let hostManifest: [String: Any] = [
            "name": "com.hridya.foundry",
            "description": "Foundry Firefox tab connector",
            "path": executable.path,
            "type": "stdio",
            "allowed_extensions": [Self.extensionID]
        ]
        let manifestData = try JSONSerialization.data(withJSONObject: hostManifest, options: [.prettyPrinted, .sortedKeys])
        try? FileManager.default.removeItem(at: hostDirectory.appendingPathComponent("com.honey.foundry.json"))
        try manifestData.write(to: hostDirectory.appendingPathComponent("com.hridya.foundry.json"), options: .atomic)

        guard let manifest = Bundle.packagedResources?.url(forResource: "manifest", withExtension: "json"),
              let background = Bundle.packagedResources?.url(forResource: "background", withExtension: "js") else { throw InstallerError.resourceUnavailable }
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("FoundryFirefoxConnector-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: manifest, to: source.appendingPathComponent("manifest.json"))
        try FileManager.default.copyItem(at: background, to: source.appendingPathComponent("background.js"))
        defer { try? FileManager.default.removeItem(at: source) }
        let xpi = FileManager.default.temporaryDirectory.appendingPathComponent("FoundryFirefoxConnector.xpi")
        try? FileManager.default.removeItem(at: xpi)
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.arguments = ["-qr", xpi.path, "."]
        zip.currentDirectoryURL = source
        try zip.run()
        zip.waitUntilExit()
        guard zip.terminationStatus == 0 else { throw InstallerError.archiveFailed }
        let openFirefox = Process()
        openFirefox.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        openFirefox.arguments = ["-a", "Firefox", "about:debugging#/runtime/this-firefox"]
        try openFirefox.run()
        NSWorkspace.shared.activateFileViewerSelecting([xpi])
    }
}

private enum InstallerError: LocalizedError {
    case executableUnavailable
    case resourceUnavailable
    case archiveFailed

    var errorDescription: String? {
        switch self {
        case .executableUnavailable: "Foundry executable is unavailable"
        case .resourceUnavailable: "Firefox connector resources are unavailable"
        case .archiveFailed: "Could not package the Firefox connector"
        }
    }
}

enum FirefoxNativeTabsStore {
    static func url(home: URL) -> URL {
        home.appendingPathComponent("Library/Application Support/Foundry/firefox-tabs.json")
    }
}

enum FirefoxNativeHost {
    static let maxMessageLength = 16 * 1024 * 1024

    /// Firefox starts a host with the manifest path and the extension ID; it has no field for extra arguments.
    static func isLaunch(_ arguments: [String]) -> Bool {
        arguments.contains("--firefox-native-host") || arguments.contains(FirefoxConnectorInstaller.extensionID)
    }

    static func run() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        run(input: .standardInput, outputURL: FirefoxNativeTabsStore.url(home: home))
    }

    static func run(input: FileHandle, outputURL: URL) {
        let directory = outputURL.deletingLastPathComponent()
        var preparedDirectory = false

        while let payload = readMessageData(from: input) {
            guard isValidJSONObjectPayload(payload) else { continue }
            if preparedDirectory == false {
                BestEffort.attempt("prepare firefox tabs store") {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                }
                preparedDirectory = true
            }
            BestEffort.attempt("write firefox tabs") {
                try payload.write(to: outputURL, options: .atomic)
            }
        }
    }

    static func readMessageData(from input: FileHandle) -> Data? {
        guard let header = readExactly(4, from: input) else { return nil }
        let length = UInt32(header[0])
            | (UInt32(header[1]) << 8)
            | (UInt32(header[2]) << 16)
            | (UInt32(header[3]) << 24)
        guard length > 0, length <= UInt32(maxMessageLength) else { return nil }
        return readExactly(Int(length), from: input)
    }

    static func isValidJSONObjectPayload(_ data: Data) -> Bool {
        guard data.isEmpty == false else { return false }
        return data.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            var validator = JSONObjectValidator(bytes: bytes)
            return validator.validateRootObject()
        }
    }

    private static func readExactly(_ count: Int, from input: FileHandle) -> Data? {
        var data = Data()
        data.reserveCapacity(count)
        while data.count < count {
            let chunk = input.readData(ofLength: count - data.count)
            guard chunk.isEmpty == false else { return nil }
            data.append(chunk)
        }
        return data
    }
}

private struct JSONObjectValidator {
    private static let maxDepth = 128

    let bytes: UnsafeBufferPointer<UInt8>
    var index = 0

    mutating func validateRootObject() -> Bool {
        skipWhitespace()
        guard index < bytes.count, bytes[index] == 0x7B else { return false }
        guard parseObject(depth: 0) else { return false }
        skipWhitespace()
        return index == bytes.count
    }

    private mutating func skipWhitespace() {
        while index < bytes.count {
            switch bytes[index] {
            case 0x20, 0x09, 0x0A, 0x0D:
                index += 1
            default:
                return
            }
        }
    }

    private mutating func parseValue(depth: Int) -> Bool {
        guard depth <= Self.maxDepth, index < bytes.count else { return false }
        switch bytes[index] {
        case 0x7B: return parseObject(depth: depth)
        case 0x5B: return parseArray(depth: depth)
        case 0x22: return parseString()
        case 0x74: return consumeLiteral(0x74, 0x72, 0x75, 0x65)
        case 0x66: return consumeFalse()
        case 0x6E: return consumeLiteral(0x6E, 0x75, 0x6C, 0x6C)
        case 0x2D, 0x30...0x39: return parseNumber()
        default: return false
        }
    }

    private mutating func parseObject(depth: Int) -> Bool {
        guard depth <= Self.maxDepth else { return false }
        index += 1 // '{'
        skipWhitespace()
        if index < bytes.count, bytes[index] == 0x7D {
            index += 1
            return true
        }
        while true {
            guard index < bytes.count, bytes[index] == 0x22, parseString() else { return false }
            skipWhitespace()
            guard index < bytes.count, bytes[index] == 0x3A else { return false }
            index += 1 // ':'
            skipWhitespace()
            guard parseValue(depth: depth + 1) else { return false }
            skipWhitespace()
            guard index < bytes.count else { return false }
            if bytes[index] == 0x2C {
                index += 1
                skipWhitespace()
                continue
            }
            if bytes[index] == 0x7D {
                index += 1
                return true
            }
            return false
        }
    }

    private mutating func parseArray(depth: Int) -> Bool {
        guard depth <= Self.maxDepth else { return false }
        index += 1 // '['
        skipWhitespace()
        if index < bytes.count, bytes[index] == 0x5D {
            index += 1
            return true
        }
        while true {
            guard parseValue(depth: depth + 1) else { return false }
            skipWhitespace()
            guard index < bytes.count else { return false }
            if bytes[index] == 0x2C {
                index += 1
                skipWhitespace()
                continue
            }
            if bytes[index] == 0x5D {
                index += 1
                return true
            }
            return false
        }
    }

    private mutating func parseString() -> Bool {
        index += 1 // '"'
        while index < bytes.count {
            let b = bytes[index]
            if b == 0x22 {
                index += 1
                return true
            }
            if b == 0x5C {
                index += 1
                guard index < bytes.count else { return false }
                switch bytes[index] {
                case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74:
                    index += 1
                case 0x75:
                    index += 1
                    guard index + 4 <= bytes.count else { return false }
                    for offset in 0..<4 {
                        guard Self.isHexDigit(bytes[index + offset]) else { return false }
                    }
                    index += 4
                default:
                    return false
                }
                continue
            }
            if b < 0x20 {
                return false
            }
            if b < 0x80 {
                index += 1
                continue
            }
            guard consumeUTF8Sequence() else { return false }
        }
        return false
    }

    private mutating func consumeUTF8Sequence() -> Bool {
        let b0 = bytes[index]
        switch b0 {
        case 0xC2...0xDF:
            guard index + 1 < bytes.count, Self.isContinuation(bytes[index + 1]) else { return false }
            index += 2
            return true
        case 0xE0:
            guard index + 2 < bytes.count, (0xA0...0xBF).contains(bytes[index + 1]), Self.isContinuation(bytes[index + 2]) else { return false }
            index += 3
            return true
        case 0xE1...0xEC, 0xEE...0xEF:
            guard index + 2 < bytes.count, Self.isContinuation(bytes[index + 1]), Self.isContinuation(bytes[index + 2]) else { return false }
            index += 3
            return true
        case 0xED:
            guard index + 2 < bytes.count, (0x80...0x9F).contains(bytes[index + 1]), Self.isContinuation(bytes[index + 2]) else { return false }
            index += 3
            return true
        case 0xF0:
            guard index + 3 < bytes.count, (0x90...0xBF).contains(bytes[index + 1]),
                  Self.isContinuation(bytes[index + 2]), Self.isContinuation(bytes[index + 3]) else { return false }
            index += 4
            return true
        case 0xF1...0xF3:
            guard index + 3 < bytes.count, Self.isContinuation(bytes[index + 1]),
                  Self.isContinuation(bytes[index + 2]), Self.isContinuation(bytes[index + 3]) else { return false }
            index += 4
            return true
        case 0xF4:
            guard index + 3 < bytes.count, (0x80...0x8F).contains(bytes[index + 1]),
                  Self.isContinuation(bytes[index + 2]), Self.isContinuation(bytes[index + 3]) else { return false }
            index += 4
            return true
        default:
            return false
        }
    }

    private mutating func parseNumber() -> Bool {
        if bytes[index] == 0x2D {
            index += 1
            guard index < bytes.count else { return false }
        }
        if bytes[index] == 0x30 {
            index += 1
        } else if (0x31...0x39).contains(bytes[index]) {
            index += 1
            while index < bytes.count, (0x30...0x39).contains(bytes[index]) {
                index += 1
            }
        } else {
            return false
        }
        if index < bytes.count, bytes[index] == 0x2E {
            index += 1
            guard index < bytes.count, (0x30...0x39).contains(bytes[index]) else { return false }
            while index < bytes.count, (0x30...0x39).contains(bytes[index]) {
                index += 1
            }
        }
        if index < bytes.count, bytes[index] == 0x65 || bytes[index] == 0x45 {
            index += 1
            if index < bytes.count, bytes[index] == 0x2B || bytes[index] == 0x2D {
                index += 1
            }
            guard index < bytes.count, (0x30...0x39).contains(bytes[index]) else { return false }
            while index < bytes.count, (0x30...0x39).contains(bytes[index]) {
                index += 1
            }
        }
        return true
    }

    private mutating func consumeLiteral(_ b0: UInt8, _ b1: UInt8, _ b2: UInt8, _ b3: UInt8) -> Bool {
        guard index + 4 <= bytes.count,
              bytes[index] == b0, bytes[index + 1] == b1,
              bytes[index + 2] == b2, bytes[index + 3] == b3 else { return false }
        index += 4
        return true
    }

    private mutating func consumeFalse() -> Bool {
        guard index + 5 <= bytes.count,
              bytes[index] == 0x66, bytes[index + 1] == 0x61, bytes[index + 2] == 0x6C,
              bytes[index + 3] == 0x73, bytes[index + 4] == 0x65 else { return false }
        index += 5
        return true
    }

    private static func isContinuation(_ byte: UInt8) -> Bool {
        (0x80...0xBF).contains(byte)
    }

    private static func isHexDigit(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x41...0x46).contains(byte) || (0x61...0x66).contains(byte)
    }
}
