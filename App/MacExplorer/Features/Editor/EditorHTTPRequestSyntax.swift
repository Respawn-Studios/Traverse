import Foundation

/// Highlights request files in the editor. Scripts, URLs and file references stay text.
enum EditorHTTPRequestSyntax {
    static func findVariable(in draft: String, at caret: Int, toward direction: EditorDraftReferenceDirection,
                             cancelled: @Sendable () -> Bool) -> EditorDraftReferenceResult {
        guard draft.utf8.count <= EditorDocumentPreview.maximumBytes, !cancelled() else {
            return .unavailable("Traverse couldn’t check the complete HTTP request draft for this variable.")
        }
        let lines = EditorLineIndex(draft)
        let (syntax, _) = prepare(draft, lines: lines, cancelled: cancelled)
        guard case .tokens(let tokens) = syntax else {
            return .unavailable("Traverse couldn’t check the complete HTTP request draft for this variable.")
        }
        let source = draft as NSString
        guard let selected = tokens.first(where: { $0.range.contains(caret) }),
              let identifier = variableName(selected, in: source), direction != .target || selected.kind == .literal else {
            return .unavailable("Place the caret in a file variable such as {{name}}.")
        }
        let kind: TextSyntaxToken.Kind = direction == .target ? .property : .literal
        let label = direction == .target ? "@" + identifier : "{{" + identifier + "}}"
        var rows: [EditorDraftReferenceResult.Match] = []
        for (index, token) in tokens.enumerated() {
            if index.isMultiple(of: 128), cancelled() { return .unavailable("") }
            guard token.kind == kind, variableName(token, in: source) == identifier,
                  let location = lines.location(at: token.range.location) else { continue }
            if rows.count == EditorDraftReferenceResult.maximumMatches {
                return .matches(identifier: identifier, rows: rows, hasMore: true)
            }
            rows.append(.init(offset: token.range.location, line: location.line, excerpt: label))
        }
        guard !rows.isEmpty else {
            return .unavailable(direction == .target ? "No matching file variable is declared in this draft."
                : "No matching variable references were found in this draft.")
        }
        return .matches(identifier: identifier, rows: rows, hasMore: false)
    }

    private static func variableName(_ token: TextSyntaxToken, in source: NSString) -> String? {
        // Only literal file identifiers. System variables, nested values and
        // request/response expressions are outside this source navigation.
        guard (2...128).contains(token.range.length) else { return nil }
        let spelling = source.substring(with: token.range)
        let name: String
        switch token.kind {
        case .property where spelling.hasPrefix("@"):
            name = String(spelling.dropFirst())
        case .literal where spelling.hasPrefix("{{") && spelling.hasSuffix("}}"):
            name = spelling.dropFirst(2).dropLast(2).trimmingCharacters(in: .whitespaces)
        default: return nil
        }
        guard (1...64).contains(name.utf16.count), let first = name.utf16.first,
              EditorLexicalCursor.asciiIdentifierStart(first),
              name.utf16.allSatisfy({ EditorLexicalCursor.asciiIdentifierContinuation($0) || $0 == 45 }) else { return nil }
        return name
    }

    static func prepare(_ text: String, lines: EditorLineIndex, hurl: Bool = false,
                        cancelled: @Sendable () -> Bool) -> (TextSyntaxResult, EditorDocumentOutline) {
        withoutActuallyEscaping(cancelled) { cancelled in
            var scanner = Scanner(cursor: .init(Array(text.utf16), cancelled: cancelled), hurl: hurl)
            do {
                for row in 0..<lines.contentLineCount {
                    if cancelled() { throw EditorLexicalStop.cancelled }
                    if let line = lines.contentRange(at: row) { try scanner.read(line, number: row + 1) }
                }
                scanner.finishRequest(at: scanner.cursor.units.count + 1)
                let syntax = scanner.cursor.finish()
                guard case .tokens = syntax else { return (syntax, .init(availability: .limited, entries: [])) }
                return (syntax, .init(availability: scanner.isLimited ? .limited : .ready,
                                      entries: scanner.entries, scopes: scanner.scopes))
            } catch let stop as EditorLexicalStop {
                return (stop.result, .init(availability: .limited, entries: []))
            } catch {
                return (.plain(.cancelled), .init(availability: .limited, entries: []))
            }
        }
    }

    private struct Scanner {
        private static let hurlSections: Set<String> = [
            "BasicAuth", "Query", "QueryStringParams", "Form", "FormParams", "Multipart", "MultipartFormData",
            "Cookies", "Options", "Captures", "Asserts",
        ]
        var cursor: EditorLexicalCursor
        let hurl: Bool
        var entries: [EditorDocumentOutline.Entry] = []
        var scopes: [EditorDocumentOutline.Scope] = []
        var isLimited = false
        private enum Part { case prelude, headers, body }
        private var part = Part.prelude
        private var script = false
        private var name: String?
        private var request: EditorDocumentOutline.Entry?
        private var hurlBodyEnd = 0
        private var hurlFence = false
        private var hurlAsserts = false

        init(cursor: EditorLexicalCursor, hurl: Bool) { self.cursor = cursor; self.hurl = hurl }

        mutating func read(_ line: NSRange, number: Int) throws {
            let after = NSMaxRange(line)
            let end = cursor.at(after - 1, 13) ? after - 1 : after
            let start = try cursor.horizontalEnd(line.location)
            if hurl { try readHurl(start: start, end: end, line: line, number: number); return }
            if script {
                if has("%}", at: start, before: end) { script = false }
                return
            }
            guard start < end else {
                if part == .headers { part = .body }
                return
            }
            if has("###", at: start, before: end), start + 3 == end || EditorLexicalCursor.horizontal(cursor.units[start + 3]) {
                finishRequest(at: line.location)
                part = .prelude
                name = try readName(at: start + 3, end: end)
                try cursor.emit(start, .comment, end: end)
                return
            }
            if try beginScript(at: start, end: end) { return }
            if part != .body, cursor.at(start, 35) || has("//", at: start, before: end) {
                let leader = cursor.at(start, 35) ? 1 : 2
                let annotation = try cursor.horizontalEnd(start + leader)
                if part == .prelude, has("@name", at: annotation, before: end),
                   annotation + 5 < end, [9, 32, 61].contains(cursor.units[annotation + 5]) {
                    name = try readName(at: annotation + 5, end: end) ?? name
                }
                try cursor.emit(start, .comment, end: end)
                return
            }
            switch part {
            case .prelude:
                if cursor.at(start, 64) { try variableDefinition(at: start, end: end); return }
                try requestLine(at: start, end: end, number: number)
            case .headers:
                try headerOrVariables(start: start, end: end)
            case .body:
                try emitVariables(in: start..<end)
            }
        }

        private mutating func headerOrVariables(start: Int, end: Int) throws {
            var fieldEnd = start
            while fieldEnd < end, isHeaderUnit(cursor.units[fieldEnd]) { fieldEnd += 1; try cursor.poll() }
            if fieldEnd > start, fieldEnd < end, cursor.at(fieldEnd, 58) {
                try cursor.emit(start, .property, end: fieldEnd)
                try cursor.emit(fieldEnd, .punctuation, end: fieldEnd + 1)
                try emitVariables(in: (fieldEnd + 1)..<end)
            } else { try emitVariables(in: start..<end) }
        }

        private mutating func readHurl(start: Int, end: Int, line: NSRange, number: Int) throws {
            guard start < end else { return }
            if start < hurlBodyEnd {
                try emitVariables(in: start..<min(end, hurlBodyEnd), surrounding: .string)
                return
            }
            if hurlFence {
                try emitVariables(in: start..<end, surrounding: .string)
                if has("```", at: start, before: end) {
                    let tail = try cursor.horizontalEnd(start + 3)
                    if tail >= end || cursor.at(tail, 35) { hurlFence = false }
                }
                return
            }
            if cursor.at(start, 35) { try cursor.emit(start, .comment, end: end); return }
            if request != nil {
                if let fence = try hurlFenceStart(from: start, through: end) {
                    try emitVariables(in: start..<fence)
                    try cursor.emit(fence, .string, end: end)
                    hurlFence = true
                    return
                }
                if cursor.at(start, 91), try hurlSection(start: start, end: end, number: number) { return }
                if cursor.at(start, 123) && !has("{{", at: start, before: end) || cursor.at(start, 91) || cursor.at(start, 60) {
                    let bodyEnd = if cursor.at(start, 60) { try hurlXMLBodyEnd(start) } else { try hurlJSONBodyEnd(start) }
                    hurlBodyEnd = bodyEnd ?? cursor.units.count
                    try emitVariables(in: start..<min(end, hurlBodyEnd), surrounding: .string)
                    return
                }
                if try hurlResponse(start: start, end: end, number: number) { return }
                if let literal = ["file,", "hex,", "base64,"].first(where: { has($0, at: start, before: end) }) {
                    var offset = start + literal.utf16.count
                    while offset < cursor.units.count, !cursor.at(offset, 59) {
                        try cursor.poll()
                        if let placeholder = try variableEnd(at: offset, before: cursor.units.count) { offset = placeholder }
                        else { offset += cursor.at(offset, 92) ? 2 : 1 }
                    }
                    hurlBodyEnd = min(offset + 1, cursor.units.count)
                    try emitVariables(in: start..<min(end, hurlBodyEnd), surrounding: .string)
                    return
                }
                if cursor.at(start, 96) {
                    try emitVariables(in: start..<end, surrounding: .string)
                    return
                }
            }
            try requestLine(at: start, end: end, number: number, lineStart: line.location)
            if request?.line != number { try headerOrVariables(start: start, end: end) }
        }

        private mutating func hurlFenceStart(from start: Int, through end: Int) throws -> Int? {
            if has("```", at: start, before: end) { return start }
            guard hurlAsserts else { return nil }
            var offset = start, quoted = false
            while offset < end {
                try cursor.poll()
                if cursor.at(offset, 92) { offset += 2; continue }
                if cursor.at(offset, 34) { quoted.toggle() }
                if !quoted {
                    if cursor.at(offset, 35) { break }
                    if has("```", at: offset, before: end) { return offset }
                }
                offset += 1
            }
            return nil
        }

        private mutating func hurlSection(start: Int, end: Int, number: Int) throws -> Bool {
            var closing = start + 1
            while closing < end, closing - start <= 32, EditorLexicalCursor.asciiIdentifierContinuation(cursor.units[closing]) {
                closing += 1
            }
            guard closing < end, cursor.at(closing, 93) else { return false }
            let label = String(decoding: cursor.units[(start + 1)..<closing], as: UTF16.self)
            guard Self.hurlSections.contains(label) else { return false }
            let tail = try cursor.horizontalEnd(closing + 1)
            guard tail >= end || cursor.at(tail, 35) else { return false }
            try cursor.emit(start, .type, end: closing + 1)
            if tail < end { try cursor.emit(tail, .comment, end: end) }
            addHurlHeading(label, at: start, line: number)
            hurlAsserts = label == "Asserts"
            return true
        }

        private mutating func hurlResponse(start: Int, end: Int, number: Int) throws -> Bool {
            for version in ["HTTP/1.0", "HTTP/1.1", "HTTP/2", "HTTP/3", "HTTP"] where has(version, at: start, before: end) {
                let next = start + version.utf16.count
                guard next < end, EditorLexicalCursor.horizontal(cursor.units[next]) else { continue }
                let status = try cursor.horizontalEnd(next)
                guard status < end else { return false }
                let count = cursor.at(status, 42) ? 1 : 3
                let stop = status + count
                guard stop <= end, count == 1 || cursor.units[status..<stop].allSatisfy(EditorLexicalCursor.digit),
                      stop == end || EditorLexicalCursor.horizontal(cursor.units[stop]) || cursor.at(stop, 35) else { return false }
                let tail = try cursor.horizontalEnd(stop)
                guard tail >= end || cursor.at(tail, 35) else { return false }
                try cursor.emit(start, .keyword, end: next)
                try cursor.emit(status, .number, end: stop)
                if tail < end { try cursor.emit(tail, .comment, end: end) }
                addHurlHeading(version + " " + String(decoding: cursor.units[status..<stop], as: UTF16.self) + " response",
                    at: start, line: number)
                hurlAsserts = false
                return true
            }
            return false
        }

        private mutating func addHurlHeading(_ title: String, at offset: Int, line: Int) {
            guard entries.count < EditorDocumentOutline.maximumEntries else { isLimited = true; return }
            entries.append(.init(title: title, line: line, offset: offset, depth: 1, kind: .heading))
        }

        // Raw bodies can contain request-looking lines. Find their closing
        // delimiter before returning to the request grammar.
        private mutating func hurlJSONBodyEnd(_ start: Int) throws -> Int? {
            let end = cursor.units.count
            var offset = start, stack: [UInt16] = [], quoted = false
            while offset < end {
                try cursor.poll()
                let unit = cursor.units[offset]
                if quoted {
                    if unit == 92 { offset += 2; continue }
                    if unit == 34 { quoted = false }
                } else if let placeholder = try variableEnd(at: offset, before: end) {
                    offset = placeholder
                    continue
                } else {
                    switch unit {
                    case 34: quoted = true
                    case 91, 123:
                        guard stack.count < 128 else { return nil }
                        stack.append(unit == 91 ? 93 : 125)
                    case 93, 125:
                        guard stack.popLast() == unit else { return nil }
                        if stack.isEmpty { return offset + 1 }
                    case 35:
                        while offset + 1 < end, ![10, 13].contains(cursor.units[offset + 1]) {
                            offset += 1; try cursor.poll()
                        }
                    default: break
                    }
                }
                offset += 1
            }
            return nil
        }

        private mutating func hurlXMLBodyEnd(_ start: Int) throws -> Int? {
            let end = cursor.units.count
            var offset = start, stack: [Range<Int>] = []
            while offset < end {
                while offset < end, !cursor.at(offset, 60) { offset += 1; try cursor.poll() }
                guard offset < end else { return nil }
                let nameStart = offset + (cursor.at(offset + 1, 47) ? 2 : 1)
                let closes = nameStart == offset + 2
                if let special = [("<!--", "-->"), ("<![CDATA[", "]]>"), ("<?", "?>")]
                    .first(where: { has($0.0, at: offset, before: end) }) {
                    offset += special.0.utf16.count
                    while offset < end, !has(special.1, at: offset, before: end) { offset += 1; try cursor.poll() }
                    guard offset < end else { return nil }
                    offset += special.1.utf16.count
                    continue
                }
                guard nameStart < end, EditorLexicalCursor.name(cursor.units[nameStart]) else { return nil }
                offset = nameStart + 1
                while offset < end, EditorLexicalCursor.name(cursor.units[offset]) || [46, 58].contains(cursor.units[offset])
                    || EditorLexicalCursor.digit(cursor.units[offset]) { offset += 1; try cursor.poll() }
                let name = nameStart..<offset
                guard name.count <= 180, stack.count < 128 else { return nil }
                var quote: UInt16?
                while offset < end, quote != nil || !cursor.at(offset, 62) {
                    try cursor.poll()
                    let unit = cursor.units[offset]
                    if let open = quote {
                        if unit == open { quote = nil }
                    } else if unit == 34 || unit == 39 { quote = unit }
                    else if unit == 60 { return nil }
                    offset += 1
                }
                guard offset < end else { return nil }
                if closes {
                    guard let prior = stack.popLast(), cursor.units[prior].elementsEqual(cursor.units[name]) else { return nil }
                } else if !cursor.at(offset - 1, 47) { stack.append(name) }
                offset += 1
                if stack.isEmpty { return offset }
            }
            return nil
        }

        mutating func finishRequest(at offset: Int) {
            if let request { scopes.append(.init(entry: request, end: offset, contentStartsAfterLine: request.line)) }
            request = nil
        }

        private mutating func requestLine(at start: Int, end: Int, number: Int, lineStart: Int? = nil) throws {
            var target = start
            var method = "GET"
            if hurl || !isTarget(at: start, end: end, short: true) {
                var methodEnd = start
                while methodEnd < end, methodEnd - start <= 24,
                      (65...90).contains(cursor.units[methodEnd]) || !hurl && cursor.at(methodEnd, 45) { methodEnd += 1 }
                guard methodEnd > start, methodEnd < end, methodEnd - start <= 24,
                      EditorLexicalCursor.horizontal(cursor.units[methodEnd]) else { return }
                target = try cursor.horizontalEnd(methodEnd)
                guard target < end, isTarget(at: target, end: end, short: false) else { return }
                method = String(decoding: cursor.units[start..<methodEnd], as: UTF16.self)
                try cursor.emit(start, .keyword, end: methodEnd)
            }
            if hurl {
                finishRequest(at: lineStart ?? start)
                hurlAsserts = false
            }
            var targetEnd = target
            while targetEnd < end, !EditorLexicalCursor.horizontal(cursor.units[targetEnd]) {
                targetEnd = try variableEnd(at: targetEnd, before: end) ?? (targetEnd + 1)
                try cursor.poll()
            }
            try emitVariables(in: target..<targetEnd, surrounding: .string)
            if !hurl {
                let version = try cursor.horizontalEnd(targetEnd)
                var scriptStart = version
                if has("HTTP/", at: version, before: end) {
                    var versionEnd = version + 5
                    while versionEnd < end, !EditorLexicalCursor.horizontal(cursor.units[versionEnd]) {
                        versionEnd += 1; try cursor.poll()
                    }
                    try cursor.emit(version, .literal, end: versionEnd)
                    scriptStart = try cursor.horizontalEnd(versionEnd)
                }
                _ = try beginScript(at: scriptStart, end: end)
            } else {
                let comment = try cursor.horizontalEnd(targetEnd)
                if comment < end, cursor.at(comment, 35) { try cursor.emit(comment, .comment, end: end) }
            }
            part = .headers
            guard entries.count < EditorDocumentOutline.maximumEntries else { isLimited = true; return }
            let row = EditorDocumentOutline.Entry(title: name ?? "\(method) request", line: number, offset: start,
                                                  depth: 0, kind: .heading)
            entries.append(row)
            request = row
        }

        private mutating func variableDefinition(at start: Int, end: Int) throws {
            var stop = start + 1
            while stop < end, isHeaderUnit(cursor.units[stop]) { stop += 1; try cursor.poll() }
            let equals = try cursor.horizontalEnd(stop)
            guard stop > start + 1, equals < end, cursor.at(equals, 61) else { return }
            try cursor.emit(start, .property, end: stop)
            try cursor.emit(equals, .punctuation, end: equals + 1)
            try emitVariables(in: (equals + 1)..<end)
        }

        private mutating func beginScript(at start: Int, end: Int) throws -> Bool {
            guard start < end, cursor.at(start, 60) || cursor.at(start, 62),
                  has("{%", at: try cursor.horizontalEnd(start + 1), before: end) else { return false }
            var trimmedEnd = end
            while trimmedEnd > start, EditorLexicalCursor.horizontal(cursor.units[trimmedEnd - 1]) {
                trimmedEnd -= 1; try cursor.poll()
            }
            script = !has("%}", at: trimmedEnd - 2, before: trimmedEnd)
            return true
        }

        private mutating func variableEnd(at start: Int, before end: Int) throws -> Int? {
            guard has("{{", at: start, before: end) else { return nil }
            var index = start + 2
            while index < end, !cursor.at(index, 123), !cursor.at(index, 125) { index += 1; try cursor.poll() }
            return index > start + 2 && has("}}", at: index, before: end) ? index + 2 : nil
        }

        private mutating func emitVariables(in range: Range<Int>, surrounding: TextSyntaxToken.Kind? = nil) throws {
            var index = range.lowerBound, plain = index
            while index < range.upperBound {
                if let end = try variableEnd(at: index, before: range.upperBound) {
                    if let surrounding { try cursor.emit(plain, surrounding, end: index) }
                    try cursor.emit(index, .literal, end: end)
                    plain = end
                    index = end
                } else { index += 1; try cursor.poll() }
            }
            if let surrounding { try cursor.emit(plain, surrounding, end: range.upperBound) }
        }

        private mutating func readName(at first: Int, end: Int) throws -> String? {
            let start = try cursor.horizontalEnd(first)
            let nameStart = try cursor.horizontalEnd(cursor.at(start, 61) ? start + 1 : start)
            guard nameStart < end else { return nil }
            let maxTitle = EditorDocumentOutline.maximumTitleUnits
            var stop = min(end, nameStart + maxTitle - 1)
            if stop < end, (0xd800...0xdbff).contains(cursor.units[stop - 1]) { stop -= 1 }
            let value = String(decoding: cursor.units[nameStart..<stop], as: UTF16.self).trimmingCharacters(in: .whitespaces)
            return value.isEmpty ? nil : value + (stop < end ? "…" : "")
        }

        private func isTarget(at start: Int, end: Int, short: Bool) -> Bool {
            has("https://", at: start, before: end) || has("http://", at: start, before: end)
                || has("{{", at: start, before: end) || !short && (cursor.at(start, 47) || cursor.at(start, 42))
        }

        private func isHeaderUnit(_ unit: UInt16) -> Bool {
            EditorLexicalCursor.asciiIdentifierContinuation(unit) || unit == 45 || unit == 46
        }

        private func has(_ text: String, at start: Int, before end: Int) -> Bool {
            let count = text.utf16.count
            return start >= 0 && start + count <= end && cursor.units[start..<(start + count)].elementsEqual(text.utf16)
        }
    }
}
