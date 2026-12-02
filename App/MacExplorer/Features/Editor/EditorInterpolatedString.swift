/// Return the whole quoted token so braces inside an interpolated string
/// cannot be mistaken for the surrounding document's code blocks.
enum EditorInterpolatedString {
    enum Dialect { case kotlin, dart, scala }

    private enum Mode {
        case quoted(mark: UInt16, multiline: Bool, escapes: Bool, interpolationMarkers: Int)
        case expression(depth: Int)
        case lineComment
        case blockComment(depth: Int)
    }

    static func end(in source: [UInt16], startingAt start: Int, dialect: Dialect,
                    cancelled: () -> Bool) -> Result<Int, TextSyntaxResult.Fallback> {
        var index = start
        var modes: [Mode] = []
        var sinceCheck = 0

        func unit(_ offset: Int) -> UInt16? { source.indices.contains(offset) ? source[offset] : nil }
        func isDartRawStart() -> Bool {
            guard dialect == .dart, unit(index) == 114, unit(index + 1) == 39 || unit(index + 1) == 34 else { return false }
            return unit(index - 1).map { !EditorLexicalCursor.asciiIdentifierContinuation($0) && $0 != 36 } ?? true
        }
        func openingQuote() -> Mode? {
            if dialect == .dart {
                let raw = isDartRawStart()
                if raw { index += 1 }
                let mark = source[index]
                let multiline = unit(index + 1) == mark && unit(index + 2) == mark
                index += multiline ? 3 : 1
                return .quoted(mark: mark, multiline: multiline, escapes: !raw, interpolationMarkers: raw ? 0 : 1)
            }
            let mark = source[index]
            let multiline = mark == 34 && unit(index + 1) == 34 && unit(index + 2) == 34
            if dialect == .scala {
                let interpolated = unit(index - 1).map(EditorScalaSyntax.identifierPart) == true
                index += multiline ? 3 : 1
                return .quoted(mark: mark, multiline: multiline, escapes: !multiline, interpolationMarkers: interpolated ? 1 : 0)
            }
            var markers = 0
            if mark == 34 {
                while markers < 64, unit(index - markers - 1) == 36 { markers += 1 }
                guard unit(index - markers - 1) != 36 else { return nil }
            }
            index += multiline ? 3 : 1
            return .quoted(mark: mark, multiline: multiline, escapes: !multiline && mark != 96,
                           interpolationMarkers: mark == 34 ? max(1, markers) : 0)
        }

        guard let first = openingQuote() else { return .failure(.stringNesting) }
        modes.append(first)
        while index < source.count, let mode = modes.last {
            if sinceCheck.isMultiple(of: 256), cancelled() { return .failure(.cancelled) }
            sinceCheck += 1
            guard modes.count <= 64 else { return .failure(.stringNesting) }
            let current = source[index]
            let next = unit(index + 1)
            switch mode {
            case .quoted(let mark, let multiline, let escapes, let markers):
                if current == mark && (!multiline || next == mark && unit(index + 2) == mark) {
                    index += multiline ? 3 : 1
                    if multiline && dialect != .dart {
                        // A longer quote run includes literal quotes before
                        // the last three, which delimit the raw string.
                        while unit(index) == mark {
                            if index.isMultiple(of: 256), cancelled() { return .failure(.cancelled) }
                            index += 1
                        }
                    }
                    modes.removeLast()
                } else if !multiline && (current == 10 || current == 13) {
                    modes.removeLast()
                } else if escapes, current == 92, multiline || next != 10 && next != 13,
                          dialect != .scala || markers == 0 || next == 34 || next == 92 {
                    index = min(index + 2, source.count)
                } else if dialect == .dart && markers > 0 && current == 36 && next == 123 {
                    index += 2
                    modes.append(.expression(depth: 1))
                } else if dialect == .scala && markers > 0 && current == 36 {
                    if next == 36 || next == 34 {
                        index += 2
                    } else if next == 123 {
                        index += 2
                        modes.append(.expression(depth: 1))
                    } else { index += 1 }
                } else if dialect == .kotlin && markers > 0 && current == 36 {
                    let start = index
                    repeat {
                        index += 1
                        if index.isMultiple(of: 256), cancelled() { return .failure(.cancelled) }
                    } while unit(index) == 36
                    if index - start >= markers, unit(index) == 123 {
                        index += 1
                        modes.append(.expression(depth: 1))
                    }
                } else { index += 1 }
            case .expression(let depth):
                switch current {
                case 39 where dialect == .scala:
                    guard let end = EditorScalaSyntax.apostropheEnd(in: source, at: index) else { return .failure(.ambiguousScalaStructure) }
                    index = end
                case 96 where dialect == .scala:
                    guard let end = EditorScalaSyntax.backtickEnd(in: source, at: index, cancelled: cancelled)
                    else { return .failure(cancelled() ? .cancelled : .ambiguousScalaStructure) }
                    index = end
                case 60 where dialect == .scala && EditorScalaSyntax.beginsXML(in: source, at: index):
                    return .failure(.ambiguousScalaStructure)
                case 34, 39:
                    guard let quote = openingQuote() else { return .failure(.stringNesting) }
                    modes.append(quote)
                case 96 where dialect == .kotlin:
                    guard let quote = openingQuote() else { return .failure(.stringNesting) }
                    modes.append(quote)
                case 114 where isDartRawStart():
                    guard let quote = openingQuote() else { return .failure(.stringNesting) }
                    modes.append(quote)
                case 47 where next == 47:
                    index += 2
                    modes.append(.lineComment)
                case 47 where next == 42:
                    index += 2
                    modes.append(.blockComment(depth: 1))
                case 123:
                    guard depth < 64 else { return .failure(.stringNesting) }
                    index += 1
                    modes[modes.count - 1] = .expression(depth: depth + 1)
                case 125:
                    index += 1
                    if depth == 1 { modes.removeLast() }
                    else { modes[modes.count - 1] = .expression(depth: depth - 1) }
                default: index += 1
                }
            case .lineComment:
                if current == 10 || current == 13 { modes.removeLast() }
                index += 1
            case .blockComment(let depth):
                if current == 47 && next == 42 {
                    guard depth < TextSyntax.maximumCommentNesting else { return .failure(.commentNesting) }
                    index += 2
                    modes[modes.count - 1] = .blockComment(depth: depth + 1)
                } else if current == 42 && next == 47 {
                    index += 2
                    if depth == 1 { modes.removeLast() }
                    else { modes[modes.count - 1] = .blockComment(depth: depth - 1) }
                } else { index += 1 }
            }
        }
        return .success(index)
    }
}
