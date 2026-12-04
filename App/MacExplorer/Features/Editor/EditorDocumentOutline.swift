import Foundation

/// A bounded view of the already-open buffer's prepared syntax. Its offsets
/// use the same coordinate space as the editor's line index and native caret.
struct EditorDocumentOutline: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    enum Availability: Equatable, Sendable { case unsupported, ready, limited }

    struct Entry: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        enum Kind: Hashable, Sendable {
            case heading, property, type, typeAlias, function, element, logWarning, logError, subtitleCue, calendarComponent, contactCard

            var isDeclaration: Bool { self == .type || self == .typeAlias || self == .function }

            var icon: String {
                switch self {
                case .heading: "text.alignleft"
                case .property: "curlybraces"
                case .type: "square.stack.3d.up"
                case .typeAlias: "equal.square"
                case .function: "function"
                case .element: "chevron.left.forwardslash.chevron.right"
                case .logWarning: "exclamationmark.triangle"
                case .logError: "xmark.octagon"
                case .subtitleCue: "captions.bubble"
                case .calendarComponent: "calendar"
                case .contactCard: "person.crop.rectangle"
                }
            }
        }
        let title: String
        let line: Int
        let offset: Int
        let depth: Int
        let kind: Kind
        let signatureLine: Int?
        let parametersOffset: Int?
        let bodyOpening: Int?
        let pythonTypeParameters: Range<Int>?
        let goTypeParameters: Range<Int>?
        var valueRange: Range<Int>? = nil
        var headingDetail: String? = nil

        var displayTitle: String { headingDetail ?? title }

        init(title: String, line: Int, offset: Int, depth: Int, kind: Kind,
             signatureLine: Int? = nil, parametersOffset: Int? = nil, bodyOpening: Int? = nil,
             pythonTypeParameters: Range<Int>? = nil, goTypeParameters: Range<Int>? = nil) {
            self.title = title; self.line = line; self.offset = offset
            self.depth = depth; self.kind = kind; self.signatureLine = signatureLine
            self.parametersOffset = parametersOffset
            self.bodyOpening = bodyOpening
            self.pythonTypeParameters = pythonTypeParameters
            self.goTypeParameters = goTypeParameters
        }

        var description: String { "<editor outline entry>" }
        var debugDescription: String { description }
    }

    struct Scope: Equatable, Sendable {
        struct RustMethod: Equatable, Sendable {
            let implementation: Int
            let hasReceiver: Bool
            let nested: [Range<Int>]
        }

        struct PythonDefinition: Equatable, Sendable {
            struct MethodDecorator: Equatable, Sendable {
                enum Kind: String, Sendable {
                    case classMethod = "classmethod"
                    case staticMethod = "staticmethod"
                }
                let kind: Kind
                let offset: Int
            }
            let directOwner: Int?
            let hasDecorator: Bool
            let methodDecorator: MethodDecorator?
            let headerColon: Int
            var firstStatement: Int? = nil
        }

        struct TagPair: Equatable, Sendable {
            let opening: Range<Int>
            let closing: Range<Int>

            func counterpart(at offset: Int) -> Int? {
                if opening.contains(offset) { return closing.lowerBound }
                if closing.contains(offset) { return opening.lowerBound }
                return nil
            }
        }

        let entry: Entry
        let end: Int
        let contentStartsAfterLine: Int?
        let tags: TagPair?
        let openingOffset: Int?
        let pythonDefinition: PythonDefinition?
        var rustMethod: RustMethod? = nil

        init(entry: Entry, end: Int, contentStartsAfterLine: Int? = nil, tags: TagPair? = nil, openingOffset: Int? = nil,
             pythonDefinition: PythonDefinition? = nil) {
            self.entry = entry
            self.end = end
            self.contentStartsAfterLine = contentStartsAfterLine
            self.tags = tags
            self.openingOffset = openingOffset
            self.pythonDefinition = pythonDefinition
        }
    }

    struct Match: Sendable, CustomStringConvertible {
        let entry: Entry
        let preview: String
        var description: String { "<document declaration match>" }
    }

    static let maximumEntries = 512
    static let declarationLanguages = Set<TextSyntaxLanguage>([.swift, .python, .gdScript, .starlark, .rust, .javascript, .typescript, .go, .kotlin, .graphql, .protobuf, .hcl, .zig, .ruby, .perl, .dart, .lua, .elixir, .powershell, .fsharp, .haskell, .ocaml, .php, .r, .julia, .groovy, .scala, .moduleMap, .fortran])
        .union(EditorCFamilyOutline.languages)
    static let maximumTitleUnits = 180
    private static let swiftTypeIntroducers: Set<String> = ["actor", "associatedtype", "class", "enum", "extension", "protocol", "struct", "typealias"]
    private static let swiftModifiers: Set<String> = ["class", "convenience", "distributed", "dynamic", "fileprivate", "final", "internal", "isolated", "mutating", "nonisolated", "nonmutating", "open", "override", "package", "private", "public", "required", "static"]
    private static let rustTypeIntroducers: Set<String> = ["enum", "impl", "mod", "struct", "trait", "type", "union"]
    private static let rustModifiers: Set<String> = ["async", "auto", "const", "default", "extern", "pub", "safe", "unsafe"]
    private static let scriptModifiers: Set<String> = ["async", "default", "export"]
    private static let typeScriptModifiers: Set<String> = ["abstract", "const", "declare"]
    private static let typeScriptIntroducers: Set<String> = ["enum", "interface", "namespace", "type"]
    private static let kotlinModifiers: Set<String> = ["abstract", "actual", "annotation", "companion", "data", "enum", "expect", "external", "final", "fun", "infix", "inline", "inner", "internal", "open", "operator", "override", "private", "protected", "public", "sealed", "suspend", "tailrec", "value"]
    let availability: Availability
    let entries: [Entry]
    let scopes: [Scope]
    let diagnostic: EditorDiagnostic?
    var description: String { "<editor document outline>" }
    var debugDescription: String { description }

    init(availability: Availability, entries: [Entry], scopes: [Scope] = [], diagnostic: EditorDiagnostic? = nil) {
        self.availability = availability
        self.entries = entries
        self.scopes = scopes
        self.diagnostic = diagnostic
    }

    func scrolledScopes(at offset: Int, onLine line: Int, limit: Int = 2) -> [Entry] {
        visibleScrollScopes(at: offset, onLine: line, limit: limit).map(\.entry)
    }

    func visibleScrollScopes(at offset: Int, onLine line: Int, limit: Int,
                             foldedHeader: Range<Int>? = nil) -> [Scope] {
        let visible = scopes.reversed().lazy.filter {
            if ($0.contentStartsAfterLine ?? $0.entry.line) < line && $0.entry.offset <= offset && offset < $0.end { return true }
            guard let foldedHeader else { return false }
            let ownsOpening = $0.openingOffset.map { $0 == foldedHeader.lowerBound } ?? ($0.entry.line == line)
            return ownsOpening && $0.entry.offset <= foldedHeader.lowerBound && foldedHeader.upperBound <= $0.end
        }
            .prefix(limit)
        return Array(visible.reversed())
    }

    func scope(containing selection: NSRange, includesStart: Bool = true) -> Scope? {
        scopes.last { scope in
            (includesStart ? scope.entry.offset <= selection.location : scope.entry.offset < selection.location)
                && selection.location < scope.end && NSMaxRange(selection) <= scope.end
        }
    }

    /// Nil leaves ordinary name lookup in charge. An empty result records a
    /// recognized receiver without a checked declaration in its scope.
    func receiverDeclarations(for member: NSRange, in source: NSString, lines: EditorLineIndex,
                              language: TextSyntaxLanguage, tokens: [TextSyntaxToken], matchingPrefix: Bool = false) -> [Entry]? {
        switch language {
        case .python: pythonReceiverMembers(for: member, in: source, lines: lines, matchingPrefix: matchingPrefix)?.declarations
        case .swift: swiftReceiverDeclarations(for: member, in: source, lines: lines, tokens: tokens, matchingPrefix: matchingPrefix)
        case .rust where !matchingPrefix: rustReceiverDeclarations(for: member, in: source, lines: lines, tokens: tokens)
        default: nil
        }
    }

    private func rustReceiverDeclarations(for member: NSRange, in source: NSString, lines: EditorLineIndex,
                                          tokens: [TextSyntaxToken]) -> [Entry]? {
        guard availability == .ready, lines.length == source.length,
              EditorCodeNameSearch.identifier(in: source, at: member, language: .rust) == member else { return nil }
        func tokenEnding(at offset: Int) -> TextSyntaxToken? {
            var lower = 0, upper = tokens.count
            while lower < upper {
                let middle = (lower + upper) / 2
                if NSMaxRange(tokens[middle].range) < offset { lower = middle + 1 }
                else { upper = middle }
            }
            guard tokens.indices.contains(lower), NSMaxRange(tokens[lower].range) == offset else { return nil }
            return tokens[lower]
        }
        func beforeTrivia(_ end: Int) -> Int {
            let limit = max(0, end - 256)
            var offset = end
            while offset > limit {
                if EditorLexicalCursor.white(source.character(at: offset - 1)) { offset -= 1 }
                else if let token = tokenEnding(at: offset), token.kind == .comment,
                        token.range.length > 0, token.range.location >= limit {
                    offset = token.range.location
                } else { break }
            }
            return offset
        }
        let raw = member.location >= 2 && source.character(at: member.location - 2) == 114
            && source.character(at: member.location - 1) == 35
        let period = beforeTrivia(member.location - (raw ? 2 : 0)) - 1
        guard period >= 0, source.character(at: period) == 46 else { return nil }
        let end = beforeTrivia(period)
        guard end >= 4 else { return nil }
        let receiver = NSRange(location: end - 4, length: 4)
        guard source.substring(with: receiver) == "self",
              EditorCodeNameSearch.identifier(in: source, at: receiver, language: .rust) == receiver else { return nil }
        let preceding = beforeTrivia(receiver.location)
        guard !raw, preceding == 0 || ![35, 36, 39, 46, 58].contains(source.character(at: preceding - 1)),
              tokenEnding(at: end)?.kind == .keyword, tokenEnding(at: end)?.range == receiver else { return [] }

        var call = NSMaxRange(member)
        let limit = min(source.length, call + 256)
        while call < limit, EditorLexicalCursor.white(source.character(at: call)) { call += 1 }
        let name = source.substring(with: member).utf16
        guard call < limit, source.character(at: call) == 40,
              name.first.map(EditorLexicalCursor.asciiIdentifierStart) == true,
              name.allSatisfy(EditorLexicalCursor.asciiIdentifierContinuation),
              let caller = scope(containing: member), let body = caller.openingOffset,
              let scope = caller.rustMethod, scope.hasReceiver, body < receiver.location, call < caller.end,
              !scope.nested.contains(where: { $0.contains(receiver.location) }) else { return [] }

        let matches = scopes.filter { candidate in
            candidate.rustMethod?.implementation == scope.implementation && candidate.entry.title.utf16.elementsEqual(name)
        }
        guard matches.count == 1, let match = matches.first, match.rustMethod?.hasReceiver == true else { return [] }
        return [match.entry]
    }

    private func swiftReceiverDeclarations(for member: NSRange, in source: NSString, lines: EditorLineIndex,
                                          tokens: [TextSyntaxToken], matchingPrefix: Bool) -> [Entry]? {
        guard availability == .ready, lines.length == source.length,
              EditorCodeNameSearch.identifier(in: source, at: member, language: .swift) == member,
              let line = lines.location(at: member.location)?.line, let lineStart = lines.start(ofLine: line) else { return nil }
        func beforeSpace(_ end: Int) -> Int {
            var offset = end
            while offset > lineStart, EditorLexicalCursor.horizontal(source.character(at: offset - 1)) { offset -= 1 }
            return offset
        }
        let period = beforeSpace(member.location) - 1
        guard period >= lineStart, source.character(at: period) == 46 else { return nil }
        let receiverEnd = beforeSpace(period), receiverStart = receiverEnd - 4
        guard receiverStart >= lineStart,
              source.substring(with: .init(location: receiverStart, length: 4)) == "self",
              EditorCodeNameSearch.identifier(in: source, at: .init(location: receiverStart, length: 4), language: .swift) != nil
        else { return nil }
        let chain = beforeSpace(receiverStart)
        guard chain == lineStart || source.character(at: chain - 1) != 46 else { return [] }
        guard let method = scope(containing: member), method.entry.kind == .function,
              let body = method.openingOffset, body < receiverStart,
              let type = scope(containing: .init(location: method.entry.offset, length: 0), includesStart: false),
              type.entry.kind == .type, let start = type.openingOffset, start < method.entry.offset,
              method.end < type.end, (1...512).contains(start - type.entry.offset) else { return [] }
        let declaration = source.substring(with: .init(location: type.entry.offset, length: start - type.entry.offset))
        guard let kind = declaration.split(whereSeparator: \.isWhitespace).first,
              ["actor", "class", "enum", "struct"].contains(kind) else { return [] }

        let typeMethod = Self.swiftTypeMethod(method.entry, in: source, tokens: tokens)
        let name = source.substring(with: member).utf16
        return entries.filter { entry in
            entry.kind == .function
                && (matchingPrefix ? entry.title.utf16.starts(with: name) : entry.title.utf16.elementsEqual(name))
                && scope(containing: .init(location: entry.offset, length: 0), includesStart: false)?.entry == type.entry
                && Self.swiftTypeMethod(entry, in: source, tokens: tokens) == typeMethod
        }
    }

    private static func swiftTypeMethod(_ entry: Entry, in source: NSString, tokens: [TextSyntaxToken]) -> Bool {
        var lower = 0, upper = tokens.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if tokens[middle].range.location < entry.offset { lower = middle + 1 }
            else { upper = middle }
        }
        var end = entry.offset
        for token in tokens[..<lower].reversed() {
            let gap = end - NSMaxRange(token.range)
            guard entry.offset - token.range.location <= 512, (0...512).contains(gap),
                source.substring(with: .init(location: NSMaxRange(token.range), length: gap))
                .allSatisfy(\.isWhitespace) else { break }
            end = token.range.location
            if token.kind == .comment { continue }
            let word = source.substring(with: token.range)
            if word == "static" || word == "class" { return true }
            guard swiftModifiers.contains(word) else { break }
        }
        return false
    }

    enum PythonReceiver: String {
        case instance = "self", type = "cls"
    }

    func pythonReceiverMembers(for member: NSRange, in source: NSString, lines: EditorLineIndex, matchingPrefix: Bool = false)
        -> (receiver: PythonReceiver, declarations: [Entry])? {
        guard availability == .ready, lines.length == source.length,
              EditorCodeNameSearch.identifier(in: source, at: member, language: .python) == member,
              let line = lines.location(at: member.location)?.line, let lineStart = lines.start(ofLine: line) else { return nil }
        func beforeWhitespace(_ end: Int) -> Int {
            var offset = end
            while offset > lineStart, EditorLexicalCursor.horizontal(source.character(at: offset - 1)) { offset -= 1 }
            return offset
        }
        let period = beforeWhitespace(member.location) - 1
        guard period >= lineStart, source.character(at: period) == 46 else { return nil }
        let receiverEnd = beforeWhitespace(period)
        guard receiverEnd > lineStart else { return nil }
        let hasCall = source.character(at: receiverEnd - 1) == 41
        let wordEnd: Int
        if hasCall {
            let opener = beforeWhitespace(receiverEnd - 1) - 1
            guard opener >= lineStart, source.character(at: opener) == 40 else { return nil }
            wordEnd = beforeWhitespace(opener)
        } else { wordEnd = receiverEnd }
        guard wordEnd > lineStart,
              let receiver = EditorCodeNameSearch.identifier(in: source, at: .init(location: wordEnd - 1, length: 0), language: .python),
              NSMaxRange(receiver) == wordEnd else { return nil }
        let word = source.substring(with: receiver)
        let explicit = PythonReceiver(rawValue: word)
        guard hasCall ? word == "super" : explicit != nil else { return nil }
        let chain = beforeWhitespace(receiver.location)
        guard chain == lineStart || source.character(at: chain - 1) != 46 else { return nil }

        func enclosingScope(of entry: Entry) -> Scope? {
            scope(containing: .init(location: entry.offset, length: 0), includesStart: false)
        }
        guard let method = scope(containing: member), method.entry.kind == .function,
              let header = method.contentStartsAfterLine, header < line,
              let type = enclosingScope(of: method.entry), type.entry.kind == .type,
              let kind = pythonMethodReceiver(of: method.entry, in: source, lines: lines),
              explicit.map({ $0 == kind }) != false else { return (explicit ?? .instance, []) }
        let target: Entry
        if hasCall {
            guard let base = pythonSingleLocalBase(of: type.entry, in: source, lines: lines) else { return (kind, []) }
            target = base
        } else { target = type.entry }
        let memberName = source.substring(with: member).utf16
        let declarations = entries.filter { entry in
            entry.kind == .function
                && (matchingPrefix ? entry.title.utf16.starts(with: memberName) : entry.title.utf16.elementsEqual(memberName))
                && enclosingScope(of: entry)?.entry == target
        }
        return (kind, declarations)
    }

    private func pythonSingleLocalBase(of type: Entry, in source: NSString, lines: EditorLineIndex) -> Entry? {
        guard let line = lines.contentRange(at: type.line - 1), line.location == type.offset,
              line.length <= Self.maximumTitleUnits else { return nil }
        let header = source.substring(with: line)
        guard header.hasPrefix("class"), let opening = header.firstIndex(of: "("),
              let closing = header[opening...].firstIndex(of: ")"),
              header[header.index(after: closing)...].drop(while: Self.isHorizontalSpace).first == ":" else { return nil }
        let declaration = header[header.index(header.startIndex, offsetBy: 5)..<opening]
        guard declaration.trimmingCharacters(in: .whitespaces).utf16.elementsEqual(type.title.utf16) else { return nil }
        let name = header[header.index(after: opening)..<closing].trimmingCharacters(in: .whitespaces)
        guard Self.isIdentifier(name, language: .python) else { return nil }
        let matches = entries.filter { $0.kind.isDeclaration && $0.title.utf16.elementsEqual(name.utf16) }
        guard matches.count == 1, let base = matches.first, base.kind == .type, base.offset < type.offset,
              lines.start(ofLine: base.line) == base.offset,
              scopes.contains(where: { $0.entry == base }) else { return nil }
        return base
    }

    func pythonMethodReceiver(of method: Entry, in source: NSString, lines: EditorLineIndex) -> PythonReceiver? {
        guard let opener = method.parametersOffset, opener + 1 < source.length else { return nil }
        let next = opener + 1
        let signature = source.substring(with: .init(location: next, length: min(128, source.length - next)))
            .drop(while: \.isWhitespace)
        func previousLine(_ distance: Int) -> String {
            lines.contentRange(at: method.line - distance - 1)
                .map { source.substring(with: $0).trimmingCharacters(in: .whitespaces) } ?? ""
        }
        let decorator = previousLine(1)
        let definition = scopes.first(where: { $0.entry == method })?.pythonDefinition
        let classMethod = definition.map { $0.methodDecorator?.kind == .classMethod }
            ?? (decorator == "@classmethod" && !previousLine(2).hasPrefix("@"))
        let kind: PythonReceiver = classMethod ? .type : .instance
        let name = kind.rawValue
        guard (kind == .type || !(definition?.hasDecorator ?? decorator.hasPrefix("@"))), signature.hasPrefix(name),
              let separator = signature.dropFirst(name.count).drop(while: \.isWhitespace).first,
              [",", ")", ":"].contains(separator) else { return nil }
        return kind
    }

    func completions(for prefix: String, language: TextSyntaxLanguage, near caret: Int,
                     allowsAbbreviations: Bool, among scopedMembers: [Entry]? = nil) -> [Entry] {
        guard availability == .ready, Self.isIdentifier(prefix, language: language) else { return [] }
        let prefixUnits = Array(prefix.utf16)
        let declarations = (scopedMembers ?? entries).filter {
            $0.kind.isDeclaration && $0.title.utf16.count > prefixUnits.count && Self.isIdentifier($0.title, language: language)
        }
        var matches = declarations.filter { $0.title.utf16.starts(with: prefixUnits) }
        // An exact typed prefix wins. Only the explicit command may complete
        // from word initials, because that may replace the whole typed word.
        if matches.isEmpty, allowsAbbreviations,
           (2...12).contains(prefix.utf8.count), prefix.utf8.allSatisfy(Self.asciiLetter) {
            let query = prefix.utf8.map(Self.lowerASCII)
            matches = declarations.filter { Self.initials(of: $0.title).starts(with: query) }
        }
        let local = scope(containing: .init(location: caret, length: 0))
        func inSameScope(_ entry: Entry) -> Bool {
            guard let local else { return false }
            return local.entry.offset <= entry.offset && entry.offset < local.end
        }
        matches.sort { left, right in
            let a = inSameScope(left), b = inSameScope(right)
            if a != b { return a }
            let leftDistance = abs(left.offset - caret), rightDistance = abs(right.offset - caret)
            if leftDistance != rightDistance { return leftDistance < rightDistance }
            if left.offset != right.offset { return left.offset < right.offset }
            return left.title.utf16.lexicographicallyPrecedes(right.title.utf16)
        }
        var seen = Set<[UInt16]>()
        return Array(matches.filter { seen.insert(Array($0.title.utf16)).inserted }.prefix(100))
    }

    private static func upperASCII(_ byte: UInt8) -> Bool { (65...90).contains(byte) }
    private static func lowerASCII(_ byte: UInt8) -> UInt8 { upperASCII(byte) ? byte + 32 : byte }
    private static func asciiLetter(_ byte: UInt8) -> Bool { (97...122).contains(lowerASCII(byte)) }

    private static func initials(of title: String) -> [UInt8] {
        let bytes = Array(title.utf8)
        guard bytes.allSatisfy({ $0 < 128 }) else { return [] }
        return bytes.indices.compactMap { index in
            let byte = bytes[index]
            guard asciiLetter(byte) else { return nil }
            if index == 0 || bytes[index - 1] == 95 || bytes[index - 1] == 36 { return lowerASCII(byte) }
            guard upperASCII(byte) else { return nil }
            let nextIsLower = index + 1 < bytes.count && (97...122).contains(bytes[index + 1])
            return !upperASCII(bytes[index - 1]) || nextIsLower ? lowerASCII(byte) : nil
        }
    }

    static func isIdentifier(_ name: String, language: TextSyntaxLanguage) -> Bool {
        if language == .dart || language == .lua {
            guard let first = name.utf16.first,
                  EditorLexicalCursor.asciiIdentifierStart(first) || language == .dart && first == 36 else { return false }
            return name.unicodeScalars.dropFirst().allSatisfy { isIdentifierContinuation($0, language: language) }
        }
        let script = language == .javascript || language == .typescript
        let identifier = language == .elixir && (name.hasSuffix("!") || name.hasSuffix("?"))
            ? name.dropLast() : name[...]
        let units = identifier.unicodeScalars
        guard let first = units.first, first == "_" || first.properties.isXIDStart || (script || language == .java) && first == "$" else { return false }
        if language == .elixir { return units.dropFirst().allSatisfy { $0 == "_" || $0.properties.isXIDContinue } }
        return units.dropFirst().allSatisfy { isIdentifierContinuation($0, language: language) }
    }

    static func isIdentifierContinuation(_ scalar: Unicode.Scalar, language: TextSyntaxLanguage) -> Bool {
        if language == .dart || language == .lua {
            return language == .dart && scalar == "$" || scalar.value <= 127 && EditorLexicalCursor.asciiIdentifierContinuation(UInt16(scalar.value))
        }
        let script = language == .javascript || language == .typescript
        return scalar == "_" || scalar.properties.isXIDContinue
            || script && (scalar == "$" || scalar.value == 0x200C || scalar.value == 0x200D)
            || language == .java && scalar == "$"
            || language == .elixir && (scalar == "!" || scalar == "?")
            || (language == .fsharp || language == .haskell || language == .ocaml) && scalar == "'"
    }

    static func prepare(text: String, syntax: TextSyntaxResult, language: TextSyntaxLanguage, lines: EditorLineIndex,
                        preparedDelimiters: EditorDelimiterWalk.Capture? = nil,
                        cancelled: @Sendable () -> Bool) -> Self {
        let goManifest = EditorGoManifestSyntax.Format(language)
        guard declarationLanguages.contains(language) || language.isStylesheet || language.isProseMarkup || goManifest != nil
                || [.markdown, .json, .jsonc, .json5, .yaml, .ini, .toml, .xml, .log, .patch, .cmake, .meson, .ninja, .xcconfig, .sql, .gitIgnore, .gitAttributes, .nix,
                    .javaProperties, .appleStrings, .xcodeProject, .astro, .vue, .svelte, .editorConfig, .latex, .bibtex, .gettext, .sshConfig,
                    .systemdUnit, .desktopEntry, .gitConfig, .httpRequest, .hurl, .dotenv, .nginx, .typst, .fish, .nushell, .cue, .justfile, .kdl, .gherkin,
                    .subRip, .webVTT, .iCalendar, .vCard, .groovy, .scala, .clojure, .edn, .windowsBatch, .webAssembly, .wgsl, .tcl, .systemVerilog, .vhdl, .pkl, .fortran, .prisma].contains(language) else {
            return .init(availability: .unsupported, entries: [])
        }
        guard case .tokens(let tokens) = syntax else { return .init(availability: .limited, entries: []) }
        if let goManifest { return EditorGoManifestSyntax.prepare(text, format: goManifest, lines: lines, cancelled: cancelled).1 }
        if language == .moduleMap { return EditorCFamilySyntax.moduleMapOutline(text as NSString, lines: lines, tokens: tokens, cancelled: cancelled) }
        let script = language == .javascript || language == .typescript
        let preparedDelimiters = preparedDelimiters ?? (language == .starlark || language == .gdScript || language == .go || script
            ? EditorDelimiterWalk.capture(in: text, syntax: syntax, language: language, cancelled: cancelled) : nil)
        if language.isProseMarkup { return EditorProseMarkupSyntax.prepare(text, language: language, lines: lines, cancelled: cancelled).1 }
        if language == .gettext { return EditorGettextSyntax.prepare(text, lines: lines, cancelled: cancelled).1 }
        if language == .sshConfig { return EditorSSHConfigSyntax.prepare(text, lines: lines, cancelled: cancelled).1 }
        if language == .gitConfig { return EditorGitConfigSyntax.prepare(text, lines: lines, cancelled: cancelled).1 }
        if language == .httpRequest || language == .hurl {
            return EditorHTTPRequestSyntax.prepare(text, lines: lines, hurl: language == .hurl, cancelled: cancelled).1
        }
        if language == .dotenv { return EditorDotEnvSyntax.prepare(text, lines: lines, cancelled: cancelled).1 }
        if language == .nginx { return EditorNginxSyntax.prepare(text, lines: lines, cancelled: cancelled).1 }
        if language == .typst { return EditorTypstSyntax.prepare(text, lines: lines, cancelled: cancelled).1 }
        if language == .fish { return EditorFishSyntax.prepare(text, lines: lines, cancelled: cancelled).1 }
        if language == .nushell {
            guard let delimiters = preparedDelimiters ?? EditorDelimiterWalk.capture(in: text, syntax: syntax, language: language,
                cancelled: cancelled) else { return .init(availability: .limited, entries: []) }
            return EditorNushellSyntax.outline(text, tokens: tokens, lines: lines, delimiters: delimiters, cancelled: cancelled)
        }
        if language == .groovy {
            guard let delimiters = preparedDelimiters ?? EditorDelimiterWalk.capture(in: text, syntax: syntax, language: language,
                cancelled: cancelled) else { return .init(availability: .limited, entries: []) }
            return EditorGroovySyntax.outline(text, tokens: tokens, lines: lines, delimiters: delimiters, cancelled: cancelled)
        }
        if language == .scala {
            guard let delimiters = preparedDelimiters ?? EditorDelimiterWalk.capture(in: text, syntax: syntax, language: language,
                cancelled: cancelled) else { return .init(availability: .limited, entries: []) }
            return EditorScalaSyntax.outline(text, tokens: tokens, lines: lines, delimiters: delimiters, cancelled: cancelled)
        }
        if language == .cue { return EditorCUESyntax.prepare(text, lines: lines, cancelled: cancelled).1 }
        if language == .justfile { return EditorJustfileSyntax.prepare(text, lines: lines, cancelled: cancelled).1 }
        if language == .kdl { return EditorKDLSyntax.prepare(text, lines: lines, cancelled: cancelled).1 }
        if language == .gherkin { return EditorGherkinSyntax.prepare(text, lines: lines, cancelled: cancelled).1 }
        if let format = EditorContentLineSyntax.Format(language) {
            return EditorContentLineSyntax.prepare(text, format: format, lines: lines, cancelled: cancelled).1
        }
        if let format = EditorSubtitleSyntax.Format(language) {
            return EditorSubtitleSyntax.prepare(text, format: format, lines: lines, cancelled: cancelled).1
        }
        if language == .r { return EditorRSyntax.outline(text, lines: lines, tokens: tokens, delimiters: preparedDelimiters, cancelled: cancelled) }
        if language == .julia { return EditorJuliaSyntax.outline(text, lines: lines, tokens: tokens, delimiters: preparedDelimiters, cancelled: cancelled) }
        if language == .astro || language == .vue || language == .svelte {
            return EditorComponentSyntax.outline(text, language: language, lines: lines, cancelled: cancelled)
        }
        let source = text as NSString
        if language == .lua {
            let delimiters = preparedDelimiters ?? EditorDelimiterWalk.capture(in: text, syntax: syntax, language: language, cancelled: cancelled)
            return EditorLuaSyntax.outline(source, lines: lines, tokens: tokens, brackets: delimiters?.matches, cancelled: cancelled)
        }
        if language == .elixir { return EditorElixirSyntax.outline(source, lines: lines, tokens: tokens, cancelled: cancelled) }
        if language == .ruby { return EditorRubySyntax.outline(source, lines: lines, tokens: tokens, cancelled: cancelled) }
        if language == .perl {
            guard let delimiters = preparedDelimiters ?? EditorDelimiterWalk.capture(in: text, syntax: syntax, language: language,
                cancelled: cancelled) else { return .init(availability: .limited, entries: []) }
            return EditorPerlSyntax.outline(source, lines: lines, tokens: tokens, brackets: delimiters.matches, cancelled: cancelled)
        }
        if language == .dart {
            return EditorDartSyntax.outline(source, lines: lines, tokens: tokens, delimiters: preparedDelimiters, cancelled: cancelled)
        }
        if language == .powershell {
            return EditorPowerShellSyntax.outline(source, lines: lines, tokens: tokens, delimiters: preparedDelimiters, cancelled: cancelled)
        }
        if language == .fsharp { return EditorFSharpSyntax.outline(source, lines: lines, tokens: tokens, cancelled: cancelled) }
        if language == .haskell { return EditorHaskellSyntax.outline(source, lines: lines, tokens: tokens, cancelled: cancelled) }
        if language == .ocaml { return EditorOCamlSyntax.outline(source, lines: lines, tokens: tokens, cancelled: cancelled) }
        if language == .php { return EditorPHPSyntax.outline(source, lines: lines, tokens: tokens, cancelled: cancelled) }
        if language == .latex { return EditorLaTeXSyntax.outline(source, lines: lines, tokens: tokens, cancelled: cancelled) }
        if language == .bibtex { return EditorBibTeXSyntax.outline(source, lines: lines, tokens: tokens, cancelled: cancelled) }
        if language == .markdown {
            return EditorMarkdownPreview.preparePresentation(text, lines: lines, syntax: syntax,
                rendersPreview: false, cancelled: cancelled).outline
        }
        if language == .gitIgnore { return EditorGitIgnoreSyntax.outline(source, lines: lines, tokens: tokens, cancelled: cancelled) }
        if language == .gitAttributes { return EditorGitAttributesSyntax.outline(source, lines: lines, tokens: tokens, cancelled: cancelled) }
        if language == .javaProperties { return EditorJavaPropertiesSyntax.outline(source, lines: lines, tokens: tokens, cancelled: cancelled) }
        if language == .appleStrings { return EditorAppleStringsSyntax.outline(source, lines: lines, tokens: tokens, cancelled: cancelled) }
        if language == .xcodeProject { return EditorXcodeProjectSyntax.outline(source, lines: lines, tokens: tokens, cancelled: cancelled) }
        if language == .cmake { return EditorCMakeSyntax.outline(source, lines: lines, tokens: tokens, cancelled: cancelled) }
        if language == .meson {
            return EditorMesonSyntax.outline(text, lines: lines, syntax: syntax, prepared: preparedDelimiters, cancelled: cancelled)
        }
        if language == .ninja { return EditorNinjaSyntax.prepare(text, lines: lines, cancelled: cancelled).1 }
        if language == .windowsBatch { return EditorWindowsBatchSyntax.prepare(text, lines: lines, cancelled: cancelled).1 }
        if language == .webAssembly { return EditorWebAssemblySyntax.prepare(text, lines: lines, cancelled: cancelled).1 }
        if language == .wgsl { return EditorWGSLSyntax.prepare(text, lines: lines, cancelled: cancelled).1 }
        if language == .tcl { return EditorTclSyntax.prepare(text, lines: lines, cancelled: cancelled).1 }
        if language == .systemVerilog { return EditorSystemVerilogSyntax.prepare(text, lines: lines, cancelled: cancelled).1 }
        if language == .vhdl { return EditorVHDLSyntax.prepare(text, lines: lines, cancelled: cancelled).1 }
        if language == .pkl { return EditorPklSyntax.prepare(text, lines: lines, cancelled: cancelled).1 }
        if language == .fortran { return EditorFortranSyntax.prepare(text, lines: lines, cancelled: cancelled).1 }
        if language == .prisma { return EditorPrismaSyntax.prepare(text, lines: lines, cancelled: cancelled).1 }
        if language == .sql { return EditorSQLOutline.read(source, lines: lines, tokens: tokens, cancelled: cancelled) }
        if language.isStylesheet {
            let outline = EditorCSSSyntax.outline(source, lines: lines, tokens: tokens, cancelled: cancelled)
            return .init(availability: outline.limited ? .limited : .ready, entries: outline.entries, scopes: outline.scopes)
        }
        if language == .graphql {
            let outline = EditorGraphQLSyntax.outline(source, lines: lines, tokens: tokens, cancelled: cancelled)
            return .init(availability: outline.limited ? .limited : .ready, entries: outline.entries, scopes: outline.scopes)
        }
        if language == .protobuf {
            guard let preparedDelimiters else { return .init(availability: .limited, entries: []) }
            let outline = EditorProtobufOutline.read(source, lines: lines, tokens: tokens, delimiters: preparedDelimiters, cancelled: cancelled)
            return .init(availability: outline.limited ? .limited : .ready, entries: outline.entries, scopes: outline.scopes)
        }
        if language == .hcl {
            guard let preparedDelimiters else { return .init(availability: .limited, entries: []) }
            let outline = EditorHCLSyntax.outline(source, lines: lines, tokens: tokens,
                delimiters: preparedDelimiters, cancelled: cancelled)
            return .init(availability: outline.limited ? .limited : .ready, entries: outline.entries, scopes: outline.scopes)
        }
        if language == .zig {
            return EditorZigOutline.read(source, lines: lines, tokens: tokens, delimiters: preparedDelimiters, cancelled: cancelled)
        }
        if language == .nix { return EditorNixSyntax.outline(source, lines: lines, tokens: tokens, cancelled: cancelled) }
        if language == .clojure || language == .edn {
            return EditorClojureSyntax.outline(text, language: language, lines: lines, cancelled: cancelled)
        }
        if language == .xml {
            let outline = EditorMarkupSyntax.xmlOutline(source, lines: lines, tokens: tokens, cancelled: cancelled)
            return .init(availability: outline.limited ? .limited : .ready, entries: outline.entries, scopes: outline.scopes,
                         diagnostic: outline.diagnostic)
        }
        if language == .toml {
            let result = EditorTOMLOutline.read(source, lines: lines, tokens: tokens, cancelled: cancelled)
            let scopes = EditorOutlineScopes.sectionScopes(result.entries, end: result.limited ? nil : source.length)
            return .init(availability: result.limited ? .limited : .ready, entries: result.entries, scopes: scopes,
                         diagnostic: result.diagnostic)
        }
        var entries = language == .go ? goBuildConstraints(source, tokens: tokens, lines: lines, cancelled: cancelled) : []
        var containers: [UInt16] = []
        var indents: [Int] = []
        var hasINISection = false
        var fileNamespace: Entry?
        let tracksCollections = [.yaml, .json, .jsonc, .json5].contains(language)
        var scriptHidden = preparedDelimiters?.opaqueScriptTokens?.makeIterator()
        var opaque = scriptHidden?.next()
        for (index, token) in tokens.enumerated() {
            if index.isMultiple(of: 128), cancelled() { return .init(availability: .limited, entries: []) }
            while let current = opaque, NSMaxRange(current.range) <= token.range.location { opaque = scriptHidden?.next() }
            if let opaque, NSIntersectionRange(opaque.range, token.range).length > 0 { continue }
            if tracksCollections && token.kind == .punctuation {
                let mark = source.character(at: token.range.location)
                switch mark {
                case 91, 123:
                    guard containers.count < 64 else { return .init(availability: .limited, entries: entries) }
                    containers.append(mark)
                case 93, 125:
                    let expected: UInt16 = mark == 93 ? 91 : 123
                    guard containers.popLast() == expected else { return .init(availability: .limited, entries: entries) }
                default: break
                }
                continue
            }
            let entry: Entry?
            switch language {
            case .log:
                entry = EditorLogSyntax.outlineEntry(for: token, in: source, lines: lines)
            case .patch:
                entry = EditorPatchSyntax.outlineEntry(for: token, in: source, lines: lines)
            case .swift, .python, .gdScript, .starlark, .rust, .javascript, .typescript, .go, .kotlin:
                if token.kind == .keyword {
                    entry = declaration(token.range, source: source, lines: lines, language: language,
                        following: tokens[(index + 1)...], matches: preparedDelimiters?.matches, indents: &indents)
                } else if language == .go, token.kind == .comment, let preparedDelimiters {
                    entry = goEmbedDirective(token.range, source: source, lines: lines, following: tokens[(index + 1)...],
                        enclosing: preparedDelimiters.pairs)
                } else { entry = nil }
            case .c, .cpp, .objectiveC, .objectiveCPP, .java, .csharp:
                entry = EditorCFamilyOutline.declaration(for: token, in: source, lines: lines, language: language,
                    pairs: preparedDelimiters?.matches).map { declaration in
                    let depth = outlineDepth(at: declaration.indent, levels: &indents) + (fileNamespace == nil ? 0 : 1)
                    let named = Entry(title: declaration.name, line: declaration.line, offset: token.range.location,
                        depth: depth, kind: declaration.kind, parametersOffset: declaration.parametersOffset, bodyOpening: declaration.bodyOpening)
                    if declaration.fileScoped, fileNamespace == nil { fileNamespace = named }
                    return named
                }
            case .yaml:
                if token.kind == .keyword { indents.removeAll(keepingCapacity: true) }
                entry = token.kind == .property && containers.isEmpty
                    ? yamlKey(token.range, source: source, lines: lines, indents: &indents) : nil
            case .ini, .xcconfig, .editorConfig, .systemdUnit, .desktopEntry:
                let start = token.range.location
                let hasSections = language != .xcconfig
                if hasSections, let line = lines.location(at: start)?.line, token.kind == .keyword {
                    hasINISection = true
                    entry = .init(title: title(source, start: start + 1, length: token.range.length - 2),
                                  line: line, offset: start, depth: 0, kind: .heading)
                } else if let line = lines.location(at: start)?.line, token.kind == .property {
                    var property = Entry(title: title(source, start: start, length: token.range.length),
                                         line: line, offset: start, depth: hasINISection ? 1 : 0, kind: .property)
                    if hasSections, language != .systemdUnit, tokens.indices.contains(index + 1), let content = lines.contentRange(at: line - 1) {
                        let separator = tokens[index + 1]
                        let start = NSMaxRange(separator.range), end = NSMaxRange(content)
                        if separator.kind == .punctuation, start <= end { property.valueRange = start..<end }
                    }
                    entry = property
                } else { entry = nil }
            case .json, .jsonc, .json5:
                if token.kind == .property, containers.last == 123, let line = lines.location(at: token.range.location)?.line {
                    let first = source.character(at: token.range.location)
                    let quote = first == 34 || first == 39 ? 1 : 0
                    let raw = title(source, start: token.range.location + quote, length: token.range.length - 2 * quote)
                    entry = .init(title: raw.isEmpty ? "Empty key" : raw, line: line, offset: token.range.location,
                                  depth: containers.count - 1, kind: .property)
                } else { entry = nil }
            default:
                entry = nil
            }
            if let entry {
                if entries.count == maximumEntries { return .init(availability: .limited, entries: entries) }
                entries.append(entry)
            }
        }
        var aliases: [Entry] = [], nextAliasToken = tokens.startIndex
        var aliasLimitReached = false
        let aliasLimit = maximumEntries - entries.count
        let inspectPythonStatement: ((Range<Int>, Int) -> Void)?
        if language == .python, let matches = preparedDelimiters?.matches {
            inspectPythonStatement = { statement, depth in
                guard !aliasLimitReached, let alias = pythonTypeAlias(statement, atDepth: depth, source: source,
                    lines: lines, matches: matches, tokens: tokens, nextToken: &nextAliasToken) else { return }
                if aliases.count == aliasLimit { aliasLimitReached = true }
                else { aliases.append(alias) }
            }
        } else { inspectPythonStatement = nil }
        var scopes = script && preparedDelimiters?.opaqueScriptTokens == nil ? [] :
            EditorOutlineScopes.build(entries: entries, source: source, lines: lines, tokens: preparedDelimiters?.opaqueScriptTokens ?? tokens,
                language: language, preparedPairs: preparedDelimiters?.pairs, inspectingPythonStatements: inspectPythonStatement,
                cancelled: cancelled)
        if !aliases.isEmpty {
            guard !cancelled() else { return .init(availability: .limited, entries: []) }
            entries = (entries + aliases).sorted { $0.offset < $1.offset }
        }
        if let fileNamespace, !cancelled() { scopes.insert(.init(entry: fileNamespace, end: source.length), at: 0) }
        if language == .starlark {
            guard let preparedDelimiters else { return .init(availability: .limited, entries: entries, scopes: scopes) }
            let calls = EditorStarlarkOutline.namedCalls(in: source, lines: lines, tokens: tokens,
                pairs: preparedDelimiters.pairs, limit: maximumEntries - entries.count, cancelled: cancelled)
            return .init(availability: calls.isLimited ? .limited : .ready,
                entries: (entries + calls.scopes.map(\.entry)).sorted { $0.offset < $1.offset },
                scopes: (scopes + calls.scopes).sorted { $0.entry.offset < $1.entry.offset })
        }
        if language == .yaml {
            let references = EditorYAMLSyntax.referenceIssue(in: source, lines: lines, tokens: tokens, cancelled: cancelled)
            return .init(availability: references.partial ? .limited : .ready, entries: entries, scopes: scopes,
                         diagnostic: references.diagnostic)
        }
        if language == .editorConfig {
            let issue = EditorINISyntax.editorConfigDiagnostic(in: source, lines: lines, cancelled: cancelled)
            return .init(availability: .ready, entries: entries, scopes: scopes, diagnostic: issue)
        }
        if language == .desktopEntry {
            let issue = EditorINISyntax.desktopEntryDiagnostic(in: source, lines: lines, tokens: tokens, cancelled: cancelled)
            return .init(availability: .ready, entries: entries, scopes: scopes, diagnostic: issue)
        }
        let limited = aliasLimitReached || EditorCFamilyOutline.languages.contains(language) && preparedDelimiters == nil
        return .init(availability: limited ? .limited : .ready, entries: entries, scopes: scopes)
    }

    /// Recognize written constraints in the source header. The compiler owns
    /// expression validation and determines which tags are active for a build.
    private static func goBuildConstraints(_ source: NSString, tokens: [TextSyntaxToken], lines: EditorLineIndex,
                                           cancelled: @Sendable () -> Bool) -> [Entry] {
        let whitespace = CharacterSet.whitespacesAndNewlines
        let nonWhitespace = whitespace.inverted
        let leadingBOM = source.length > 0 && source.character(at: 0) == 0xfeff ? 1 : 0
        var end = leadingBOM
        var modern: [Entry] = [], legacy: [Entry] = []
        for token in tokens.prefix(128) {
            if cancelled() { return [] }
            let start = token.range.location
            guard start >= end, start < 16_384, token.kind == .comment,
                  source.rangeOfCharacter(from: nonWhitespace, range: NSRange(location: end, length: start - end)).location == NSNotFound
            else { break }
            end = NSMaxRange(token.range)
            guard token.range.length <= maximumTitleUnits, let location = lines.location(at: start) else { continue }
            let lineStart = max(leadingBOM, start - (location.column - 1))
            let indent = NSRange(location: lineStart, length: start - lineStart)
            guard source.rangeOfCharacter(from: nonWhitespace, range: indent).location == NSNotFound else { continue }
            let comment = source.substring(with: token.range).trimmingCharacters(in: whitespace)
            guard comment.hasPrefix("//") else { continue }
            let content = comment.dropFirst(2)
            let legacyContent = content.drop(while: isHorizontalSpace)
            let isModern = content.hasPrefix("go:build") && content.dropFirst(8).first.map(isHorizontalSpace) == true
            let isLegacy = legacyContent.hasPrefix("+build") && legacyContent.dropFirst(6).first.map(isHorizontalSpace) == true
            guard isModern || isLegacy else { continue }
            let entry = Entry(title: comment, line: location.line, offset: start, depth: 0, kind: .property)
            if isModern { modern.append(entry) } else { legacy.append(entry) }
            if modern.count + legacy.count == 16 { break }
        }
        // gofmt can keep a matching legacy directive beside its newer one.
        return modern.isEmpty ? legacy : modern
    }

    /// A lexical jump to the directive. Go resolves the written patterns at build time.
    private static func goEmbedDirective(_ range: NSRange, source: NSString, lines: EditorLineIndex,
                                         following: ArraySlice<TextSyntaxToken>, enclosing pairs: [EditorDelimiterWalk.Pair]) -> Entry? {
        let prefix = "//go:embed"
        let start = range.location
        let nonWhitespace = CharacterSet.whitespacesAndNewlines.inverted
        guard (prefix.utf16.count + 2...maximumTitleUnits).contains(range.length),
              source.substring(with: NSRange(location: start, length: prefix.utf16.count)) == prefix,
              let location = lines.location(at: start), location.column <= 257,
              source.rangeOfCharacter(from: nonWhitespace,
                  range: NSRange(location: start + 1 - location.column, length: location.column - 1)).location == NSNotFound
        else { return nil }
        let directive = source.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
        let patterns = directive.dropFirst(prefix.count)
        guard patterns.first.map(isHorizontalSpace) == true, !patterns.drop(while: isHorizontalSpace).isEmpty,
              !pairs.contains(where: { $0.opening < start && start < $0.closing }) else { return nil }
        var end = NSMaxRange(range)
        for token in following.prefix(64) {
            let next = token.range.location
            guard (end...min(source.length, end + 2_048)).contains(next),
                  source.rangeOfCharacter(from: nonWhitespace, range: NSRange(location: end, length: next - end)).location == NSNotFound
            else { return nil }
            if token.kind == .comment, token.range.length >= 2,
               source.substring(with: NSRange(location: next, length: 2)) == "//" {
                end = NSMaxRange(token.range)
                continue
            }
            guard token.kind == .keyword, token.range.length == 3, source.substring(with: token.range) == "var",
                  let variable = lines.location(at: next), let line = lines.contentRange(at: variable.line - 1) else { return nil }
            let afterVar = NSMaxRange(token.range)
            let spelling = source.substring(with: NSRange(location: afterVar,
                length: min(maximumTitleUnits, NSMaxRange(line) - afterVar)))
            let words = spelling.split(maxSplits: 1, whereSeparator: isHorizontalSpace)
            guard spelling.first.map(isHorizontalSpace) == true, words.count == 2, isIdentifier(String(words[0]), language: .go),
                  let type = words[1].drop(while: isHorizontalSpace).first, type == "[" || type.isLetter || type == "_" else { return nil }
            return .init(title: directive, line: location.line, offset: start, depth: 0, kind: .property)
        }
        return nil
    }

    private static func yamlKey(_ range: NSRange, source: NSString, lines: EditorLineIndex, indents: inout [Int]) -> Entry? {
        let start = range.location, end = NSMaxRange(range)
        guard let location = lines.location(at: start), location.column <= 257, end > start,
              lines.location(at: end - 1)?.line == location.line else { return nil }
        var prefix = start + 1 - location.column
        // Only an indented block key or a compact sequence mapping key.
        // Mid-value colons, flow keys and explicit complex keys stay out.
        while prefix < start {
            let unit = source.character(at: prefix)
            if unit == 32 { prefix += 1 }
            else if unit == 45, prefix + 1 < start, source.character(at: prefix + 1) == 32 { prefix += 2 }
            else { return nil }
        }
        let first = source.character(at: start)
        let quoted = range.length >= 2 && (first == 34 || first == 39) && source.character(at: end - 1) == first
        let raw = title(source, start: start + (quoted ? 1 : 0), length: range.length - (quoted ? 2 : 0))
        let depth = outlineDepth(at: location.column - 1, levels: &indents)
        return .init(title: raw.isEmpty ? "Empty key" : raw, line: location.line, offset: start, depth: depth, kind: .property)
    }

    private static func outlineDepth(at indent: Int, levels: inout [Int]) -> Int {
        while let previous = levels.last, previous >= indent { levels.removeLast() }
        let depth = levels.count
        levels.append(indent)
        return depth
    }

    /// Recognize named declarations from bounded lexical headers.
    /// Indentation groups the rows. The lexer supplies comment and string boundaries.
    private static func declaration(_ range: NSRange, source: NSString, lines: EditorLineIndex,
                                    language: TextSyntaxLanguage, following: ArraySlice<TextSyntaxToken>,
                                    matches: EditorDelimiterWalk.MatchIndex?,
                                    indents: inout [Int]) -> Entry? {
        guard range.length <= 16 else { return nil }
        let keyword = source.substring(with: range)
        let kind: Entry.Kind
        let unnamed = language == .swift && ["init", "deinit", "subscript"].contains(keyword)
        let script = language == .javascript || language == .typescript
        let scriptBinding = script && ["const", "let", "var"].contains(keyword)
        switch language {
        case .swift where unnamed || keyword == "func", .python where keyword == "def", .starlark where keyword == "def", .rust where keyword == "fn",
             .go where keyword == "func", .gdScript where keyword == "func", .kotlin where keyword == "fun",
             .javascript where keyword == "function" || scriptBinding, .typescript where keyword == "function" || scriptBinding:
            kind = .function
        case .swift where swiftTypeIntroducers.contains(keyword), .python where keyword == "class",
             .rust where rustTypeIntroducers.contains(keyword), .javascript where keyword == "class",
             .go where keyword == "type", .gdScript where ["class", "class_name", "enum"].contains(keyword),
             .kotlin where ["class", "interface", "object", "typealias"].contains(keyword),
             .typescript where keyword == "class" || typeScriptIntroducers.contains(keyword):
            kind = .type
        case .gdScript where keyword == "signal":
            kind = .property
        default: return nil
        }

        let offset = range.location
        guard let location = lines.location(at: offset), location.column <= 257 else { return nil }
        let start = offset + 1 - location.column
        let prefix = source.substring(with: .init(location: start, length: offset - start))
        let modifiers = prefix.split(whereSeparator: \.isWhitespace)
        switch language {
        case .swift:
            guard modifiers.allSatisfy({ swiftModifiers.contains(String($0))
                || $0.first == "@" && $0.dropFirst().first?.isLetter == true && $0.dropFirst().allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." } }) else { return nil }
        case .python:
            guard modifiers.isEmpty || (keyword == "def" && modifiers == ["async"]) else { return nil }
        case .gdScript:
            let annotations = kind == .function && modifiers.last == "static" ? modifiers.dropLast() : modifiers[...]
            guard annotations.allSatisfy({ $0.first == "@" && isIdentifier(String($0.dropFirst()), language: language) })
            else { return nil }
        case .starlark:
            guard modifiers.isEmpty else { return nil }
        case .rust:
            guard rustDeclarationPrefix(prefix) else { return nil }
        case .go:
            guard modifiers.isEmpty else { return nil }
        case .kotlin:
            guard modifiers.allSatisfy({ kotlinModifiers.contains(String($0)) }) else { return nil }
        case .javascript, .typescript:
            guard modifiers.allSatisfy({ scriptModifiers.contains(String($0))
                || language == .typescript && typeScriptModifiers.contains(String($0)) }) else { return nil }
            if scriptBinding, !modifiers.isEmpty, modifiers != ["export"] { return nil }
        default: return nil
        }

        let end = NSMaxRange(range)
        let endOfLine = lines.start(ofLine: location.line + 1) ?? source.length
        let inline = source.substring(with: .init(location: end, length: min(maximumTitleUnits, endOfLine - end)))
        let firstContent = inline.drop(while: isHorizontalSpace)
        let continuesSwiftFunction = language == .swift && keyword == "func"
            && (firstContent.isEmpty || firstContent.first?.isNewline == true
                || firstContent.hasPrefix("//") || firstContent.hasPrefix("/*"))
        let candidate: String
        let candidateStart: Int
        let signatureLine: Int?
        if continuesSwiftFunction {
            guard let start = swiftFunctionName(after: end, source: source, following: following),
                  let line = lines.location(at: start)?.line, line - location.line <= 8 else { return nil }
            let nextEnd = lines.start(ofLine: line + 1) ?? source.length
            candidate = source.substring(with: .init(location: start, length: min(maximumTitleUnits, nextEnd - start)))
            candidateStart = start
            signatureLine = line
        } else {
            candidate = inline
            candidateStart = end
            signatureLine = nil
        }
        var lookahead = candidate.drop(while: isHorizontalSpace)
        let goMethod = language == .go && keyword == "func" && lookahead.first == "("
        if language == .kotlin && kind == .function {
            guard let functionName = kotlinFunctionName(in: lookahead) else { return nil }
            lookahead = functionName
        }
        let name: String
        if unnamed {
            // Swift member references can spell `init` without declaring it.
            guard keyword == "deinit" ? lookahead.first == "{" : "(?!<".contains(lookahead.first ?? " ") else { return nil }
            name = keyword
        } else if language == .rust && keyword == "impl" {
            // A complete introducing line distinguishes an implementation
            // block from an ordinary use of an opaque `impl Trait` type.
            let header = lookahead.prefix { $0 != "{" && !$0.isNewline }
            let bounds = header.range(of: " where ")
            guard lookahead.contains("{") || bounds != nil else { return nil }
            let subject = header[..<(bounds?.lowerBound ?? header.endIndex)].trimmingCharacters(in: .whitespaces)
            guard !subject.isEmpty else { return nil }
            name = (subject.first == "<" ? "impl" : "impl ") + subject
        } else {
            // A generator can write `function*` with no intervening space.
            if script, keyword == "function", lookahead.first == "*" {
                lookahead = lookahead.dropFirst().drop(while: { $0 == " " || $0 == "\t" })
            } else {
                guard continuesSwiftFunction || end < source.length && [9, 32].contains(source.character(at: end)) else { return nil }
            }
            if goMethod {
                guard let receiverEnd = lookahead.firstIndex(of: ")") else { return nil }
                lookahead = lookahead[lookahead.index(after: receiverEnd)...].drop(while: isHorizontalSpace)
            }
            if (language == .swift || language == .kotlin) && lookahead.first == "`" {
                let contents = lookahead.dropFirst()
                guard let close = contents.firstIndex(of: "`"), close != contents.startIndex else { return nil }
                name = String(contents[..<close])
            } else {
                let raw = language == .rust && lookahead.hasPrefix("r#")
                let identifier = raw ? lookahead.dropFirst(2) : lookahead
                guard let first = identifier.unicodeScalars.first,
                      first == "_" || first.properties.isXIDStart || script && first == "$" else { return nil }
                let scalars = identifier.unicodeScalars.prefix { isIdentifierContinuation($0, language: language)
                    || ["extension", "namespace"].contains(keyword) && $0 == "." }
                name = (raw ? "r#" : "") + String(scalars)
                // `class` can be a Swift method modifier.
                guard language != .swift || keyword != "class" || !["func", "var", "subscript"].contains(name) else { return nil }
                // An anonymous class can have a base class without a name.
                guard !script || keyword != "class" || name != "extends" else { return nil }
            }
        }
        var parametersOffset: Int?, pythonTypeParameters: Range<Int>?, goTypeParameters: Range<Int>?
        if language == .swift, keyword == "init", lookahead.first == "(" {
            parametersOffset = candidateStart + candidate.utf16.count - lookahead.utf16.count
        }
        if language == .swift && keyword == "func" || language == .kotlin && keyword == "fun"
            || (language == .python || language == .starlark) && keyword == "def" || script && keyword == "function"
            || language == .gdScript && keyword == "func" {
            let spelling = name.count + (lookahead.first == "`" ? 2 : 0)
            let rest = lookahead.dropFirst(spelling).drop(while: isHorizontalSpace)
            if continuesSwiftFunction, rest.first != "(", rest.first != "<" { return nil }
            if language == .kotlin, rest.first != "(" { return nil }
            if language == .starlark || language == .gdScript, rest.first != "(" { return nil }
            let next = candidateStart + candidate.utf16.count - rest.utf16.count
            if rest.first == "(" { parametersOffset = next }
            if language == .python, rest.first == "[", let matches,
               let typeParameters = pythonTypeParameterClause(at: next, in: source, following: following, matches: matches) {
                var opener = typeParameters.upperBound
                while opener < source.length, EditorLexicalCursor.horizontal(source.character(at: opener)) { opener += 1 }
                if opener < source.length, source.character(at: opener) == 40 {
                    pythonTypeParameters = typeParameters
                    parametersOffset = opener
                }
            }
        }
        if language == .python && keyword == "class", let matches {
            let rest = lookahead.dropFirst(name.count).drop(while: isHorizontalSpace)
            let next = candidateStart + candidate.utf16.count - rest.utf16.count
            if rest.first == "[", let clause = pythonTypeParameterClause(at: next, in: source, following: following, matches: matches) {
                var colon = clause.upperBound
                while colon < source.length, EditorLexicalCursor.horizontal(source.character(at: colon)) { colon += 1 }
                if colon < source.length, source.character(at: colon) == 58 { pythonTypeParameters = clause }
            }
        }
        if language == .go && keyword == "func" {
            let rest = lookahead.dropFirst(name.count).drop(while: isHorizontalSpace)
            guard rest.first == "(" || rest.first == "[" else { return nil }
            if name != "_", goMethod || name != "init" {
                let next = candidateStart + candidate.utf16.count - rest.utf16.count
                if rest.first == "(" {
                    parametersOffset = next
                } else if !goMethod, let matches,
                          let clause = goTypeParameterClause(at: next, in: source, following: following, matches: matches) {
                    var opener = clause.upperBound
                    while opener < source.length, EditorLexicalCursor.horizontal(source.character(at: opener)) { opener += 1 }
                    if opener < source.length, source.character(at: opener) == 40 {
                        goTypeParameters = clause
                        parametersOffset = opener
                    }
                }
            }
        }
        if language == .rust && keyword == "fn" {
            let rest = lookahead.dropFirst(name.count).drop(while: isHorizontalSpace)
            if rest.first == "(" { parametersOffset = candidateStart + candidate.utf16.count - rest.utf16.count }
        }
        if scriptBinding {
            let afterName = end + candidate.utf16.count - lookahead.utf16.count + name.utf16.count
            guard scriptFunctionInitializer(at: afterName, through: end + candidate.utf16.count,
                in: source, tokens: following, typed: language == .typescript) else { return nil }
        }
        let indent = prefix.prefix(while: { $0 == " " || $0 == "\t" }).reduce(0) { width, unit in
            unit == "\t" ? (width / 8 + 1) * 8 : width + 1
        }
        let depth = outlineDepth(at: indent, levels: &indents)
        return .init(title: name, line: location.line, offset: offset, depth: depth, kind: kind,
            signatureLine: signatureLine, parametersOffset: parametersOffset, pythonTypeParameters: pythonTypeParameters,
            goTypeParameters: goTypeParameters)
    }

    /// Only plain, named constraints and simple unions supply argument help.
    private static func goTypeParameterClause(at opening: Int, in source: NSString,
        following: ArraySlice<TextSyntaxToken>, matches: EditorDelimiterWalk.MatchIndex) -> Range<Int>? {
        guard let (begin, end) = matches.matchingOffsets(at: .init(location: opening, length: 1)),
              begin == opening, (2...512).contains(end - opening), end < source.length,
              source.character(at: end) == 93,
              !following.prefix(while: { $0.range.location < end }).contains(where: {
                  $0.range.location > opening && [.comment, .keyword, .literal, .string].contains($0.kind)
              }) else { return nil }
        let clause = source.substring(with: .init(location: opening + 1, length: end - opening - 1))
        var parts = clause.split(separator: ",", omittingEmptySubsequences: false)
        if parts.last?.allSatisfy(\.isWhitespace) == true { parts.removeLast() }
        guard (1...24).contains(parts.count) else { return nil }
        var names = Set<String>()
        for (index, part) in parts.enumerated() {
            let words = part.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard let name = words.first.map(String.init), name != "_", isIdentifier(name, language: .go),
                  names.insert(name).inserted else { return nil }
            if words.count == 1 {
                guard index < parts.count - 1 else { return nil }
                continue
            }
            let terms = words[1].split(separator: "|", omittingEmptySubsequences: false)
            for term in terms {
                let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
                let type = trimmed.first == "~" ? trimmed.dropFirst() : trimmed[...]
                let path = type.split(separator: ".", omittingEmptySubsequences: false)
                guard (1...2).contains(path.count), path.allSatisfy({ isIdentifier(String($0), language: .go) }) else { return nil }
            }
        }
        return opening..<(end + 1)
    }

    private static func pythonTypeAlias(_ statement: Range<Int>, atDepth depth: Int, source: NSString, lines: EditorLineIndex,
        matches: EditorDelimiterWalk.MatchIndex, tokens: [TextSyntaxToken], nextToken: inout Int) -> Entry? {
        let offset = statement.lowerBound
        let afterKeyword = offset + 4
        guard statement.count > 5, source.character(at: offset) == 116,
              source.substring(with: .init(location: offset, length: 4)) == "type",
              EditorLexicalCursor.horizontal(source.character(at: afterKeyword)) else { return nil }
        // The logical statement walk already excludes strings, comments and
        // lines continued inside other expressions. `type` is a soft keyword.
        let prefixSize = min(2 * maximumTitleUnits, statement.upperBound - afterKeyword)
        let prefix = source.substring(with: .init(location: afterKeyword, length: prefixSize))
        var cursor = EditorLexicalCursor(Array(prefix.utf16), cancelled: { false })
        guard let start = try? cursor.horizontalEnd(0) else { return nil }
        cursor.index = start
        guard (try? cursor.consumeIdentifier()) == true, cursor.index - start <= maximumTitleUnits,
              cursor.index < cursor.units.count else { return nil }
        let nameOffset = afterKeyword + start
        while nextToken < tokens.endIndex, tokens[nextToken].range.location < nameOffset { nextToken += 1 }
        if nextToken < tokens.endIndex, tokens[nextToken].range.location == nameOffset,
           tokens[nextToken].kind == .keyword || tokens[nextToken].kind == .literal { return nil }

        func pastSpaces(_ start: Int) -> Int {
            let limit = min(statement.upperBound, offset + 2_048 + prefixSize)
            var index = start
            while index < limit, EditorLexicalCursor.horizontal(source.character(at: index)) { index += 1 }
            return index
        }
        var equals = pastSpaces(afterKeyword + cursor.index)
        var typeParameters: Range<Int>?
        if equals < statement.upperBound, source.character(at: equals) == 91 {
            guard let parameters = pythonTypeParameterClause(at: equals, in: source, following: tokens[nextToken...], matches: matches),
                  parameters.upperBound < statement.upperBound else { return nil }
            typeParameters = parameters
            equals = pastSpaces(parameters.upperBound)
        }
        guard equals + 1 < statement.upperBound, source.character(at: equals) == 61,
              source.character(at: equals + 1) != 61, let line = lines.location(at: offset)?.line else { return nil }
        let value = pastSpaces(equals + 1)
        guard value < statement.upperBound, ![59, 61].contains(source.character(at: value)) else { return nil }
        let name = String(decoding: cursor.units[start..<cursor.index], as: UTF16.self)
        return .init(title: name, line: line, offset: offset, depth: depth, kind: .typeAlias, pythonTypeParameters: typeParameters)
    }

    private static func pythonTypeParameterClause(at opening: Int, in source: NSString,
        following: ArraySlice<TextSyntaxToken>, matches: EditorDelimiterWalk.MatchIndex) -> Range<Int>? {
        guard let (begin, end) = matches.matchingOffsets(at: .init(location: opening, length: 1)),
              begin == opening, (2...2_048).contains(end - begin), end < source.length,
              source.character(at: end) == 93 else { return nil }
        let opaque = Dictionary(uniqueKeysWithValues: following.prefix(while: { $0.range.location < end }).lazy
            .filter { $0.kind == .comment || $0.kind == .string }.map { ($0.range.location, $0) })
        let contents = source.substring(with: .init(location: opening + 1, length: end - opening - 1))
        var cursor = EditorLexicalCursor(Array(contents.utf16), cancelled: { false })
        func skipTrivia() {
            while cursor.index < cursor.units.count {
                if EditorLexicalCursor.white(cursor.units[cursor.index]) { cursor.index += 1 }
                else if let token = opaque[opening + 1 + cursor.index], token.kind == .comment {
                    cursor.index = NSMaxRange(token.range) - opening - 1
                } else { break }
            }
        }
        var names = Set<String>()
        for _ in 0..<32 {
            skipTrivia()
            let stars = cursor.at(cursor.index, 42) ? (cursor.at(cursor.index + 1, 42) ? 2 : 1) : 0
            cursor.index += stars
            skipTrivia()
            let first = cursor.index
            guard (try? cursor.consumeIdentifier()) == true else { return nil }
            let name = String(decoding: cursor.units[first..<cursor.index], as: UTF16.self)
            guard names.insert(name).inserted else { return nil }
            skipTrivia()
            if cursor.at(cursor.index, 61) || stars == 0 && cursor.at(cursor.index, 58) {
                cursor.index += 1
                skipTrivia()
                let value = cursor.index
                while cursor.index < cursor.units.count, !cursor.at(cursor.index, 44) {
                    let offset = opening + 1 + cursor.index
                    if let token = opaque[offset] {
                        cursor.index = NSMaxRange(token.range) - opening - 1
                    } else if [40, 91, 123].contains(cursor.units[cursor.index]) {
                        guard let (start, finish) = matches.matchingOffsets(at: .init(location: offset, length: 1)),
                              start == offset, finish > start, finish < end else { return nil }
                        cursor.index = finish - opening
                    } else { cursor.index += 1 }
                }
                guard cursor.index > value else { return nil }
            }
            if cursor.index == cursor.units.count { return opening..<(end + 1) }
            guard cursor.at(cursor.index, 44) else { return nil }
            cursor.index += 1
            skipTrivia()
            if cursor.index == cursor.units.count { return opening..<(end + 1) }
        }
        return nil
    }

    private static func isHorizontalSpace(_ value: Character) -> Bool { value == " " || value == "\t" }

    private static func kotlinFunctionName(in header: Substring) -> Substring? {
        // The lexer bounds this single-line header. Skip balanced generic
        // parameters and a named receiver without treating their words as a name.
        func afterGeneric(_ text: Substring) -> Substring? {
            var depth = 0
            for index in text.indices {
                switch text[index] {
                case "<": depth += 1
                case ">":
                    depth -= 1
                    if depth == 0 { return text[text.index(after: index)...] }
                case "\n", "\r", "{", "}", "=", "\"", "'", "`": return nil
                default: break
                }
            }
            return nil
        }
        var remaining = header
        if remaining.first == "<" {
            guard let rest = afterGeneric(remaining) else { return nil }
            remaining = rest.drop(while: isHorizontalSpace)
        }
        while let first = remaining.first {
            let after: Substring
            if first == "`" {
                guard let close = remaining.dropFirst().firstIndex(of: "`") else { return nil }
                after = remaining[remaining.index(after: close)...]
            } else {
                guard first == "_" || first.isLetter else { return nil }
                after = remaining.drop(while: { $0 == "_" || $0.isLetter || $0.isNumber })
            }
            var suffix = after.drop(while: isHorizontalSpace)
            if suffix.first == "(" { return remaining }
            if suffix.first == "<" {
                guard let rest = afterGeneric(suffix) else { return nil }
                suffix = rest.drop(while: isHorizontalSpace)
            }
            if suffix.first == "?" { suffix = suffix.dropFirst().drop(while: isHorizontalSpace) }
            guard suffix.first == "." else { return nil }
            remaining = suffix.dropFirst().drop(while: isHorizontalSpace)
        }
        return nil
    }

    private static func swiftFunctionName(after offset: Int, source: NSString,
                                          following tokens: ArraySlice<TextSyntaxToken>) -> Int? {
        let limit = min(source.length, offset + 512)
        var position = offset
        func skipWhitespace() {
            while position < limit, EditorLexicalCursor.white(source.character(at: position)) { position += 1 }
        }
        skipWhitespace()
        for comment in tokens.prefix(8) {
            guard comment.kind == .comment, comment.range.location == position, NSMaxRange(comment.range) < limit else { break }
            position = NSMaxRange(comment.range)
            skipWhitespace()
        }
        return position > offset && position < limit ? position : nil
    }

    /// Recognize a direct function or arrow initializer on its introducing
    /// line. Calls, nested callbacks and type-only bindings do not add entries.
    private static func scriptFunctionInitializer(at start: Int, through limit: Int, in source: NSString,
                                                  tokens: ArraySlice<TextSyntaxToken>, typed: Bool) -> Bool {
        guard start < limit else { return false }
        let tail = source.substring(with: .init(location: start, length: limit - start))
        var remaining = tail.drop(while: isHorizontalSpace)
        if typed, remaining.first == ":" {
            guard let assignment = remaining.firstIndex(of: "="),
                  isSimpleScriptType(remaining[remaining.index(after: remaining.startIndex)..<assignment]) else { return false }
            remaining = remaining[assignment...]
        }
        guard remaining.first == "=" else { return false }
        remaining = remaining.dropFirst().drop(while: isHorizontalSpace)
        if remaining.hasPrefix("async") {
            let suffix = remaining.dropFirst(5)
            let arguments = suffix.drop(while: isHorizontalSpace)
            if suffix.first == "(" || (suffix.first.map(isHorizontalSpace) == true && !arguments.hasPrefix("=>")) {
                remaining = arguments
            }
        }
        if remaining.hasPrefix("function"), let next = remaining.dropFirst(8).first,
           next == "(" || next == "*" || isHorizontalSpace(next) {
            var header = remaining.dropFirst(8).drop(while: isHorizontalSpace)
            if header.first == "*" { header = header.dropFirst().drop(while: isHorizontalSpace) }
            let name = String(header.unicodeScalars.prefix { isIdentifierContinuation($0, language: .javascript) })
            return (name.isEmpty || isIdentifier(name, language: .javascript))
                && header.dropFirst(name.count).drop(while: isHorizontalSpace).first == "("
        }
        if remaining.first == "(" {
            let absolute = limit - remaining.utf16.count
            let arguments = String(remaining) as NSString
            let ignored = tokens.prefix(while: { $0.range.location < limit }).compactMap { token -> TextSyntaxToken? in
                guard token.range.location >= absolute, token.kind == .comment || token.kind == .string else { return nil }
                let range = NSIntersectionRange(token.range, .init(location: absolute, length: limit - absolute))
                return .init(range: .init(location: range.location - absolute, length: range.length), kind: token.kind)
            }
            var end: Int?
            _ = EditorDelimiterWalk.pairs(in: arguments, tokens: ignored, cancelled: { false }) { pair in
                guard pair.opening == 0 else { return true }
                end = pair.closing + 1
                return false
            }
            guard let end else { return false }
            let suffix = arguments.substring(from: end)
            remaining = suffix.drop(while: isHorizontalSpace)
            if typed, remaining.first == ":", let arrow = remaining.range(of: "=>") {
                let annotation = remaining[remaining.index(after: remaining.startIndex)..<arrow.lowerBound]
                guard isSimpleScriptType(annotation) else { return false }
                remaining = remaining[arrow.lowerBound...]
            }
        } else {
            let parameter = remaining.unicodeScalars.prefix { isIdentifierContinuation($0, language: .javascript) }
            let name = String(parameter)
            guard isIdentifier(name, language: .javascript) else { return false }
            remaining = remaining.dropFirst(name.count).drop(while: isHorizontalSpace)
        }
        return remaining.hasPrefix("=>")
    }

    private static func isSimpleScriptType(_ value: Substring) -> Bool {
        let type = value.trimmingCharacters(in: .whitespaces)
        guard let first = type.first, first.isLetter || first == "_" || first == "$" else { return false }
        var closes: [Character] = []
        for unit in type {
            switch unit {
            case "<": closes.append(">")
            case "[": closes.append("]")
            case ">", "]": guard closes.popLast() == unit else { return false }
            default: guard unit.isLetter || unit.isNumber || "_$. ,\t|&".contains(unit) else { return false }
            }
        }
        return closes.isEmpty
    }

    private static func rustDeclarationPrefix(_ prefix: String) -> Bool {
        var remaining = prefix.drop(while: \.isWhitespace)
        let visibility = remaining.hasPrefix("pub") ? remaining.dropFirst(3).drop(while: \.isWhitespace) : remaining
        if remaining.hasPrefix("pub"), visibility.first == "(" {
            guard let close = visibility.firstIndex(of: ")") else { return false }
            let scope = visibility[visibility.index(after: visibility.startIndex)..<close]
                .split(whereSeparator: \.isWhitespace)
            guard scope.count == 1 && ["crate", "self", "super"].contains(scope[0])
                || scope.first == "in" && scope.count > 1 && scope.dropFirst().allSatisfy({ part in
                    part.unicodeScalars.allSatisfy { $0.properties.isXIDContinue || $0 == ":" || $0 == "#" }
                }) else { return false }
            remaining = visibility[visibility.index(after: close)...]
            guard remaining.first?.isWhitespace == true else { return false }
        }
        var afterExtern = false
        for word in remaining.split(whereSeparator: \.isWhitespace) {
            guard rustModifiers.contains(String(word))
                || afterExtern && word.count > 2 && word.first == "\"" && word.last == "\"" else { return false }
            afterExtern = word == "extern"
        }
        return true
    }

    static func markdown(_ text: String, lines: EditorLineIndex, syntax: TextSyntaxResult,
                         underlined: [(entry: Entry, underlineLine: Int)], cancelled: () -> Bool) -> Self {
        guard case .tokens(let tokens) = syntax else { return .init(availability: .limited, entries: []) }
        let source = text as NSString
        var entries: [Entry] = []
        for (index, token) in tokens.enumerated() {
            if index.isMultiple(of: 128), cancelled() { return .init(availability: .limited, entries: []) }
            if token.kind == .keyword, let entry = heading(token.range, source: source, lines: lines) {
                entries.append(entry)
                if entries.count > maximumEntries { break }
            }
        }
        let hashHeadingLines = Set(entries.map(\.line))
        var headerEnds: [Int: Int] = [:]
        for (entry, underlineLine) in underlined where !hashHeadingLines.contains(entry.line) {
            entries.append(entry)
            headerEnds[entry.line] = underlineLine
        }
        let limited = entries.count > maximumEntries
        let visible = Array(entries.sorted { $0.offset < $1.offset }.prefix(maximumEntries))
        let scopes = limited ? [] : EditorOutlineScopes.sectionScopes(visible, end: source.length, headerEnds: headerEnds)
        return .init(availability: limited ? .limited : .ready, entries: visible, scopes: scopes)
    }

    private static func heading(_ range: NSRange, source: NSString, lines: EditorLineIndex) -> Entry? {
        let start = range.location, end = NSMaxRange(range)
        var hashes = start
        while hashes < end, hashes - start < 6, source.character(at: hashes) == 35 { hashes += 1 }
        guard hashes > start, let line = lines.location(at: start)?.line else { return nil }
        let snippet = title(source, start: hashes, length: end - hashes).trimmingCharacters(in: .whitespaces)
        // A closing ATX sequence belongs to the heading syntax when separated
        // by whitespace. Keep embedded and escaped hashes in the actual name.
        let tail = snippet.reversed().prefix { $0 == "#" }.count
        let trimmed = snippet.dropLast(tail)
        let text = tail > 0 && (trimmed.isEmpty || trimmed.last?.isWhitespace == true)
            ? trimmed.trimmingCharacters(in: .whitespaces) : snippet
        return .init(title: text.isEmpty ? "Untitled heading" : text, line: line, offset: start,
                     depth: hashes - start - 1, kind: .heading)
    }

    static func title(_ source: NSString, start: Int, length: Int) -> String {
        var count = min(maximumTitleUnits, length)
        if count < length, (0xD800...0xDBFF).contains(source.character(at: start + count - 1)) { count -= 1 }
        let text = source.substring(with: .init(location: start, length: count))
        return length > count ? text + "…" : text
    }
}

extension EditorDocumentOutline.Scope {
    /// Python treats a string as documentation only in the first statement of a suite.
    func pythonDocstring(at caret: Int, in source: NSString, lines: EditorLineIndex) -> EditorIndentationReplacement? {
        guard entry.kind.isDeclaration, let definition = pythonDefinition, let first = definition.firstStatement,
              let headerLine = contentStartsAfterLine, let caretLine = lines.location(at: caret)?.line,
              caretLine >= entry.line, caretLine <= headerLine, definition.headerColon < first, first < min(end, source.length),
              let bodyLine = lines.location(at: first)?.line, bodyLine > headerLine,
              let start = lines.start(ofLine: bodyLine), start < first,
              let indent = EditorCodeSnippet.blankIndent(in: source, line: .init(location: start, length: first - start))
        else { return nil }
        // A quote, parenthesis, or explicit continuation could introduce a docstring.
        if [40, 92].contains(source.character(at: first)) { return nil }
        var quote = first
        let prefixes = "bBrRuUfFtT".utf16
        while quote < min(first + 2, source.length), prefixes.contains(source.character(at: quote)) { quote += 1 }
        if quote < source.length, [34, 39].contains(source.character(at: quote)) { return nil }
        let placeholder = "Summary."
        return .init(range: .init(location: start, length: 0), text: indent + "\"\"\"" + placeholder + "\"\"\"\n",
            selection: .init(location: first + 3, length: placeholder.utf16.count))
    }
}
