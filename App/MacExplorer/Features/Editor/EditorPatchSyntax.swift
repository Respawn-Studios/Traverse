import Foundation

/// Presentation for unified diff text. The path spellings remain text and
/// the lexer has no access to a checkout, index or patch application.
enum EditorPatchSyntax {
    private static let git = Array("diff --git ".utf16)
    private static let oldFile = Array("--- ".utf16)
    private static let newFile = Array("+++ ".utf16)
    private static let hunkPrefix = Array("@@ -".utf16)
    private static let noNewline = Array("\\ No newline at end of file".utf16)
    private static let nullPath = Array("/dev/null".utf16)
    private static let hunkPattern = try? NSRegularExpression(pattern:
        #"^@@ -([0-9]{1,9})(?:,([0-9]{1,9}))? [+]([0-9]{1,9})(?:,([0-9]{1,9}))? @@(?=[ \t]|\z)"#)

    private struct Hunk {
        var oldLines: Int
        var newLines: Int

        var complete: Bool { oldLines == 0 && newLines == 0 }

        mutating func consume(_ prefix: UInt16?) -> Bool {
            switch prefix {
            case 32 where oldLines > 0 && newLines > 0: oldLines -= 1; newLines -= 1
            case 45 where oldLines > 0: oldLines -= 1
            case 43 where newLines > 0: newLines -= 1
            default: return false
            }
            return true
        }
    }

    static func color(_ units: [UInt16], cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        withoutActuallyEscaping(cancelled) { cancellation in
            var cursor = EditorLexicalCursor(units, cancelled: cancellation)
            var gitHeaderNeedsPair = false
            var oldHeader: Range<Int>?
            var mayStartHunk = false
            var hunk: Hunk?
            var followsBodyLine = false
            do {
                while cursor.index < units.count {
                    let start = cursor.index
                    while cursor.index < units.count, !cursor.at(cursor.index, 10) {
                        try cursor.advance()
                    }
                    let end = cursor.index
                    if end < units.count { try cursor.advance() }
                    let line = units[start..<end]
                    if followsBodyLine, line.elementsEqual(noNewline) {
                        try cursor.emit(start, .comment, end: end)
                        followsBodyLine = false
                        continue
                    }
                    if var active = hunk, active.consume(line.first) {
                        if line.first == 43 { try cursor.emit(start, .patchAddition, end: end) }
                        if line.first == 45 { try cursor.emit(start, .patchDeletion, end: end) }
                        hunk = active.complete ? nil : active
                        followsBodyLine = true
                        continue
                    }
                    hunk = nil
                    followsBodyLine = false
                    if line.starts(with: git), line.count > git.count {
                        gitHeaderNeedsPair = true
                        mayStartHunk = false
                        oldHeader = nil
                        try cursor.emit(start, .patchFile, end: end)
                    } else if line.starts(with: oldFile), line.count > oldFile.count {
                        mayStartHunk = false
                        oldHeader = start..<end
                    } else if let previous = oldHeader, line.starts(with: newFile), line.count > newFile.count {
                        let path = line.dropFirst(newFile.count).prefix(while: { $0 != 9 })
                        let removed = path.elementsEqual(nullPath)
                        try cursor.emit(previous.lowerBound, !gitHeaderNeedsPair && removed ? .patchFile : .comment,
                            end: previous.upperBound)
                        try cursor.emit(start, gitHeaderNeedsPair || removed ? .comment : .patchFile, end: end)
                        gitHeaderNeedsPair = false
                        oldHeader = nil
                        mayStartHunk = true
                    } else {
                        oldHeader = nil
                        if mayStartHunk, line.starts(with: hunkPrefix), let next = parseHunk(line) {
                            hunk = next
                            try cursor.emit(start, .patchHunk, end: end)
                        }
                    }
                }
                return cursor.finish()
            } catch let stop as EditorLexicalStop { return stop.result }
            catch { return .plain(.cancelled) }
        }
    }

    private static func parseHunk(_ line: ArraySlice<UInt16>) -> Hunk? {
        // The numeric header fits well within this prefix even at the limit.
        // A long function-context suffix never enters the regex.
        let prefix = String(decoding: line.prefix(80), as: UTF16.self) as NSString
        guard let match = hunkPattern?.firstMatch(in: prefix as String, range: .init(location: 0, length: prefix.length))
        else { return nil }
        func number(_ group: Int) -> Int? {
            let range = match.range(at: group)
            return range.location == NSNotFound ? nil : Int(prefix.substring(with: range))
        }
        let old = number(2) ?? 1, new = number(4) ?? 1
        guard old > 0 || new > 0, number(1) != 0 || old == 0, number(3) != 0 || new == 0 else { return nil }
        return .init(oldLines: old, newLines: new)
    }

    static func outlineEntry(for token: TextSyntaxToken, in source: NSString,
                             lines: EditorLineIndex) -> EditorDocumentOutline.Entry? {
        guard token.kind == .patchFile || token.kind == .patchHunk,
              let location = lines.location(at: token.range.location) else { return nil }
        let start = token.range.location
        let hunk = token.kind == .patchHunk
        let prefix = hunk ? 0 : source.character(at: start) == 100 ? git.count : newFile.count
        let title = EditorDocumentOutline.title(source, start: start + prefix, length: token.range.length - prefix)
        return .init(title: title, line: location.line, offset: start, depth: hunk ? 1 : 0, kind: .heading)
    }
}
