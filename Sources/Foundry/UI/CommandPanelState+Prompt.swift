import Foundation

// In-panel prompts (ConfirmBar/PanelForm): actions request a spec, the
// overlay resolves it asynchronously. Modal UI never runs under tests —
// the default PanelPorts prompt returns `.cancelled`.
extension CommandPanelState {
    /// Presents a prompt and suspends until the user answers or the panel
    /// lifecycle cancels it. The panel is raised first when hidden — a
    /// confirmation can arrive from a hotkey-invoked action.
    func requestPrompt(_ spec: PanelPromptSpec) async -> PanelPromptResult {
        shell?.ensurePanelVisible()
        cancelPrompt()
        return await withCheckedContinuation { continuation in
            pendingPrompt = PendingPrompt(spec: spec) { result in
                continuation.resume(returning: result)
            }
        }
    }

    func resolvePrompt(_ result: PanelPromptResult) {
        guard let prompt = pendingPrompt else { return }
        pendingPrompt = nil
        prompt.resume(result)
    }

    func cancelPrompt() {
        resolvePrompt(.cancelled)
    }

    /// The footer while a prompt, the drop chooser or the actions menu is up, in any mode.
    var overlayFooterActions: [FooterActionSpec]? {
        if let prompt = pendingPrompt {
            return [
                .init(label: prompt.spec.confirmLabel, keys: "↵", emphasized: true),
                .init(label: prompt.spec.cancelLabel ?? "Cancel", keys: "esc"),
            ]
        }
        if pendingDropURLs != nil, dropChoices.indices.contains(dropSelection) {
            return [
                .init(label: LocalizedStringResource("\(dropChoices[dropSelection].title)"), keys: "↵", emphasized: true),
                .init(label: "Cancel", keys: "esc"),
            ]
        }
        if session.isShowingActions {
            return [
                .init(label: session.selectedAction.map { LocalizedStringResource("\($0.title)") } ?? "Run", keys: "↵", emphasized: true),
                .init(label: "Back", keys: "esc"),
            ]
        }
        return nil
    }

    func searchFooterActions(isWindowLayoutQuery: Bool, run: (() -> Void)? = nil) -> [FooterActionSpec] {
        if let overlayFooterActions { return overlayFooterActions }
        let label: LocalizedStringResource
        if isWindowLayoutQuery {
            label = "Apply"
        } else if let title = session.preferredActionTitle {
            label = LocalizedStringResource("\(title)")
        } else {
            return []
        }
        return [
            .init(label: label, keys: "↵", emphasized: true, perform: run),
            .init(label: "Actions", keys: "⌘K", perform: { [weak self] in self?.session.toggleActions() })
        ]
    }
}
