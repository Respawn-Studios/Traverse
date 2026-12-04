import Foundation

/// Lexical presentation for CMake text already in the editor. Includes and
/// variables stay literal. No project tools or additional files are opened.
enum EditorCMakeSyntax {
    private static let controlWords: Set<String> = [
        "block", "endblock", "if", "elseif", "else", "endif", "while", "endwhile", "foreach", "endforeach",
        "function", "endfunction", "macro", "endmacro", "project", "cmake_minimum_required"
    ]
    private static let targetDeclarations: Set<String> = ["add_library", "add_executable", "add_custom_target"]
    private static let targetCommands: Set<String> = [
        "add_dependencies", "target_compile_definitions", "target_compile_features", "target_compile_options",
        "target_include_directories", "target_link_directories", "target_link_libraries", "target_link_options",
        "target_precompile_headers", "target_sources"
    ]
    private static let linkModifiers: Set<String> = [
        "INTERFACE", "LINK_INTERFACE_LIBRARIES", "LINK_PRIVATE", "LINK_PUBLIC", "PRIVATE", "PUBLIC",
        "debug", "general", "optimized"
    ]

    static func color(_ units: [UInt16], cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        withoutActuallyEscaping(cancelled) { cancellation in
            var cursor = EditorLexicalCursor(units, cancelled: cancellation)
            do { return try scan(&cursor) }
            catch let error as EditorLexicalStop { return error.result }
            catch { return .plain(.cancelled) }
        }
    }

    private static func scan(_ cursor: inout EditorLexicalCursor) throws -> TextSyntaxResult {
        var depth = 0, startsStatement = true, startsArgument = true
        while cursor.index < cursor.units.count {
            let start = cursor.index, unit = cursor.units[start]
            if EditorLexicalCursor.white(unit) {
                if depth == 0 && (unit == 10 || unit == 13) { startsStatement = true }
                startsArgument = true
                try cursor.advance()
                continue
            }
            if unit == 35 {
                try cursor.advance()
                if try !readBracket(&cursor) {
                    while cursor.index < cursor.units.count && !cursor.at(cursor.index, 10) && !cursor.at(cursor.index, 13) {
                        try cursor.advance()
                    }
                }
                try cursor.emit(start, .comment)
                startsArgument = true
                continue
            }
            if unit == 40 || unit == 41 {
                depth = unit == 40 ? depth + 1 : max(0, depth - 1)
                try cursor.advance()
                try cursor.emit(start, .punctuation)
                startsArgument = true
                startsStatement = false
                continue
            }
            if startsStatement && depth == 0 && EditorLexicalCursor.asciiIdentifierStart(unit) {
                try cursor.advance()
                while cursor.index < cursor.units.count && EditorLexicalCursor.asciiIdentifierContinuation(cursor.units[cursor.index]) {
                    try cursor.advance()
                }
                let opening = try cursor.horizontalEnd(cursor.index)
                if cursor.at(opening, 40) {
                    let word = cursor.index - start <= 32 ? String(decoding: cursor.units[start..<cursor.index], as: UTF16.self).lowercased() : ""
                    try cursor.emit(start, controlWords.contains(word) ? .keyword : .function)
                }
            } else if unit == 34 {
                try cursor.advance()
                while cursor.index < cursor.units.count {
                    let offset = cursor.index
                    let escaped = cursor.at(offset, 92)
                    try cursor.advance(escaped ? min(2, cursor.units.count - offset) : 1)
                    if cursor.at(offset, 34) { break }
                }
                try cursor.emit(start, .string)
            } else if startsArgument, unit == 91, try readBracket(&cursor) {
                try cursor.emit(start, .string)
            } else if unit == 36, let end = try variableEnd(&cursor) {
                try cursor.advance(end - start)
                try cursor.emit(start, .property)
            } else {
                try cursor.advance(unit == 92 ? min(2, cursor.units.count - start) : 1)
            }
            startsStatement = false
            startsArgument = false
        }
        return cursor.finish()
    }

    private static func readBracket(_ cursor: inout EditorLexicalCursor) throws -> Bool {
        let start = cursor.index
        guard cursor.at(start, 91) else { return false }
        var end = start + 1
        while cursor.at(end, 61) { end += 1; try cursor.poll() }
        guard cursor.at(end, 91) else { return false }
        let width = end - start - 1
        try cursor.advance(end + 1 - start)
        while cursor.index < cursor.units.count {
            let closing = cursor.index
            try cursor.advance()
            guard cursor.at(closing, 93) else { continue }
            while cursor.at(cursor.index, 61) { try cursor.advance() }
            if cursor.index - closing - 1 == width && cursor.at(cursor.index, 93) {
                try cursor.advance()
                break
            }
        }
        return true
    }

    private static func variableEnd(_ cursor: inout EditorLexicalCursor) throws -> Int? {
        let opening = cursor.index + 1
        let limit = min(cursor.units.count, opening + 5)
        var name = opening
        while name < limit && (65...90).contains(cursor.units[name]) { name += 1 }
        if name != opening {
            let prefix = String(decoding: cursor.units[opening..<name], as: UTF16.self)
            guard prefix == "ENV" || prefix == "CACHE" else { return nil }
        }
        guard cursor.at(name, 123) else { return nil }
        name += 1
        var end = name
        while end < cursor.units.count && (EditorLexicalCursor.asciiIdentifierContinuation(cursor.units[end]) || [45, 46].contains(cursor.units[end])) {
            end += 1; try cursor.poll()
        }
        return end > name && cursor.at(end, 125) ? end + 1 : nil
    }

    private struct Definition {
        let command: String
        let entry: EditorDocumentOutline.Entry?
        let headerLine: Int
    }

    static func findReference(in draft: String, at caret: Int, toward direction: EditorDraftReferenceDirection,
                              cancelled: @Sendable () -> Bool) -> EditorDraftReferenceResult {
        guard case .tokens(let tokens) = TextSyntax.color(draft, language: .cmake, cancelled: cancelled) else {
            return .unavailable("The CMake draft is too large or could not be scanned.")
        }
        let source = draft as NSString
        let outline = Self.outline(source, lines: .init(draft), tokens: tokens, cancelled: cancelled)
        guard !cancelled(), outline.availability == .ready else {
            return .unavailable("Traverse could only read part of the CMake draft.")
        }
        let declarations = outline.entries.filter { $0.kind == .function }
        let invocation = tokens.first { $0.kind == .function && ($0.range.location...NSMaxRange($0.range)).contains(caret) }
        let identifier: String
        if let invocation, invocation.range.length <= 180 {
            identifier = source.substring(with: invocation.range)
        } else if direction == .references, let declaration = declarations.first(where: {
            ($0.offset...($0.offset + $0.title.utf16.count)).contains(caret)
        }) {
            identifier = declaration.title
        } else {
            return findTarget(in: draft, source: source, tokens: tokens, at: caret, toward: direction, cancelled: cancelled)
        }
        let folded = identifier.lowercased()
        let matching = declarations.filter { $0.title.lowercased() == folded }
        guard matching.count == 1, let definition = matching.first else {
            return .unavailable(matching.isEmpty ? "No function or macro with this name appears in the current draft."
                : "More than one function or macro has this name in the current draft.")
        }
        guard outline.scopes.contains(where: { $0.entry.offset == definition.offset }) else {
            return .unavailable("Close the function or macro before following this command.")
        }
        if direction == .target {
            let range = NSRange(location: definition.offset, length: definition.title.utf16.count)
            return .locations([range], named: definition.title, in: draft)
        }
        var matches: [NSRange] = []
        for (index, token) in tokens.enumerated() {
            if index.isMultiple(of: 128), cancelled() { return .unavailable("The CMake command search was stopped.") }
            guard token.kind == .function, token.range.length == identifier.utf16.count,
                  source.substring(with: token.range).lowercased() == folded else { continue }
            matches.append(token.range)
            if matches.count > EditorDraftReferenceResult.maximumMatches { break }
        }
        guard !matches.isEmpty else { return .unavailable("No calls to this command appear in the current draft.") }
        return .locations(matches, named: definition.title, in: draft)
    }

    private struct TargetArgument {
        let name: String
        let range: NSRange
    }

    private static func findTarget(in draft: String, source: NSString, tokens: [TextSyntaxToken], at caret: Int,
                                   toward direction: EditorDraftReferenceDirection,
                                   cancelled: @Sendable () -> Bool) -> EditorDraftReferenceResult {
        var definitions: [TargetArgument] = []
        var references: [TargetArgument] = []
        for (index, token) in tokens.enumerated() {
            if index.isMultiple(of: 128), cancelled() { return .unavailable("The CMake target search was stopped.") }
            guard token.kind == .function, token.range.length <= 32 else { continue }
            let command = source.substring(with: token.range).lowercased()
            let declaresTarget = targetDeclarations.contains(command)
            guard declaresTarget || targetCommands.contains(command),
                  let bounds = arguments(after: index, in: source, tokens: tokens, cancelled: cancelled) else { continue }
            let argumentCount = switch command {
            case "add_dependencies", "target_link_libraries": 64
            case "add_library", "add_executable": 3
            default: 1
            }
            let targets = leadingTargetArguments(in: bounds, after: index, source: source, tokens: tokens,
                                                 maximumCount: argumentCount)
            guard let target = targets.first else { continue }
            if declaresTarget {
                let alias = targets.count == 3 && targets[1].name == "ALIAS"
                let imported = command == "add_executable" && targets.dropFirst().first?.name == "IMPORTED"
                    || command == "add_library" && targets.count == 3 && targets[2].name == "IMPORTED"
                guard !target.name.contains("::") || alias || imported else { continue }
                definitions.append(target)
                if alias { references.append(targets[2]) }
            } else {
                references.append(target)
                if command == "add_dependencies" {
                    references.append(contentsOf: targets.dropFirst())
                } else if command == "target_link_libraries" {
                    references.append(contentsOf: targets.dropFirst().filter {
                        !linkModifiers.contains($0.name) && !$0.name.hasPrefix("-")
                    })
                }
            }
            guard definitions.count + references.count <= 8_192 else {
                return .unavailable("The CMake draft has too many target references to check.")
            }
        }
        guard !cancelled() else { return .unavailable("The CMake target search was stopped.") }
        let selected = definitions.first(where: { ($0.range.location...NSMaxRange($0.range)).contains(caret) })
            ?? references.first(where: { ($0.range.location...NSMaxRange($0.range)).contains(caret) })
        guard let selected else { return .unavailable("Place the caret on a CMake command or literal target name.") }
        let matching = definitions.filter { $0.name == selected.name }
        guard matching.count == 1, let definition = matching.first else {
            return .unavailable(matching.isEmpty ? "No target with this name appears in the current draft."
                : "More than one target has this name in the current draft.")
        }
        if direction == .target { return .locations([definition.range], named: definition.name, in: draft) }
        let matches = references.lazy.filter { $0.name == definition.name }.prefix(EditorDraftReferenceResult.maximumMatches + 1)
        guard !matches.isEmpty else { return .unavailable("No direct references to this target appear in the current draft.") }
        return .locations(matches.map(\.range), named: definition.name, in: draft)
    }

    /// An expansion can change argument positions. Only inspect the literal
    /// prefix of recognized calls, preserving source ranges inside quotes.
    private static func leadingTargetArguments(in bounds: Range<Int>, after command: Int, source: NSString,
                                               tokens: [TextSyntaxToken], maximumCount: Int) -> [TargetArgument] {
        var arguments: [TargetArgument] = []
        var position = bounds.lowerBound
        var tokenIndex = command + 2
        let limit = min(bounds.upperBound, position + 4_096)
        while position < limit, arguments.count < maximumCount {
            let first = source.character(at: position)
            if EditorLexicalCursor.white(first) { position += 1; continue }
            if first == 35 {
                while tokenIndex < tokens.count, tokens[tokenIndex].range.location < position { tokenIndex += 1 }
                guard tokenIndex < tokens.count, tokens[tokenIndex].kind == .comment,
                      tokens[tokenIndex].range.location == position else { break }
                position = NSMaxRange(tokens[tokenIndex].range)
                continue
            }
            let quoted = first == 34
            if quoted { position += 1 }
            let start = position
            while position < limit {
                let unit = source.character(at: position)
                guard EditorLexicalCursor.asciiIdentifierContinuation(unit) || [43, 45, 46, 58].contains(unit) else { break }
                position += 1
            }
            let range = NSRange(location: start, length: position - start)
            guard (1...180).contains(range.length) else { break }
            if quoted {
                guard position < limit, source.character(at: position) == 34 else { break }
                position += 1
            }
            guard position == bounds.upperBound || position < limit &&
                (EditorLexicalCursor.white(source.character(at: position)) || source.character(at: position) == 35) else { break }
            let name = source.substring(with: range)
            guard name.components(separatedBy: "::").allSatisfy({ !$0.isEmpty && !$0.contains(":") }) else { break }
            arguments.append(.init(name: name, range: range))
        }
        return arguments
    }

    static func callParameters(_ query: EditorCallParameterQuery, in source: NSString, preparingInsertion: Bool,
                               cancelled: @Sendable () -> Bool) -> EditorCallParameterQuery.Result? {
        let tokens = query.tokens, caret = query.caret
        guard !cancelled(), let call = tokens.lastIndex(where: {
            $0.kind == .function && NSMaxRange($0.range) <= caret
        }), tokens[call].range.length <= 180,
              let interior = arguments(after: call, in: source, tokens: tokens, cancelled: cancelled),
              (interior.lowerBound...interior.upperBound).contains(caret) else { return nil }
        let spelling = source.substring(with: tokens[call].range)
        let definitions = query.outline.entries.filter { $0.kind == .function && $0.title.lowercased() == spelling.lowercased() }
        guard definitions.count == 1, let definition = definitions.first, definition.depth == 0,
              query.outline.scopes.contains(where: { $0.entry.offset == definition.offset && $0.end < tokens[call].range.location }),
              let opening = definition.parametersOffset,
              let opener = tokens.firstIndex(where: { $0.range.location == opening }), opener > 0,
              let header = arguments(after: opener - 1, in: source, tokens: tokens, cancelled: cancelled),
              header.count <= 512 else { return nil }
        let words = source.substring(with: .init(location: header.lowerBound, length: header.count))
            .split { $0.utf16.allSatisfy(EditorLexicalCursor.white) }
        let names = words.dropFirst().map(String.init)
        guard words.first.map(String.init) == definition.title, names.count <= 16, Set(names).count == names.count,
              names.allSatisfy({ name in
                  name.utf16.first.map(EditorLexicalCursor.asciiIdentifierStart) == true
                      && name.utf16.allSatisfy(EditorLexicalCursor.asciiIdentifierContinuation)
              }), !cancelled() else { return nil }

        let empty = EditorArgumentTemplate.emptyInterior(at: caret, in: source)
        let template: EditorArgumentTemplate?
        if preparingInsertion {
            guard let empty, empty.location == interior.lowerBound, NSMaxRange(empty) == interior.upperBound,
                  let arguments = EditorArgumentTemplate(cmake: names) else { return nil }
            template = arguments
        } else { template = nil }
        let parameter = empty == nil ? nil : names.first
        let candidate = EditorCallParameterQuery.Candidate(signature: "\(definition.title)(\(names.joined(separator: " ")))",
            parameter: parameter, entry: definition, argumentTemplate: template)
        return .init(name: spelling, argument: parameter == nil ? nil : 1, candidates: [candidate],
                     hasMore: false, emptyArguments: preparingInsertion ? empty : nil)
    }

    static func outline(_ source: NSString, lines: EditorLineIndex, tokens: [TextSyntaxToken],
                        cancelled: @Sendable () -> Bool) -> EditorDocumentOutline {
        var entries: [EditorDocumentOutline.Entry] = []
        var scopes: [EditorDocumentOutline.Scope] = []
        var stack: [Definition] = []
        var limited = false
        for (index, token) in tokens.enumerated() {
            if index.isMultiple(of: 128), cancelled() { return .init(availability: .limited, entries: []) }
            guard token.kind == .keyword else { continue }
            let command = source.substring(with: token.range).lowercased()
            guard ["project", "function", "macro", "endfunction", "endmacro"].contains(command),
                  let header = arguments(after: index, in: source, tokens: tokens, cancelled: cancelled),
                  let end = lines.location(at: header.upperBound)?.line else { continue }
            if command == "endfunction" || command == "endmacro" {
                guard let definition = stack.last, command.dropFirst(3) == definition.command else { continue }
                stack.removeLast()
                guard let entry = definition.entry, header.count <= 256 else { continue }
                let closingName = source.substring(with: NSRange(location: header.lowerBound, length: header.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard closingName.isEmpty || closingName.utf8.elementsEqual(entry.title.utf8) else { continue }
                scopes.append(.init(entry: entry, end: token.range.location, contentStartsAfterLine: definition.headerLine))
                continue
            }
            guard entries.count < EditorDocumentOutline.maximumEntries, stack.count < 64 else { limited = true; break }
            let name = literalName(in: header, source: source, isProject: command == "project")
            let entry = name.flatMap { item in
                lines.location(at: item.offset).map {
                    EditorDocumentOutline.Entry(title: item.title, line: $0.line, offset: item.offset,
                        depth: stack.count, kind: command == "project" ? .heading : .function,
                        signatureLine: lines.location(at: token.range.location)?.line,
                        parametersOffset: command == "project" ? nil : header.lowerBound - 1)
                }
            }
            if let entry { entries.append(entry) }
            if command != "project" { stack.append(.init(command: command, entry: entry, headerLine: end)) }
        }
        return .init(availability: limited ? .limited : .ready, entries: entries,
            scopes: scopes.sorted { $0.entry.offset < $1.entry.offset })
    }

    private static func arguments(after index: Int, in source: NSString, tokens: [TextSyntaxToken],
                                  cancelled: @Sendable () -> Bool) -> Range<Int>? {
        let first = index + 1
        guard first < tokens.count, tokens[first].kind == .punctuation,
              source.character(at: tokens[first].range.location) == 40 else { return nil }
        var depth = 0
        for (offset, token) in tokens[first...].enumerated() {
            if offset.isMultiple(of: 128), cancelled() { return nil }
            guard token.kind == .punctuation else { continue }
            if source.character(at: token.range.location) == 40 { depth += 1 }
            else {
                depth -= 1
                if depth == 0 { return NSMaxRange(tokens[first].range)..<token.range.location }
            }
        }
        return nil
    }

    private static func literalName(in arguments: Range<Int>, source: NSString, isProject: Bool) -> (title: String, offset: Int)? {
        var start = arguments.lowerBound
        // Label only simple declarations. Names generated through expansions
        // and heavily padded headers stay unindexed.
        let limit = min(arguments.upperBound, start + 256)
        while start < limit && EditorLexicalCursor.white(source.character(at: start)) { start += 1 }
        guard start < limit && EditorLexicalCursor.asciiIdentifierStart(source.character(at: start)) else { return nil }
        var end = start + 1
        while end < limit {
            let unit = source.character(at: end)
            guard EditorLexicalCursor.asciiIdentifierContinuation(unit) || isProject && (unit == 45 || unit == 46 || unit == 43) else { break }
            end += 1
        }
        guard end - start <= 180,
              end == arguments.upperBound || EditorLexicalCursor.white(source.character(at: end)) else { return nil }
        return (source.substring(with: .init(location: start, length: end - start)), start)
    }
}
