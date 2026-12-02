import Foundation

/// The legacy OpenStep project source. The Outline identifies named targets
/// and build configurations in the captured buffer without resolving paths.
enum EditorXcodeProjectSyntax {
    private static let objectTypes: Set<String> = ["PBXNativeTarget", "PBXAggregateTarget", "PBXLegacyTarget", "XCBuildConfiguration"]
    private static let propertyNames: Set<String> = ["archiveVersion", "objectVersion", "rootObject", "objects", "isa", "name"]
    private static let punctuation: Set<UInt16> = [40, 41, 44, 59, 61, 123, 125]

    static func color(_ units: [UInt16], cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        withoutActuallyEscaping(cancelled) { cancellation in
            var cursor = EditorLexicalCursor(units, cancelled: cancellation)
            do {
                while cursor.index < units.count {
                    let start = cursor.index, unit = units[start]
                    if EditorLexicalCursor.white(unit) || unit == 11 || unit == 12 || start == 0 && unit == 0xFEFF {
                        try cursor.advance()
                    } else if cursor.at(start, 47), cursor.at(start + 1, 47) {
                        try cursor.consumeLineComment()
                        try cursor.emit(start, .comment)
                    } else if cursor.at(start, 47), cursor.at(start + 1, 42) {
                        try cursor.advance(2)
                        while cursor.index < units.count && !(cursor.at(cursor.index, 42) && cursor.at(cursor.index + 1, 47)) {
                            try cursor.advance()
                        }
                        if cursor.index < units.count { try cursor.advance(2) }
                        try cursor.emit(start, .comment)
                    } else if unit == 34 || unit == 60 {
                        let quote = unit == 34
                        try cursor.advance()
                        while cursor.index < units.count {
                            let next = units[cursor.index]
                            try cursor.advance()
                            if next == (quote ? 34 : 62) { break }
                            if quote && next == 92 && cursor.index < units.count { try cursor.advance() }
                        }
                        try cursor.emit(start, .string)
                    } else if punctuation.contains(unit) {
                        try cursor.advance()
                        try cursor.emit(start, .punctuation)
                    } else {
                        repeat { try cursor.advance() } while cursor.index < units.count
                            && !EditorLexicalCursor.white(units[cursor.index]) && !punctuation.contains(units[cursor.index])
                            && !cursor.at(cursor.index, 34) && !cursor.at(cursor.index, 60)
                            && !(cursor.at(cursor.index, 47) && (cursor.at(cursor.index + 1, 47) || cursor.at(cursor.index + 1, 42)))
                        let length = cursor.index - start
                        let text = length <= 24 ? String(decoding: units[start..<cursor.index], as: UTF16.self) : ""
                        let kind: TextSyntaxToken.Kind = propertyNames.contains(text) ? .property
                            : objectTypes.contains(text) ? .type : .literal
                        try cursor.emit(start, kind)
                    }
                }
                return cursor.finish()
            } catch let stop as EditorLexicalStop { return stop.result }
            catch { return .plain(.cancelled) }
        }
    }

    private struct Block {
        let closing: UInt16
        let objectDictionary: Bool
        let object: (offset: Int, id: String)?
        let opening: Int
        var type: String? = nil
        var name: String? = nil
    }

    static func outline(_ input: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken],
                        cancelled: @Sendable () -> Bool) -> EditorDocumentOutline {
        let code = tokens.filter { $0.kind != .comment }
        var blocks: [Block] = [], entries: [EditorDocumentOutline.Entry] = [], scopes: [EditorDocumentOutline.Scope] = []
        var seen = Set<String>(), observedObjects = false
        func mark(_ index: Int) -> UInt16? {
            guard code.indices.contains(index), code[index].kind == .punctuation else { return nil }
            return input.character(at: code[index].range.location)
        }
        func atom(_ index: Int) -> String? {
            guard code.indices.contains(index) else { return nil }
            let token = code[index]
            guard (1...EditorDocumentOutline.maximumTitleUnits).contains(token.range.length), token.kind != .punctuation else { return nil }
            let text = input.substring(with: token.range)
            if token.kind != .string { return text }
            guard text.utf16.count >= 2, text.hasPrefix("\""), text.hasSuffix("\"") else { return nil }
            return String(text.dropFirst().dropLast())
        }
        func result(_ ready: Bool) -> EditorDocumentOutline {
            .init(availability: ready ? .ready : .limited, entries: entries, scopes: scopes)
        }
        for index in code.indices {
            if index.isMultiple(of: 128), cancelled() { return .init(availability: .limited, entries: []) }
            let token = code[index]
            switch mark(index) {
            case 40, 123:
                guard blocks.count < 64 else { return result(false) }
                let dictionary = mark(index) == 123
                let hasKey = dictionary && mark(index - 1) == 61
                let key = hasKey ? atom(index - 2) : nil
                let objectDictionary = blocks.count == 1 && blocks[0].closing == 125 && key == "objects"
                observedObjects = observedObjects || objectDictionary
                let object: (offset: Int, id: String)? = if blocks.last?.objectDictionary == true, let key,
                    (24...32).contains(key.utf8.count), key.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) }) {
                        (code[index - 2].range.location, key)
                    } else { nil }
                blocks.append(.init(closing: dictionary ? 125 : 41, objectDictionary: objectDictionary,
                                    object: object, opening: token.range.location))
            case 41, 125:
                guard let block = blocks.popLast(), block.closing == mark(index) else { return result(false) }
                guard let object = block.object, let type = block.type, objectTypes.contains(type),
                      let rawName = block.name, !rawName.isEmpty, let line = lines.location(at: object.offset)?.line else { continue }
                guard seen.insert(object.id).inserted, entries.count < EditorDocumentOutline.maximumEntries else { return result(false) }
                let name = rawName.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                guard !name.isEmpty else { continue }
                var entry = EditorDocumentOutline.Entry(title: name, line: line, offset: object.offset, depth: 0,
                                                        kind: type == "XCBuildConfiguration" ? .property : .type)
                entry.headingDetail = (type == "XCBuildConfiguration" ? "Build configuration · " : "Target · ") + name
                entries.append(entry)
                scopes.append(.init(entry: entry, end: NSMaxRange(token.range), openingOffset: block.opening))
            default:
                guard let block = blocks.indices.last, blocks[block].object != nil,
                      mark(index - 1) == 123 || mark(index - 1) == 59,
                      mark(index + 1) == 61, mark(index + 3) == 59,
                      let value = atom(index + 2) else { continue }
                switch atom(index) {
                case "isa": blocks[block].type = value
                case "name": blocks[block].name = value
                default: break
                }
            }
        }
        return result(observedObjects && blocks.isEmpty)
    }
}
