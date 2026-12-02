import FileOperations
import Foundation

/// Lexical source colors and paired XML element ranges. Declarations, entities
/// and external references remain opaque. HTML uses colors without a tag outline.
enum EditorMarkupSyntax {
    private static let maximumTagNameLength = 180
    private static let htmlTextElements: Set<String> = [
        "script", "style", "title", "textarea", "iframe", "xmp", "noembed", "noframes", "plaintext"
    ]
    private static let htmlIndentableBlocks: Set<String> = [
        "article", "aside", "blockquote", "details", "div", "dl", "fieldset", "figure", "footer", "form",
        "header", "li", "main", "nav", "ol", "section", "table", "tbody", "tfoot", "thead", "tr", "ul"
    ]

    private enum HTMLScriptState { case data, escaped, doubleEscaped }

    struct MissingClosingTag: Equatable, Sendable {
        let name: String
        let opening: Int
        let insertion: Int
        var text: String { "</\(name)>" }
    }

    enum ElementXPath: Equatable, Sendable {
        case found(String), noElement, unavailable(String)
    }

    enum XPathLocation: Equatable, Sendable {
        case found(Int), noElement, unavailable(String)
    }

    static let maximumXPathBytes = 65_536

    static func elementXPath(in text: String, selection: NSRange, propertyList: Bool = false,
                             encoding: TextDocumentFormat.Encoding = .utf8) throws -> ElementXPath {
        let length = (text as NSString).length
        guard selection.location >= 0, selection.location <= length, selection.length >= 0,
              selection.length <= length - selection.location else { return .noElement }
        switch try checkedXPath(in: text, query: .covering(selection), propertyList: propertyList, encoding: encoding) {
        case .found(let path, _): return .found(path)
        case .noElement: return .noElement
        case .unavailable(let reason): return .unavailable(reason)
        }
    }

    static func location(ofElementXPath path: String, in text: String, propertyList: Bool = false,
                         encoding: TextDocumentFormat.Encoding = .utf8) throws -> XPathLocation {
        guard path.utf8.count <= maximumXPathBytes else { return .unavailable("The element path exceeds the XML navigation limit.") }
        let wanted = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard wanted.hasPrefix("/*[") else { return .noElement }
        switch try checkedXPath(in: text, query: .exact(wanted), propertyList: propertyList, encoding: encoding) {
        case .found(_, let offset): return .found(offset)
        case .noElement: return .noElement
        case .unavailable(let reason): return .unavailable(reason)
        }
    }

    private enum XPathQuery {
        case covering(NSRange), exact(String)
    }

    private enum CheckedXPath {
        case found(String, Int), noElement, unavailable(String)
    }

    private static func checkedXPath(in text: String, query: XPathQuery, propertyList: Bool,
                                     encoding: TextDocumentFormat.Encoding) throws -> CheckedXPath {
        switch try EditorXMLCheck.check(text, propertyList: propertyList, processingNamespaces: true, encoding: encoding) {
        case .unavailable(let reason): return .unavailable(reason)
        case .checked(let issues, let more) where !issues.isEmpty || more:
            return .unavailable("Check the XML syntax before using an element XPath.")
        case .checked: break
        }
        let source = text as NSString
        let limited = CheckedXPath.unavailable("This draft exceeds the XML structure limit for element paths.")
        guard case .tokens(let tokens) = TextSyntax.color(text, language: .xml, cancelled: { Task.isCancelled }) else {
            try Task.checkCancellation()
            return limited
        }
        let outline = xmlOutline(source, lines: .init(text), tokens: tokens, cancelled: { Task.isCancelled })
        try Task.checkCancellation()
        guard !outline.limited, outline.diagnostic == nil else { return limited }
        let pairedEnds = Dictionary(uniqueKeysWithValues: outline.scopes.map { ($0.entry.offset, $0.end) })

        struct Parent {
            let step: String
            var children = 0
        }
        var parents = [Parent(step: "")]
        var match: CheckedXPath = .noElement
        for entry in outline.entries {
            try Task.checkCancellation()
            if parents.count > entry.depth + 1 { parents.removeLast(parents.count - entry.depth - 1) }
            let qualifiedName = entry.title.split(separator: ":", omittingEmptySubsequences: false)
            guard parents.count == entry.depth + 1, (1...2).contains(qualifiedName.count),
                  qualifiedName.allSatisfy({ TagRename.isName($0) }), let local = qualifiedName.last else { return limited }
            let end: Int
            if let paired = pairedEnds[entry.offset] { end = paired }
            else {
                let slash = entry.valueRange?.upperBound ?? entry.offset + 1 + entry.title.utf16.count
                guard slash <= source.length - 2, source.character(at: slash) == 47,
                      source.character(at: slash + 1) == 62 else { return limited }
                end = slash + 2
            }
            let parent = parents.count - 1
            parents[parent].children += 1
            // Match the physical element position first. A namespace prefix or
            // an evaluator's spelling normalization cannot choose another sibling.
            let step = "/*[\(parents[parent].children)][local-name()='\(local)']"
            switch query {
            case .covering(let selection) where (entry.offset..<end).contains(selection.location) && NSMaxRange(selection) <= end:
                match = .found(parents.map(\.step).joined() + step, entry.offset)
            case .exact(let wanted):
                let path = parents.map(\.step).joined() + step
                if path.utf16.elementsEqual(wanted.utf16) { match = .found(path, entry.offset) }
            default: break
            }
            if pairedEnds[entry.offset] != nil { parents.append(.init(step: step)) }
        }
        return match
    }

    struct TagRename {
        let localName: String
        let prefix: String
        private let opening: NSRange
        private let closing: NSRange
        private let startsAtClosingTag: Bool

        init?(scope: EditorDocumentOutline.Scope, selection: NSRange) {
            guard let tags = scope.tags else { return nil }
            let qualifiedName = scope.entry.title
            let parts = qualifiedName.split(separator: ":", omittingEmptySubsequences: false)
            guard (1...2).contains(parts.count), parts.allSatisfy({ Self.isName($0) }), let local = parts.last else { return nil }
            localName = String(local)
            prefix = parts.count == 2 ? String(parts[0]) + ":" : ""
            let length = qualifiedName.utf16.count
            opening = .init(location: tags.opening.lowerBound + 1, length: length)
            closing = .init(location: tags.closing.lowerBound + 2, length: length)
            startsAtClosingTag = tags.closing.contains(selection.location)
            let current = startsAtClosingTag ? tags.closing : tags.opening
            guard current.contains(selection.location), NSMaxRange(selection) <= current.upperBound else { return nil }
        }

        func validationMessage(for name: String) -> String? {
            if name.utf16.elementsEqual(localName.utf16) { return "Enter a different element name." }
            guard prefix.utf16.count + name.utf16.count <= maximumTagNameLength else { return "Use a shorter element name." }
            return Self.isName(name[...]) ? nil : "Enter a valid XML name without a namespace prefix."
        }

        func replacement(for name: String, in text: String) -> EditorIndentationReplacement? {
            let source = text as NSString
            let original = prefix + localName
            guard validationMessage(for: name) == nil, NSMaxRange(opening) <= closing.location,
                  NSMaxRange(closing) <= source.length,
                  source.substring(with: opening).utf16.elementsEqual(original.utf16),
                  source.substring(with: closing).utf16.elementsEqual(original.utf16) else { return nil }
            let middle = source.substring(with: .init(location: NSMaxRange(opening), length: closing.location - NSMaxRange(opening)))
            let qualified = prefix + name
            let chosen = startsAtClosingTag ? opening.location + qualified.utf16.count + middle.utf16.count : opening.location
            return .init(range: .init(location: opening.location, length: NSMaxRange(closing) - opening.location),
                         text: qualified + middle + qualified,
                         selection: .init(location: chosen + prefix.utf16.count, length: name.utf16.count))
        }

        // XML 1.0 NameStartChar and NameChar, restricted to the local part of a QName.
        static func isName(_ value: Substring) -> Bool {
            func startsName(_ scalar: Unicode.Scalar) -> Bool {
                switch scalar.value {
                case 0x41...0x5A, 0x5F, 0x61...0x7A, 0xC0...0xD6, 0xD8...0xF6, 0xF8...0x2FF,
                     0x370...0x37D, 0x37F...0x1FFF, 0x200C...0x200D, 0x2070...0x218F, 0x2C00...0x2FEF,
                     0x3001...0xD7FF, 0xF900...0xFDCF, 0xFDF0...0xFFFD, 0x10000...0xEFFFF: true
                default: false
                }
            }
            guard let first = value.unicodeScalars.first, startsName(first) else { return false }
            return value.unicodeScalars.dropFirst().allSatisfy { scalar in
                switch scalar.value {
                case 0x2D, 0x2E, 0x30...0x39, 0xB7, 0x300...0x36F, 0x203F...0x2040: true
                default: startsName(scalar)
                }
            }
        }
    }

    static func color(_ units: [UInt16], xml: Bool, component: Bool = false,
                      cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        withoutActuallyEscaping(cancelled) { cancellation in
            var c = EditorLexicalCursor(units, cancelled: cancellation)
            do { return try scan(&c, xml: xml, component: component) }
            catch let stop as EditorLexicalStop { return stop.result }
            catch { return .plain(.cancelled) }
        }
    }
    private static func matches(_ text: [UInt16], at index: Int, in c: EditorLexicalCursor) -> Bool {
        index + text.count <= c.units.count && text.indices.allSatisfy { c.units[index + $0] == text[$0] }
    }
    private static func until(_ ending: [UInt16], cursor c: inout EditorLexicalCursor) throws {
        while c.index < c.units.count {
            if matches(ending, at: c.index, in: c) { try c.advance(ending.count); return }
            try c.advance()
        }
    }

    /// A real declaration is distinct from markup examples in opaque text.
    static func documentType(in source: String) throws -> NSRange? {
        guard source.range(of: "<!DOCTYPE", options: .literal) != nil else { return nil }
        var cursor = EditorLexicalCursor(Array(source.utf16), cancelled: { Task.isCancelled })
        let declaration = Array("<!DOCTYPE".utf16)
        let opaque = [(Array("<!--".utf16), Array("-->".utf16)),
                      (Array("<![CDATA[".utf16), Array("]]>".utf16)),
                      (Array("<?".utf16), Array("?>".utf16))]
        while cursor.index < cursor.units.count {
            if cursor.at(cursor.index, 60) {
                if matches(declaration, at: cursor.index, in: cursor) {
                    let start = cursor.index
                    try cursor.advance(declaration.count)
                    try Self.declaration(&cursor)
                    return .init(location: start, length: cursor.index - start)
                }
                if let (opening, closing) = opaque.first(where: { matches($0.0, at: cursor.index, in: cursor) }) {
                    try cursor.advance(opening.count)
                    try until(closing, cursor: &cursor)
                    continue
                }
            }
            try cursor.advance()
        }
        return nil
    }
    private static func name(_ c: inout EditorLexicalCursor) throws {
        while c.index < c.units.count {
            let u = c.units[c.index]
            guard EditorLexicalCursor.name(u) || EditorLexicalCursor.digit(u) || u == 58 || u == 46 else { return }
            try c.advance()
        }
    }

    /// Skip a lexical XML declaration, including a possible internal subset.
    private static func declaration(_ c: inout EditorLexicalCursor) throws {
        var quoted: UInt16?
        var brackets = 0
        while c.index < c.units.count {
            let u = c.units[c.index]
            if let quote = quoted {
                if u == quote { quoted = nil }
            } else if u == 34 || u == 39 {
                quoted = u
            } else if matches([60, 33, 45, 45], at: c.index, in: c) {
                try c.advance(4)
                try until([45, 45, 62], cursor: &c)
                continue
            } else if matches([60, 63], at: c.index, in: c) {
                try c.advance(2)
                try until([63, 62], cursor: &c)
                continue
            } else if u == 91 {
                brackets += 1
            } else if u == 93, brackets > 0 {
                brackets -= 1
            } else if u == 62, brackets == 0 {
                try c.advance()
                return
            }
            try c.advance()
        }
    }

    private static func htmlText(_ element: String, cursor c: inout EditorLexicalCursor) throws {
        let start = c.index
        let spelling = Array(element.utf16)
        let script = element == "script"
        var scriptState = HTMLScriptState.data
        func nameEnds(at offset: Int) -> Bool {
            guard offset + spelling.count < c.units.count else { return false }
            guard spelling.indices.allSatisfy({ i in
                let actual = c.units[offset + i]
                return ((65...90).contains(actual) ? actual + 32 : actual) == spelling[i]
            }) else { return false }
            return [9, 10, 12, 13, 32, 47, 62].contains(c.units[offset + spelling.count])
        }
        while c.index < c.units.count {
            if element != "plaintext", c.at(c.index, 60), c.at(c.index + 1, 47), nameEnds(at: c.index + 2) {
                if scriptState != .doubleEscaped { break }
                scriptState = .escaped
                try c.advance(spelling.count + 2)
            } else if script, scriptState == .data, matches([60, 33, 45, 45], at: c.index, in: c) {
                scriptState = .escaped
                try c.advance(4)
            } else if script, scriptState != .data, matches([45, 45, 62], at: c.index, in: c) {
                scriptState = .data
                try c.advance(3)
            } else if script, scriptState == .escaped, c.at(c.index, 60), nameEnds(at: c.index + 1) {
                scriptState = .doubleEscaped
                try c.advance(spelling.count + 1)
            } else { try c.advance() }
        }
        if c.index > start { try c.emit(start, .string) }
    }

    private static func scan(_ c: inout EditorLexicalCursor, xml: Bool, component: Bool) throws -> TextSyntaxResult {
        if c.cancelled() { throw EditorLexicalStop.cancelled }
        var inTag = false, expectsName = false
        var canStartHTMLText = false
        var htmlTextElement: String?
        while c.index < c.units.count {
            let start = c.index, u = c.units[start]
            if matches([60, 33, 45, 45], at: start, in: c) {
                try c.advance(4); try until([45, 45, 62], cursor: &c); try c.emit(start, .comment)
                inTag = false; continue
            }
            if matches([60, 33, 91, 67, 68, 65, 84, 65, 91], at: start, in: c) {
                try c.advance(9); try until([93, 93, 62], cursor: &c); try c.emit(start, .string)
                inTag = false; continue
            }
            if xml, u == 60, !inTag, c.at(start + 1, 63) || c.at(start + 1, 33) {
                try c.advance(2)
                if c.at(start + 1, 63) { try until([63, 62], cursor: &c) }
                else { try declaration(&c) }
                try c.emit(start, .comment)
                continue
            }
            if u == 60, c.index + 1 < c.units.count,
               EditorLexicalCursor.name(c.units[start + 1]) || [47, 33, 63].contains(c.units[start + 1])
                || xml && c.at(start + 1, 58) {
                try c.advance()
                canStartHTMLText = !xml && !inTag && ![47, 33, 63].contains(c.units[c.index])
                htmlTextElement = nil
                if c.at(c.index, 47) || c.at(c.index, 33) || c.at(c.index, 63) { try c.advance() }
                try c.emit(start, .punctuation); inTag = true; expectsName = true; continue
            }
            if inTag {
                if u == 34 || u == 39 {
                    try c.advance()
                    while c.index < c.units.count {
                        let closed = c.units[c.index] == u
                        try c.advance(); if closed { break }
                    }
                    try c.emit(start, .string)
                } else if u == 62 || (u == 47 || u == 63) && c.at(start + 1, 62) {
                    try c.advance(u == 62 ? 1 : 2); try c.emit(start, .punctuation); inTag = false
                    if let htmlTextElement, !component || u == 62 { try htmlText(htmlTextElement, cursor: &c) }
                    htmlTextElement = nil
                } else if EditorLexicalCursor.name(u) || EditorLexicalCursor.digit(u) || u == 58 {
                    try name(&c)
                    if expectsName, canStartHTMLText, c.index - start <= 9 {
                        let tag = String(decoding: c.units[start..<c.index], as: UTF16.self).lowercased()
                        if htmlTextElements.contains(tag) { htmlTextElement = tag }
                    }
                    try c.emit(start, expectsName ? .keyword : .property); expectsName = false
                } else {
                    try c.advance()
                    if u == 61 || u == 91 || u == 93 { try c.emit(start, .punctuation) }
                }
            } else if u == 38 {
                // A bounded entity-shaped lexeme, not entity expansion.
                var end = start + 1
                while end < c.units.count && end - start <= 64
                    && (EditorLexicalCursor.name(c.units[end]) || EditorLexicalCursor.digit(c.units[end]) || c.units[end] == 35) { end += 1 }
                if c.at(end, 59) { try c.advance(end - start + 1); try c.emit(start, .literal) }
                else { try c.advance() }
            } else { try c.advance() }
        }
        return c.finish()
    }

    static func openingTag(in text: String, endingAt caret: Int, closedAt closing: Int) -> Int? {
        let source = text as NSString
        guard caret > 0, caret <= closing, closing + 1 < source.length,
              source.character(at: caret - 1) == 62, source.character(at: closing) == 60,
              source.character(at: closing + 1) == 47,
              case .tokens(let tokens) = color(Array(text.utf16), xml: true, cancelled: { false }) else { return nil }
        let outline = xmlOutline(source, lines: EditorLineIndex(text), tokens: tokens, cancelled: { false })
        return outline.scopes.lazy.compactMap(\.tags).first {
            $0.opening.upperBound == caret && $0.closing.lowerBound == closing
        }?.opening.lowerBound
    }

    static func isEmptyHTMLBlock(in text: String, opening: Int, caret: Int, closing: Int) -> Bool {
        let source = text as NSString
        guard opening < caret - 2, source.character(at: opening) == 60, source.character(at: caret - 1) == 62,
              closing + 2 < source.length, source.character(at: closing) == 60, source.character(at: closing + 1) == 47,
              case .tokens(let tokens) = color(Array(text.utf16), xml: false, cancelled: { false }),
              let start = tokens.firstIndex(where: { $0.range.location == opening && $0.kind == .punctuation && $0.range.length == 1 }),
              let end = tokens.firstIndex(where: { $0.range.location == closing && $0.kind == .punctuation && $0.range.length == 2 }),
              start + 2 < end, end + 2 < tokens.count else { return false }
        let openName = tokens[start + 1], closeName = tokens[end + 1]
        let openEnd = tokens[end - 1], closeEnd = tokens[end + 2]
        guard openName.kind == .keyword && openName.range.location == opening + 1,
              closeName.kind == .keyword && closeName.range.location == closing + 2,
              openEnd.kind == .punctuation && openEnd.range == .init(location: caret - 1, length: 1),
              closeEnd.kind == .punctuation && closeEnd.range.length == 1 && source.character(at: closeEnd.range.location) == 62,
              tokens[(start + 2)..<(end - 1)].allSatisfy({ source.character(at: $0.range.location) != 60 })
        else { return false }
        let name = source.substring(with: openName.range).lowercased()
        return htmlIndentableBlocks.contains(name) && name == source.substring(with: closeName.range).lowercased()
    }

    struct Attribute {
        let name: String
        let value: NSRange
    }

    static func attributes(in range: Range<Int>, source: NSString) -> [Attribute]? {
        var cursor = range.lowerBound
        var result: [Attribute] = []
        func skipSpace() {
            while cursor < range.upperBound && EditorLexicalCursor.white(source.character(at: cursor)) { cursor += 1 }
        }
        while cursor < range.upperBound {
            if Task.isCancelled { return nil }
            let beforeSpace = cursor
            skipSpace()
            if cursor == range.upperBound { break }
            guard beforeSpace < cursor else { return nil }
            let start = cursor
            while cursor < range.upperBound {
                let unit = source.character(at: cursor)
                if unit == 61 || EditorLexicalCursor.white(unit) { break }
                cursor += 1
            }
            guard cursor > start else { return nil }
            let name = source.substring(with: .init(location: start, length: cursor - start))
            skipSpace()
            guard cursor < range.upperBound, source.character(at: cursor) == 61 else { return nil }
            cursor += 1
            skipSpace()
            guard cursor < range.upperBound else { return nil }
            let quote = source.character(at: cursor)
            guard quote == 34 || quote == 39 else { return nil }
            cursor += 1
            let value = cursor
            while cursor < range.upperBound && source.character(at: cursor) != quote { cursor += 1 }
            guard cursor < range.upperBound else { return nil }
            result.append(.init(name: name, value: .init(location: value, length: cursor - value)))
            cursor += 1
        }
        return result
    }

    private static func projectOutlineLabel(_ tag: String, in source: NSString, attributes range: Range<Int>,
                                            root: String?, parent: String?) -> String? {
        let identity: Set<String>
        switch (root, parent, tag) {
        case ("Solution", "Solution", "Folder"), ("Solution", "Folder", "Folder"):
            identity = ["Name"]
        case ("Solution", "Solution", "Project"), ("Solution", "Folder", "Project"),
             ("Solution", "Folder", "File"):
            identity = ["Path"]
        case ("Project", "Project", "Target"):
            identity = ["Name"]
        case ("Project", "Project", "Import"), ("Project", "ImportGroup", "Import"):
            identity = ["Project"]
        case ("Project", "ItemGroup", "PackageReference"), ("Project", "ItemGroup", "ProjectReference"),
             ("Project", "ItemGroup", "PackageVersion"):
            identity = ["Include", "Update"]
        default: return nil
        }
        guard range.count <= 2_048, let attributes = attributes(in: range, source: source) else { return nil }
        let matches = attributes.filter { identity.contains($0.name) }
        guard matches.count == 1, let selected = matches.first,
              (1...EditorDocumentOutline.maximumTitleUnits).contains(selected.value.length) else { return nil }
        let text = source.substring(with: selected.value).trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, !text.unicodeScalars.contains(where: {
            switch $0.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: true
            default: false
            }
        }) else { return nil }
        return tag + " · " + text
    }

    static func xmlOutline(_ source: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken],
                           cancelled: () -> Bool)
        -> (entries: [EditorDocumentOutline.Entry], scopes: [EditorDocumentOutline.Scope], limited: Bool,
            diagnostic: EditorDiagnostic?) {
        struct Tag {
            let name: String
            let start: Int
            let endOfName: Int
            let closing: Bool
        }
        var entries: [EditorDocumentOutline.Entry] = []
        var scopes: [EditorDocumentOutline.Scope] = []
        var open: [(entry: EditorDocumentOutline.Entry, headerLine: Int, opening: Range<Int>)] = []
        var pending: Tag?
        var lastTagEnd = 0
        var limited = false
        var diagnostic: EditorDiagnostic?
        func report(at offset: Int, _ message: String, closing: MissingClosingTag? = nil) {
            guard diagnostic == nil, let location = lines.location(at: offset) else { return }
            diagnostic = .init(offset: offset, line: location.line, column: location.column, message: message,
                               xmlClosingTag: closing)
        }
        for (index, token) in tokens.enumerated() {
            if index.isMultiple(of: 128), cancelled() { return ([], [], true, nil) }
            guard token.kind == .punctuation else { continue }
            let start = token.range.location
            let unit = source.character(at: start)
            let length = token.range.length
            if unit == 60 {
                if let pending {
                    report(at: pending.start, "Finish this tag with > before starting another tag.")
                    open.removeAll()
                    limited = true
                }
                pending = nil
                let closing = length == 2 && source.character(at: start + 1) == 47
                guard length == 1 || closing, index + 1 < tokens.count else { continue }
                let name = tokens[index + 1]
                guard name.kind == .keyword, name.range.location == start + length,
                      name.range.length <= maximumTagNameLength, source.character(at: name.range.location) != 45 else {
                    open.removeAll()
                    limited = true
                    continue
                }
                pending = Tag(name: source.substring(with: name.range), start: start,
                              endOfName: NSMaxRange(name.range), closing: closing)
                continue
            }
            let empty = unit == 47 && length == 2
            guard (unit == 62 && length == 1) || empty, let tag = pending else { continue }
            pending = nil
            let end = NSMaxRange(token.range)
            lastTagEnd = end
            if tag.closing {
                let suffixLength = start - tag.endOfName
                guard (0...256).contains(suffixLength) else {
                    open.removeAll()
                    limited = true
                    continue
                }
                guard !empty,
                      source.substring(with: .init(location: tag.endOfName, length: suffixLength))
                          .utf16.allSatisfy(EditorLexicalCursor.white) else {
                    report(at: tag.start, "End this closing tag after its name.")
                    open.removeAll()
                    limited = true
                    continue
                }
                guard let parent = open.last else {
                    if !limited { report(at: tag.start, "This closing tag has no matching opening tag.") }
                    limited = true
                    continue
                }
                guard parent.entry.title.utf16.elementsEqual(tag.name.utf16) else {
                    report(at: tag.start, "Expected </\(parent.entry.title)> here.")
                    open.removeAll()
                    limited = true
                    continue
                }
                open.removeLast()
                scopes.append(.init(entry: parent.entry, end: end, contentStartsAfterLine: parent.headerLine,
                                    tags: .init(opening: parent.opening, closing: tag.start..<end)))
            } else {
                guard entries.count < EditorDocumentOutline.maximumEntries, open.count < 64 else {
                    limited = true
                    break
                }
                guard let line = lines.location(at: tag.start)?.line,
                      let header = lines.location(at: start)?.line else { continue }
                var entry = EditorDocumentOutline.Entry(title: tag.name, line: line, offset: tag.start,
                                                        depth: open.count, kind: .element)
                if start > tag.endOfName {
                    let range = tag.endOfName..<start
                    entry.valueRange = range
                    entry.headingDetail = projectOutlineLabel(tag.name, in: source, attributes: range,
                        root: open.first?.entry.title, parent: open.last?.entry.title)
                }
                entries.append(entry)
                if !empty { open.append((entry, header, tag.start..<end)) }
            }
        }
        if !limited {
            if let pending {
                if let tail = tokens.last, tail.kind == .string, tail.range.location >= pending.endOfName,
                   (tail.range.length == 1 || source.character(at: tail.range.location) != source.character(at: NSMaxRange(tail.range) - 1)) {
                    report(at: tail.range.location, "Close this quoted attribute.")
                } else { report(at: pending.start, "Finish this tag with >.") }
            } else if let last = open.last {
                let name = last.entry.title
                let parts = name.split(separator: ":", omittingEmptySubsequences: false)
                let tail = source.substring(from: lastTagEnd)
                // A trailing partial tag, entity, comment or CDATA section
                // makes EOF ambiguous even if the opener is already known.
                let safeTail = !tail.contains("<") && !tail.contains("&") && !tail.contains("]]>")
                let closing = safeTail && (1...2).contains(parts.count) && parts.allSatisfy(TagRename.isName)
                    ? MissingClosingTag(name: name, opening: last.entry.offset, insertion: source.length) : nil
                report(at: last.entry.offset, "Add a closing </\(name)> tag.", closing: closing)
            }
        }
        return (entries, scopes.sorted { $0.entry.offset < $1.entry.offset }, limited || pending != nil || !open.isEmpty, diagnostic)
    }
}
