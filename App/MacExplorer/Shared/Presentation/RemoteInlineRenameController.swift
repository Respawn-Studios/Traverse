import AppKit

/// Lightweight inline filename editor for remote and cloud `RemoteFileTableView` rows.
/// Overlays a native `NSTextField` over column 0's text field, selects the stem
/// without extension, commits on Return, and cancels on Escape or focus loss.
@MainActor final class RemoteInlineRenameController: NSObject, NSTextFieldDelegate {
    private weak var table: NSTableView?
    private var editor: NSTextField?
    private var originalName: String = ""
    private var onCommit: ((String) -> Void)?
    private var onCancel: (() -> Void)?
    private var ending = false

    var isEditing: Bool { editor != nil }

    /// Async convenience wrapper for inline renaming in async cloud/remote workflows.
    /// Returns the committed new name, or `nil` if cancelled or unchanged.
    func prompt(in table: NSTableView, row: Int, currentName: String, isFolder: Bool) async -> String? {
        await withCheckedContinuation { continuation in
            var resumed = false
            let finish: (String?) -> Void = { value in
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: value)
            }
            let started = begin(in: table, row: row, currentName: currentName, isFolder: isFolder) { proposed in
                finish(proposed)
            }
            if started {
                onCancel = { finish(nil) }
            } else {
                onCancel = nil
                finish(nil)
            }
        }
    }

    func begin(in table: NSTableView, row: Int, currentName: String, isFolder: Bool,
               onCommit: @escaping (String) -> Void) -> Bool {
        cancel()
        guard row >= 0, row < table.numberOfRows,
              let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? NSTableCellView,
              let label = cell.textField else { return false }

        let field = NSTextField(frame: label.frame.insetBy(dx: -2, dy: -2))
        field.stringValue = currentName
        field.font = label.font
        field.isEditable = true
        field.isSelectable = true
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.focusRingType = .default
        field.lineBreakMode = .byTruncatingTail
        field.usesSingleLineMode = true
        field.delegate = self
        field.translatesAutoresizingMaskIntoConstraints = true
        field.autoresizingMask = [.width]

        cell.addSubview(field)
        label.isHidden = true
        self.table = table
        self.editor = field
        self.originalName = currentName
        self.onCommit = onCommit

        table.window?.makeFirstResponder(field)
        if let textEditor = field.currentEditor() {
            let nsName = currentName as NSString
            let stemLength: Int
            if !isFolder, let dot = currentName.lastIndex(of: "."), dot != currentName.startIndex {
                stemLength = (String(currentName[..<dot]) as NSString).length
            } else {
                stemLength = nsName.length
            }
            textEditor.selectedRange = NSRange(location: 0, length: max(0, stemLength))
        }
        return true
    }

    func cancel() {
        guard !ending else { return }
        ending = true
        defer { ending = false }
        if let field = editor {
            if let cell = field.superview as? NSTableCellView {
                cell.textField?.isHidden = false
            }
            field.removeFromSuperview()
        }
        editor = nil
        onCommit = nil
        let cancelHandler = onCancel
        onCancel = nil
        if let table { table.window?.makeFirstResponder(table) }
        cancelHandler?()
    }

    private func commit() {
        guard !ending, let field = editor else { return }
        let proposed = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let original = originalName
        let handler = onCommit
        let cancelHandler = onCancel
        onCancel = nil
        cancel()
        guard !proposed.isEmpty, proposed != original else {
            cancelHandler?()
            return
        }
        handler?(proposed)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            commit()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            cancel()
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard !ending else { return }
        if let movement = obj.userInfo?["NSTextMovement"] as? Int, movement == NSReturnTextMovement {
            commit()
        } else {
            cancel()
        }
    }
}
