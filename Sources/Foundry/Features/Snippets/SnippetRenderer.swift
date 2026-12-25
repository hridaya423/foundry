import AppKit
@preconcurrency import ApplicationServices
import Foundation
import os

enum SnippetRenderer {
    private static let openBrace = UInt8(ascii: "{")

    static func argumentNames(in content: String) -> [String] {
        guard content.utf8.contains(openBrace) else { return [] }
        var seen = Set<String>()
        var names: [String] = []
        var index = content.startIndex
        while let open = content[index...].firstIndex(of: "{"), let close = content[open...].firstIndex(of: "}") {
            let token = String(content[open...close])
            if let name = argumentName(in: token), seen.insert(name).inserted { names.append(name) }
            index = content.index(after: close)
        }
        return names
    }

    private static func argumentName(in token: String) -> String? {
        if token == "{argument}" { return String(localized: "Argument") }
        guard token.hasPrefix("{argument "), token.hasSuffix("}") else { return nil }
        let body = token.dropFirst("{argument ".count).dropLast()
        guard body.hasPrefix("name=\""), body.hasSuffix("\"") else { return nil }
        let name = body.dropFirst("name=\"".count).dropLast()
        return name.isEmpty ? nil : String(name)
    }

    static func render(_ content: String, arguments: [String: String] = [:]) -> RenderedSnippet {
        renderImpl(content, context: nil, arguments: arguments)
    }

    static func render(_ content: String, context: SnippetRenderContext, arguments: [String: String] = [:]) -> RenderedSnippet {
        renderImpl(content, context: context, arguments: arguments)
    }

    private static func renderImpl(_ content: String, context: SnippetRenderContext?, arguments: [String: String]) -> RenderedSnippet {
        guard content.utf8.contains(openBrace) else {
            return RenderedSnippet(text: content, cursorOffsetFromEnd: 0)
        }

        var nowValue: Date?
        var standardFormatter: DateFormatter?
        var customFormatter: DateFormatter?
        var cachedDate: String?
        var cachedTime: String?
        var cachedClipboard: String?
        var cachedSelection: String?

        func resolvedNow() -> Date {
            if let nowValue { return nowValue }
            let value = context?.now ?? Date()
            nowValue = value
            return value
        }

        func makeBaseFormatter() -> DateFormatter {
            let formatter = DateFormatter()
            let calendar = context?.calendar ?? .current
            formatter.locale = context?.locale ?? .current
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            return formatter
        }

        func resolvedDate() -> String {
            if let cachedDate { return cachedDate }
            let formatter = standardFormatter ?? {
                let value = makeBaseFormatter()
                standardFormatter = value
                return value
            }()
            formatter.dateStyle = .medium
            formatter.timeStyle = .none
            let value = formatter.string(from: resolvedNow())
            cachedDate = value
            return value
        }

        func resolvedTime() -> String {
            if let cachedTime { return cachedTime }
            let formatter = standardFormatter ?? {
                let value = makeBaseFormatter()
                standardFormatter = value
                return value
            }()
            formatter.dateStyle = .none
            formatter.timeStyle = .short
            let value = formatter.string(from: resolvedNow())
                .replacingOccurrences(of: "\u{202F}", with: " ")
                .replacingOccurrences(of: "\u{00A0}", with: " ")
            cachedTime = value
            return value
        }

        func resolvedClipboard() -> String {
            if let cachedClipboard { return cachedClipboard }
            let value = context?.clipboard ?? NSPasteboard.general.string(forType: .string) ?? ""
            cachedClipboard = value
            return value
        }

        func resolvedSelection() -> String {
            if let cachedSelection { return cachedSelection }
            let value = context?.selection ?? SelectionSnapshot.current
            cachedSelection = value
            return value
        }

        var result = ""
        result.reserveCapacity(content.utf8.count)
        var cursorPosition: Int?
        var index = content.startIndex
        while index < content.endIndex {
            guard let open = content[index...].firstIndex(of: "{") else {
                result.append(contentsOf: content[index...])
                break
            }
            result.append(contentsOf: content[index..<open])
            guard let close = content[open...].firstIndex(of: "}") else {
                result.append(contentsOf: content[open...])
                break
            }

            let end = content.index(after: close)
            let token = String(content[open..<end])
            if token == "{cursor}" {
                if cursorPosition == nil { cursorPosition = result.count }
            } else if token == "{date}" {
                result.append(contentsOf: resolvedDate())
            } else if token == "{time}" {
                result.append(contentsOf: resolvedTime())
            } else if token == "{clipboard}" {
                result.append(contentsOf: resolvedClipboard())
            } else if token == "{selection}" {
                result.append(contentsOf: resolvedSelection())
            } else if token.hasPrefix("{date:"), token.hasSuffix("}") {
                let formatter = customFormatter ?? {
                    let value = makeBaseFormatter()
                    customFormatter = value
                    return value
                }()
                formatter.dateFormat = String(token.dropFirst("{date:".count).dropLast())
                let formatted = formatter.string(from: resolvedNow())
                result.append(contentsOf: formatted.isEmpty ? token : formatted)
            } else if let name = Self.argumentName(in: token) {
                result.append(contentsOf: arguments[name] ?? token)
            } else {
                result.append(contentsOf: token)
            }
            index = end
        }
        let cursorOffset = cursorPosition.map { result.count - $0 } ?? 0
        return RenderedSnippet(text: result, cursorOffsetFromEnd: cursorOffset)
    }
}

struct RenderedSnippet: Equatable, Sendable { let text: String; let cursorOffsetFromEnd: Int }
struct SnippetRenderContext: Sendable {
    let now: Date; let locale: Locale; let calendar: Calendar; let clipboard: String; var selection: String = ""
    static func current() -> Self {
        Self(now: Date(), locale: .current, calendar: .current,
             clipboard: NSPasteboard.general.string(forType: .string) ?? "",
             selection: SelectionSnapshot.current)
    }
}

enum SelectionSnapshot {
    private static let storage = OSAllocatedUnfairLock<String?>(initialState: nil)

    static var current: String { storage.withLock { $0 } ?? focusedSelection(in: AXUIElementCreateSystemWide()) ?? "" }

    static func capture(processIdentifier: pid_t?) {
        storage.withLock { $0 = "" }
        guard let processIdentifier else { return }
        Task.detached(priority: .userInitiated) {
            guard AXIsProcessTrusted() else { return }
            let text = focusedSelection(in: AXUIElementCreateApplication(processIdentifier)) ?? ""
            storage.withLock { if $0 != nil { $0 = text } }
        }
    }

    static func clear() { storage.withLock { $0 = nil } }

    private static func focusedSelection(in root: AXUIElement) -> String? {
        guard AXIsProcessTrusted() else { return nil }
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(root, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let element = focused, CFGetTypeID(element) == AXUIElementGetTypeID() else { return nil }
        var selected: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element as! AXUIElement, kAXSelectedTextAttribute as CFString, &selected) == .success else { return nil }
        return selected as? String
    }
}
