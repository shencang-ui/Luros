import GhosttyTerminal
import UIKit

/// Standard terminal clipboard formatting: keeps all leading indentation
/// intact and trims trailing horizontal whitespace / CR from each line.
enum TerminalCopyFormatter {
    static func cleanTrailingWhitespace(_ text: String) -> String {
        text
            .components(separatedBy: "\n")
            .map { line in
                var substring = Substring(line)
                while let last = substring.last, last == " " || last == "\t" || last == "\r" {
                    substring = substring.dropLast()
                }
                return String(substring)
            }
            .joined(separator: "\n")
    }
}

/// Host subclass of `TerminalView` that preserves leading indentation on copy
/// instead of stripping `startColumn` spaces across multi-line selections, and
/// disables implicit Core Animation transitions on Ghostty's Metal sublayers so
/// keyboard switches and frame changes never stretch or flicker the pane.
final class LurosTerminalView: TerminalView {
    private static let disabledLayerActions: [String: any CAAction] = [
        "bounds": NSNull(),
        "position": NSNull(),
        "frame": NSNull(),
        "contentsScale": NSNull(),
        "contents": NSNull(),
        "contentsGravity": NSNull(),
        "backgroundColor": NSNull(),
    ]

    private var surfaceBackgroundColor: UIColor = TerminalAppearance.shared.background

    @objc dynamic func applySurfaceBackground(_ color: UIColor) {
        surfaceBackgroundColor = color
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        isOpaque = true
        backgroundColor = color
        layer.actions = Self.disabledLayerActions
        layer.backgroundColor = color.cgColor
        disableSublayerAnimations()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        applySurfaceBackground(surfaceBackgroundColor)
    }

    override func layoutSubviews() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        UIView.performWithoutAnimation {
            super.layoutSubviews()
        }
        layer.actions = Self.disabledLayerActions
        layer.backgroundColor = surfaceBackgroundColor.cgColor
        disableSublayerAnimations()
    }

    private func disableSublayerAnimations() {
        guard let sublayers = layer.sublayers else { return }
        let bgCG = surfaceBackgroundColor.cgColor
        for sublayer in sublayers where !(sublayer.delegate is UIView) {
            sublayer.actions = Self.disabledLayerActions
            // Keep the previous IOSurface 1:1 top-left anchored with matching
            // opaque background while Ghostty renders the resized drawable.
            sublayer.contentsGravity = .topLeft
            sublayer.masksToBounds = true
            sublayer.isOpaque = true
            sublayer.backgroundColor = bgCG
            sublayer.removeAllAnimations()
        }
    }

    @discardableResult
    override func copySelectedTextToPasteboard() -> Bool {
        if let raw = surface?.readSelection(), !raw.isEmpty {
            UIPasteboard.general.string = TerminalCopyFormatter.cleanTrailingWhitespace(raw)
            return true
        }
        return super.copySelectedTextToPasteboard()
    }

    override func touchSelectionMenuItems(for context: TerminalTouchSelectionMenuContext) -> [UIMenuElement] {
        let items = super.touchSelectionMenuItems(for: context)
        let copyID = UIAction.Identifier("terminal.copy")
        return items.map { element in
            guard let action = element as? UIAction, action.identifier == copyID else {
                return element
            }
            let rawText = context.selectedText
            return UIAction(
                title: action.title,
                image: action.image,
                identifier: copyID
            ) { [weak self] _ in
                guard let self else { return }
                // Let the base view dismiss the touch selection overlay cleanly,
                // then overwrite the pasteboard with indentation-preserving text.
                _ = self.copyTouchSelectionPreservingIndentation(rawText: rawText)
            }
        }
    }

    private func copyTouchSelectionPreservingIndentation(rawText: String) -> Bool {
        let formatted = TerminalCopyFormatter.cleanTrailingWhitespace(rawText)
        let dismissed = super.copySelectedTextToPasteboard()
        if !formatted.isEmpty {
            UIPasteboard.general.string = formatted
            return true
        }
        return dismissed
    }
}

/// Preserved UIKit terminal surface owned by a live `TerminalSession` while the
/// page is off-screen or the app is backgrounded, avoiding full history replay.
@MainActor
final class TerminalSurfaceHost {
    let view: LurosTerminalView
    let state: TerminalViewState
    let emulator: InMemoryTerminalSession

    init(view: LurosTerminalView, state: TerminalViewState, emulator: InMemoryTerminalSession) {
        self.view = view
        self.state = state
        self.emulator = emulator
    }
}
