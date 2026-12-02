import Foundation

/// Editable fields from the bounded source parameters shown by Call Parameters.
struct EditorArgumentTemplate: Sendable {
    let language: TextSyntaxLanguage
    let text: String
    private let fields: [NSRange]
    private let exitAdvance: Int

    init?(fortran names: [String]) {
        // The statement reader has checked the explicit local declaration.
        self.init(language: .fortran, arguments: names.map { ($0 + "=", $0) })
    }

    init?(cmake names: [String]) {
        self.init(language: .cmake, arguments: names.map { ("", $0) }, separator: " ")
    }

    init?(powerShell names: [String]) {
        self.init(language: .powershell, arguments: names.map { ("-\($0) ", $0) }, separator: " ",
            leading: " ", exitAdvance: 0)
    }

    init?(swift parameters: [String]) {
        var arguments: [(prefix: String, name: String)] = []
        for parameter in parameters {
            guard let colon = parameter.firstIndex(of: ":") else { return nil }
            let names = parameter[..<colon].split(whereSeparator: \.isWhitespace)
            guard (1...2).contains(names.count), let label = names.first, let name = names.last,
                  names.allSatisfy({
                      $0.utf16.first.map(EditorLexicalCursor.asciiIdentifierStart) == true
                          && $0.utf16.allSatisfy(EditorLexicalCursor.asciiIdentifierContinuation)
                  }) else { return nil }
            let declaration = parameter[parameter.index(after: colon)...]
            let parts = declaration.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let type = parts.first, let firstWord = type.split(whereSeparator: \.isWhitespace).first else { return nil }
            if parts.count == 2 {
                guard parts[1].contains(where: { !$0.isWhitespace }) else { return nil }
                continue
            }
            let prefix = (label == "_" ? "" : label + ": ") + (firstWord == "inout" ? "&" : "")
            arguments.append((prefix, name == "_" ? "value" : String(name)))
        }
        self.init(language: .swift, arguments: arguments)
    }

    init?(python parameters: [String], defaulted: Set<Int>, omittingImplicitReceiver: Bool = false) {
        var arguments: [(String, String)] = []
        var names: Set<String> = []
        let positionalOnly = parameters.firstIndex(of: "/")
        var keywordOnly = false, bareStar = false, keywordNames = 0, hasPositionalDefault = false
        for (index, parameter) in parameters.enumerated() {
            let optional = defaulted.contains(index)
            if parameter == "/" {
                guard index > 0, index == positionalOnly, !keywordOnly, !optional else { return nil }
                continue
            }
            if parameter == "*" {
                guard !keywordOnly, !optional else { return nil }
                keywordOnly = true
                bareStar = true
                continue
            }
            let stars = parameter.prefix { $0 == "*" }.count
            let declaration = parameter.dropFirst(stars)
            let identifier = declaration.prefix { character in
                character.asciiValue.map { EditorLexicalCursor.asciiIdentifierContinuation(UInt16($0)) } == true
            }
            guard let first = identifier.utf16.first, EditorLexicalCursor.asciiIdentifierStart(first), stars <= 2 else { return nil }
            let name = String(identifier)
            let suffix = declaration[identifier.endIndex...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard names.insert(name).inserted, !optional || suffix.last != "=",
                  suffix.isEmpty || suffix.first == ":" && suffix.count > 1 || optional && suffix.first == "=" && suffix.count > 1
            else { return nil }
            if stars == 2 {
                guard index == parameters.count - 1, !optional else { return nil }
                continue
            }
            if stars == 1 {
                guard !keywordOnly, !optional else { return nil }
                keywordOnly = true
                continue
            }
            if keywordOnly { keywordNames += 1 }
            else if optional { hasPositionalDefault = true }
            else if hasPositionalDefault { return nil }
            if !optional && (!omittingImplicitReceiver || index > 0) {
                let positional = positionalOnly.map { index < $0 } == true
                arguments.append((positional ? "" : name + "=", name))
            }
        }
        guard !bareStar || keywordNames > 0 else { return nil }
        self.init(language: .python, arguments: arguments)
    }

    init?(go parameters: [String]) {
        var arguments: [(String, String)] = []
        var names: Set<String> = []
        var grouped: [String] = []
        for (index, parameter) in parameters.enumerated() {
            let parts = parameter.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard let identifier = parts.first, let first = identifier.utf16.first,
                  EditorLexicalCursor.asciiIdentifierStart(first),
                  identifier.utf16.allSatisfy(EditorLexicalCursor.asciiIdentifierContinuation),
                  identifier != "_", names.insert(String(identifier)).inserted else { return nil }
            guard parts.count == 2 else {
                grouped.append(String(identifier))
                continue
            }
            let type = parts[1]
            if type.hasPrefix("...") {
                guard grouped.isEmpty, index == parameters.count - 1, !type.dropFirst(3).trimmingCharacters(in: .whitespaces).isEmpty
                else { return nil }
            } else {
                guard !type.hasPrefix(".") else { return nil }
                grouped.append(String(identifier))
                arguments += grouped.map { ("", $0) }
                grouped.removeAll(keepingCapacity: true)
            }
        }
        guard grouped.isEmpty else { return nil }
        self.init(language: .go, arguments: arguments)
    }

    init?(zig parameters: [String]) {
        var arguments: [(String, String)] = []
        var names = Set<String>()
        let typePunctuation: Set<UInt16> = [32, 42, 46, 63, 91, 93]
        for parameter in parameters {
            let pieces = parameter.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard pieces.count == 2 else { return nil }
            let left = pieces[0].split(whereSeparator: \.isWhitespace)
            guard (1...2).contains(left.count), let name = left.last, name != "_",
                  name.utf16.first.map(EditorLexicalCursor.asciiIdentifierStart) == true,
                  name.utf16.allSatisfy(EditorLexicalCursor.asciiIdentifierContinuation),
                  left.count == 1 || ["comptime", "noalias"].contains(left[0]),
                  names.insert(String(name)).inserted else { return nil }
            let type = pieces[1].trimmingCharacters(in: .whitespacesAndNewlines)
            guard type.utf16.contains(where: EditorLexicalCursor.asciiIdentifierStart),
                  type.utf16.allSatisfy({ EditorLexicalCursor.asciiIdentifierContinuation($0) || typePunctuation.contains($0) })
            else { return nil }
            arguments.append(("", String(name)))
        }
        self.init(language: .zig, arguments: arguments)
    }

    init?(php parameters: [String], defaulted: Set<Int>) {
        var arguments: [(String, String)] = []
        var names = Set<String>()
        var sawDefault = false
        for (index, parameter) in parameters.enumerated() {
            let parts = parameter.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let isOptional = defaulted.contains(index)
            guard let declaration = parts.first, let sigil = declaration.firstIndex(of: "$"),
                  isOptional == (parts.count == 2),
                  !isOptional || parts[1].contains(where: { !$0.isWhitespace }) else { return nil }
            let name = String(declaration[declaration.index(after: sigil)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard EditorDocumentOutline.isIdentifier(name, language: .php), names.insert(name).inserted else { return nil }
            var type = String(declaration[..<sigil]).trimmingCharacters(in: .whitespacesAndNewlines)
            let variadic = type.hasSuffix("...")
            if variadic { type = String(type.dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines) }
            if type.hasSuffix("&") { type = String(type.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
            guard Self.admitsPHPType(type) else { return nil }
            if variadic {
                guard index == parameters.count - 1, !isOptional else { return nil }
            } else if isOptional {
                sawDefault = true
            } else {
                guard !sawDefault else { return nil }
                // PHP's declaration marker makes the parameter by reference.
                // Calls still supply a normal variable expression.
                arguments.append(("", "$" + name))
            }
        }
        self.init(language: .php, arguments: arguments)
    }

    init?(r parameters: [String]) {
        guard let names = EditorRSyntax.requiredArgumentNames(parameters) else { return nil }
        self.init(language: .r, arguments: names.map { ($0 + " = ", $0) })
    }

    init?(ruby parameters: [String]) {
        guard let arguments = EditorRubySyntax.requiredArguments(parameters) else { return nil }
        self.init(language: .ruby, arguments: arguments)
    }

    init?(lua parameters: [String]) {
        guard let names = EditorLuaSyntax.positionalFormals(parameters) else { return nil }
        self.init(language: .lua, arguments: names.map { ("", $0) })
    }

    init?(julia parameters: [String], keywordStart: Int?, defaulted: Set<Int>) {
        guard let names = EditorJuliaSyntax.requiredArgumentNames(parameters, keywordStart: keywordStart, defaulted: defaulted)
        else { return nil }
        self.init(language: .julia, arguments: names.positional.map { ("", $0) } + names.named.map { ($0 + " = ", $0) },
            keywordStart: names.named.isEmpty ? nil : names.positional.count)
    }

    init?(cFamily parameters: [String], language: TextSyntaxLanguage, defaulted: Set<Int>) {
        var arguments: [(String, String)] = []
        var names: Set<String> = []
        var sawDefault = false
        let allowsDefaults = language == .cpp || language == .objectiveCPP
        for (index, parameter) in parameters.enumerated() {
            if parameter == "..." {
                guard index == parameters.count - 1 else { return nil }
                continue
            }
            let parts = parameter.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let declaration = parts.first, let name = EditorCFamilyOutline.argumentName(in: declaration),
                  names.insert(name).inserted else { return nil }
            if parts.count == 2 {
                guard allowsDefaults, defaulted.contains(index), parts[1].contains(where: { !$0.isWhitespace }) else { return nil }
                sawDefault = true
            } else {
                guard !sawDefault else { return nil }
                arguments.append(("", name))
            }
        }
        self.init(language: language, arguments: arguments)
    }

    static func admitsPHPType(_ type: String) -> Bool {
        if type.isEmpty { return true }
        let nullable = type.hasPrefix("?")
        let spelling = nullable ? String(type.dropFirst()) : type
        let separator: Character = spelling.contains("|") ? "|" : "&"
        let alternatives = spelling.split(separator: separator, omittingEmptySubsequences: false)
        guard !nullable || alternatives.count == 1 else { return false }
        return alternatives.allSatisfy { alternative in
            let name = alternative.trimmingCharacters(in: .whitespacesAndNewlines)
            let path = name.hasPrefix("\\") ? name.dropFirst() : name[...]
            return !path.isEmpty && path.split(separator: "\\", omittingEmptySubsequences: false)
                .allSatisfy { EditorDocumentOutline.isIdentifier(String($0), language: .php) }
        }
    }

    static func kotlinBinding(_ parameter: String) -> (name: String, variadic: Bool)? {
        guard let colon = parameter.firstIndex(of: ":") else { return nil }
        let binding = parameter[..<colon].split(whereSeparator: \.isWhitespace)
        let type = parameter[parameter.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
        let variadic = binding.count == 2 && binding.first == "vararg"
        guard binding.count == 1 || variadic, let name = binding.last, name != "_",
              EditorDocumentOutline.isIdentifier(String(name), language: .kotlin), !type.isEmpty, type.first != "="
        else { return nil }
        return (String(name), variadic)
    }

    init?(kotlin parameters: [String], defaulted: Set<Int>) {
        var arguments: [(String, String)] = []
        var names: Set<String> = []
        var hasVararg = false
        for (index, parameter) in parameters.enumerated() {
            guard let binding = Self.kotlinBinding(parameter), names.insert(binding.name).inserted,
                  parameter.last != "=" else { return nil }
            if binding.variadic {
                guard !hasVararg else { return nil }
                hasVararg = true
            } else if !defaulted.contains(index) {
                arguments.append((binding.name + " = ", binding.name))
            }
        }
        self.init(language: .kotlin, arguments: arguments)
    }

    init?(rust parameters: [String]) {
        var arguments: [(String, String)] = []
        var names: Set<String> = []
        for parameter in parameters {
            guard let colon = parameter.firstIndex(of: ":") else { return nil }
            let binding = parameter[..<colon].split(whereSeparator: \.isWhitespace)
            let type = parameter[parameter.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard let name = binding.last, binding.count == 1 || binding.count == 2 && binding.first == "mut",
                  EditorDocumentOutline.isIdentifier(String(name), language: .rust), name != "_", name != "self",
                  names.insert(String(name)).inserted, !type.isEmpty, type != "...", type.first != ":",
                  !type.contains("=") else { return nil }
            arguments.append(("", String(name)))
        }
        self.init(language: .rust, arguments: arguments)
    }

    init?(java parameters: [String]) {
        var arguments: [(String, String)] = []
        var names: Set<String> = []
        for (index, parameter) in parameters.enumerated() {
            guard let binding = EditorJavaOutline.argumentBinding(parameter), names.insert(binding.name).inserted else { return nil }
            if binding.variadic {
                guard index == parameters.count - 1 else { return nil }
            } else { arguments.append(("", binding.name)) }
        }
        self.init(language: .java, arguments: arguments)
    }

    init?(csharp parameters: [String]) {
        var arguments: [(String, String)] = []
        var names: Set<String> = []
        var sawOptional = false
        for (index, parameter) in parameters.enumerated() {
            guard let binding = EditorCSharpOutline.argumentBinding(parameter) else { return nil }
            let field = binding.name.hasPrefix("@") ? String(binding.name.dropFirst()) : binding.name
            guard names.insert(field).inserted else { return nil }
            if binding.variadic {
                guard index == parameters.count - 1 else { return nil }
            } else if binding.optional {
                sawOptional = true
            } else {
                guard !sawOptional else { return nil }
                arguments.append((binding.name + ": " + binding.prefix, field))
            }
        }
        self.init(language: .csharp, arguments: arguments)
    }

    init?(dart formals: [EditorDartSyntax.Formal]) {
        let arguments: [(String, String)] = formals.compactMap { parameter in
            switch parameter.kind {
            case .positional: ("", parameter.name)
            case .requiredNamed: (parameter.name + ": ", parameter.name)
            case .optionalPositional, .optionalNamed: nil
            }
        }
        self.init(language: .dart, arguments: arguments)
    }

    init?(script parameters: [String], language: TextSyntaxLanguage, defaulted: Set<Int>) {
        let typed = language == .typescript
        guard typed || language == .javascript else { return nil }
        var positions: [(name: String, optional: Bool)] = []
        var names: Set<String> = []
        for (index, parameter) in parameters.enumerated() {
            let rest = parameter.hasPrefix("...")
            let binding = rest ? String(parameter.dropFirst(3)) : parameter
            let prefix = binding.unicodeScalars.prefix { EditorDocumentOutline.isIdentifierContinuation($0, language: language) }
            let name = String(prefix)
            guard EditorDocumentOutline.isIdentifier(name, language: language), names.insert(name).inserted else { return nil }
            let suffix = String(binding.unicodeScalars[prefix.endIndex...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let optional = typed && suffix.hasPrefix("?")
            let declaration = optional ? String(suffix.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines) : suffix
            let hasDefault = defaulted.contains(index)
            switch declaration.first {
            case nil: guard !optional, !hasDefault else { return nil }
            case ":": guard typed, declaration.count > 1, !hasDefault || declaration.last != "=" else { return nil }
            case "=": guard hasDefault, declaration.count > 1 else { return nil }
            default: return nil
            }
            if name == "this" {
                guard typed, index == 0, declaration.hasPrefix(":"), !optional, !hasDefault, !rest else { return nil }
                continue
            }
            if rest {
                guard index == parameters.count - 1, !optional, !hasDefault else { return nil }
                continue
            }
            guard !optional || !hasDefault else { return nil }
            positions.append((name, optional || hasDefault))
        }
        // Defaults before a required argument still occupy a positional slot.
        guard let lastRequired = positions.lastIndex(where: { !$0.optional }) else { return nil }
        self.init(language: language, arguments: positions[...lastRequired].map { ("", $0.name) })
    }

    private init?(language: TextSyntaxLanguage, arguments: [(prefix: String, name: String)], keywordStart: Int? = nil,
                  separator: String = ", ", leading: String = "", exitAdvance: Int = 1) {
        guard !arguments.isEmpty else { return nil }
        var text = leading, fields: [NSRange] = []
        for (index, argument) in arguments.enumerated() {
            if index == keywordStart { text += "; " }
            else if index > 0 { text += separator }
            text += argument.prefix
            let field = "<#\(argument.name)#>"
            fields.append(.init(location: text.utf16.count, length: field.utf16.count))
            text += field
        }
        self.language = language
        self.text = text
        self.fields = fields
        self.exitAdvance = exitAdvance
    }

    func positions(startingAt offset: Int) -> EditorArgumentFields {
        let selected = fields.map { NSRange(location: offset + $0.location, length: $0.length) }
        return .init(ranges: selected, exit: offset + text.utf16.count + exitAdvance)
    }

    static func emptyInterior(at caret: Int, in source: NSString) -> NSRange? {
        guard (0...source.length).contains(caret) else { return nil }
        var start = caret, end = caret
        while start > 0, caret - start < 64, EditorLexicalCursor.horizontal(source.character(at: start - 1)) { start -= 1 }
        while end < source.length, end - start < 64, EditorLexicalCursor.horizontal(source.character(at: end)) { end += 1 }
        guard start > 0, end < source.length, source.character(at: start - 1) == 40,
              source.character(at: end) == 41 else { return nil }
        return .init(location: start, length: end - start)
    }
}

/// Tab stops follow native UTF-16 edits within the current field. An edit
/// elsewhere ends the session, so it cannot steer a later, unrelated Tab.
struct EditorArgumentFields {
    private var ranges: [NSRange]
    private var index = 0
    private var exit: Int

    init(ranges: [NSRange], exit: Int) {
        self.ranges = ranges
        self.exit = exit
    }

    var current: NSRange { ranges[index] }

    func contains(_ selection: NSRange) -> Bool {
        selection.location >= current.location && selection.location <= NSMaxRange(current)
            && selection.length >= 0 && selection.length <= NSMaxRange(current) - selection.location
    }

    mutating func followEdit(_ changed: NSRange, delta: Int, length: Int) -> Bool {
        let previous = NSRange(location: changed.location, length: changed.length - delta)
        guard contains(previous), (0...length).contains(exit + delta) else { return false }
        ranges[index].length += delta
        for remaining in (index + 1)..<ranges.count { ranges[remaining].location += delta }
        exit += delta
        return true
    }

    mutating func step(forward: Bool) -> (selection: NSRange, finished: Bool) {
        if forward && index == ranges.count - 1 { return (.init(location: exit, length: 0), true) }
        index = max(0, index + (forward ? 1 : -1))
        return (current, false)
    }
}
