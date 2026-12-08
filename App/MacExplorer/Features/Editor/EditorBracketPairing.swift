import Foundation

/// A keystroke proposal only. The native view owns admission, Undo and the
/// provenance of closes it inserted. Context is a bounded prefix, never a scan
/// of the full document on each key.
enum EditorBracketPairing {
    enum Plan: Equatable { case native, insert(String, UInt16), skip }

    static func close(forOpening unit: UInt16) -> UInt16? {
        switch unit { case 34, 39: unit; case 40: 41; case 91: 93; case 123: 125; default: nil }
    }

    static func isClosing(_ unit: UInt16) -> Bool { unit == 41 || unit == 93 || unit == 125 }

    private static func isJSON(_ language: TextSyntaxLanguage) -> Bool { [.json, .jsonc, .json5].contains(language) }

    static func isEnabled(in language: TextSyntaxLanguage, json: Bool, code: Bool) -> Bool {
        isJSON(language) ? json : code && EditorIndentation.supportsCodeStructure(language)
    }

    static func needsContext(_ unit: UInt16, next: UInt16?, ownsNextClose: Bool,
                             language: TextSyntaxLanguage, jsonQuotes: Bool = false, codeQuotes: Bool = false) -> Bool {
        if unit == 34 || unit == 39 {
            if isJSON(language) {
                guard jsonQuotes, unit == 34 || language == .json5 else { return false }
                guard let next else { return true }
                return (ownsNextClose && next == unit) || [9, 10, 13, 32, 44, 58, 93, 125].contains(next)
            }
            guard codeQuotes, EditorIndentation.supportsCodeStructure(language) else { return false }
            if (language == .rust || language == .swift) && unit == 39 { return false }
            guard let next else { return true }
            return (ownsNextClose && next == unit) || [9, 10, 13, 32, 41, 44, 58, 59, 93, 125].contains(next)
        }
        if isJSON(language), unit == 40 || unit == 41 { return false }
        if isClosing(unit) { return ownsNextClose && next == unit }
        guard close(forOpening: unit) != nil else { return false }
        guard let next else { return true }
        return [9, 10, 13, 32, 44, 93, 125].contains(next) || !isJSON(language) && [41, 59].contains(next)
    }

    static func plan(_ typed: String, prefix: String?, next: UInt16?,
                     ownsNextClose: Bool, language: TextSyntaxLanguage, enabled: Bool,
                     jsonQuotes: Bool = false, codeQuotes: Bool = false) -> Plan {
        guard typed.utf16.count == 1, let unit = typed.utf16.first, let prefix,
              needsContext(unit, next: next, ownsNextClose: ownsNextClose, language: language,
                           jsonQuotes: jsonQuotes, codeQuotes: codeQuotes) else {
            return .native
        }
        let offset = prefix.utf16.count
        if unit == 34 || unit == 39 {
            if isJSON(language) {
                switch EditorIndentation.jsonContext(at: offset, in: prefix as NSString, json5: language == .json5) {
                case .code where next != unit: return .insert(String(decoding: [unit, unit], as: UTF16.self), unit)
                case .string(let quote) where quote == unit && ownsNextClose && next == unit:
                    let escapes = prefix.utf16.reversed().prefix { $0 == 92 }.count
                    return escapes.isMultiple(of: 2) ? .skip : .native
                default: return .native
                }
            }
            if ownsNextClose && next == unit {
                let escapes = prefix.utf16.reversed().prefix { $0 == 92 }.count
                return escapes.isMultiple(of: 2) ? .skip : .native
            }
            guard next != unit, offset < EditorIndentation.lexicalInputLimit else { return .native }
            if let previous = prefix.utf16.last {
                if previous == 92 || previous == unit { return .native }
                if unit == 39 && ((48...57).contains(previous) || (65...90).contains(previous)
                    || (97...122).contains(previous) || previous == 95) { return .native }
            }
            let probe = (prefix + "(") as NSString
            let lineStart = probe.lineRange(for: .init(location: offset, length: 0)).location
            guard EditorIndentation.codeRanges(at: offset, lineStart: lineStart, in: probe,
                language: language, checkingRustCharacter: true) != nil else { return .native }
            return .insert(String(decoding: [unit, unit], as: UTF16.self), unit)
        }
        guard isEnabled(in: language, json: enabled, code: enabled),
              let close = close(forOpening: unit) ?? (isClosing(unit) ? unit : nil) else { return .native }
        if isJSON(language) {
            guard EditorIndentation.jsonCode(at: offset, in: prefix as NSString, json5: language == .json5) else { return .native }
        } else {
            guard offset < EditorIndentation.lexicalInputLimit else { return .native }
            let probe = (prefix + typed) as NSString
            let lineStart = probe.lineRange(for: .init(location: offset, length: 0)).location
            guard EditorIndentation.codeRanges(at: offset, lineStart: lineStart, in: probe,
                language: language, checkingRustCharacter: true) != nil else { return .native }
        }
        if isClosing(unit) { return .skip }
        return .insert(String(decoding: [unit, close], as: UTF16.self), close)
    }
}
