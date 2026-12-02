import Foundation

/// Colors and indexes assignments in the open draft. Treat includes and macro
/// references as literal source text.
enum EditorXcodeConfigurationSyntax {
    private static let include = Array("#include".utf16)

    static func color(_ units: [UInt16], cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        withoutActuallyEscaping(cancelled) { cancellation in
            var cursor = EditorLexicalCursor(units, cancelled: cancellation)
            do { return try scan(&cursor) }
            catch let stop as EditorLexicalStop { return stop.result }
            catch { return .plain(.cancelled) }
        }
    }

    private static func scan(_ cursor: inout EditorLexicalCursor) throws -> TextSyntaxResult {
        var continuesAssignment = false
        var quoted = false
        while cursor.index < cursor.units.count {
            var end = cursor.index
            while end < cursor.units.count && !cursor.at(end, 10) && !cursor.at(end, 13) {
                end += 1
                try cursor.poll()
            }
            let start = min(end, try cursor.horizontalEnd(cursor.index))
            try cursor.advance(start - cursor.index)
            let assignment = continuesAssignment ? nil : try settingNameEnd(&cursor, endingBefore: end)
            if let nameEnd = assignment {
                try cursor.advance(nameEnd - cursor.index)
                try cursor.emit(start, .property)
            } else if !continuesAssignment && end - start >= include.count
                        && cursor.units[start..<(start + include.count)].elementsEqual(include) {
                var limit = start + include.count
                if cursor.at(limit, 63) { limit += 1 }
                if limit == end || EditorLexicalCursor.horizontal(cursor.units[limit]) {
                    try cursor.advance(limit - cursor.index)
                    try cursor.emit(start, .keyword)
                }
            }

            let inAssignment = continuesAssignment || assignment != nil
            var valueEnd = end
            if inAssignment {
                // Swift Build strips line comments and a trailing semicolon before
                // looking for a continuation, even in a partly quoted value.
                valueEnd = cursor.index
                while valueEnd < end && !(cursor.at(valueEnd, 47) && cursor.at(valueEnd + 1, 47)) {
                    valueEnd += 1
                    try cursor.poll()
                }
            }
            while cursor.index < valueEnd {
                let offset = cursor.index
                let unit = cursor.units[offset]
                if unit == 47 && cursor.at(offset + 1, 47) {
                    try cursor.advance(end - offset)
                    try cursor.emit(offset, .comment)
                    break
                }
                if quoted || unit == 34 {
                    if !quoted {
                        quoted = true
                        try cursor.advance()
                    }
                    while cursor.index < valueEnd {
                        let next = cursor.index
                        try cursor.advance(cursor.at(next, 92) ? min(2, valueEnd - next) : 1)
                        if cursor.at(next, 34) {
                            quoted = false
                            break
                        }
                    }
                    try cursor.emit(offset, .string)
                } else if unit == 36 && cursor.at(offset + 1, 40) {
                    try cursor.advance(2)
                    var depth = 1
                    while depth > 0 && cursor.index < valueEnd {
                        if cursor.at(cursor.index, 40) { depth += 1 }
                        if cursor.at(cursor.index, 41) { depth -= 1 }
                        try cursor.advance()
                    }
                    try cursor.emit(offset, .type)
                } else if unit == 92 && offset + 1 < valueEnd && !EditorLexicalCursor.horizontal(cursor.units[offset + 1]) {
                    try cursor.advance(2)
                } else { try cursor.advance() }
            }
            if valueEnd < end {
                try cursor.advance(end - valueEnd)
                try cursor.emit(valueEnd, .comment)
            }
            continuesAssignment = inAssignment ? try continuesValue(&cursor, from: start, before: valueEnd) : false
            if !continuesAssignment { quoted = false }
            if cursor.at(cursor.index, 13) { try cursor.advance() }
            if cursor.at(cursor.index, 10) { try cursor.advance() }
        }
        return cursor.finish()
    }

    private static func continuesValue(_ cursor: inout EditorLexicalCursor, from start: Int, before valueEnd: Int) throws -> Bool {
        var end = valueEnd
        while end > start && EditorLexicalCursor.horizontal(cursor.units[end - 1]) {
            end -= 1
            try cursor.poll()
        }
        if end > start && cursor.at(end - 1, 59) {
            end -= 1
            while end > start && EditorLexicalCursor.horizontal(cursor.units[end - 1]) {
                end -= 1
                try cursor.poll()
            }
        }
        return end > start && cursor.at(end - 1, 92)
    }

    private static func settingNameEnd(_ cursor: inout EditorLexicalCursor, endingBefore end: Int) throws -> Int? {
        let start = cursor.index
        guard start < end, EditorLexicalCursor.asciiIdentifierStart(cursor.units[start]) else { return nil }
        var nameEnd = start + 1
        while nameEnd < end && EditorLexicalCursor.asciiIdentifierContinuation(cursor.units[nameEnd]) {
            nameEnd += 1; try cursor.poll()
        }
        var next = min(end, try cursor.horizontalEnd(nameEnd))
        while next < end && cursor.at(next, 91) {
            next += 1
            let keyStart = next
            while next < end && EditorLexicalCursor.asciiIdentifierContinuation(cursor.units[next]) {
                next += 1; try cursor.poll()
            }
            guard next > keyStart, cursor.at(next, 61) else { return nil }
            next += 1
            let valueStart = next
            while next < end && !cursor.at(next, 93) && !cursor.at(next, 91) {
                next += 1; try cursor.poll()
            }
            guard next > valueStart, cursor.at(next, 93) else { return nil }
            nameEnd = next + 1
            next = min(end, try cursor.horizontalEnd(nameEnd))
        }
        return next < end && cursor.at(next, 61) ? nameEnd : nil
    }
}
