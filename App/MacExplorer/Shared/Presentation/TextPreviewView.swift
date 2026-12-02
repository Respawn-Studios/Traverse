import AppKit

@MainActor final class TextPreviewView: NSScrollView {
    let textView = NSTextView(frame: .init(x: 0, y: 0, width: 740, height: 450))

    init(accessibilityLabel: String, fontFamily: EditorFontFamily = .system) {
        super.init(frame: .zero)
        hasVerticalScroller = true
        autohidesScrollers = true
        drawsBackground = false
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = false
        setSourceFont(fontFamily)
        textView.textColor = .labelColor
        textView.textContainerInset = .init(width: 10, height: 10)
        textView.isVerticallyResizable = true
        textView.layoutManager?.allowsNonContiguousLayout = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticTextCompletionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.setAccessibilityLabel(accessibilityLabel)
        documentView = textView
        setWrapping(true)
    }

    required init?(coder: NSCoder) { nil }

    func setSourceFont(_ family: EditorFontFamily) {
        InterfaceMetrics.setFont(textView, base: family.nativeFont(ofSize: 12))
    }

    func showFindInterface() {
        let command = NSMenuItem()
        command.tag = NSTextFinder.Action.showFindInterface.rawValue
        textView.performTextFinderAction(command)
    }

    func setWrapping(_ wraps: Bool) {
        hasHorizontalScroller = !wraps
        textView.isHorizontallyResizable = !wraps
        textView.autoresizingMask = wraps ? [.width] : []
        if !wraps || contentSize.width > 0 {
            let width = wraps ? contentSize.width : CGFloat.greatestFiniteMagnitude
            textView.textContainer?.containerSize = .init(width: width, height: .greatestFiniteMagnitude)
        }
        textView.textContainer?.widthTracksTextView = wraps
    }

    func show(_ text: String, tokens: [TextSyntaxToken], palette: EditorSyntaxPalette) {
        textView.string = text
        guard let layout = textView.layoutManager else { return }
        for token in tokens {
            layout.addTemporaryAttribute(.foregroundColor, value: EditorSyntaxColors.color(for: token.kind, palette: palette),
                                         forCharacterRange: token.range)
        }
    }
}
