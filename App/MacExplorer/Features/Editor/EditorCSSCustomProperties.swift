import Foundation

/// Match custom-property declarations and var() references in one stylesheet.
/// The source lookup leaves cascade and preprocessor evaluation to their owners.
enum EditorCSSCustomProperties {
    static func find(in draft: String, language: TextSyntaxLanguage, at caret: Int,
                     toward direction: EditorDraftReferenceDirection,
                     cancelled: @Sendable () -> Bool) -> EditorDraftReferenceResult {
        guard language.isStylesheet, draft.utf8.count <= EditorDocumentPreview.maximumBytes,
              case .tokens(let tokens) = TextSyntax.color(draft, language: language, cancelled: cancelled) else {
            return .unavailable("Traverse couldn’t check the complete stylesheet for this property.")
        }
        let source = draft as NSString
        var definitions: [Data: [NSRange]] = [:], uses: [Data: [NSRange]] = [:]
        var origin: String?
        for (index, token) in tokens.enumerated() {
            if index.isMultiple(of: 128), cancelled() { return .unavailable("") }
            if token.kind == .property, let name = customName(token.range, in: source) {
                definitions[Data(name.utf8), default: []].append(token.range)
                if direction == .references, contains(caret, in: token.range) { origin = name }
            }
            if token.kind == .function, let range = reference(in: source, tokens: tokens, function: index),
               let name = customName(range, in: source) {
                uses[Data(name.utf8), default: []].append(range)
                if contains(caret, in: range) { origin = name }
            }
        }
        guard !cancelled() else { return .unavailable("") }
        guard let origin else {
            return .unavailable(direction == .target ? "Place the caret on a custom property inside var()."
                : "Place the caret on a CSS custom property declaration or a var() reference.")
        }
        let ranges = (direction == .target ? definitions : uses)[Data(origin.utf8), default: []]
        guard !ranges.isEmpty else {
            return .unavailable(direction == .target ? "No matching declaration was found in this stylesheet."
                : "No var() references were found for this property in the draft.")
        }
        return .locations(ranges, named: origin, in: draft)
    }

    private static func contains(_ caret: Int, in range: NSRange) -> Bool {
        range.location <= caret && caret <= NSMaxRange(range)
    }

    private static func reference(in source: NSString, tokens: [TextSyntaxToken], function: Int) -> NSRange? {
        let token = tokens[function].range
        let open = NSMaxRange(token)
        guard token.length <= 24, open < source.length, source.character(at: open) == 40,
              identifier(source.substring(with: token))?.lowercased() == "var",
              function + 1 < tokens.count, tokens[function + 1].kind == .punctuation,
              tokens[function + 1].range == .init(location: open, length: 1) else { return nil }
        var next = function + 2
        let start = skipTrivia(from: open + 1, in: source, tokens: tokens, next: &next)
        guard next < tokens.count, tokens[next].kind == .literal, tokens[next].range.location == start else { return nil }
        let name = tokens[next].range
        next += 1
        let end = skipTrivia(from: NSMaxRange(name), in: source, tokens: tokens, next: &next)
        guard end < source.length, [41, 44].contains(source.character(at: end)) else { return nil }
        return name
    }

    private static func skipTrivia(from offset: Int, in source: NSString, tokens: [TextSyntaxToken], next: inout Int) -> Int {
        var offset = offset
        while offset < source.length {
            let unit = source.character(at: offset)
            if EditorLexicalCursor.white(unit) || unit == 12 { offset += 1 }
            else if next < tokens.count, tokens[next].kind == .comment, tokens[next].range.location == offset {
                offset = NSMaxRange(tokens[next].range)
                next += 1
            } else { break }
        }
        return offset
    }

    private static func customName(_ range: NSRange, in source: NSString) -> String? {
        guard (3...256).contains(range.length), let name = identifier(source.substring(with: range)),
              name.utf8.starts(with: [45, 45]), name.utf8.count > 2 else { return nil }
        return name
    }

    private static func identifier(_ spelling: String) -> String? {
        let scalars = Array(spelling.unicodeScalars)
        var output: [Unicode.Scalar] = [], offset = 0
        while offset < scalars.count {
            let scalar = scalars[offset]
            offset += 1
            if scalar != "\\" { output.append(scalar); continue }
            guard offset < scalars.count else { return nil }
            let start = offset
            var code: UInt32 = 0
            while offset < scalars.count, offset - start < 6, let digit = hex(scalars[offset].value) {
                code = code * 16 + digit
                offset += 1
            }
            if offset == start {
                output.append(scalars[offset])
                offset += 1
            } else {
                guard let decoded = Unicode.Scalar(code) else { return nil }
                output.append(decoded)
                if offset < scalars.count, [9, 10, 12, 13, 32].contains(scalars[offset].value) { offset += 1 }
            }
        }
        guard output.allSatisfy({ $0.value >= 0x21 && !(0x7f...0x9f).contains($0.value) }) else { return nil }
        return String(String.UnicodeScalarView(output))
    }

    private static func hex(_ value: UInt32) -> UInt32? {
        switch value {
        case 48...57: value - 48
        case 65...70: value - 55
        case 97...102: value - 87
        default: nil
        }
    }
}
