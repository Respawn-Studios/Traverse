import AppKit
#if canImport(FileOperations)
import FileOperations
#endif

@MainActor
final class EditorCodeTextView: NSTextView {
    struct InlineName: Equatable {
        let suffix: String
        let offset: Int
    }

    var comparisonHighlights: [NSRange] = [] { didSet { needsDisplay = true } }
    var comparisonDetails: [NSRange] = [] { didSet { needsDisplay = true } }
    var comparisonAccent: EditorComparisonBackground.Accent? { didSet { needsDisplay = true } }
    var findHighlights: [NSRange] = [] { didSet { needsDisplay = true } }
    var currentFindHighlight: NSRange? { didSet { if oldValue != currentFindHighlight { needsDisplay = true } } }
    var findHighlightColor = NSColor.systemBlue { didSet { needsDisplay = true } }
    var bracketHighlights: [NSRange] = [] { didSet { if oldValue != bracketHighlights { needsDisplay = true } } }
    var diagnosticRanges: [NSRange] = [] { didSet { if oldValue != diagnosticRanges { needsDisplay = true } } }
    var foldedOpenings: [NSRange] = [] { didSet { if oldValue != foldedOpenings { needsDisplay = true } } }
    var highlightsCurrentLine = false {
        didSet { if oldValue != highlightsCurrentLine { setNeedsDisplay(visibleRect) } }
    }
    var showsInlineNames = false
    var inlineName: InlineName? { didSet { if oldValue != inlineName { needsDisplay = true } } }
    var onTypedNameKey: (() -> Void)?
    var onAcceptInlineName: (() -> Bool)?
    var onDismissInlineName: (() -> Bool)?
    var onEndOccurrenceSelection: (() -> Bool)?
    var onWillApplyMultiCursorEdit: (() -> Void)?
    var onDidApplyMultiCursorEdit: (([NSRange]) -> Void)?
    var onStepArgument: ((Bool) -> Bool)?
    var onDismissArguments: (() -> Bool)?
    #if DEBUG
    private(set) var findBackgroundDrawsForVerification = 0
    #endif
    var onFindAction: ((NSTextFinder.Action) -> Void)?
    var onCompleteLocalName: (() -> Void)?
    override func complete(_ sender: Any?) { onCompleteLocalName?() }
    override func performTextFinderAction(_ sender: Any?) {
        guard let item = sender as? NSMenuItem, let action = NSTextFinder.Action(rawValue: item.tag) else { return }
        onFindAction?(action)
    }
    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        EditorCurrentLine.draw(in: self, dirtyRect: rect)
        EditorComparisonBackground.draw(comparisonHighlights, details: comparisonDetails, accent: comparisonAccent,
            text: self, dirtyRect: rect)
        EditorIndentGuides.draw(in: self, dirtyRect: rect)
        #if DEBUG
        if !findHighlights.isEmpty { findBackgroundDrawsForVerification += 1 }
        #endif
        EditorFindHighlights.draw(findHighlights, current: currentFindHighlight, color: findHighlightColor,
                                  text: self, dirtyRect: rect)
        drawMatchingBrackets(in: rect)
        drawDiagnostics(in: rect)
        EditorCodeFolding.drawOpenings(foldedOpenings, text: self, dirtyRect: rect)
        EditorWhitespaceMarks.draw(in: self, dirtyRect: rect)
        if let (suffix, frame, attributes) = inlineNameLayout(), frame.intersects(rect) {
            (suffix as NSString).draw(at: frame.origin, withAttributes: attributes)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        drawSecondaryCarets(in: dirtyRect)
    }

    /// AppKit's NSTextView only draws one blinking primary insertion caret.
    /// Render crisp 1.5pt secondary carets for every additional zero-length cursor.
    private func drawSecondaryCarets(in dirtyRect: NSRect) {
        let ranges = selectedRanges.map(\.rangeValue)
        guard ranges.count > 1, isEditable, !hasMarkedText(),
              window?.isKeyWindow == true, window?.firstResponder === self,
              let layout = layoutManager, let container = textContainer else { return }
        let docLen = textStorage?.length ?? 0
        let caretColor = NSColor.controlAccentColor.withAlphaComponent(0.92)
        caretColor.setFill()
        let origin = textContainerOrigin
        for (idx, range) in ranges.enumerated() where idx > 0 && range.length == 0 {
            let loc = min(max(0, range.location), docLen)
            let rect: NSRect
            if docLen == 0 {
                rect = NSRect(x: origin.x + container.lineFragmentPadding, y: origin.y, width: 1.5, height: font?.boundingRectForFont.height ?? 14)
            } else if loc == docLen, layout.extraLineFragmentTextContainer === container {
                let extra = layout.extraLineFragmentRect
                rect = NSRect(x: origin.x + extra.minX + container.lineFragmentPadding, y: origin.y + extra.minY + 1, width: 1.5, height: max(10, extra.height - 2))
            } else {
                let glyphIdx = layout.glyphIndexForCharacter(at: min(loc, max(0, docLen - 1)))
                let lineRect = layout.lineFragmentRect(forGlyphAt: glyphIdx, effectiveRange: nil)
                let glyphLoc = layout.location(forGlyphAt: glyphIdx)
                let xOffset: CGFloat
                if loc == docLen {
                    let used = layout.lineFragmentUsedRect(forGlyphAt: glyphIdx, effectiveRange: nil)
                    xOffset = used.maxX
                } else {
                    xOffset = lineRect.minX + glyphLoc.x
                }
                rect = NSRect(x: origin.x + xOffset, y: origin.y + lineRect.minY + 1, width: 1.5, height: max(10, lineRect.height - 2))
            }
            if rect.intersects(dirtyRect) {
                rect.fill()
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection([.option, .command, .control, .shift])
        if mods == .option, isEditable, !hasMarkedText(), event.clickCount == 1 {
            if window?.firstResponder !== self {
                window?.makeFirstResponder(self)
            }
            let pt = convert(event.locationInWindow, from: nil)
            let clickedIdx = characterIndexForInsertion(at: pt)
            if clickedIdx != NSNotFound {
                var current = selectedRanges.map(\.rangeValue)
                let newRange = NSRange(location: clickedIdx, length: 0)
                if let existingIdx = current.firstIndex(where: { $0.location == clickedIdx && $0.length == 0 }),
                   current.count > 1 {
                    current.remove(at: existingIdx)
                } else if !current.contains(where: {
                    $0.location == clickedIdx || ($0.length > 0 && clickedIdx >= $0.location && clickedIdx <= NSMaxRange($0))
                }) {
                    current.append(newRange)
                    current.sort { $0.location < $1.location }
                }
                setSelectedRanges(current.map(NSValue.init(range:)), affinity: .downstream, stillSelecting: false)
                needsDisplay = true
                return
            }
        }
        super.mouseDown(with: event)
    }

    var hasVisibleInlineName: Bool { inlineNameLayout() != nil }

    private func inlineNameLayout() -> (String, NSRect, [NSAttributedString.Key: Any])? {
        guard let hint = inlineName, let font, let window, window.isKeyWindow, window.attachedSheet == nil,
              window.firstResponder === self,
              selectedRanges.count == 1, selectedRange() == NSRange(location: hint.offset, length: 0),
              !hasMarkedText(), isEditable else { return nil }
        var actual = NSRange()
        let screen = firstRect(forCharacterRange: selectedRange(), actualRange: &actual)
        guard actual == selectedRange(), screen.height > 0 else { return nil }
        let caret = convert(window.convertFromScreen(screen), from: nil)
        let color: NSColor = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? .labelColor : .secondaryLabelColor
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let size = (hint.suffix as NSString).size(withAttributes: attributes)
        let frame = NSRect(x: caret.minX, y: caret.minY + (caret.height - size.height) / 2,
                           width: size.width, height: size.height)
        guard visibleRect.insetBy(dx: textContainer?.lineFragmentPadding ?? 0, dy: 0).contains(frame) else { return nil }
        return (hint.suffix, frame, attributes)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            if onDismissArguments?() == true || onDismissInlineName?() == true || onEndOccurrenceSelection?() == true { return }
            if selectedRanges.count > 1, let first = selectedRanges.first?.rangeValue {
                setSelectedRange(NSRange(location: first.location, length: 0))
                needsDisplay = true
                return
            }
        }
        guard showsInlineNames, isEditable, !hasMarkedText(), selectedRanges.count == 1,
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              let typed = event.characters, typed.utf16.count == 1, let scalar = typed.unicodeScalars.first,
              scalar.isASCII, EditorDocumentOutline.isIdentifierContinuation(scalar, language: indentationLanguage) else {
            super.keyDown(with: event); return
        }
        let initial = selectedRange(), mutation = textMutationCount
        super.keyDown(with: event)
        if initial.length == 0, textMutationCount == mutation &+ 1, !hasMarkedText(),
           selectedRange() == NSRange(location: initial.location + 1, length: 0) {
            onTypedNameKey?()
        }
    }

    private func drawDiagnostics(in rect: NSRect) {
        guard !diagnosticRanges.isEmpty, !hasMarkedText(),
              let viewport = EditorTextViewport(self, drawing: rect) else { return }
        let line = NSBezierPath()
        line.lineWidth = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 2.5 : 1.8
        let flipped = isFlipped
        for range in diagnosticRanges {
            viewport.forEachVisibleBox(in: range) { bounds in
                let y = flipped ? bounds.maxY - 2 : bounds.minY + 2
                line.move(to: .init(x: bounds.minX, y: y))
                line.line(to: .init(x: max(bounds.maxX, bounds.minX + 5), y: y))
            }
        }
        InterfaceStatusTone.error.nativeColor.setStroke()
        line.stroke()
    }

    private func drawMatchingBrackets(in rect: NSRect) {
        guard !bracketHighlights.isEmpty, window?.isKeyWindow == true, window?.firstResponder === self,
              !hasMarkedText(), let viewport = EditorTextViewport(self, drawing: rect) else { return }
        let highContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let color = NSColor.labelColor
        for range in bracketHighlights {
            viewport.forEachVisibleBox(in: range) { bounds in
                let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: -0.5, dy: 0.5), xRadius: 2, yRadius: 2)
                color.withAlphaComponent(0.09).setFill()
                shape.fill()
                color.withAlphaComponent(highContrast ? 0.9 : 0.53).setStroke()
                shape.lineWidth = highContrast ? 1.5 : 1
                shape.stroke()
            }
        }
    }
    var indentationPreferences = EditorIndentationPreferences.fresh {
        didSet { if oldValue != indentationPreferences { clearBracketPairs(); needsDisplay = true } }
    }
    var indentationLanguage = TextSyntaxLanguage.plain {
        didSet { if oldValue != indentationLanguage { clearBracketPairs(); diagnosticRanges = []; needsDisplay = true } }
    }
    var showsIndentGuides = true { didSet { if oldValue != showsIndentGuides { needsDisplay = true } } }
    var showsWhitespaceMarks = false { didSet { if oldValue != showsWhitespaceMarks { needsDisplay = true } } }
    var completesJSONBrackets = true {
        didSet { if oldValue != completesJSONBrackets { clearBracketPairs() } }
    }
    var completesJSONQuotes = false {
        didSet { if oldValue != completesJSONQuotes { clearBracketPairs() } }
    }
    var completesCodeBrackets = false {
        didSet { if oldValue != completesCodeBrackets { clearBracketPairs() } }
    }
    var completesCodeQuotes = false {
        didSet { if oldValue != completesCodeQuotes { clearBracketPairs() } }
    }
    private var bracketPairingEnabled: Bool {
        EditorBracketPairing.isEnabled(in: indentationLanguage, json: completesJSONBrackets, code: completesCodeBrackets)
    }
    private var quotePairingEnabled: Bool {
        EditorBracketPairing.isEnabled(in: indentationLanguage, json: completesJSONQuotes, code: completesCodeQuotes)
    }
    var indentsJSONBlocks = true {
        didSet { if oldValue != indentsJSONBlocks { clearBracketPairs() } }
    }
    var indentsCodeBlocks = true
    var backspaceUnindents = true
    private var bracketCloses: [Int: UInt16] = [:]
    private var bracketSelection: NSRange?
    private var bracketEpoch = UUID()
    private var trackedInput = false
    private var textMutationCount = 0
    var onIndentationRefusal: ((TextDocumentFailure) -> Void)?
    var onInputSettled: (() -> Void)?
    var onMarkedText: (() -> Void)?
    var onInputFocusLost: (() -> Void)?
    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { refreshFocusPresentation() }
        return accepted
    }
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            clearBracketPairs()
            onInputFocusLost?()
            refreshFocusPresentation()
        }
        return resigned
    }
    /// Native insertion still owns selection, replacement, IME and text Undo.
    /// Explicit pasted CRLF is normalized to the editor's LF buffer. Bracket
    /// completion remains one native insertion, with no secondary Undo stack.
    override func insertText(_ insertString: Any, replacementRange: NSRange) {
        let normalized: String
        if let value = insertString as? String {
            normalized = value.replacingOccurrences(of: "\r\n", with: "\n")
        } else if let value = insertString as? NSAttributedString {
            normalized = value.string.replacingOccurrences(of: "\r\n", with: "\n")
        } else {
            clearBracketPairs()
            super.insertText(insertString, replacementRange: replacementRange)
            if !hasMarkedText() { onInputSettled?() }
            return
        }
        if replacementRange.location == NSNotFound, selectedRanges.count > 1, isEditable, !hasMarkedText() {
            if applyMultiCursorEdit(mode: .insert(normalized)) { return }
        }
        if replacementRange.location == NSNotFound { _ = onEndOccurrenceSelection?() }
        guard !trackedInput, isEditable, !hasMarkedText(), selectedRanges.count == 1,
              let storage = textStorage else {
            clearBracketPairs()
            super.insertText(normalized, replacementRange: replacementRange)
            if !hasMarkedText() { onInputSettled?() }
            return
        }
        let selected = selectedRange()
        let range = replacementRange.location == NSNotFound ? selected : replacementRange
        let length = storage.length
        guard range.location >= 0, range.length >= 0, range.location <= length,
              range.length <= length - range.location else {
            clearBracketPairs(); super.insertText(normalized, replacementRange: replacementRange)
            if !hasMarkedText() { onInputSettled?() }
            return
        }
        let source = storage.mutableString
        func scalarBoundary(_ offset: Int) -> Bool {
            offset == 0 || offset == length || !((0xD800...0xDBFF).contains(source.character(at: offset - 1))
                && (0xDC00...0xDFFF).contains(source.character(at: offset)))
        }
        var plan = EditorBracketPairing.Plan.native
        var closingOffset = range.location
        if bracketPairingEnabled || quotePairingEnabled, normalized.utf16.count == 1, let unit = normalized.utf16.first,
           range == selected, range.length == 0, scalarBoundary(range.location) {
            // Smart Return leaves an empty inner line before the owned close.
            // A closing key may cross only a small whitespace-only gap, never
            // user content or an unowned delimiter.
            if EditorBracketPairing.isClosing(unit),
               let offset = bracketCloses.keys.filter({ $0 >= range.location }).min(),
               offset < length, offset - range.location <= 4096,
               source.substring(with: .init(location: range.location, length: offset - range.location))
                .utf16.allSatisfy({ [9, 10, 32].contains($0) }) {
                closingOffset = offset
            }
            let next = closingOffset < length ? source.character(at: closingOffset) : nil
            let owned = next != nil && bracketCloses[closingOffset] == next
            if range.location < EditorIndentation.lexicalInputLimit,
               EditorBracketPairing.needsContext(unit, next: next, ownsNextClose: owned,
                    language: indentationLanguage, jsonQuotes: completesJSONQuotes, codeQuotes: completesCodeQuotes) {
                plan = EditorBracketPairing.plan(normalized, prefix: source.substring(to: range.location),
                    next: next, ownsNextClose: owned, language: indentationLanguage,
                    enabled: bracketPairingEnabled, jsonQuotes: completesJSONQuotes, codeQuotes: completesCodeQuotes)
            }
            if case .insert = plan, bracketCloses.count >= 64 { clearBracketPairs(); plan = .native }
        }
        if case .skip = plan {
            bracketCloses.removeValue(forKey: closingOffset)
            setTrackedSelection(.init(location: closingOffset + 1, length: 0))
            scrollRangeToVisible(selectedRange())
            onInputSettled?(); return
        }
        let inserted: String
        let newClose: UInt16?
        if case .insert(let pair, let close) = plan { inserted = pair; newClose = close }
        else { inserted = normalized; newClose = nil }
        let epoch = bracketEpoch, mutation = textMutationCount
        trackedInput = true
        if newClose != nil { breakUndoCoalescing() }
        super.insertText(inserted, replacementRange: range)
        if newClose != nil { breakUndoCoalescing() }
        trackedInput = false
        // Native admission, callbacks or composition may reject/change input.
        // Verify only the bounded inserted span and length; no full-buffer copy.
        let insertedLength = inserted.utf16.count
        if bracketEpoch == epoch, textMutationCount == mutation &+ 1,
           storage.length == length - range.length + insertedLength,
           range.location + insertedLength <= storage.length,
           storage.mutableString.substring(with: .init(location: range.location, length: insertedLength)).utf16.elementsEqual(inserted.utf16) {
            var adjusted: [Int: UInt16] = [:]
            for (offset, close) in bracketCloses {
                if offset < range.location { adjusted[offset] = close }
                else if offset >= NSMaxRange(range) { adjusted[offset - range.length + insertedLength] = close }
            }
            bracketCloses = adjusted
            if let newClose {
                bracketCloses[range.location + 1] = newClose
                setTrackedSelection(.init(location: range.location + 1, length: 0))
            }
            bracketSelection = selectedRange()
        } else { clearBracketPairs() }
        if !hasMarkedText() { onInputSettled?() }
    }
    func clearBracketPairs() {
        bracketCloses.removeAll(keepingCapacity: true); bracketSelection = nil; bracketEpoch = UUID()
    }
    func nativeTextDidChange() {
        textMutationCount &+= 1
        refreshCurrentLine()
        if !trackedInput { clearBracketPairs() }
    }
    func nativeSelectionDidChange() {
        refreshCurrentLine()
        guard !trackedInput else { return }
        if bracketSelection != selectedRange() { clearBracketPairs() }
    }
    func refreshFocusPresentation() {
        if !bracketHighlights.isEmpty { needsDisplay = true }
        else { refreshCurrentLine() }
    }
    private func refreshCurrentLine() {
        if highlightsCurrentLine && isEditable { setNeedsDisplay(visibleRect) }
    }
    private func setTrackedSelection(_ range: NSRange) {
        bracketSelection = range
        setSelectedRange(range)
    }
    private func retainSelectionForRedo(_ range: NSRange) {
        guard let manager = undoManager, manager.isUndoRegistrationEnabled else { return }
        // Register after the native text edit. Undo keeps AppKit's selection;
        // Redo runs this after restoring the text and returns to its inner caret.
        manager.registerUndo(withTarget: self) { view in
            view.retainSelectionForRedo(range)
            guard view.undoManager?.isRedoing == true, let storage = view.textStorage,
                  range.location >= 0, range.length >= 0, range.location <= storage.length,
                  range.length <= storage.length - range.location else { return }
            view.setTrackedSelection(range)
            view.scrollRangeToVisible(range)
        }
    }
    override func unmarkText() {
        super.unmarkText()
        refreshCurrentLine()
        if !hasMarkedText() { onInputSettled?() }
    }
    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        _ = onEndOccurrenceSelection?()
        clearBracketPairs()
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        refreshCurrentLine()
        if hasMarkedText() { onMarkedText?() } else { onInputSettled?() }
    }
    override func insertTab(_ sender: Any?) {
        if onStepArgument?(true) == true { return }
        guard onAcceptInlineName?() != true else { return }
        if selectedRanges.count > 1, isEditable, !hasMarkedText() {
            let tabStr = indentationPreferences.insertion == .tabs ? "\t" : String(repeating: " ", count: max(1, indentationPreferences.columns))
            if applyMultiCursorEdit(mode: .insert(tabStr)) { return }
        }
        _ = onEndOccurrenceSelection?()
        if !performIndentation(.indent) { super.insertTab(sender) }
    }
    override func insertBacktab(_ sender: Any?) {
        if onStepArgument?(false) == true { return }
        _ = onEndOccurrenceSelection?()
        if !performIndentation(.outdent) { super.insertBacktab(sender) }
    }
    override func insertNewline(_ sender: Any?) {
        if selectedRanges.count > 1, isEditable, !hasMarkedText() {
            if applyMultiCursorEdit(mode: .insert("\n")) { return }
        }
        _ = onEndOccurrenceSelection?()
        if !performIndentation(.newline) { super.insertNewline(sender) }
    }
    override func deleteForward(_ sender: Any?) {
        if selectedRanges.count > 1, isEditable, !hasMarkedText() {
            if applyMultiCursorEdit(mode: .deleteForward) { return }
        }
        _ = onEndOccurrenceSelection?()
        super.deleteForward(sender)
    }
    override func deleteBackward(_ sender: Any?) {
        if selectedRanges.count > 1, isEditable, !hasMarkedText() {
            if applyMultiCursorEdit(mode: .deleteBackward) { return }
        }
        _ = onEndOccurrenceSelection?()
        let caret = selectedRange()
        guard bracketPairingEnabled || quotePairingEnabled, isEditable, !hasMarkedText(), selectedRanges.count == 1, caret.length == 0,
              let storage = textStorage, caret.location > 0, caret.location < storage.length,
              let close = bracketCloses[caret.location],
              storage.mutableString.character(at: caret.location) == close,
              EditorBracketPairing.close(forOpening: storage.mutableString.character(at: caret.location - 1)) == close else {
            clearBracketPairs()
            if backspaceUnindents, indentationLanguage != .plain, isEditable,
               !hasMarkedText(), selectedRanges.count == 1, let storage = textStorage,
               let deletion = EditorIndentation.backspaceRange(in: storage.mutableString,
                    selection: caret, preferences: indentationPreferences) {
                breakUndoCoalescing()
                insertText("", replacementRange: deletion)
                breakUndoCoalescing()
                return
            }
            super.deleteBackward(sender)
            if !hasMarkedText() { onInputSettled?() }; return
        }
        // Only this view's still-owned empty pair is removed together. The same
        // native insertion/admission path keeps one Undo and validates the edit.
        breakUndoCoalescing()
        insertText("", replacementRange: .init(location: caret.location - 1, length: 2))
        breakUndoCoalescing()
    }

    private enum MultiCursorEditMode {
        case insert(String)
        case deleteBackward
        case deleteForward
    }

    /// Applies a synchronized edit across all active multi-cursor ranges in a single
    /// AppKit undo group, recalculating each caret's adjusted post-edit position.
    private func applyMultiCursorEdit(mode: MultiCursorEditMode) -> Bool {
        guard isEditable, !hasMarkedText(), let storage = textStorage else { return false }
        let mapped: [NSRange] = selectedRanges.map(\.rangeValue)
        let sorted = mapped.sorted { lhs, rhs in
            if lhs.location != rhs.location { return lhs.location < rhs.location }
            return lhs.length < rhs.length
        }
        // Deduplicate overlapping ranges so bottom-to-top replacement is always well-ordered.
        var raw: [NSRange] = []
        raw.reserveCapacity(sorted.count)
        for r in sorted {
            if let last = raw.last, r.location < NSMaxRange(last) {
                let mergedEnd = max(NSMaxRange(last), NSMaxRange(r))
                raw[raw.count - 1] = NSRange(location: last.location, length: mergedEnd - last.location)
            } else if let last = raw.last, r.location == last.location && r.length == 0 && last.length == 0 {
                continue
            } else {
                raw.append(r)
            }
        }
        guard raw.count > 1 else { return false }
        let source = storage.mutableString
        let docLen = storage.length
        var editRanges: [NSRange] = []
        var replacements: [String] = []
        editRanges.reserveCapacity(raw.count)
        replacements.reserveCapacity(raw.count)

        for r in raw {
            guard r.location >= 0, r.location + r.length <= docLen else { return false }
            switch mode {
            case .insert(let text):
                editRanges.append(r)
                replacements.append(text)
            case .deleteBackward:
                if r.length > 0 {
                    editRanges.append(r)
                    replacements.append("")
                } else if r.location > 0 {
                    let composed = source.rangeOfComposedCharacterSequence(at: r.location - 1)
                    editRanges.append(composed)
                    replacements.append("")
                } else {
                    editRanges.append(r)
                    replacements.append("")
                }
            case .deleteForward:
                if r.length > 0 {
                    editRanges.append(r)
                    replacements.append("")
                } else if r.location < docLen {
                    let composed = source.rangeOfComposedCharacterSequence(at: r.location)
                    editRanges.append(composed)
                    replacements.append("")
                } else {
                    editRanges.append(r)
                    replacements.append("")
                }
            }
        }
        // Ensure deletion ranges didn't become overlapping after composed-sequence expansion.
        for idx in 1..<editRanges.count where editRanges[idx].location < NSMaxRange(editRanges[idx - 1]) {
            return false
        }
        let values = editRanges.map(NSValue.init(range:))
        guard shouldChangeText(inRanges: values, replacementStrings: replacements) else { return false }
        clearBracketPairs()
        onWillApplyMultiCursorEdit?()
        storage.beginEditing()
        // Apply bottom-to-top so earlier offsets remain exact
        for idx in stride(from: editRanges.count - 1, through: 0, by: -1) {
            storage.replaceCharacters(in: editRanges[idx], with: replacements[idx])
        }
        storage.endEditing()
        didChangeText()

        // Recompute post-edit zero-length caret ranges in ascending order
        var delta = 0
        var nextNSRanges: [NSRange] = []
        nextNSRanges.reserveCapacity(editRanges.count)
        for idx in 0..<editRanges.count {
            let r = editRanges[idx]
            let repLen = (replacements[idx] as NSString).length
            let caretLoc = max(0, min(storage.length, r.location + delta + repLen))
            nextNSRanges.append(NSRange(location: caretLoc, length: 0))
            delta += repLen - r.length
        }
        onDidApplyMultiCursorEdit?(nextNSRanges)
        selectedRanges = nextNSRanges.map(NSValue.init(range:))
        refreshCurrentLine()
        needsDisplay = true
        onInputSettled?()
        return true
    }

    private func performIndentation(_ command: EditorIndentationCommand) -> Bool {
        guard isEditable, !hasMarkedText(), selectedRanges.count == 1 else { return false }
        let original = string
        switch EditorIndentation.plan(command, text: original, selection: selectedRange(),
                                      preferences: indentationPreferences, maximumBytes: TextDocumentValue.maximumBytes,
                                      language: indentationLanguage, indentsJSONBlocks: indentsJSONBlocks,
                                      indentsCodeBlocks: indentsCodeBlocks) {
        case .native: return false
        case .unchanged: return true
        case .refused(let reason):
            onIndentationRefusal?(reason == .tooLarge ? .tooLarge : .invalidReceipt)
            return true
        case .replace(let replacement):
            let expected = (original as NSString).replacingCharacters(in: replacement.range, with: replacement.text)
            guard expected.utf8.count <= TextDocumentValue.maximumBytes else {
                onIndentationRefusal?(.tooLarge); return true
            }
            breakUndoCoalescing()
            insertText(replacement.text, replacementRange: replacement.range)
            breakUndoCoalescing()
            // Native admission can refuse independently. Never publish the
            // planned selection unless the bounded actual buffer is exact.
            let actual = string
            if actual.utf8.count <= TextDocumentValue.maximumBytes,
               actual.utf16.elementsEqual(expected.utf16) {
                setTrackedSelection(replacement.selection)
                retainSelectionForRedo(replacement.selection)
            }
            return true
        }
    }
}

/// A native editing surface only. Reads, Save/Undo, access and durable recovery
/// belong to the separate document owner and FileOperations, never callbacks here.
@MainActor
final class NativeTextEditorSurface: NSView, NSTextViewDelegate, @preconcurrency NSTextStorageDelegate {
    static let whitespaceMarksTitle = "Show Whitespace Marks"

    struct OutlinePresentation {
        let value: EditorDocumentOutline
        let generation: UUID
        let language: TextSyntaxLanguage
        let opaqueScriptTokens: [TextSyntaxToken]?
    }
    struct ScrollContext: Equatable {
        struct Fold: Equatable {
            let line: Int
            let collapsed: Bool
        }
        let generation: UUID
        let scopes: [EditorDocumentOutline.Entry]
        let fold: Fold?
    }
    struct NameCompletionInput {
        let prefix: String
        let range: NSRange
        let generation: UUID
        let language: TextSyntaxLanguage
        let scopedMembers: [EditorDocumentOutline.Entry]?
    }
    struct NameCompletion {
        let input: NameCompletionInput
        let entries: [EditorDocumentOutline.Entry]
    }

    let scrollView = NSScrollView()
    let textView = EditorCodeTextView(frame: .zero)
    lazy var find = EditorFindController(surface: self)
    lazy var lineCommands = EditorLineCommandController(surface: self)
    private var jumps = EditorJumpTrail<EditorNavigationPosition>()
    private(set) var documentFormat = TextDocumentFormat(bom: false, lineEnding: .lf)
    private(set) var generation = UUID()
    private(set) var lineIndex: EditorLineIndex?
    private(set) var presentedGeneration: UUID?
    private(set) var outlinePresentation: OutlinePresentation?
    private(set) var styleRangeCount = 0
    private(set) var visibleStyleRangeCount = 0
    var onEdit: ((String, UUID) -> Void)?
    var onRejectedEdit: ((TextDocumentFailure) -> Void)?
    var onCaret: (((line: Int, column: Int)?) -> Void)?
    var onIndentationChanged: (() -> Void)?
    var onOutlineChanged: (() -> Void)?
    var onNavigationJump: ((EditorNavigationPosition) -> Void)?
    var onScrollContextChanged: ((ScrollContext?) -> Void)?
    var onViewportChanged: (() -> Void)?
    var onDiagnosticsChanged: ((EditorDiagnostics) -> Void)?
    var onPresentationOptionsChanged: (() -> Void)?
    var documentPreview: (format: EditorDocumentPreview.Format, update: (EditorDocumentPreview?, UUID) -> Void)?
    var usesNotebookOutline = false {
        didSet { if usesNotebookOutline != oldValue { onPresentationOptionsChanged?() } }
    }
    var onReviewUnsavedLine: ((Int) -> Bool)?
    var onUnsavedLineBaselineChanged: (() -> Void)?
    var onWindowAttachment: (() -> Void)?
    private(set) var scrollContext: ScrollContext?
    private var contextLine: Int?
    private var showsScrollContext = true
    private var installing = false
    private var lastEditOffset: Int?
    private var pendingInlineName: (generation: UUID, caret: NSRange)?
    private var offeredInlineName: (entry: EditorDocumentOutline.Entry, request: NameCompletion)?
    private var lineBookmarks = EditorLineBookmarks()
    private var gutter: EditorLineRuler!
    let minimap = EditorMinimapView()
    private var minimapWidthConstraint: NSLayoutConstraint?
    private(set) var showsMinimap = false
    private(set) var customFontFamily = ""
    var gitHeadLineChanges: [Int: EditorGitLineChange] = [:] {
        didSet {
            gutter?.needsDisplay = true
            minimap.refreshContent(gitMarks: gitHeadLineChanges)
        }
    }
    private var syntaxTokens: [TextSyntaxToken] = []
    private var taskComments: EditorTaskComments?
    private var styledRange = NSRange(location: 0, length: 0)
    private var refreshingViewport = false
    private var tabPresentationPending = true
    var observesFileIndentation = false
    private(set) var detectedFileIndentation: EditorIndentationStyle?
    private(set) var indentationChoice = EditorIndentationChoice.settings
    private var projectIndentation: (insertion: EditorIndentationPreferences.Insertion, columns: Int, tabColumns: Int)?
    private var indentationDefaults = EditorIndentationPreferences.fresh
    private var matchesFileIndentationByDefault = EditorPreferences().matchesFileIndentation
    private var pointSizePending: CGFloat?
    private var defaultWhitespaceMarks = false
    private var whitespaceMarksOverride: Bool?
    private var requestedPointSize: CGFloat = 13
    private var basePointSize = 13
    private(set) var fontFamily = EditorFontFamily.system
    private var applyingPendingPresentation = false
    private(set) var wrapsLines = true
    private(set) var syntaxPalette = EditorSyntaxPalette.adaptive
    private(set) var showsLineNumbers = true
    private var showsUnsavedLineChanges = true
    private var showsMatchingBrackets = true
    private var showsLiveSyntaxIssues = true
    private(set) var selectedJSONSchema: EditorJSONSchemaSnapshot?
    private var jsonSchemaForPresentation: EditorJSONSchemaSnapshot? {
        let language = textView.indentationLanguage
        return showsLiveSyntaxIssues && (language == .json || language == .jsonc) ? selectedJSONSchema : nil
    }
    var preparationOptions: EditorPresentationOptions {
        .init(jsonSchema: jsonSchemaForPresentation, documentPreview: documentPreview?.format,
              showsLiveSyntaxIssues: showsLiveSyntaxIssues, usesNotebookOutline: usesNotebookOutline)
    }
    private var liveDiagnostics: EditorDiagnostics?
    private var checkedDiagnostics: EditorDiagnostics?
    private var lastReportedIssues: EditorDiagnostics?
    struct OccurrenceSelection: Equatable, Sendable {
        let generation: UUID
        let ranges: [NSRange]
        let allowsMore: Bool
    }
    private var repeatedOccurrences: OccurrenceSelection?
    private var applyingMultiCursorEdit = false
    fileprivate var fallbackLineIndex: EditorLineIndex?
    private var argumentFields: EditorArgumentFields?
    private(set) var visibleDiagnostics = EditorDiagnostics()
    var issues: [EditorDiagnostic] { visibleDiagnostics.issues }
    private var bracketMatches: EditorDelimiterWalk.MatchIndex?
    private lazy var codeFolding = EditorCodeFolding(layout: textView.layoutManager)
    private var foldIndex: EditorFoldIndex?
    private var lineChangeBaselineID: UUID?
    private(set) var unsavedLineChanges: EditorUnsavedLineChanges? {
        didSet {
            if oldValue?.baselineID != unsavedLineChanges?.baselineID { onUnsavedLineBaselineChanged?() }
            gutter?.needsDisplay = true
            updateChangeMarkerCursor()
        }
    }
    private(set) var conflictMarkers: EditorConflictMarkers?

    override init(frame: NSRect) {
        super.init(frame: frame)
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        // The native ruler may draw past its dirty region on recent macOS.
        // Keep its separator and partially visible labels inside the editor.
        scrollView.clipsToBounds = true
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isEditable = true
        textView.isSelectable = true
        textView.usesFindBar = false
        textView.isIncrementalSearchingEnabled = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.isAutomaticTextCompletionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.drawsBackground = false
        textView.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        textView.textColor = .labelColor
        textView.insertionPointColor = .labelColor
        textView.textContainerInset = .init(width: 10, height: 10)
        textView.minSize = .init(width: 0, height: 0)
        textView.maxSize = .init(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.containerSize = .init(width: bounds.width, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        // The ruler, viewport styling and native caret share this layout
        // manager. Keep TextKit's contiguous default: native tab activation can
        // otherwise loop while filling layout holes in a multiline document.
        textView.layoutManager?.allowsNonContiguousLayout = false
        textView.layoutManager?.delegate = codeFolding
        textView.delegate = self
        // The callbacks belong to this main-actor text view's storage.
        textView.textStorage?.delegate = self
        textView.setAccessibilityLabel("Document text")
        textView.setAccessibilityElement(true)
        textView.setAccessibilityRole(.textArea)
        scrollView.documentView = textView
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged),
            name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged),
            name: NSView.frameDidChangeNotification, object: scrollView.contentView)
        gutter = EditorLineRuler(surface: self)
        gutter.setAccessibilityLabel("Line numbers and diff indicators")
        scrollView.hasVerticalRuler = true
        scrollView.verticalRulerView = gutter
        scrollView.rulersVisible = true
        addSubview(scrollView)
        minimap.translatesAutoresizingMaskIntoConstraints = false
        minimap.isHidden = true
        minimap.attach(scrollView: scrollView, textView: textView)
        addSubview(minimap)
        let minimapWidth = minimap.widthAnchor.constraint(equalToConstant: 0)
        minimapWidthConstraint = minimapWidth
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: minimap.leadingAnchor),
            scrollView.topAnchor.constraint(equalTo: find.bar.bottomAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            minimap.trailingAnchor.constraint(equalTo: trailingAnchor),
            minimap.topAnchor.constraint(equalTo: find.bar.bottomAnchor),
            minimap.bottomAnchor.constraint(equalTo: bottomAnchor),
            minimapWidth
        ])
        textView.onIndentationRefusal = { [weak self] value in self?.onRejectedEdit?(value) }
        textView.onInputSettled = { [weak self] in
            self?.applyPendingPresentation(); self?.find.inputSettled()
            self?.updateBracketHighlights()
            self?.publishDiagnosticsIfChanged()
        }
        textView.onFindAction = { [weak self] action in self?.find.perform(action) }
        textView.onMarkedText = { [weak self] in
            self?.lineCommands.inputDidChange(); self?.find.documentDidChange()
            self?.dismissInlineName()
            self?.dismissArguments()
            self?.updateBracketHighlights()
            self?.publishDiagnosticsIfChanged()
        }
        textView.onInputFocusLost = { [weak self] in
            self?.lineCommands.inputDidChange(preservingExpansion: true)
            self?.dismissInlineName()
            self?.dismissArguments()
        }
        textView.onEndOccurrenceSelection = { [weak self] in self?.endOccurrenceSelection() ?? false }
        textView.onWillApplyMultiCursorEdit = { [weak self] in self?.applyingMultiCursorEdit = true }
        textView.onDidApplyMultiCursorEdit = { [weak self] nextRanges in
            guard let self else { return }
            self.applyingMultiCursorEdit = false
            if self.repeatedOccurrences != nil {
                self.repeatedOccurrences = .init(generation: self.generation, ranges: nextRanges, allowsMore: false)
            }
        }
        textView.onTypedNameKey = { [weak self] in self?.requestInlineName() }
        textView.onAcceptInlineName = { [weak self] in self?.acceptInlineName() == true }
        textView.onDismissInlineName = { [weak self] in self?.dismissInlineName() == true }
        textView.onStepArgument = { [weak self] forward in self?.stepArgument(forward: forward) == true }
        textView.onDismissArguments = { [weak self] in self?.dismissArguments() == true }
        applyPendingPresentation()
    }
    required init?(coder: NSCoder) { nil }

    /// Initial/reloaded text is a document-owner decision. Never call this for
    /// syntax delivery: it intentionally replaces the native Undo stack.
    func install(_ value: TextDocumentValue) {
        textView.clearBracketPairs()
        dismissInlineName()
        dismissArguments()
        lineCommands.inputDidChange()
        installing = true
        defer { installing = false; tabPresentationPending = true; applyPendingPresentation() }
        generation = UUID()
        repeatedOccurrences = nil
        documentPreview?.update(nil, generation)
        jumps = .init()
        lastEditOffset = nil
        lineBookmarks = .init()
        lineChangeBaselineID = nil
        unsavedLineChanges = nil
        conflictMarkers = nil
        outlinePresentation = nil
        invalidateScrollContext()
        onOutlineChanged?()
        documentFormat = value.format
        textView.string = value.text
        detectedFileIndentation = observesFileIndentation ? EditorIndentation.detectStyle(in: value.text) : nil
        projectIndentation = nil
        applyIndentation()
        textView.undoManager?.removeAllActions()
        lineIndex = EditorLineIndex(value.text)
        fallbackLineIndex = lineIndex
        presentedGeneration = nil
        clearStyling()
        textView.setSelectedRange(.init(location: 0, length: 0))
        updateGutterWidth()
        gutter.needsDisplay = true
        if showsMinimap {
            minimap.refreshContent(gitMarks: gitHeadLineChanges)
            minimap.refreshViewport()
        }
        find.documentDidChange()
        publishCaret()
    }

    func textDidChange(_ notification: Notification) {
        guard !installing else { return }
        if !applyingMultiCursorEdit {
            repeatedOccurrences = nil
        }
        textView.nativeTextDidChange()
        dismissInlineName()
        lineCommands.inputDidChange()
        let historyChange = textView.undoManager.map { $0.isUndoing || $0.isRedoing } ?? false
        if historyChange { dismissArguments() }
        if let currentIndex = lineIndex {
            fallbackLineIndex = currentIndex
        }
        generation = UUID(); presentedGeneration = nil; lineIndex = nil
        documentPreview?.update(nil, generation)
        jumps = .init()
        unsavedLineChanges = nil
        conflictMarkers = nil
        invalidateScrollContext()
        if outlinePresentation != nil { onOutlineChanged?() }
        clearStyling()
        gutter.needsDisplay = true
        if showsMinimap {
            minimap.refreshContent(gitMarks: gitHeadLineChanges)
        }
        if historyChange && !applyingPendingPresentation {
            // Native history can restore old attributed paragraphs. Keep its
            // characters/selection, but use the user's latest presentation.
            pointSizePending = requestedPointSize; tabPresentationPending = true
            applyPendingPresentation()
        }
        find.documentDidChange()
        onEdit?(textView.string, generation)
        publishCaret()
    }

    var canChooseLineEnding: Bool {
        textView.isEditable && !textView.hasMarkedText() && onEdit != nil
            && textView.undoManager?.isUndoRegistrationEnabled == true
    }

    func chooseLineEnding(_ value: TextDocumentFormat.LineEnding) {
        guard canChooseLineEnding, value != documentFormat.lineEnding, let undo = textView.undoManager else { return }
        textView.breakUndoCoalescing()
        undo.beginUndoGrouping()
        applyLineEnding(value, undo: undo)
        undo.endUndoGrouping()
    }

    private func applyLineEnding(_ value: TextDocumentFormat.LineEnding, undo: UndoManager) {
        let previous = documentFormat.lineEnding
        guard value != previous, let onEdit else { return }
        undo.registerUndo(withTarget: self) { surface in
            guard let undo = surface.textView.undoManager else { return }
            surface.applyLineEnding(previous, undo: undo)
        }
        undo.setActionName("Change Line Endings")
        documentFormat = .init(bom: documentFormat.bom, lineEnding: value, encoding: documentFormat.encoding)
        // Line endings are an edit to the encoded draft. The canonical text,
        // layout, selected ranges and scroll position do not change.
        dismissInlineName()
        dismissArguments()
        lineCommands.inputDidChange()
        let previousGeneration = generation
        generation = UUID(); presentedGeneration = nil
        find.formatDidChange(from: previousGeneration)
        onEdit(textView.string, generation)
    }

    func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
                     range editedRange: NSRange, changeInLength delta: Int) {
        guard !installing, textView.isEditable, editedMask.contains(.editedCharacters),
              editedRange.location != NSNotFound else { return }
        lastEditOffset = min(editedRange.location, textStorage.length)
        lineBookmarks.followEdit(in: editedRange, delta: delta, length: textStorage.length)
        if argumentFields?.followEdit(editedRange, delta: delta, length: textStorage.length) == false {
            dismissArguments()
        }
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        if let argumentFields, textView.selectedRanges.count != 1
            || !argumentFields.contains(textView.selectedRange()) { dismissArguments() }
        if let repeatedOccurrences, textView.selectedRanges.map(\.rangeValue) != repeatedOccurrences.ranges {
            self.repeatedOccurrences = nil
        }
        if let expected = pendingInlineName?.caret ?? textView.inlineName.map({ NSRange(location: $0.offset, length: 0) }),
           textView.selectedRanges.count != 1 || textView.selectedRange() != expected { dismissInlineName() }
        if textView.selectedRanges.count == 1 { revealFoldedText(textView.selectedRange(), explicitly: false) }
        textView.nativeSelectionDidChange()
        lineCommands.selectionDidChange(); find.selectionDidChange(); publishCaret()
        updateBracketHighlights()
    }
    func textView(_ textView: NSTextView, shouldChangeTextIn affectedCharRange: NSRange,
                  replacementString: String?) -> Bool {
        guard let replacementString else { return true }
        let current = textView.string
        guard let affected = Range(affectedCharRange, in: current) else {
            onRejectedEdit?(.invalidReceipt); return false
        }
        let added = replacementString.utf8.count
        guard added <= TextDocumentValue.maximumBytes,
              current.utf8.count - current[affected].utf8.count <= TextDocumentValue.maximumBytes - added else {
            onRejectedEdit?(.tooLarge); return false
        }
        revealFoldedText(affectedCharRange)
        return true
    }

    func textView(_ textView: NSTextView, shouldChangeTextInRanges affectedRanges: [NSValue],
                  replacementStrings: [String]?) -> Bool {
        guard let replacementStrings else { return true }
        guard !affectedRanges.isEmpty, affectedRanges.count == replacementStrings.count else {
            onRejectedEdit?(.invalidReceipt); return false
        }
        if affectedRanges.count == 1 {
            return self.textView(textView, shouldChangeTextIn: affectedRanges[0].rangeValue, replacementString: replacementStrings[0])
        }
        let current = textView.string, limit = TextDocumentValue.maximumBytes
        let ranges = affectedRanges.map(\.rangeValue)
        var end = 0, budget = limit - current.utf8.count, added = 0
        for (range, replacement) in zip(ranges, replacementStrings) {
            guard range.location >= end, let valid = Range(range, in: current) else {
                onRejectedEdit?(.invalidReceipt); return false
            }
            end = NSMaxRange(range)
            budget += current[valid].utf8.count
            let bytes = replacement.utf8.count
            guard bytes <= limit - added else { onRejectedEdit?(.tooLarge); return false }
            added += bytes
        }
        guard added <= budget else { onRejectedEdit?(.tooLarge); return false }
        for range in ranges { revealFoldedText(range) }
        return true
    }

    @discardableResult func present(_ prepared: EditorPreparedPresentation, for expected: UUID) -> Bool {
        guard present(prepared.value, syntax: prepared.syntax, lines: prepared.lines, for: expected) else { return false }
        conflictMarkers = prepared.conflicts.blocks.isEmpty ? nil : prepared.conflicts
        if let marks = prepared.unsavedLines, marks.baselineID == lineChangeBaselineID, showsUnsavedLineChanges {
            unsavedLineChanges = marks
        }
        outlinePresentation = .init(value: prepared.outline, generation: expected, language: prepared.syntaxLanguage,
            opaqueScriptTokens: prepared.opaqueScriptTokens)
        taskComments = prepared.taskComments
        bracketMatches = prepared.bracketMatches
        foldIndex = prepared.folds
        if prepared.syntaxLanguage == textView.indentationLanguage, prepared.schemaID == jsonSchemaForPresentation?.id {
            liveDiagnostics = prepared.diagnostics
        }
        if prepared.syntaxLanguage == textView.indentationLanguage, let preview = prepared.documentPreview,
           let documentPreview, documentPreview.format == preview.format {
            documentPreview.update(preview.value, expected)
        }
        updateDiagnostics()
        updateGutterWidth()
        gutter.needsDisplay = true
        updateBracketHighlights()
        prepareInlineName()
        onOutlineChanged?()
        contextLine = nil
        refreshScrollContext()
        return true
    }

    func presentDiagnostics(_ issues: [EditorDiagnostic], hasMore: Bool = false, for expected: UUID) {
        guard generation == expected, !textView.hasMarkedText() else { return }
        checkedDiagnostics = .init(issues: issues.prefix(24).sorted { $0.offset < $1.offset },
                                   hasMore: hasMore || issues.count > 24)
        updateDiagnostics()
    }

    func selectJSONSchema(_ schema: EditorJSONSchemaSnapshot?) {
        if selectedJSONSchema === schema { return }
        if let schema, let previous = selectedJSONSchema, previous.fileName == schema.fileName,
           previous.text.utf8.elementsEqual(schema.text.utf8) { return }
        selectedJSONSchema = schema
        checkedDiagnostics = nil
        liveDiagnostics = nil
        updateDiagnostics()
        onPresentationOptionsChanged?()
    }

    private func publishDiagnosticsIfChanged() {
        let current = currentReportedIssues
        let presentation = checkedDiagnostics ?? (showsLiveSyntaxIssues ? liveDiagnostics : nil) ?? .init()
        guard current != lastReportedIssues || presentation != visibleDiagnostics else { return }
        lastReportedIssues = current
        visibleDiagnostics = presentation
        onDiagnosticsChanged?(presentation)
    }

    private func updateDiagnostics() {
        publishDiagnosticsIfChanged()
        let visible = visibleDiagnostics.issues
        let source = textView.string as NSString
        guard !visible.isEmpty, source.length > 0 else { textView.diagnosticRanges = []; return }
        textView.diagnosticRanges = visible.compactMap { issue in
            guard (0...source.length).contains(issue.offset) else { return nil }
            // An insertion point has no glyph. Mark the character just before it.
            let anchor = issue.marksPreviousCharacter ? max(0, issue.offset - 1) : issue.offset
            var index = min(anchor, source.length - 1)
            let limit = max(0, index - 12)
            while index > limit, [9, 10, 13, 32].contains(source.character(at: index)) { index -= 1 }
            return source.rangeOfComposedCharacterSequence(at: index)
        }
    }

    func prepareLineChangeBaseline(_ baseline: EditorSavedTextBaseline?) -> EditorSavedTextBaseline? {
        let selected = showsUnsavedLineChanges ? baseline : nil
        if lineChangeBaselineID != selected?.id {
            lineChangeBaselineID = selected?.id
            unsavedLineChanges = nil
        }
        return selected
    }

    func needsLineChangePreparation(for baseline: EditorSavedTextBaseline?) -> Bool {
        lineChangeBaselineID != (showsUnsavedLineChanges ? baseline?.id : nil)
    }

    @discardableResult
    func present(_ value: TextDocumentValue, syntax: TextSyntaxResult,
                 lines: EditorLineIndex, for expected: UUID) -> Bool {
        guard generation == expected, textView.string == value.text,
              lines.length == value.utf16Count, lines.matches(value.text), !textView.hasMarkedText(),
              textView.layoutManager != nil else { return false }
        let tokens: [TextSyntaxToken]
        switch syntax { case .tokens(let values): tokens = values; case .plain: tokens = [] }
        guard tokens.count <= TextSyntax.maximumTokens,
              tokens.allSatisfy({ $0.range.location >= 0 && $0.range.length > 0
                  && $0.range.location <= value.utf16Count
                  && $0.range.length <= value.utf16Count - $0.range.location }) else { return false }
        var end = 0
        for token in tokens {
            guard token.range.location >= end else { return false }
            end = NSMaxRange(token.range)
        }
        clearStyling()
        // Retain the bounded, ordered token map, but install native attributes
        // only around the viewport. Styling must not rebuild57,000 ranges on
        // the main actor on each edit or carry them through a distant scroll.
        syntaxTokens = tokens
        lineIndex = lines; fallbackLineIndex = lines; styleRangeCount = tokens.count; presentedGeneration = expected
        lineBookmarks.align(to: lines)
        refreshVisibleStyling()
        updateGutterWidth()
        gutter.needsDisplay = true
        if showsMinimap {
            minimap.refreshContent(gitMarks: gitHeadLineChanges)
        }
        publishCaret()
        return true
    }

    func setWrapping(_ enabled: Bool) {
        guard enabled != wrapsLines else { return }
        let selection = textView.selectedRange()
        wrapsLines = enabled
        scrollView.hasHorizontalScroller = !enabled
        textView.isHorizontallyResizable = !enabled
        textView.autoresizingMask = enabled ? [.width] : []
        textView.textContainer?.widthTracksTextView = enabled
        textView.textContainer?.containerSize = .init(width: enabled ? max(1, scrollView.contentSize.width) : CGFloat.greatestFiniteMagnitude,
                                                       height: CGFloat.greatestFiniteMagnitude)
        if enabled { textView.setFrameSize(.init(width: max(1, scrollView.contentSize.width), height: textView.frame.height)) }
        textView.setSelectedRange(selection)
        textView.needsDisplay = true; gutter.needsDisplay = true
        refreshVisibleStyling()
    }
    func setPointSize(_ size: CGFloat) {
        guard size.isFinite, (10...48).contains(size) else { return }
        requestedPointSize = size; pointSizePending = size; tabPresentationPending = true
        applyPendingPresentation()
    }

    func applyInterfaceSize(_ size: InterfaceSize) {
        setPointSize(CGFloat(basePointSize) * size.scale)
        find.applyInterfaceScale(size.scale)
    }

    var showsWhitespaceMarks: Bool { whitespaceMarksOverride ?? defaultWhitespaceMarks }

    func setWhitespaceMarks(_ visible: Bool) {
        whitespaceMarksOverride = visible
        textView.showsWhitespaceMarks = visible
    }

    /// Shared presentation for editable, read-only and comparison text. None of
    /// these choices changes characters, document format, generation or Undo.
    func applyEditorPreferences(_ value: EditorPreferences, pointSize: CGFloat, applyWrapping: Bool = true) {
        if showsScrollContext != value.showsScrollContext {
            showsScrollContext = value.showsScrollContext
            contextLine = nil
            refreshScrollContext()
        }
        if applyWrapping { setWrapping(value.wrapsLines) }
        setLineNumbers(value.showsLineNumbers)
        textView.highlightsCurrentLine = value.highlightsCurrentLine
        textView.showsIndentGuides = value.showsIndentGuides
        showsMatchingBrackets = value.showsMatchingBrackets
        updateBracketHighlights()
        if showsLiveSyntaxIssues != value.showsLiveSyntaxIssues {
            showsLiveSyntaxIssues = value.showsLiveSyntaxIssues
            liveDiagnostics = nil
            onPresentationOptionsChanged?()
            updateDiagnostics()
        }
        defaultWhitespaceMarks = value.showsWhitespaceMarks
        textView.showsWhitespaceMarks = showsWhitespaceMarks
        if showsUnsavedLineChanges != value.showsUnsavedLineChanges {
            showsUnsavedLineChanges = value.showsUnsavedLineChanges
            if !showsUnsavedLineChanges { _ = prepareLineChangeBaseline(nil) }
        }
        basePointSize = value.basePointSize
        fontFamily = value.fontFamily
        setPointSize(pointSize)
        find.applyInterfaceScale(pointSize / CGFloat(value.basePointSize))
        indentationDefaults = value.indentation
        matchesFileIndentationByDefault = value.matchesFileIndentation
        applyIndentation()
        textView.indentsJSONBlocks = value.indentsJSONBlocks
        textView.indentsCodeBlocks = value.indentsCodeBlocks
        textView.completesJSONBrackets = value.completesJSONBrackets
        textView.completesJSONQuotes = value.completesJSONQuotes
        textView.completesCodeBrackets = value.completesCodeBrackets
        textView.completesCodeQuotes = value.completesCodeQuotes
        textView.showsInlineNames = value.showsInlineNames
        if !value.showsInlineNames { dismissInlineName() }
        textView.backspaceUnindents = value.backspaceUnindents
        setSyntaxPalette(value.palette)
        textView.findHighlightColor = value.findHighlightColor.nativeColor
        appearance = value.theme.appearance.nativeOverride
        textView.drawsBackground = value.theme != .followApp
        textView.backgroundColor = .textBackgroundColor
    }
    var indentationPreferences: EditorIndentationPreferences { textView.indentationPreferences }
    var usesProjectIndentation: Bool { projectIndentation != nil }
    var usesDetectedIndentation: Bool {
        projectIndentation == nil && detectedFileIndentation != nil && (indentationChoice == .matchFile
            || indentationChoice == .settings && matchesFileIndentationByDefault)
    }
    func chooseIndentation(_ choice: EditorIndentationChoice) {
        guard choice != .matchFile || detectedFileIndentation != nil else { return }
        projectIndentation = nil
        indentationChoice = choice
        applyIndentation()
    }
    func useProjectIndentation(_ insertion: EditorIndentationPreferences.Insertion?, size: Int?, tabWidth: Int?) -> Bool {
        let insertion = insertion ?? indentationDefaults.insertion
        let columns = size ?? (insertion == .tabs ? tabWidth : nil) ?? indentationDefaults.columns
        let tabColumns = tabWidth ?? columns
        guard EditorIndentationPreferences.supportedColumns.contains(columns),
              EditorIndentationPreferences.supportedColumns.contains(tabColumns) else {
            return false
        }
        projectIndentation = (insertion, columns, tabColumns)
        indentationChoice = .settings
        applyIndentation()
        return true
    }
    private func applyIndentation() {
        let style = usesDetectedIndentation ? detectedFileIndentation : indentationChoice.style
        var value = style?.apply(to: indentationDefaults) ?? indentationDefaults
        if let projectIndentation {
            value.insertion = projectIndentation.insertion
            value.columns = projectIndentation.columns
            value.tabColumns = projectIndentation.tabColumns == value.columns ? nil : projectIndentation.tabColumns
        }
        guard value.isValid else { return }
        if textView.indentationPreferences != value {
            textView.indentationPreferences = value
            tabPresentationPending = true
            applyPendingPresentation()
        }
        onIndentationChanged?()
    }
    private func applyPendingPresentation() {
        guard !installing, !applyingPendingPresentation, !textView.hasMarkedText(),
              pointSizePending != nil || tabPresentationPending else { return }
        applyingPendingPresentation = true
        defer { applyingPendingPresentation = false }
        let manager = textView.undoManager
        let registrationWasEnabled = manager?.isUndoRegistrationEnabled == true
        if registrationWasEnabled { manager?.disableUndoRegistration() }
        defer { if registrationWasEnabled { manager?.enableUndoRegistration() } }
        var viewport: EditorScrollAnchor?
        let horizontalOffset = scrollView.contentView.bounds.minX
        if let size = pointSizePending {
            pointSizePending = nil
            let font = resolvedFont(ofSize: size)
            if textView.font != font {
                viewport = scrollAnchor()
                textView.font = font
                textView.typingAttributes[.font] = font
                updateGutterWidth(); gutter?.needsDisplay = true; refreshVisibleStyling()
            }
        }
        if tabPresentationPending,
           EditorTabPresentation.apply(columns: CGFloat(textView.indentationPreferences.tabStopColumns), to: self) == .applied {
            tabPresentationPending = false
            refreshVisibleStyling()
        }
        if let viewport { scroll(to: viewport, horizontalOffset: horizontalOffset) }
    }
    func setLineNumbers(_ enabled: Bool) {
        guard enabled != showsLineNumbers else { return }
        showsLineNumbers = enabled
        scrollView.rulersVisible = enabled
        updateGutterWidth()
        gutter.needsDisplay = true
    }
    func setSyntaxPalette(_ value: EditorSyntaxPalette) {
        guard value != syntaxPalette else { return }
        syntaxPalette = value
        visibleStyleRangeCount = 0
        refreshVisibleStyling()
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        visibleStyleRangeCount = 0
        refreshVisibleStyling()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, onWindowAttachment != nil else { return }
        Task { @MainActor [weak self] in self?.onWindowAttachment?() }
    }

    override func layout() {
        super.layout()
        updateGutterWidth()
    }
    private func updateGutterWidth() {
        guard gutter != nil else { return }
        // Fit the largest displayed line number using the actual scaled font.
        // Keep its last known width while a newer line index is preparing.
        let digits = max(2, String(lineIndex?.starts.count ?? 1).count)
        let font = NSFont.monospacedDigitSystemFont(ofSize: max(10, (textView.font?.pointSize ?? 13) - 2), weight: .regular)
        let measured = (String(repeating: "8", count: digits) as NSString).size(withAttributes: [.font: font]).width
        let padding = ceil(max(8, font.pointSize * 0.65))
        let fitted = ceil(measured + padding * 2 + foldGutterWidth)
        let thickness = lineIndex == nil ? max(gutter.ruleThickness, fitted) : fitted
        if abs(gutter.ruleThickness - thickness) > 0.5 { gutter.ruleThickness = thickness }
    }
    func showFind() { find.perform(.showFindInterface) }
    var canGoToLine: Bool { lineIndex != nil && !textView.hasMarkedText() }
    var canGoToLastEdit: Bool { canGoToLine && textView.isEditable && lastEditOffset != nil }

    var bookmarkCaretLine: Int? {
        guard canGoToLine, textView.isEditable, textView.selectedRanges.count == 1 else { return nil }
        return lineIndex?.location(at: textView.selectedRange().location)?.line
    }

    var bookmarkedLines: [Int] {
        guard let lineIndex, canGoToLine, textView.isEditable else { return [] }
        return lineBookmarks.lines(in: lineIndex)
    }

    func hasBookmark(on line: Int) -> Bool {
        lineIndex?.start(ofLine: line).map(lineBookmarks.contains) == true
    }

    func toggleBookmarkAtCaret() -> Bool {
        guard let line = bookmarkCaretLine, let offset = lineIndex?.start(ofLine: line), lineBookmarks.toggle(offset) else { return false }
        gutter.needsDisplay = true
        return true
    }

    func bookmarkLine(toward direction: EditorJumpDirection) -> Int? {
        guard let current = bookmarkCaretLine else { return nil }
        let lines = bookmarkedLines
        let target = direction == .next ? lines.first { $0 > current } ?? lines.first : lines.last { $0 < current } ?? lines.last
        return target == current ? nil : target
    }

    func selectionStructure() -> EditorSelectionStructure {
        let selection = textView.selectedRange()
        let word = selection.length == 0 ? rangeOfWord(at: selection) : nil
        let current = outlinePresentation?.generation == generation
            && outlinePresentation?.language == textView.indentationLanguage && presentedGeneration == generation
        return .init(word: word, tokens: current ? syntaxTokens : [], scopes: current ? outlinePresentation?.value.scopes ?? [] : [],
            language: textView.indentationLanguage)
    }

    private func rangeOfWord(at selection: NSRange) -> NSRange {
        textView.selectionRange(forProposedRange: selection, granularity: .selectByWord)
    }

    func occurrenceSeed() -> (query: String, wholeWord: Bool)? {
        guard textView.isEditable, !textView.hasMarkedText(), textView.selectedRanges.count == 1 else { return nil }
        let selection = textView.selectedRange()
        guard selection.length <= 256 else { return nil }
        let word = rangeOfWord(at: .init(location: selection.location, length: 0))
        let chosen = selection.length == 0 ? word : selection
        let text = textView.string
        guard chosen.length > 0, chosen.length <= 256, let range = Range(chosen, in: text) else { return nil }
        let query = String(text[range])
        guard query.rangeOfCharacter(from: .newlines) == nil,
              query.rangeOfCharacter(from: CharacterSet.whitespaces.inverted) != nil else { return nil }
        return (query, chosen == word)
    }

    var currentOutlineForSymbols: OutlinePresentation? {
        guard let outlinePresentation, outlinePresentation.generation == generation,
              outlinePresentation.language == textView.indentationLanguage, outlinePresentation.value.availability == .ready,
              presentedGeneration == generation, !textView.hasMarkedText() else { return nil }
        return outlinePresentation
    }

    var currentOutlineItem: EditorDocumentOutline.Entry? {
        guard let outline = currentOutlineForSymbols?.value, textView.selectedRanges.count == 1 else { return nil }
        let caret = textView.selectedRange().location
        guard let line = lineIndex?.location(at: caret)?.line else { return nil }
        return outline.entries.last { $0.line == line && $0.offset <= caret }
            ?? outline.scope(containing: .init(location: caret, length: 0))?.entry
    }

    func pythonDocstringScope() -> EditorDocumentOutline.Scope? {
        guard lineCommands.canPerform, let outline = currentOutlineForSymbols, outline.language == .python,
              let lines = lineIndex, textView.selectedRange().length == 0, let source = textView.textStorage?.mutableString
        else { return nil }
        let caret = textView.selectedRange().location
        return outline.value.scopes.last { $0.pythonDocstring(at: caret, in: source, lines: lines) != nil }
    }

    var currentTaskComments: EditorTaskComments? {
        guard presentedGeneration == generation, outlinePresentation?.language == textView.indentationLanguage,
              !textView.hasMarkedText() else { return nil }
        return taskComments
    }

    var currentReportedIssues: EditorDiagnostics? {
        guard !textView.hasMarkedText() else { return nil }
        if let checkedDiagnostics { return checkedDiagnostics }
        guard showsLiveSyntaxIssues, presentedGeneration == generation,
              outlinePresentation?.language == textView.indentationLanguage else { return nil }
        return liveDiagnostics
    }

    private var selectedXMLTag: (scope: EditorDocumentOutline.Scope, selection: NSRange)? {
        guard let outlinePresentation, outlinePresentation.generation == generation,
              outlinePresentation.language == .xml, textView.indentationLanguage == .xml,
              presentedGeneration == generation, !textView.hasMarkedText(), textView.selectedRanges.count == 1 else { return nil }
        let selection = textView.selectedRange()
        guard let scope = outlinePresentation.value.scopes.first(where: { $0.tags?.counterpart(at: selection.location) != nil })
        else { return nil }
        return (scope, selection)
    }

    var matchingTagOffset: Int? {
        guard let tag = selectedXMLTag, tag.selection.length <= 1 else { return nil }
        return tag.scope.tags?.counterpart(at: tag.selection.location)
    }

    var selectedXMLTagRename: EditorMarkupSyntax.TagRename? {
        guard textView.isEditable, let tag = selectedXMLTag else { return nil }
        return .init(scope: tag.scope, selection: tag.selection)
    }

    private var outlineSelection: (outline: EditorDocumentOutline, range: NSRange)? {
        guard let outline = currentOutlineForSymbols, let length = lineIndex?.length,
              textView.selectedRanges.count == 1 else { return nil }
        let selection = textView.selectedRange()
        guard selection.location >= 0, selection.location <= length,
              selection.length <= length - selection.location else { return nil }
        return (outline.value, selection)
    }

    var currentSearchScope: (name: String, range: NSRange)? {
        guard let selection = outlineSelection, let length = lineIndex?.length,
              let scope = selection.outline.scope(containing: selection.range) else { return nil }
        let start = scope.entry.offset, end = min(length, scope.end)
        guard start >= 0, end > start else { return nil }
        return (scope.entry.title, .init(location: start, length: end - start))
    }

    var enclosingOutlineEntry: EditorDocumentOutline.Entry? {
        guard let selection = outlineSelection else { return nil }
        return selection.outline.scope(containing: selection.range, includesStart: false)?.entry
    }

    func adjacentOutlineEntry(toward direction: EditorJumpDirection) -> EditorDocumentOutline.Entry? {
        guard let selection = outlineSelection else { return nil }
        switch direction {
        case .previous:
            return selection.outline.entries.last { $0.offset < selection.range.location }
        case .next:
            let minimum = selection.range.location + max(1, selection.range.length)
            return selection.outline.entries.first { $0.offset >= minimum }
        }
    }

    var canFindDeclaration: Bool {
        guard let outlinePresentation = currentOutlineForSymbols,
              textView.selectedRanges.count == 1, canGoToLine else { return false }
        return outlinePresentation.value.entries.contains { $0.kind.isDeclaration }
    }

    var canFollowYAMLAlias: Bool {
        selectedYAMLReferenceIndex.map { syntaxTokens[$0].kind == .yamlAlias } == true
    }
    var canFindYAMLAliases: Bool { selectedYAMLReferenceIndex != nil }

    var hasLocalBazelLabelAtCaret: Bool {
        guard textView.indentationLanguage == .starlark, presentedGeneration == generation, canGoToLine,
              textView.selectedRanges.count == 1, textView.selectedRange().length == 0,
              let source = textView.textStorage?.mutableString else { return false }
        let caret = textView.selectedRange().location
        let index = firstSyntaxToken(endingAfter: caret)
        guard syntaxTokens.indices.contains(index), NSLocationInRange(caret, syntaxTokens[index].range) else { return false }
        return EditorStarlarkOutline.localLabel(in: source, token: syntaxTokens[index]) != nil
    }

    private var selectedYAMLReferenceIndex: Int? {
        guard textView.indentationLanguage == .yaml, presentedGeneration == generation,
              canGoToLine, textView.selectedRanges.count == 1 else { return nil }
        let selection = textView.selectedRange()
        let next = firstSyntaxToken(endingAfter: selection.location)
        return [next, next - 1].first { index in
            guard syntaxTokens.indices.contains(index),
                  syntaxTokens[index].kind == .yamlAlias || syntaxTokens[index].kind == .yamlAnchor else { return false }
            let token = syntaxTokens[index].range
            return token.location <= selection.location && NSMaxRange(selection) <= NSMaxRange(token)
        }
    }

    func selectedYAMLAnchor() -> NSRange? {
        guard let index = selectedYAMLReferenceIndex, let source = textView.textStorage?.mutableString else { return nil }
        return EditorYAMLSyntax.anchor(forAlias: index, in: source, tokens: syntaxTokens)
    }

    func yamlAliasQuery() -> EditorYAMLSyntax.AliasQuery? {
        guard let reference = selectedYAMLReferenceIndex else { return nil }
        return .init(text: textView.string, tokens: syntaxTokens, reference: reference)
    }

    var canShowCallParameters: Bool {
        let language = textView.indentationLanguage
        guard EditorCallParameterQuery.supports(language), presentedGeneration == generation, canGoToLine,
              textView.selectedRanges.count == 1, textView.selectedRange().length == 0,
              !textView.hasMarkedText(), let outline = currentOutlineForSymbols?.value, outline.availability == .ready else { return false }
        return outline.entries.contains { entry in
            entry.kind == .function && (entry.parametersOffset != nil || language == .powershell && entry.bodyOpening != nil)
        }
    }

    func callParameterQuery() -> EditorCallParameterQuery? {
        guard canShowCallParameters, let outline = currentOutlineForSymbols?.value else { return nil }
        return .init(text: textView.string, tokens: syntaxTokens, outline: outline,
            language: textView.indentationLanguage, caret: textView.selectedRange().location)
    }

    var canFillArguments: Bool {
        guard EditorCallParameterQuery.supportsArgumentTemplates(textView.indentationLanguage),
              lineCommands.canPerform, canShowCallParameters else { return false }
        return currentEmptyArguments() != nil
    }

    private func currentEmptyArguments() -> NSRange? {
        guard let source = textView.textStorage?.mutableString else { return nil }
        let caret = textView.selectedRange().location
        if textView.indentationLanguage == .powershell {
            guard let lineIndex, let target = EditorPowerShellSyntax.emptyCommand(in: source, at: caret, lines: lineIndex),
                  isCode(target.command) else { return nil }
            return target.arguments
        }
        guard let range = EditorArgumentTemplate.emptyInterior(at: caret, in: source),
              isCode(.init(location: range.location - 1, length: range.length + 2)) else { return nil }
        return range
    }

    @discardableResult func dismissArguments() -> Bool {
        let active = argumentFields != nil
        argumentFields = nil
        return active
    }

    private func stepArgument(forward: Bool) -> Bool {
        guard lineCommands.canPerform, var fields = argumentFields, fields.contains(textView.selectedRange()) else {
            dismissArguments()
            return false
        }
        let next = fields.step(forward: forward)
        argumentFields = next.finished ? nil : fields
        textView.setSelectedRange(next.selection)
        textView.scrollRangeToVisible(next.selection)
        return true
    }

    func applyArguments(_ template: EditorArgumentTemplate, to range: NSRange, generation expected: UUID) -> Bool {
        guard generation == expected, textView.indentationLanguage == template.language, canFillArguments,
              let storage = textView.textStorage, currentEmptyArguments() == range
        else { return false }
        let count = template.text.utf16.count
        let length = storage.length - range.length + count
        dismissArguments()
        textView.breakUndoCoalescing()
        textView.insertText(template.text, replacementRange: range)
        textView.breakUndoCoalescing()
        let inserted = NSRange(location: range.location, length: count)
        guard generation != expected, storage.length == length,
              storage.mutableString.substring(with: inserted).utf16.elementsEqual(template.text.utf16) else { return false }
        textView.undoManager?.setActionName("Fill \(template.language.title) Call Arguments")
        let fields = template.positions(startingAt: range.location)
        argumentFields = fields
        textView.setSelectedRange(fields.current)
        textView.scrollRangeToVisible(fields.current)
        return true
    }

    func codeNameIndex() -> EditorCodeNameSearch.Index? {
        guard canGoToLine, let outline = currentOutlineForSymbols, EditorCodeNameSearch.supports(outline.language),
              let lines = lineIndex else { return nil }
        return .init(language: outline.language, tokens: syntaxTokens, lines: lines)
    }

    func codeNameSearch() -> EditorCodeNameSearch? {
        guard textView.selectedRanges.count == 1, let index = codeNameIndex(), let source = textView.textStorage?.mutableString,
              let range = EditorCodeNameSearch.identifier(in: source, at: textView.selectedRange(), language: index.language, tokens: index.tokens),
              isCode(range) else { return nil }
        return .init(language: index.language, origin: range, tokens: index.tokens, lines: index.lines)
    }

    func codeNamesInScope() -> EditorCodeNameSearch.ScopeSelection? {
        guard let prepared = currentOutlineForSymbols, let selected = codeNameSearch(), let source = textView.textStorage?.mutableString,
              !syntaxTokens.contains(where: { $0.kind == .keyword && NSIntersectionRange(selected.origin, $0.range).length > 0 }),
              let scope = prepared.value.scope(containing: selected.origin), scope.entry.kind == .function else { return nil }
        let query: EditorCodeNameSearch
        switch prepared.language {
        case .swift, .python, .go, .kotlin: query = selected
        case .lua:
            guard prepared.value.availability == .ready, scope.entry.parametersOffset != nil,
                  !syntaxTokens.contains(where: { $0.kind == .literal && NSIntersectionRange(selected.origin, $0.range).length > 0 }) else { return nil }
            query = selected
        case .c, .cpp:
            guard EditorCFamilySyntax.admitsNameSelection(start: scope.entry.offset, end: scope.end,
                in: source, tokens: syntaxTokens, checksLambdas: prepared.language == .cpp) else { return nil }
            query = selected
        case .javascript, .typescript:
            // Use the same structural tokens as the outline. The color
            // lexer alone cannot distinguish every regex literal from division.
            guard let opaque = prepared.opaqueScriptTokens,
                  !opaque.contains(where: { NSIntersectionRange(selected.origin, $0.range).length > 0 }) else { return nil }
            query = .init(language: selected.language, origin: selected.origin, tokens: opaque, lines: selected.lines)
        default: return nil
        }
        if prepared.language == .python, scope.pythonDefinition?.firstStatement == nil { return nil }
        return query.scoped(to: scope, in: prepared.value, source: source)
    }

    func matchingDeclarations() -> [EditorDocumentOutline.Match] {
        guard canFindDeclaration, let prepared = currentOutlineForSymbols, let lines = lineIndex else { return [] }
        let selection = textView.selectedRange(), source = textView.string as NSString
        let usesReceiver = prepared.language == .python || prepared.language == .swift
        let rust = prepared.language == .rust
        let identifier = usesReceiver || rust
            ? EditorCodeNameSearch.identifier(in: source, at: selection, language: prepared.language) : nil
        let rustMatches = rust ? identifier.flatMap {
            prepared.value.receiverDeclarations(for: $0, in: source, lines: lines, language: .rust, tokens: syntaxTokens)
        } : nil
        let range: NSRange? = if usesReceiver || rustMatches != nil { identifier }
            else { selection.length == 0 ? rangeOfWord(at: selection) : selection }
        guard let range else { return [] }
        guard (1...180).contains(range.length), range.location >= 0, range.location <= source.length - range.length,
              isCode(range) else { return [] }
        let name = source.substring(with: range)
        let scoped = rustMatches ?? prepared.value.receiverDeclarations(for: range, in: source, lines: lines,
            language: prepared.language, tokens: syntaxTokens)
        let declarations = scoped ?? prepared.value.entries.filter { $0.kind.isDeclaration && $0.title.utf16.elementsEqual(name.utf16) }
        return declarations.map { entry in
            let end = lines.start(ofLine: entry.line + 1) ?? lines.length
            let preview = source.substring(with: .init(location: entry.offset, length: min(180, end - entry.offset)))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return .init(entry: entry, preview: preview)
        }
    }

    var canCompleteLocalName: Bool {
        canFindDeclaration && textView.isEditable && textView.selectedRange().length == 0
    }

    var snippetInsertionIsAvailable: Bool {
        guard lineCommands.canPerform, presentedGeneration == generation, let lineIndex,
              let storage = textView.textStorage else { return false }
        let selection = textView.selectedRange()
        guard selection.length == 0, let line = lineIndex.location(at: selection.location)?.line,
              let start = lineIndex.start(ofLine: line) else { return false }
        let end = lineIndex.start(ofLine: line + 1).map { $0 - 1 } ?? lineIndex.length
        let tokenIndex = firstSyntaxToken(endingAfter: selection.location)
        if syntaxTokens.indices.contains(tokenIndex), NSLocationInRange(selection.location, syntaxTokens[tokenIndex].range),
           [.comment, .string].contains(syntaxTokens[tokenIndex].kind) { return false }
        return EditorCodeSnippet.blankIndent(in: storage.mutableString, line: .init(location: start, length: end - start)) != nil
    }

    func nameCompletionInput() -> NameCompletionInput? {
        guard textView.isEditable, canGoToLine, textView.selectedRanges.count == 1, textView.selectedRange().length == 0,
              let outline = currentOutlineForSymbols, let lines = lineIndex else { return nil }
        let caret = textView.selectedRange(), source = textView.string as NSString
        let member = (outline.language == .python || outline.language == .swift)
            ? EditorCodeNameSearch.identifier(in: source, at: caret, language: outline.language) : nil
        let scopedMembers = member.flatMap {
            outline.value.receiverDeclarations(for: $0, in: source, lines: lines, language: outline.language,
                tokens: syntaxTokens, matchingPrefix: true)
        }
        let range = (scopedMembers == nil ? nil : member) ?? textView.rangeForUserCompletion
        guard (1...180).contains(range.length), range.location >= 0, range.location <= source.length - range.length,
              NSMaxRange(range) == caret.location, isCode(range) else { return nil }
        let end = NSMaxRange(range)
        if end < source.length, let following = source.substring(with: source.rangeOfComposedCharacterSequence(at: end)).unicodeScalars.first,
           EditorDocumentOutline.isIdentifierContinuation(following, language: outline.language) { return nil }
        return .init(prefix: source.substring(with: range), range: range, generation: generation, language: outline.language,
                     scopedMembers: scopedMembers)
    }

    func nameCompletion(allowsAbbreviations: Bool = true) -> NameCompletion? {
        guard let input = nameCompletionInput(), let outline = currentOutlineForSymbols else { return nil }
        let entries = outline.value.completions(for: input.prefix, language: input.language, near: NSMaxRange(input.range),
            allowsAbbreviations: allowsAbbreviations, among: input.scopedMembers)
        return entries.isEmpty ? nil : .init(input: input, entries: entries)
    }

    func completeLocalName(_ entry: EditorDocumentOutline.Entry, with request: NameCompletion) -> Bool {
        request.entries.contains(entry) && applyNameCompletion(entry.title, using: request.input)
    }

    func applyNameCompletion(_ name: String, using input: NameCompletionInput) -> Bool {
        guard let current = nameCompletionInput(), current.generation == input.generation, current.language == input.language,
              current.range == input.range, current.prefix.utf16.elementsEqual(input.prefix.utf16),
              current.scopedMembers == input.scopedMembers else { return false }
        textView.breakUndoCoalescing()
        textView.insertText(name, replacementRange: input.range)
        textView.breakUndoCoalescing()
        guard generation != input.generation else { return false }
        textView.undoManager?.setActionName("Complete Name")
        return true
    }

    private func requestInlineName() {
        guard argumentFields == nil else { return }
        pendingInlineName = (generation, textView.selectedRange())
        if presentedGeneration == generation { prepareInlineName() }
    }

    private func prepareInlineName() {
        guard let pending = pendingInlineName else { return }
        pendingInlineName = nil
        guard textView.showsInlineNames, pending.generation == generation, pending.caret == textView.selectedRange(),
              window?.isKeyWindow == true, window?.attachedSheet == nil, window?.firstResponder === textView,
              let request = nameCompletion(allowsAbbreviations: false),
              request.input.prefix.utf16.count >= 3, request.entries.count == 1,
              let entry = request.entries.first, entry.title.utf8.allSatisfy({ $0 < 128 }),
              let storage = textView.textStorage, (0...storage.length).contains(pending.caret.location),
              pending.caret.location == storage.length
                || storage.mutableString.character(at: pending.caret.location) == 10 else { return }
        offeredInlineName = (entry, request)
        textView.inlineName = .init(suffix: String(entry.title.dropFirst(request.input.prefix.count)), offset: pending.caret.location)
    }

    @discardableResult func dismissInlineName() -> Bool {
        let active = pendingInlineName != nil || offeredInlineName != nil
        pendingInlineName = nil; offeredInlineName = nil; textView.inlineName = nil
        return active
    }

    private func acceptInlineName() -> Bool {
        let visible = textView.hasVisibleInlineName
        let suggestion = offeredInlineName
        dismissInlineName()
        guard visible, let suggestion, generation == suggestion.request.input.generation else { return false }
        _ = completeLocalName(suggestion.entry, with: suggestion.request)
        return true
    }

    private func isCode(_ range: NSRange) -> Bool {
        var index = firstSyntaxToken(endingAfter: range.location)
        while index < syntaxTokens.count, syntaxTokens[index].range.location < NSMaxRange(range) {
            let kind = syntaxTokens[index].kind
            if kind == .string || kind == .comment { return false }
            index += 1
        }
        return true
    }
    @discardableResult
    func goToLine(_ line: Int, generation expected: UUID, remembersLocation: Bool = true) -> Bool {
        guard let start = lineIndex?.start(ofLine: line) else { return false }
        return goToTextOffset(start, generation: expected, remembersLocation: remembersLocation)
    }

    @discardableResult
    func goTo(_ address: EditorLineAddress, generation expected: UUID, remembersLocation: Bool = true) -> Bool {
        guard let offset = lineIndex?.offset(at: address) else { return false }
        return goToTextOffset(offset, generation: expected, remembersLocation: remembersLocation)
    }

    func goToLastEdit() {
        guard canGoToLastEdit, let offset = lastEditOffset else { return }
        _ = goToTextOffset(offset, generation: generation)
    }

    func unsavedChangeLine(toward direction: EditorJumpDirection) -> Int? {
        guard canGoToLine, textView.selectedRanges.count == 1,
              let line = lineIndex?.location(at: textView.selectedRange().location)?.line,
              let target = unsavedLineChanges?.line(from: line - 1, toward: direction) else { return nil }
        return target + 1
    }

    var selectedUnsavedLine: Int? {
        guard canGoToLine, textView.selectedRanges.count == 1,
              let line = lineIndex?.location(at: textView.selectedRange().location)?.line,
              unsavedLineChanges?.mark(at: line - 1) != nil else { return nil }
        return line
    }

    func unsavedLineAnchor(_ line: Int) -> (NSView, NSRect) {
        if !gutter.isHiddenOrHasHiddenAncestor, let rect = gutter.changeRect(at: line) { return (gutter, rect) }
        return (scrollView, .init(x: 0, y: scrollView.isFlipped ? 10 : scrollView.bounds.maxY - 10, width: 1, height: 1))
    }

    @discardableResult func goToTextOffset(_ offset: Int, generation expected: UUID, remembersLocation: Bool = true) -> Bool {
        goToTextRange(.init(location: offset, length: 0), generation: expected, remembersLocation: remembersLocation)
    }

    @discardableResult func goToTextRange(_ range: NSRange, generation expected: UUID, remembersLocation: Bool = true) -> Bool {
        guard generation == expected, !textView.hasMarkedText(), let lineIndex,
              lineIndex.matches(textView.string), (0...lineIndex.length).contains(range.location),
              (0...(lineIndex.length - range.location)).contains(range.length) else { return false }
        revealNavigationSelection(range, remembersLocation: remembersLocation)
        return true
    }

    func goToDiagnostic(_ issue: EditorDiagnostic, generation expected: UUID, firstProperty: Bool = false) -> Bool {
        // An explicitly checked diagnostic already owns an offset in this draft.
        // It can arrive before the independent outline and line preparation.
        guard generation == expected, !textView.hasMarkedText(), issues.contains(issue),
              let offset = firstProperty ? issue.firstProperty?.offset : issue.offset,
              let storage = textView.textStorage, (0...storage.length).contains(offset) else { return false }
        revealNavigationSelection(.init(location: offset, length: 0))
        return true
    }

    func repairDiagnostic(_ issue: EditorDiagnostic, generation expected: UUID, reveal: Bool) {
        guard let window, window.isKeyWindow, window.isVisible, window.attachedSheet == nil,
              textView.isEditable, generation == expected, currentReportedIssues?.issues.contains(issue) == true,
              let repair = issue.repair(in: textView.indentationLanguage) else { return }
        if reveal {
            guard goToDiagnostic(issue, generation: expected) else { return }
        } else if !window.makeFirstResponder(textView) { return }
        lineCommands.performCurrent(repair.command, generation: expected)
    }

    @discardableResult func goToVisibleScope() -> Bool {
        guard let context = scrollContext, let entry = context.scopes.last,
              window?.attachedSheet == nil, !textView.hasMarkedText() else { return false }
        return goToTextOffset(entry.offset, generation: context.generation)
    }

    func setEditingLanguage(_ language: TextSyntaxLanguage) {
        guard textView.indentationLanguage != language else { return }
        dismissInlineName()
        dismissArguments()
        lineCommands.inputDidChange()
        textView.indentationLanguage = language
        checkedDiagnostics = nil
        liveDiagnostics = nil
        updateDiagnostics()
        foldIndex = nil
        revealAllCodeBlocks()
        updateGutterWidth()
        gutter.needsDisplay = true
        find.outlineLanguageDidChange()
        updateBracketHighlights()
        contextLine = nil
        refreshScrollContext()
    }

    func revealNavigationSelection(_ range: NSRange, remembersLocation: Bool = true) {
        let origin = remembersLocation ? navigationPosition() : nil
        let expected = generation
        revealFoldedText(range)
        textView.setSelectedRange(range)
        textView.scrollRangeToVisible(range)
        _ = window?.makeFirstResponder(textView)
        publishCaret()
        if let origin, generation == expected, navigationPosition() != origin {
            if let onNavigationJump { onNavigationJump(origin) }
            else { jumps.record(origin) }
        }
    }

    func canVisitTextLocation(_ direction: EditorJumpDirection) -> Bool {
        guard let window, window.isKeyWindow, window.attachedSheet == nil, canGoToLine,
              (window.firstResponder as? NSTextView)?.hasMarkedText() != true,
              textView.selectedRanges.count == 1 else { return false }
        return jumps.hasLocation(direction)
    }

    func visitTextLocation(_ direction: EditorJumpDirection) {
        guard canVisitTextLocation(direction), let position = navigationPosition(),
              let destination = jumps.visit(direction, leaving: position) else { return }
        restoreNavigationPosition(destination)
    }

    func canRestoreNavigationPosition(_ position: EditorNavigationPosition) -> Bool {
        guard let lineIndex, !textView.hasMarkedText() else { return false }
        let range = position.selection
        return range.location >= 0 && range.location <= lineIndex.length
            && range.length >= 0 && range.length <= lineIndex.length - range.location
    }

    func restoreNavigationPosition(_ destination: EditorNavigationPosition) {
        guard canRestoreNavigationPosition(destination) else { return }
        _ = window?.makeFirstResponder(textView)
        revealFoldedText(destination.selection)
        textView.setSelectedRange(destination.selection)
        textView.scrollRangeToVisible(destination.selection)
        if let anchor = destination.anchor { scroll(to: anchor, horizontalOffset: destination.origin.x) }
        else { restoreViewportOrigin(destination.origin) }
        publishCaret()
    }

    func navigationPosition() -> EditorNavigationPosition? {
        guard canGoToLine, textView.selectedRanges.count == 1 else { return nil }
        return .init(selection: textView.selectedRange(), anchor: scrollAnchor(), origin: scrollView.contentView.bounds.origin)
    }

    func hideFind() { find.perform(.hideFindInterface) }

    var canSelectNextOccurrence: Bool {
        guard let window, window.isKeyWindow, window.attachedSheet == nil, window.firstResponder === textView,
              textView.isEditable, !textView.hasMarkedText(), canGoToLine else { return false }
        return textView.selectedRanges.count == 1 || occurrenceSelection?.allowsMore == true
    }

    var occurrenceSelection: OccurrenceSelection? {
        guard let repeatedOccurrences, repeatedOccurrences.generation == generation,
              repeatedOccurrences.ranges == textView.selectedRanges.map(\.rangeValue) else { return nil }
        return repeatedOccurrences
    }

    func selectNextOccurrence() -> Int? {
        guard canSelectNextOccurrence, let source = textView.textStorage?.mutableString else { return nil }
        let selection = occurrenceSelection?.ranges ?? [textView.selectedRange()]
        guard selection.count < EditorCodeNameSearch.maximumSelectedMatches, let first = selection.first else { return nil }
        let word = first.length == 0 ? textView.selectionRange(forProposedRange: first, granularity: .selectByWord) : first
        guard word.location >= 0, word.length > 0, word.location <= source.length,
              word.length <= source.length - word.location, word.length <= EditorFindPlan.maximumQueryBytes else { return nil }
        let query = source.substring(with: word)
        guard query.utf8.count <= EditorFindPlan.maximumQueryBytes,
              query.contains(where: { !$0.isWhitespace }), query.rangeOfCharacter(from: .newlines) == nil,
              source.rangeOfComposedCharacterSequences(for: word) == word else { return nil }
        if first.length == 0 {
            textView.setSelectedRange(word)
            return 1
        }
        guard let next = EditorFindPlan.nextLiteralOccurrence(in: source, of: query, after: selection) else { return nil }
        let ranges = (selection + [next]).sorted { $0.location < $1.location }
        return setOccurrenceSelection(ranges, showing: next, allowsMore: true)
    }

    func selectAllOccurrences() -> Int? {
        guard canSelectNextOccurrence, let source = textView.textStorage?.mutableString else { return nil }
        let selection = occurrenceSelection?.ranges ?? [textView.selectedRange()]
        guard let first = selection.first else { return nil }
        let word = first.length == 0 ? textView.selectionRange(forProposedRange: first, granularity: .selectByWord) : first
        guard word.location >= 0, word.length > 0, word.location <= source.length,
              word.length <= source.length - word.location, word.length <= EditorFindPlan.maximumQueryBytes else { return nil }
        let query = source.substring(with: word)
        guard query.utf8.count <= EditorFindPlan.maximumQueryBytes,
              query.contains(where: { !$0.isWhitespace }), query.rangeOfCharacter(from: .newlines) == nil,
              source.rangeOfComposedCharacterSequences(for: word) == word else { return nil }
        // Single-pass O(n) literal scan instead of repeated O(n^2) restarts.
        var collected: [NSRange] = []
        collected.reserveCapacity(min(64, EditorCodeNameSearch.maximumSelectedMatches))
        var cursor = 0
        let total = source.length
        while cursor < total && collected.count < EditorCodeNameSearch.maximumSelectedMatches {
            let found = source.range(of: query, options: .literal, range: NSRange(location: cursor, length: total - cursor))
            guard found.location != NSNotFound, found.length > 0 else { break }
            if source.rangeOfComposedCharacterSequences(for: found) == found {
                collected.append(found)
            }
            cursor = NSMaxRange(found)
        }
        guard collected.count >= 2 else {
            if first.length == 0 {
                textView.setSelectedRange(word)
                return 1
            }
            return nil
        }
        let visible = collected.contains(word) ? word : collected[0]
        return setOccurrenceSelection(collected, showing: visible, allowsMore: collected.count < EditorCodeNameSearch.maximumSelectedMatches)
    }

    func removeLastOccurrence() -> Int? {
        guard let current = occurrenceSelection, current.ranges.count >= 2 else { return nil }
        let reduced = Array(current.ranges.dropLast())
        if reduced.count == 1, let only = reduced.first {
            repeatedOccurrences = nil
            textView.setSelectedRange(only)
            textView.scrollRangeToVisible(only)
            return 1
        }
        guard let lastVisible = reduced.last else { return nil }
        return setOccurrenceSelection(reduced, showing: lastVisible, allowsMore: true)
    }

    func setOccurrenceSelection(_ ranges: [NSRange], showing visible: NSRange, allowsMore: Bool) -> Int? {
        guard textView.isEditable, !textView.hasMarkedText(), let source = textView.textStorage?.mutableString,
              (2...EditorCodeNameSearch.maximumSelectedMatches).contains(ranges.count), ranges.contains(visible) else { return nil }
        var previousEnd = 0
        for range in ranges {
            guard range.location >= previousEnd, range.location < source.length, range.length > 0,
                  range.length <= source.length - range.location,
                  source.rangeOfComposedCharacterSequences(for: range) == range else { return nil }
            previousEnd = NSMaxRange(range)
        }
        let previous = textView.selectedRanges, previousGroup = occurrenceSelection
        repeatedOccurrences = .init(generation: generation, ranges: ranges, allowsMore: allowsMore)
        textView.setSelectedRanges(ranges.map(NSValue.init(range:)), affinity: .downstream, stillSelecting: false)
        guard occurrenceSelection != nil else {
            repeatedOccurrences = previousGroup
            textView.setSelectedRanges(previous, affinity: .downstream, stillSelecting: false)
            return nil
        }
        if codeFolding.reveal(in: ranges, explicitly: true) { updateCodeFoldPresentation() }
        textView.scrollRangeToVisible(visible)
        return ranges.count
    }

    private func endOccurrenceSelection() -> Bool {
        if let first = occurrenceSelection?.ranges.first {
            repeatedOccurrences = nil
            textView.setSelectedRange(first)
            return true
        }
        if textView.selectedRanges.count > 1, let first = textView.selectedRanges.first?.rangeValue {
            repeatedOccurrences = nil
            textView.setSelectedRange(NSRange(location: first.location, length: 0))
            textView.needsDisplay = true
            return true
        }
        return false
    }

    func applyOccurrenceReplacement(_ plan: EditorFindReplacement, matching selection: OccurrenceSelection) -> Bool {
        guard occurrenceSelection == selection, textView.isEditable, !textView.hasMarkedText(),
              textView.string.utf16.elementsEqual(plan.original.utf16), endOccurrenceSelection() else { return false }
        if applyTextReplacement(plan.edit, expecting: plan.value, action: "Replace Selected Occurrences") { return true }
        if generation == selection.generation, textView.string.utf16.elementsEqual(plan.original.utf16) {
            repeatedOccurrences = selection
            textView.setSelectedRanges(selection.ranges.map(NSValue.init(range:)), affinity: .downstream, stillSelecting: false)
        }
        return false
    }

    @discardableResult
    func applyFindReplacement(_ plan: EditorFindReplacement, generation expected: UUID) -> Bool {
        guard generation == expected, textView.isEditable, !textView.hasMarkedText(),
              textView.string.utf16.elementsEqual(plan.original.utf16) else { return false }
        return applyTextReplacement(plan.edit, expecting: plan.value, action: plan.count > 1 ? "Replace All" : "Replace")
    }

    func applyTextReplacement(_ edit: EditorIndentationReplacement, expecting value: TextDocumentValue, action: String) -> Bool {
        let selection = edit.selection
        guard selection.location >= 0, selection.length >= 0, selection.location <= value.utf16Count,
              selection.length <= value.utf16Count - selection.location else { return false }
        textView.breakUndoCoalescing()
        textView.insertText(edit.text, replacementRange: edit.range)
        textView.breakUndoCoalescing()
        guard textView.string.utf16.elementsEqual(value.text.utf16) else { return false }
        textView.undoManager?.setActionName(action)
        textView.setSelectedRange(selection); textView.scrollRangeToVisible(selection)
        return true
    }
    func clearPrivatePresentation() {
        dismissInlineName()
        dismissArguments(); textView.onStepArgument = nil; textView.onDismissArguments = nil
        lineCommands.close()
        find.clear(); textView.comparisonHighlights = []; textView.comparisonDetails = []
        textView.onFindAction = nil; textView.onMarkedText = nil; textView.onInputFocusLost = nil; textView.onCompleteLocalName = nil
        repeatedOccurrences = nil; textView.onEndOccurrenceSelection = nil
        onEdit = nil; onCaret = nil; onRejectedEdit = nil; onNavigationJump = nil
        outlinePresentation = nil; onOutlineChanged?(); onOutlineChanged = nil
        taskComments = nil
        invalidateScrollContext(); onScrollContextChanged = nil
        onViewportChanged = nil
        selectedJSONSchema = nil; onPresentationOptionsChanged = nil; documentPreview = nil
        checkedDiagnostics = nil; liveDiagnostics = nil
        updateDiagnostics(); onDiagnosticsChanged = nil
        clearStyling()
        installing = true
        textView.string = ""; textView.undoManager?.removeAllActions()
        installing = false
        lineIndex = nil; fallbackLineIndex = nil; presentedGeneration = nil; generation = UUID(); styleRangeCount = 0
        jumps = .init()
        lineChangeBaselineID = nil; unsavedLineChanges = nil
        onReviewUnsavedLine = nil; onUnsavedLineBaselineChanged = nil
        conflictMarkers = nil
        gitHeadLineChanges = [:]
        minimap.refreshContent(gitMarks: [:])
        gutter.needsDisplay = true
    }
    private func clearStyling() {
        textView.layoutManager?.removeTemporaryAttribute(.foregroundColor,
            forCharacterRange: .init(location: 0, length: textView.string.utf16.count))
        styleRangeCount = 0
        visibleStyleRangeCount = 0; syntaxTokens = []; styledRange = .init(location: 0, length: 0)
        bracketMatches = nil
        if presentedGeneration != generation {
            foldIndex = nil
            codeFolding.unfoldAll()
            textView.foldedOpenings = []
            checkedDiagnostics = nil
            liveDiagnostics = nil
            updateDiagnostics()
        }
        textView.bracketHighlights = []
    }

    var foldGutterWidth: CGFloat { foldIndex?.byLine.isEmpty == false ? 15 : 0 }
    var hasFoldedCode: Bool { codeFolding.hasFolds }
    func canFoldLine(_ line: Int) -> Bool {
        !textView.hasMarkedText() && foldIndex?.byLine[line] != nil && codeFolding.canToggle(on: line)
    }
    func isCodeFolded(on line: Int) -> Bool { codeFolding.isFolded(on: line) }

    private var selectedFoldBlock: EditorFoldIndex.Block? {
        guard textView.selectedRanges.count == 1, !textView.hasMarkedText(), let lineIndex else { return nil }
        let selected = textView.selectedRange()
        guard let line = lineIndex.location(at: selected.location)?.line else { return nil }
        return foldIndex?.block(for: selected, on: line)
    }
    func canSetSelectedBlock(folded: Bool) -> Bool {
        guard let block = selectedFoldBlock else { return false }
        return codeFolding.isFolded(on: block.line) != folded && codeFolding.canToggle(on: block.line)
    }
    func setSelectedBlock(folded: Bool) {
        guard canSetSelectedBlock(folded: folded), let block = selectedFoldBlock else { return }
        toggleCodeFold(on: block.line)
    }

    @discardableResult func toggleCodeFold(on line: Int) -> Bool {
        guard canFoldLine(line), let block = foldIndex?.byLine[line] else { return false }
        changeCodeFolds(collapsing: codeFolding.isFolded(on: line) ? [] : [block]) { codeFolding.toggle(block) }
        return true
    }

    func toggleVisibleScopeFold() -> Bool {
        guard let scope = scrollContext, scope.generation == generation, let fold = scope.fold else { return false }
        return toggleCodeFold(on: fold.line)
    }

    var canFoldTopLevelBlocks: Bool {
        guard !textView.hasMarkedText(), let foldIndex else { return false }
        return codeFolding.canFoldAny(foldIndex.topLevel)
    }

    /// Return the number of additional top-level blocks left visible by the fold limit.
    func foldTopLevelBlocks() -> Int {
        guard canFoldTopLevelBlocks, let foldIndex else { return 0 }
        let requested = foldIndex.topLevel
        let collapsing = codeFolding.foldable(requested)
        changeCodeFolds(collapsing: collapsing) { codeFolding.fold(collapsing) }
        return requested.count { !codeFolding.isFolded(on: $0.line) }
    }

    private func changeCodeFolds(collapsing blocks: [EditorFoldIndex.Block], change: () -> Void) {
        var anchor = scrollAnchor()
        let x = scrollView.contentView.bounds.minX
        if let current = anchor, let offset = lineIndex?.start(ofLine: current.line + 1),
           let block = blocks.first(where: { NSLocationInRange(offset, $0.hidden) }) {
            anchor = .init(line: block.line - 1, column: 0, fragmentProgress: 0)
        }
        if textView.selectedRanges.count == 1 {
            let selection = textView.selectedRange()
            if let block = blocks.first(where: { $0.hidesSelectionEdge(selection) }) {
                textView.setSelectedRange(.init(location: block.opening.location, length: 0))
            }
        }
        change()
        if let anchor { scroll(to: anchor, horizontalOffset: x) }
        updateCodeFoldPresentation()
    }

    func revealAllCodeBlocks() {
        guard codeFolding.hasFolds, !textView.hasMarkedText() else { return }
        changeCodeFolds(collapsing: []) { codeFolding.unfoldAll() }
    }

    func revealFoldedText(_ range: NSRange, explicitly: Bool = true) {
        guard codeFolding.reveal(range, explicitly: explicitly) else { return }
        updateCodeFoldPresentation()
    }

    private func updateCodeFoldPresentation() {
        textView.foldedOpenings = codeFolding.visibleOpenings
        textView.needsDisplay = true
        gutter.needsDisplay = true
        window?.invalidateCursorRects(for: gutter)
        contextLine = nil
        refreshScrollContext()
    }

    private func updateBracketHighlights() {
        guard showsMatchingBrackets, presentedGeneration == generation, outlinePresentation?.generation == generation,
              outlinePresentation?.language == textView.indentationLanguage, !textView.hasMarkedText(), textView.selectedRanges.count == 1,
              let offsets = bracketMatches?.matchingOffsets(at: textView.selectedRange()) else {
            textView.bracketHighlights = []
            return
        }
        textView.bracketHighlights = [.init(location: offsets.0, length: 1), .init(location: offsets.1, length: 1)]
    }
    @objc private func viewportChanged() {
        refreshVisibleStyling()
        refreshScrollContext()
        minimap.refreshViewport()
        onViewportChanged?()
        if unsavedLineChanges?.marks.isEmpty == false { updateChangeMarkerCursor() }
    }

    func setShowsMinimap(_ visible: Bool) {
        showsMinimap = visible
        minimap.isHidden = !visible
        minimapWidthConstraint?.constant = visible ? EditorMinimapView.preferredWidth : 0
        if visible {
            minimap.refreshContent(gitMarks: gitHeadLineChanges)
            minimap.refreshViewport()
        }
    }

    private func resolvedFont(ofSize size: CGFloat) -> NSFont {
        if !customFontFamily.isEmpty, let custom = NSFont(name: customFontFamily, size: size)
            ?? NSFontManager.shared.font(withFamily: customFontFamily, traits: [], weight: 5, size: size) {
            return custom
        }
        return fontFamily.nativeFont(ofSize: size)
    }

    func setCustomFontFamily(_ familyName: String) {
        customFontFamily = familyName
        let size = textView.font?.pointSize ?? requestedPointSize
        let resolved = resolvedFont(ofSize: size)
        textView.font = resolved
        textView.typingAttributes[.font] = resolved
        updateGutterWidth()
        gutter?.needsDisplay = true
    }

    private func updateChangeMarkerCursor() {
        guard let gutter, onReviewUnsavedLine != nil else { return }
        window?.invalidateCursorRects(for: gutter)
    }

    private func invalidateScrollContext() {
        contextLine = nil
        installScrollContext(nil)
    }

    private func refreshScrollContext() {
        guard showsScrollContext, onScrollContextChanged != nil, let prepared = outlinePresentation,
              prepared.generation == generation, prepared.language == textView.indentationLanguage,
              !prepared.value.scopes.isEmpty, !textView.hasMarkedText(),
              let lineIndex, let anchor = scrollAnchor(), let start = lineIndex.start(ofLine: anchor.line + 1) else {
            invalidateScrollContext(); return
        }
        let line = anchor.line + 1
        guard contextLine != line else { return }
        contextLine = line
        let foldedHeader = codeFolding.isFolded(on: line) ? foldIndex?.byLine[line].map {
            $0.opening.location..<NSMaxRange($0.hidden)
        } : nil
        let scopes = prepared.value.visibleScrollScopes(at: start, onLine: line, limit: 8, foldedHeader: foldedHeader)
        guard let visible = scopes.last else { installScrollContext(nil); return }
        let fold: ScrollContext.Fold? = if let block = foldIndex?.block(for: visible, lines: lineIndex), canFoldLine(block.line) {
            .init(line: block.line, collapsed: codeFolding.isFolded(on: block.line))
        } else { nil }
        installScrollContext(.init(generation: generation, scopes: scopes.map(\.entry), fold: fold))
    }

    private func installScrollContext(_ value: ScrollContext?) {
        guard scrollContext != value else { return }
        scrollContext = value
        onScrollContextChanged?(value)
    }
    func setComparisonHighlights(_ ranges: [NSRange]) {
        guard textView.comparisonHighlights != ranges else { return }
        textView.comparisonHighlights = ranges
        refreshVisibleStyling(force: true)
    }
    func setComparisonDetails(_ ranges: [NSRange]) {
        guard textView.comparisonDetails != ranges else { return }
        textView.comparisonDetails = ranges
        refreshVisibleStyling(force: true)
    }

    private func refreshVisibleStyling(force: Bool = false) {
        guard !refreshingViewport, presentedGeneration == generation,
              !textView.hasMarkedText(), let lineIndex,
              let layout = textView.layoutManager, let container = textView.textContainer else { return }
        refreshingViewport = true
        defer { refreshingViewport = false }
        let viewport = textView.visibleRect.offsetBy(dx: -textView.textContainerInset.width,
            dy: -textView.textContainerInset.height).insetBy(dx: -80, dy: -120)
        let glyphs = layout.glyphRange(forBoundingRect: viewport, in: container)
        let range = NSIntersectionRange(layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil),
            NSRange(location: 0, length: lineIndex.length))
        guard force || range != styledRange || visibleStyleRangeCount == 0 else { return }
        if styledRange.length > 0 {
            layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: styledRange)
        }
        styledRange = range; visibleStyleRangeCount = 0
        guard range.length > 0 else { return }
        let changedLines = textView.comparisonHighlights
        let tint = changedLines.isEmpty ? nil
            : textView.comparisonAccent.map { EditorComparisonBackground.Tint($0, appearance: effectiveAppearance) }
        var changedColors: [TextSyntaxToken.Kind: NSColor] = [:]
        var lower = firstSyntaxToken(endingAfter: range.location)
        while lower < syntaxTokens.count && syntaxTokens[lower].range.location < NSMaxRange(range)
                && visibleStyleRangeCount < 2_048 {
            let token = syntaxTokens[lower]
            let color = EditorSyntaxColors.color(for: token.kind, palette: syntaxPalette)
            let clipped = NSIntersectionRange(token.range, range)
            if clipped.length > 0 {
                layout.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: clipped)
                if let tint {
                    let changes = EditorTextViewport.ranges(changedLines, overlapping: clipped)
                    if !changes.isEmpty {
                        let readable = changedColors[token.kind] ?? tint.readableForeground(color)
                        changedColors[token.kind] = readable
                        for change in changes {
                            let overlap = NSIntersectionRange(clipped, change)
                            if overlap.length > 0 {
                                layout.addTemporaryAttribute(.foregroundColor, value: readable, forCharacterRange: overlap)
                            }
                        }
                    }
                }
                visibleStyleRangeCount += 1
            }
            lower += 1
        }
        for change in EditorTextViewport.ranges(textView.comparisonDetails, overlapping: range).prefix(2_048) {
            let clipped = NSIntersectionRange(change, range)
            if clipped.length > 0 { layout.addTemporaryAttribute(.foregroundColor, value: NSColor.labelColor, forCharacterRange: clipped) }
        }
    }

    private func firstSyntaxToken(endingAfter offset: Int) -> Int {
        var lower = 0, upper = syntaxTokens.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if NSMaxRange(syntaxTokens[middle].range) <= offset { lower = middle + 1 }
            else { upper = middle }
        }
        return lower
    }
    private func publishCaret() {
        onCaret?(lineIndex?.location(at: textView.selectedRange().location))
    }
}

@MainActor
private final class EditorLineRuler: NSRulerView {
    private weak var surface: NativeTextEditorSurface?
    private let bookmarkSymbol = NSImage(systemSymbolName: "bookmark.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(paletteColors: [InterfaceAccent.nativeColor]))
    private let foldSymbol = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(paletteColors: [.labelColor]))
    private let unfoldSymbol = NSImage(systemSymbolName: "chevron.forward", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(paletteColors: [.labelColor]))
    init(surface: NativeTextEditorSurface) {
        self.surface = surface
        super.init(scrollView: surface.scrollView, orientation: .verticalRuler)
        clipsToBounds = true
        ruleThickness = 34
        clientView = surface.textView
    }
    required init(coder: NSCoder) { fatalError("Not a serialized view") }
    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let surface else { return }
        let text = surface.textView
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: max(10, (text.font?.pointSize ?? 13) - 2), weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        let inset = ceil(max(8, ((text.font?.pointSize ?? 13) - 2) * 0.65))
        let flagWidth = min(8, inset - 2), flagHeight = flagWidth * 1.5
        forEachVisibleLine { [self] number, line in
            let foldWidth = surface.foldGutterWidth
            if surface.canFoldLine(number) {
                let symbol = surface.isCodeFolded(on: number) ? unfoldSymbol : foldSymbol
                let marker = NSRect(x: (foldWidth - 10) / 2, y: line.midY - 5, width: 10, height: 10)
                symbol?.draw(in: marker, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
            let string = String(number) as NSString
            let size = string.size(withAttributes: attributes)
            string.draw(at: .init(x: ruleThickness - size.width - inset, y: line.minY), withAttributes: attributes)
            if surface.hasBookmark(on: number) {
                let marker = NSRect(x: foldWidth + (inset - flagWidth) / 2, y: line.midY - flagHeight / 2,
                                    width: flagWidth, height: flagHeight)
                bookmarkSymbol?.draw(in: marker, from: .zero,
                    operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
            if let mark = surface.unsavedLineChanges?.kind(at: number - 1) {
                let color = mark.interfaceTone.nativeColor
                let height: CGFloat = mark == .removed ? 3 : min(14, line.height - 2)
                let width: CGFloat = mark == .removed ? 5 : 2
                let stroke = NSRect(x: ruleThickness - width - 1, y: line.minY + (line.height - height) / 2, width: width, height: height)
                color.setFill()
                NSBezierPath(roundedRect: stroke, xRadius: 1, yRadius: 1).fill()
            } else if let accent = surface.textView.comparisonAccent,
                      !surface.textView.comparisonHighlights.isEmpty,
                      let idx = surface.lineIndex ?? surface.fallbackLineIndex,
                      let start = idx.start(ofLine: number) {
                let end = idx.start(ofLine: number + 1) ?? idx.length
                let lineRange = NSRange(location: start, length: max(1, end - start))
                if !EditorTextViewport.ranges(surface.textView.comparisonHighlights, overlapping: lineRange).isEmpty {
                    let stroke = NSRect(x: ruleThickness - 3.5, y: line.minY + 1, width: 3, height: max(2, line.height - 2))
                    accent.color.withAlphaComponent(0.92).setFill()
                    NSBezierPath(roundedRect: stroke, xRadius: 1, yRadius: 1).fill()
                }
            } else if let gitMark = surface.gitHeadLineChanges[number - 1] {
                let height: CGFloat = gitMark == .deleted ? 3 : min(14, line.height - 2)
                let width: CGFloat = gitMark == .deleted ? 5 : 2.5
                let stroke = NSRect(x: ruleThickness - width - 1, y: line.minY + (line.height - height) / 2, width: width, height: height)
                gitMark.color.setFill()
                NSBezierPath(roundedRect: stroke, xRadius: 1, yRadius: 1).fill()
            }
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        forEachVisibleFold { _, rect in self.addCursorRect(rect, cursor: .pointingHand) }
        guard surface?.onReviewUnsavedLine != nil, surface?.unsavedLineChanges?.marks.isEmpty == false else { return }
        forEachVisibleChange { _, rect in self.addCursorRect(rect, cursor: .pointingHand) }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        var foldLine: Int?
        forEachVisibleFold { number, rect in if rect.contains(point) { foldLine = number } }
        if let foldLine, surface?.toggleCodeFold(on: foldLine) == true { return }
        var clickedLine: Int?
        forEachVisibleChange { number, rect in if rect.contains(point) { clickedLine = number } }
        if let clickedLine, surface?.onReviewUnsavedLine?(clickedLine) == true { return }
        super.mouseDown(with: event)
    }

    private func forEachVisibleFold(_ body: @escaping (Int, NSRect) -> Void) {
        guard let surface, surface.foldGutterWidth > 0 else { return }
        forEachVisibleLine { number, line in
            guard surface.canFoldLine(number) else { return }
            let hit = NSRect(x: 0, y: line.minY, width: surface.foldGutterWidth, height: line.height).intersection(self.bounds)
            if !hit.isEmpty { body(number, hit) }
        }
    }

    func changeRect(at line: Int) -> NSRect? {
        var rectangle: NSRect?
        forEachVisibleChange { number, rect in if number == line { rectangle = rect } }
        return rectangle
    }

    private func forEachVisibleChange(_ body: @escaping (Int, NSRect) -> Void) {
        guard let marks = surface?.unsavedLineChanges, !marks.marks.isEmpty else { return }
        forEachVisibleLine { number, line in
            guard marks.kind(at: number - 1) != nil else { return }
            let hit = NSRect(x: self.ruleThickness - 9, y: line.minY, width: 9, height: line.height).intersection(self.bounds)
            if !hit.isEmpty { body(number, hit) }
        }
    }

    private func forEachVisibleLine(_ body: @escaping (Int, NSRect) -> Void) {
        guard let surface, let index = surface.lineIndex ?? surface.fallbackLineIndex,
              let layout = surface.textView.layoutManager,
              let container = surface.textView.textContainer else { return }
        let text = surface.textView
        func visit(_ number: Int, _ line: NSRect) {
            let y = convert(NSPoint(x: 0, y: line.minY + text.textContainerInset.height), from: text).y
            body(number, NSRect(x: 0, y: y, width: ruleThickness, height: line.height))
        }
        let glyphs = layout.glyphRange(forBoundingRect: text.visibleRect, in: container)
        layout.enumerateLineFragments(forGlyphRange: glyphs) { line, _, _, range, _ in
            let offset = layout.characterIndexForGlyph(at: range.location)
            guard let location = index.location(at: offset), location.column == 1 else { return }
            visit(location.line, line)
        }
        if layout.extraLineFragmentTextContainer === container,
           index.starts.last == index.length {
            visit(index.starts.count, layout.extraLineFragmentRect)
        }
    }
}
