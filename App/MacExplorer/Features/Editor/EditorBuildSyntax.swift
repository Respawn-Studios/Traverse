import Foundation

/// Lexical presentation for build files. Does not expand Make variables, parse
/// embedded shells, load includes or execute instructions. Reuses the common
/// UTF-16 cursor, cancellation and token bounds of every native editor.
enum EditorBuildSyntax {
    private struct HereDocument {
        let delimiter: [UInt16]
        let stripsTabs: Bool
    }
    private struct DockerStages {
        enum Instruction: String { case from = "FROM", copy = "COPY", run = "RUN" }

        struct Stage {
            let offset: Int
            let title: String
            let alias: String?
            let aliasRange: NSRange?
            let lastHeaderOffset: Int?
        }
        struct Use {
            let instruction: Instruction
            let owningStage: Int
            let name: String
            let range: NSRange
        }
        struct Pending {
            let instruction: Instruction
            let offset: Int
            var units: [UInt16]? = []
            var offsets: [Int]?

            mutating func append(_ arguments: ArraySlice<UInt16>) {
                let maximum = instruction == .from ? 2_048 : 4_096
                guard let count = units?.count, arguments.count <= maximum - count else {
                    units = nil; offsets = nil
                    return
                }
                units?.append(contentsOf: arguments)
                offsets?.append(contentsOf: arguments.indices)
            }

            func sourceRange(_ range: NSRange) -> NSRange? {
                guard let offsets, range.location != NSNotFound, range.length > 0,
                      NSMaxRange(range) <= offsets.count else { return nil }
                let start = offsets[range.location]
                // A token split across physical lines has no single source range.
                guard offsets[NSMaxRange(range) - 1] - start == range.length - 1 else { return nil }
                return .init(location: start, length: range.length)
            }
        }

        var complete: [Stage] = []
        var pending: Pending?
        var uses: [Use]?
        var limited = false

        init(tracksUses: Bool = false) { uses = tracksUses ? [] : nil }

        mutating func begin(_ instruction: Instruction, at offset: Int) {
            if instruction != .from && uses == nil { return }
            if instruction == .from && complete.count >= EditorDocumentOutline.maximumEntries {
                limited = true
                return
            }
            pending = .init(instruction: instruction, offset: offset, offsets: uses == nil ? nil : [])
        }

        mutating func append(_ arguments: ArraySlice<UInt16>, end: Int, continues: Bool) {
            pending?.append(arguments)
            guard !continues, let finished = pending else { return }
            pending = nil
            let text = finished.units.map { String(decoding: $0, as: UTF16.self) }
            if finished.instruction == .from {
                let definition = Self.definition(text)
                let aliasRange = if uses != nil, definition.alias != nil, let text {
                    finished.sourceRange((text as NSString).range(of: definition.title, options: [.literal, .backwards]))
                } else { nil as NSRange? }
                complete.append(.init(offset: finished.offset, title: definition.title, alias: definition.alias,
                    aliasRange: aliasRange, lastHeaderOffset: end))
            }
            guard uses != nil, let source = text.map({ $0 as NSString }), let owningStage = complete.last?.offset else { return }
            for use in EditorBuildSyntax.dockerStageArguments(finished.instruction, source: source) {
                guard let range = finished.sourceRange(use) else { continue }
                uses?.append(.init(instruction: finished.instruction, owningStage: owningStage,
                    name: source.substring(with: use), range: range))
            }
        }

        private static func definition(_ text: String?) -> (title: String, alias: String?) {
            guard let text else { return ("FROM", nil) }
            let arguments = text.split(whereSeparator: \.isWhitespace)
                .drop(while: { $0.hasPrefix("--") && $0.contains("=") })
            guard let image = arguments.first, image.utf16.count <= 175 else { return ("FROM", nil) }
            if arguments.count == 1 { return ("FROM " + image, nil) }
            guard arguments.count == 3, arguments[arguments.startIndex + 1].lowercased() == "as",
                  let alias = arguments.last, let key = aliasKey(String(alias)) else { return ("FROM", nil) }
            return (String(alias), key)
        }

        static func aliasKey(_ alias: String) -> String? {
            guard alias.utf8.count <= 180, alias.utf8.allSatisfy({ $0 < 128 }) else { return nil }
            let key = alias.lowercased(), name = key.utf8
            guard let first = name.first, (97...122).contains(first),
                  name.dropFirst().allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || [45, 46, 95].contains($0) }) else { return nil }
            return key
        }

        func outline(lines: EditorLineIndex) -> EditorDocumentOutline {
            var stages = complete
            if let pending, pending.instruction == .from {
                stages.append(.init(offset: pending.offset, title: "FROM", alias: nil, aliasRange: nil, lastHeaderOffset: nil))
            }
            var entries: [EditorDocumentOutline.Entry] = []
            var scopes: [EditorDocumentOutline.Scope] = []
            for (index, stage) in stages.enumerated() {
                guard let line = lines.location(at: stage.offset)?.line else { continue }
                let entry = EditorDocumentOutline.Entry(title: stage.title, line: line, offset: stage.offset, depth: 0, kind: .heading)
                entries.append(entry)
                guard let header = stage.lastHeaderOffset.flatMap({ lines.location(at: $0)?.line }) else { continue }
                let end: Int
                if index + 1 < stages.count { end = stages[index + 1].offset }
                else if !limited { end = lines.length + 1 }
                else { continue }
                scopes.append(.init(entry: entry, end: end, contentStartsAfterLine: header))
            }
            return .init(availability: limited ? .limited : .ready, entries: entries, scopes: scopes)
        }
    }

    private struct MakeTargets {
        let lines: EditorLineIndex
        var entries: [EditorDocumentOutline.Entry] = []
        var limited = false
        private var continued = false
        private var definitionDepth = 0
        private var recipePrefix: UInt16? = 9

        init(lines: EditorLineIndex) { self.lines = lines }

        mutating func observe(line: Int, first: Int, end: Int, cursor c: inout EditorLexicalCursor) throws {
            guard entries.count < EditorDocumentOutline.maximumEntries else { limited = true; return }
            let continuation = continued
            var trailing = end
            while trailing > line && c.at(trailing - 1, 92) { trailing -= 1; try c.poll() }
            continued = (end - trailing) % 2 == 1
            guard !continuation, first < end, !c.at(first, 35),
                  let recipePrefix, !c.at(line, recipePrefix) else { return }
            var start = first
            var wordEnd = try EditorBuildSyntax.wordEnd(&c, from: start, end: end)
            var word = String(decoding: c.units[start..<wordEnd], as: UTF16.self)
            while wordEnd < end, EditorLexicalCursor.horizontal(c.units[wordEnd]),
                  ["override", "export", "private"].contains(word) {
                start = try c.horizontalEnd(wordEnd)
                wordEnd = try EditorBuildSyntax.wordEnd(&c, from: start, end: end)
                word = String(decoding: c.units[start..<wordEnd], as: UTF16.self)
            }
            if wordEnd == end || EditorLexicalCursor.horizontal(c.units[wordEnd]) || c.at(wordEnd, 35) {
                if word == "define" { definitionDepth += 1; return }
                if word == "endef", definitionDepth > 0 { definitionDepth -= 1; return }
                if EditorBuildSyntax.directives.contains(word) { return }
            }
            guard definitionDepth == 0 else { return }
            if word == ".RECIPEPREFIX" {
                let assignment = try c.horizontalEnd(wordEnd)
                if let value = EditorBuildSyntax.makeAssignmentValueStart(assignment, end: end, cursor: c) {
                    let literal = try c.horizontalEnd(value)
                    let computed = continued || c.at(assignment, 33) || c.at(assignment, 43) || c.at(assignment, 63)
                        || c.at(literal, 36) || c.at(literal, 92)
                    self.recipePrefix = computed ? nil : (literal == end || c.at(literal, 35) ? 9 : c.units[literal])
                    if computed { limited = true }
                    return
                }
            }
            var separator = first, nameEnd = first
            while separator < end {
                let unit = c.units[separator]
                if Self.isLiteralNameUnit(unit) { nameEnd = separator + 1 }
                else if !EditorLexicalCursor.horizontal(unit) { break }
                separator += 1
                try c.poll()
            }
            if c.at(separator, 38) { separator += 1 }
            guard nameEnd > first, c.at(separator, 58), nameEnd - first <= 180,
                  EditorBuildSyntax.makeAssignmentValueStart(separator, end: end, cursor: c) == nil,
                  let sourceLine = lines.location(at: first)?.line else { return }
            let doubleColon = c.at(separator + 1, 58)
            let afterSeparator = separator + (doubleColon ? 2 : 1)
            guard !c.at(afterSeparator, 58) else { return }
            let title = String(decoding: c.units[first..<nameEnd], as: UTF16.self)
            let arguments = try c.horizontalEnd(afterSeparator)
            var entry = EditorDocumentOutline.Entry(title: title, line: sourceLine, offset: first, depth: 0, kind: .function)
            if arguments < end, !c.at(arguments, 35) { entry.valueRange = arguments..<end }
            entries.append(entry)
        }

        private static func isLiteralNameUnit(_ unit: UInt16) -> Bool {
            EditorLexicalCursor.name(unit) || EditorLexicalCursor.digit(unit) || [46, 47, 37, 43].contains(unit)
        }
    }
    private static let instructions: Set<String> = [
        "ADD", "ARG", "CMD", "COPY", "ENTRYPOINT", "ENV", "EXPOSE", "FROM", "HEALTHCHECK",
        "LABEL", "MAINTAINER", "ONBUILD", "RUN", "SHELL", "STOPSIGNAL", "USER", "VOLUME", "WORKDIR"
    ]
    private static let directives: Set<String> = [
        "define", "endef", "undefine", "ifdef", "ifndef", "ifeq", "ifneq", "else", "endif",
        "include", "-include", "sinclude", "override", "export", "unexport", "private", "vpath"
    ]
    static func color(_ units: [UInt16], language: TextSyntaxLanguage,
                      cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        var stages: DockerStages?
        var targets: MakeTargets?
        return color(units, docker: language == .dockerfile, stages: &stages, targets: &targets, cancelled: cancelled)
    }

    static func prepare(_ text: String, language: TextSyntaxLanguage, lines: EditorLineIndex,
                        cancelled: @Sendable () -> Bool) -> (TextSyntaxResult, EditorDocumentOutline) {
        let docker = language == .dockerfile
        var stages: DockerStages? = docker ? .init() : nil
        var targets: MakeTargets? = docker ? nil : .init(lines: lines)
        let syntax = color(Array(text.utf16), docker: docker, stages: &stages, targets: &targets, cancelled: cancelled)
        guard case .tokens = syntax else { return (syntax, .init(availability: .limited, entries: [])) }
        if let stages { return (syntax, stages.outline(lines: lines)) }
        if let targets { return (syntax, .init(availability: targets.limited ? .limited : .ready, entries: targets.entries)) }
        return (syntax, .init(availability: .unsupported, entries: []))
    }

    /// Resolves a literal reference in the current buffer using the same
    /// instruction boundaries and FROM headers as the Dockerfile outline.
    static func dockerStage(in draft: String, at caret: Int, toward direction: EditorDraftReferenceDirection = .target,
                            cancelled: @Sendable () -> Bool) -> EditorDraftReferenceResult {
        guard !cancelled(), draft.utf8.count <= EditorDocumentPreview.maximumBytes else {
            return .unavailable("Stage navigation supports drafts up to 128 KiB.")
        }
        let missing = EditorDraftReferenceResult.unavailable(direction == .target
            ? "Place the insertion point on a literal reference to an earlier Docker stage."
            : "Place the insertion point on a Docker stage name or a literal FROM, COPY, or RUN bind mount reference.")
        var stages: DockerStages? = .init(tracksUses: true), makeTargets: MakeTargets?
        guard case .tokens = color(Array(draft.utf16), docker: true, stages: &stages, targets: &makeTargets, cancelled: cancelled),
              let stages, let uses = stages.uses, !stages.limited, stages.pending?.instruction != .from,
              stages.complete.allSatisfy({ $0.alias != nil || $0.title != "FROM" }), !cancelled() else {
            return .unavailable("Traverse couldn’t check all Docker stage declarations.")
        }
        var byAlias: [String: [Int]] = [:]
        for (index, stage) in stages.complete.enumerated() {
            if let alias = stage.alias { byAlias[alias, default: []].append(index) }
        }
        func boundTarget(_ use: DockerStages.Use) -> Int? {
            let index: Int?
            if use.instruction == .copy, (1...6).contains(use.name.utf8.count), let number = Int(use.name),
               String(number) == use.name { index = number }
            else if let alias = DockerStages.aliasKey(use.name), let matches = byAlias[alias], matches.count == 1 {
                index = matches.first
            } else { index = nil }
            guard let index, stages.complete.indices.contains(index),
                  stages.complete[index].offset < use.owningStage else { return nil }
            return index
        }
        func containsCaret(_ range: NSRange) -> Bool { caret >= range.location && caret <= NSMaxRange(range) }
        let selected: Int
        if direction == .references, let index = stages.complete.firstIndex(where: { $0.aliasRange.map(containsCaret) == true }) {
            if let alias = stages.complete[index].alias, byAlias[alias]?.count != 1 { return .unavailable("More than one stage uses this name.") }
            selected = index
        } else if let use = uses.first(where: { containsCaret($0.range) }) {
            if let alias = DockerStages.aliasKey(use.name), (byAlias[alias]?.count ?? 0) > 1 {
                return .unavailable("More than one stage uses this name.")
            }
            guard let index = boundTarget(use) else { return missing }
            selected = index
        } else { return missing }
        let stage = stages.complete[selected]
        if direction == .target { return .locations([.init(location: stage.offset, length: 4)], named: stage.title, in: draft) }
        var found: [NSRange] = []
        for use in uses {
            if cancelled() { return .unavailable("Stage navigation stopped.") }
            if boundTarget(use) == selected { found.append(use.range) }
            if found.count > EditorDraftReferenceResult.maximumMatches { break }
        }
        guard !found.isEmpty else { return .unavailable("No literal references to this stage were found.") }
        return .locations(found, named: stage.title, in: draft)
    }

    private static func dockerStageArguments(_ instruction: DockerStages.Instruction, source: NSString) -> [NSRange] {
        func isSpace(_ offset: Int) -> Bool { [9, 13, 32].contains(source.character(at: offset)) }
        let end = source.length
        guard end > 0, isSpace(0) else { return [] }
        var position = 0, references: [NSRange] = []
        let copyPrefix = "--from="
        while position < end {
            while position < end, isSpace(position) { position += 1 }
            let first = position
            while position < end, !isSpace(position) { position += 1 }
            guard first < position else { break }
            let word = NSRange(location: first, length: position - first), argument = source.substring(with: word)
            if instruction == .from {
                if argument.hasPrefix("--platform=") { continue }
                return [word]
            }
            guard argument.hasPrefix("--") else { break }
            if instruction == .run {
                if let mount = dockerBindMountReference(argument, at: first) { references.append(mount) }
            } else {
                if argument == "--from" { return [] }
                if argument.hasPrefix(copyPrefix) {
                    guard references.isEmpty, word.length > copyPrefix.utf16.count else { return [] }
                    references.append(.init(location: first + copyPrefix.utf16.count, length: word.length - copyPrefix.utf16.count))
                }
            }
        }
        return references
    }

    /// A leading RUN option with literal comma-separated bind settings. Quoted
    /// CSV, expansion, and shell arguments are outside this navigation rule.
    private static func dockerBindMountReference(_ option: String, at offset: Int) -> NSRange? {
        let prefix = "--mount="
        guard option.hasPrefix(prefix), !option.utf8.contains(where: { [34, 36, 39, 92, 96].contains($0) }) else { return nil }
        let fields = option.dropFirst(prefix.count).split(separator: ",", omittingEmptySubsequences: false)
        var fieldOffset = offset + prefix.utf16.count, from: NSRange?
        var seen = Set<Substring>()
        for field in fields {
            let keyValue = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let key = keyValue.first, seen.insert(key).inserted else { return nil }
            let value = keyValue.count == 2 ? keyValue[1] : nil
            switch key {
            case "type": guard value == "bind" else { return nil }
            case "from":
                guard let value, DockerStages.aliasKey(String(value)) != nil else { return nil }
                from = NSRange(location: fieldOffset + key.utf16.count + 1, length: value.utf16.count)
            case "source", "src", "target", "dst", "destination":
                guard value?.isEmpty == false else { return nil }
            case "ro", "readonly", "rw", "readwrite":
                guard value == nil || value == "true" || value == "false" else { return nil }
            default: return nil
            }
            fieldOffset += field.utf16.count + 1
        }
        return from
    }

    private static func color(_ units: [UInt16], docker: Bool, stages: inout DockerStages?,
                              targets: inout MakeTargets?,
                              cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        withoutActuallyEscaping(cancelled) { cancellation in
            var c = EditorLexicalCursor(units, cancelled: cancellation)
            do { return try scan(&c, docker: docker, stages: &stages, targets: &targets) }
            catch let stop as EditorLexicalStop { return stop.result }
            catch { return .plain(.cancelled) }
        }
    }
    private static func wordEnd(_ c: inout EditorLexicalCursor, from start: Int, end: Int) throws -> Int {
        var next = start
        while next < end && (EditorLexicalCursor.name(c.units[next]) || EditorLexicalCursor.digit(c.units[next]) || c.at(next, 46)) {
            next += 1; try c.poll()
        }
        return next
    }

    private static func makeAssignmentValueStart(_ start: Int, end: Int, cursor c: EditorLexicalCursor) -> Int? {
        var index = start
        if index < end && [43, 63, 33].contains(c.units[index]) { index += 1 }
        else { while index < min(start + 3, end) && c.at(index, 58) { index += 1 } }
        return index < end && c.at(index, 61) ? index + 1 : nil
    }

    private static func scan(_ c: inout EditorLexicalCursor, docker: Bool, stages: inout DockerStages?,
                             targets: inout MakeTargets?) throws -> TextSyntaxResult {
        var continuation = false, escape: UInt16 = 92, parserDirectives = true
        var hereDocuments: [HereDocument] = [], recipePrefix: UInt16 = 9
        while c.index < c.units.count {
            let line = c.index
            var end = line
            while end < c.units.count && !c.at(end, 10) && !c.at(end, 13) { end += 1; try c.poll() }
            let first = min(try c.horizontalEnd(line), end)
            try targets?.observe(line: line, first: first, end: end, cursor: &c)
            if let here = hereDocuments.first {
                var content = line
                if here.stripsTabs { while content < end && c.at(content, 9) { content += 1; try c.poll() } }
                let terminator = c.units[content..<end].elementsEqual(here.delimiter)
                try c.advance(end - c.index)
                try c.emit(line, terminator ? .punctuation : .string)
                if terminator { hereDocuments.removeFirst() }
            } else if first < end && c.at(first, 35) {
                // Docker comments are whole-line only, even in a continued
                // instruction. A # in a RUN argument is not a Docker comment.
                if docker && parserDirectives {
                    let directive = String(decoding: c.units[(first + 1)..<end], as: UTF16.self)
                        .trimmingCharacters(in: .whitespaces)
                    let pair = directive.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                    if pair.count == 2 && pair[0].lowercased() == "escape", pair[1] == "`" || pair[1] == "\\" {
                        escape = pair[1] == "`" ? 96 : 92
                    } else if pair.count != 2 || !["syntax", "check"].contains(pair[0].lowercased()) { parserDirectives = false }
                }
                try c.advance(end - c.index); try c.emit(first, .comment)
            } else if first < end {
                parserDirectives = false
                let recipe = !docker && c.at(line, recipePrefix)
                let firstEnd = try wordEnd(&c, from: first, end: end)
                let word = String(decoding: c.units[first..<firstEnd], as: UTF16.self)
                let instruction = docker && !continuation ? word.uppercased() : nil
                var argumentStart = line
                try c.advance(first - c.index)
                if instruction.map(instructions.contains) == true || !docker && !recipe && directives.contains(word) {
                    if let instruction, let kind = DockerStages.Instruction(rawValue: instruction),
                       firstEnd == end || EditorLexicalCursor.horizontal(c.units[firstEnd]) {
                        stages?.begin(kind, at: first); argumentStart = firstEnd
                    }
                    try c.advance(firstEnd - c.index); try c.emit(first, .keyword)
                } else if !docker && !recipe && !continuation {
                    // Simple literal assignments and rule targets; computed
                    // names/expansion stay with the ordinary variable lexer.
                    let after = min(try c.horizontalEnd(firstEnd), end)
                    let value = makeAssignmentValueStart(after, end: end, cursor: c)
                    if firstEnd > first && (value != nil || c.at(after, 58)) {
                        try c.advance(firstEnd - c.index); try c.emit(first, value != nil ? .property : .function)
                    }
                    if word == ".RECIPEPREFIX", let value {
                        let literal = try c.horizontalEnd(value)
                        recipePrefix = literal < end && !c.at(literal, 35) ? c.units[literal] : 9
                    }
                }
                while c.index < end {
                    let start = c.index, unit = c.units[start]
                    if !docker && unit == 35 {
                        try c.advance(end - start); try c.emit(start, .comment)
                    } else if unit == 92 && !docker {
                        try c.advance(min(2, end - start)) // escaped # is ordinary content
                    } else if unit == 34 || unit == 39 {
                        try c.advance()
                        while c.index < end {
                            if c.at(c.index, 92) { try c.advance(min(2, end - c.index)) }
                            else if c.at(c.index, unit) { try c.advance(); break }
                            else { try c.advance() }
                        }
                        try c.emit(start, .string)
                    } else if unit == 36 {
                        try c.advance()
                        if c.at(c.index, 40) || c.at(c.index, 123) {
                            let opening = c.units[c.index], closing: UInt16 = opening == 40 ? 41 : 125
                            var depth = 0
                            repeat {
                                if c.at(c.index, opening) { depth += 1 }
                                if c.at(c.index, closing) { depth -= 1 }
                                try c.advance()
                            } while c.index < end && depth > 0
                        } else if !docker && c.index < end {
                            try c.advance() // Make's $@, $<, $$ and single-letter variables
                        } else {
                            let finish = try wordEnd(&c, from: c.index, end: end)
                            try c.advance(finish - c.index)
                        }
                        try c.emit(start, .property)
                    } else if docker && unit == 60 && c.at(start + 1, 60) {
                        var next = start + 2
                        let strip = c.at(next, 45)
                        if strip { next += 1 }
                        let quote: UInt16? = c.at(next, 34) ? 34 : c.at(next, 39) ? 39 : nil
                        if quote != nil { next += 1 }
                        let name = next
                        while next < end && next - name <= 128 && (EditorLexicalCursor.name(c.units[next]) || EditorLexicalCursor.digit(c.units[next])) {
                            next += 1; try c.poll()
                        }
                        if next > name && next - name <= 128 && (quote == nil || c.at(next, quote!)) && hereDocuments.count < 8 {
                            hereDocuments.append(.init(delimiter: Array(c.units[name..<next]), stripsTabs: strip))
                            if quote != nil { next += 1 }
                            try c.advance(next - start); try c.emit(start, .punctuation)
                        } else { try c.advance() }
                    } else if docker && unit == 45 && c.at(start + 1, 45) {
                        try c.advance(2)
                        while c.index < end && !EditorLexicalCursor.horizontal(c.units[c.index]) && !c.at(c.index, 61) { try c.advance() }
                        try c.emit(start, .property)
                    } else if EditorLexicalCursor.name(unit) || EditorLexicalCursor.digit(unit) {
                        let finish = try wordEnd(&c, from: start, end: end)
                        try c.advance(max(1, finish - start))
                        let after = min(try c.horizontalEnd(c.index), end)
                        if c.at(after, 61) { try c.emit(start, .property) }
                        else if try c.decimal(start, c.index) { try c.emit(start, .number) }
                    } else if [58, 61, 91, 93, 44, 59].contains(unit) {
                        try c.advance(); try c.emit(start, .punctuation)
                    } else { try c.advance() }
                }
                var tail = end
                while tail > first && EditorLexicalCursor.horizontal(c.units[tail - 1]) { tail -= 1; try c.poll() }
                var escapes = 0
                while tail > first && c.units[tail - 1] == escape { escapes += 1; tail -= 1; try c.poll() }
                continuation = escapes % 2 == 1
                if stages?.pending != nil {
                    let argumentEnd = continuation ? tail + escapes - 1 : end
                    stages?.append(c.units[argumentStart..<argumentEnd], end: end, continues: continuation)
                }
            } else { parserDirectives = false }
            if c.at(c.index, 13) { try c.advance() }
            if c.at(c.index, 10) { try c.advance() }
        }
        return c.finish()
    }
}
