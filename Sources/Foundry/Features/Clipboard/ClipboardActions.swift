import AppKit
import Foundation
import FoundryDomain
import FoundryServices

struct CopyToClipboardAction: ResultAction, Equatable {
    let value: String

    init(_ value: String) { self.value = value }

    var icon: String? { "doc.on.doc" }
    var shortcut: ActionShortcut? { ActionShortcut(key: "c", modifiers: [.shift, .command]) }

    func perform(_ ctx: ActionContext) async -> CommandOutcome {
        ctx.pasteboard.copy(value)
        ctx.diagnostics.log("Copied to clipboard")
        return ctx.finish(.copied(content: value), feedback: .success(Self.copiedMessage(for: value)))
    }

    static func copiedMessage(for value: String) -> String {
        var start = value.startIndex
        var end = value.endIndex
        while start < end, value[start].isWhitespace || value[start].isNewline {
            start = value.index(after: start)
        }
        guard start < end else { return "Copied to clipboard" }
        while end > start {
            let prev = value.index(before: end)
            let ch = value[prev]
            guard ch.isWhitespace || ch.isNewline else { break }
            end = prev
        }
        var count = 0
        var cursor = start
        while cursor < end {
            if value[cursor].isNewline { return "Copied to clipboard" }
            count += 1
            if count > 32 { return "Copied to clipboard" }
            cursor = value.index(after: cursor)
        }
        return "Copied \(value[start..<end])"
    }
}

struct CopyFileAction: ResultAction, Equatable {
    let path: String

    var icon: String? { "doc.on.doc" }
    var shortcut: ActionShortcut? { ActionShortcut(key: "c", modifiers: [.command]) }

    func perform(_ ctx: ActionContext) async -> CommandOutcome {
        let url = URL(fileURLWithPath: path)
        ctx.pasteboard.clearContents()
        ctx.pasteboard.writeObjects([url as NSURL])
        ctx.diagnostics.log("Copied file")
        return ctx.finish(.copied(content: path), feedback: .success(String(localized: "Copied \u{201C}\(url.lastPathComponent)\u{201D}")))
    }
}

struct PasteTextAction: ResultAction, Equatable {
    let value: String
    let cursorOffset: Int
    let snippetID: String?

    init(_ value: String, cursorOffset: Int = 0, snippetID: String? = nil) {
        self.value = value
        self.cursorOffset = cursorOffset
        self.snippetID = snippetID
    }

    var icon: String? { "text.insert" }
    var resultSection: ResultSection? { .snippets }

    func perform(_ ctx: ActionContext) async -> CommandOutcome {
        do {
            try ctx.directPasteService.stage(.text(value), cursorOffset: cursorOffset)
            ctx.diagnostics.log("Staged direct paste")
            return ctx.finish(.pasted(content: value), feedback: .success(String(localized: "Inserted snippet")))
        } catch DirectPasteError.missingTarget {
            return ctx.finish(
                .stayOpen(message: String(localized: "No originating application is available")),
                 feedback: .failure(String(localized: "No originating application is available")))
        } catch {
            return ctx.finish(.stayOpen(message: String(localized: "Could not stage paste")), feedback: .failure(String(localized: "Could not stage paste")))
        }
    }
}

struct PasteClipboardAsPlainTextAction: ResultAction, Equatable {
    var icon: String? { "doc.plaintext" }

    func perform(_ ctx: ActionContext) async -> CommandOutcome {
        guard let text = ctx.pasteboard.string(forType: .string), text.isEmpty == false else {
            return ctx.finish(
                .failure(message: String(localized: "Clipboard has no text"), retryable: false),
                 feedback: .info(String(localized: "Clipboard has no text")))
        }
        do {
            try ctx.directPasteService.stage(.text(text), cursorOffset: 0)
            return ctx.finish(.pasted(content: text), feedback: .success(String(localized: "Pasted as plain text")))
        } catch DirectPasteError.missingTarget {
            return ctx.finish(
                .stayOpen(message: String(localized: "No originating application is available")),
                 feedback: .failure(String(localized: "No originating application is available")))
        } catch {
            return ctx.finish(.stayOpen(message: String(localized: "Could not stage paste")), feedback: .failure(String(localized: "Could not stage paste")))
        }
    }
}
