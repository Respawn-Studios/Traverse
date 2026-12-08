import Foundation

/// Languages supported by the bounded source-import extractor.
public enum SourceImportLanguage: String, Sendable, CaseIterable {
    case swift
    case python
    case javascript
    case typescript
    case rust
    case go
    case cFamily
}

/// One extracted import/include/use statement with exact 1-based line number
/// and UTF-16 offset for direct editor navigation.
public struct SourceImportItem: Equatable, Hashable, Sendable {
    public let module: String
    public let line: Int
    public let utf16Offset: Int
    public let rawStatement: String

    public init(module: String, line: Int, utf16Offset: Int, rawStatement: String) {
        self.module = module
        self.line = line
        self.utf16Offset = utf16Offset
        self.rawStatement = rawStatement
    }
}

/// Pure, bounded, line-oriented import/dependency extractor for editor navigation.
/// Never touches the filesystem or executes external tools.
public enum SourceImportExtractor {
    public static let maximumItems = 256

    public static func extract(
        from text: String,
        language: SourceImportLanguage,
        maximumBytes: Int = 524_288
    ) -> [SourceImportItem] {
        guard !text.isEmpty, text.utf8.count <= maximumBytes else { return [] }
        let ns = text as NSString
        let totalLength = ns.length
        var items: [SourceImportItem] = []
        var offset = 0
        var lineNumber = 0
        var inBlockComment = false
        var inGoImportBlock = false

        while offset < totalLength && items.count < maximumItems {
            lineNumber += 1
            let lineRange = ns.lineRange(for: NSRange(location: offset, length: 0))
            let rawLine = ns.substring(with: lineRange)
            let lineStartOffset = lineRange.location
            offset = NSMaxRange(lineRange)

            let strippedLine = stripComments(
                rawLine,
                language: language,
                inBlockComment: &inBlockComment
            )
            let trimmed = strippedLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            let leadingTrim = leadingWhitespaceUTF16Count(in: rawLine)
            let statementOffset = min(totalLength, lineStartOffset + leadingTrim)

            switch language {
            case .swift:
                if let module = extractSwiftImport(trimmed) {
                    items.append(SourceImportItem(
                        module: module,
                        line: lineNumber,
                        utf16Offset: statementOffset,
                        rawStatement: trimmed
                    ))
                }
            case .python:
                for module in extractPythonImports(trimmed) {
                    guard items.count < maximumItems else { break }
                    items.append(SourceImportItem(
                        module: module,
                        line: lineNumber,
                        utf16Offset: statementOffset,
                        rawStatement: trimmed
                    ))
                }
            case .javascript, .typescript:
                if let module = extractJSImport(trimmed) {
                    items.append(SourceImportItem(
                        module: module,
                        line: lineNumber,
                        utf16Offset: statementOffset,
                        rawStatement: trimmed
                    ))
                }
            case .rust:
                if let module = extractRustImport(trimmed) {
                    items.append(SourceImportItem(
                        module: module,
                        line: lineNumber,
                        utf16Offset: statementOffset,
                        rawStatement: trimmed
                    ))
                }
            case .go:
                if inGoImportBlock {
                    if trimmed.hasPrefix(")") {
                        inGoImportBlock = false
                        continue
                    }
                    if let pkg = firstQuotedString(in: trimmed) {
                        items.append(SourceImportItem(
                            module: pkg,
                            line: lineNumber,
                            utf16Offset: statementOffset,
                            rawStatement: trimmed
                        ))
                    }
                    if trimmed.contains(")") { inGoImportBlock = false }
                } else if trimmed == "import (" || trimmed.hasPrefix("import (") {
                    if let pkg = firstQuotedString(in: trimmed) {
                        items.append(SourceImportItem(
                            module: pkg,
                            line: lineNumber,
                            utf16Offset: statementOffset,
                            rawStatement: trimmed
                        ))
                    }
                    if !trimmed.contains(")") { inGoImportBlock = true }
                } else if trimmed.hasPrefix("import "), let pkg = firstQuotedString(in: trimmed) {
                    items.append(SourceImportItem(
                        module: pkg,
                        line: lineNumber,
                        utf16Offset: statementOffset,
                        rawStatement: trimmed
                    ))
                }
            case .cFamily:
                if let header = extractCInclude(trimmed) {
                    items.append(SourceImportItem(
                        module: header,
                        line: lineNumber,
                        utf16Offset: statementOffset,
                        rawStatement: trimmed
                    ))
                }
            }
        }
        return items
    }

    private static func leadingWhitespaceUTF16Count(in line: String) -> Int {
        var count = 0
        for unit in line.utf16 {
            if unit == 32 || unit == 9 { count += 1 } else { break }
        }
        return count
    }

    private static func stripComments(
        _ line: String,
        language: SourceImportLanguage,
        inBlockComment: inout Bool
    ) -> String {
        if language == .python {
            var result = ""
            var inSingle = false
            var inDouble = false
            var escaped = false
            for ch in line {
                if escaped { result.append(ch); escaped = false; continue }
                if ch == "\\" && (inSingle || inDouble) { result.append(ch); escaped = true; continue }
                if ch == "'" && !inDouble { inSingle.toggle(); result.append(ch); continue }
                if ch == "\"" && !inSingle { inDouble.toggle(); result.append(ch); continue }
                if ch == "#" && !inSingle && !inDouble { break }
                result.append(ch)
            }
            return result
        }

        let chars = Array(line)
        var result = ""
        var i = 0
        var inSingle = false
        var inDouble = false
        while i < chars.count {
            if inBlockComment {
                if i + 1 < chars.count && chars[i] == "*" && chars[i + 1] == "/" {
                    inBlockComment = false
                    i += 2
                } else {
                    i += 1
                }
                continue
            }
            let ch = chars[i]
            if (inSingle || inDouble) && ch == "\\" && i + 1 < chars.count {
                result.append(ch)
                result.append(chars[i + 1])
                i += 2
                continue
            }
            if ch == "'" && !inDouble { inSingle.toggle(); result.append(ch); i += 1; continue }
            if ch == "\"" && !inSingle { inDouble.toggle(); result.append(ch); i += 1; continue }
            if !inSingle && !inDouble && i + 1 < chars.count {
                if chars[i] == "/" && chars[i + 1] == "/" { break }
                if chars[i] == "/" && chars[i + 1] == "*" {
                    inBlockComment = true
                    i += 2
                    continue
                }
            }
            result.append(ch)
            i += 1
        }
        return result
    }

    private static func extractSwiftImport(_ trimmed: String) -> String? {
        var remainder = trimmed[...]
        // Strip leading attributes like @testable, @_exported, @_spi(Name)
        while remainder.hasPrefix("@") {
            remainder = remainder.dropFirst()
            while let first = remainder.first, first.isLetter || first.isNumber || first == "_" {
                remainder = remainder.dropFirst()
            }
            if remainder.hasPrefix("(") {
                var depth = 0
                while let first = remainder.first {
                    remainder = remainder.dropFirst()
                    if first == "(" { depth += 1 }
                    else if first == ")" { depth -= 1; if depth == 0 { break } }
                }
            }
            remainder = remainder.drop(while: { $0 == " " || $0 == "\t" })
        }
        let accessModifiers = ["public ", "package ", "internal ", "fileprivate ", "private "]
        for modifier in accessModifiers where remainder.hasPrefix(modifier) {
            remainder = remainder.dropFirst(modifier.count).drop(while: { $0 == " " || $0 == "\t" })
            break
        }
        guard remainder.hasPrefix("import ") else { return nil }
        remainder = remainder.dropFirst("import ".count).drop(while: { $0 == " " || $0 == "\t" })
        let subKinds = ["typealias ", "struct ", "class ", "enum ", "protocol ", "let ", "var ", "func ", "actor "]
        for kind in subKinds where remainder.hasPrefix(kind) {
            remainder = remainder.dropFirst(kind.count).drop(while: { $0 == " " || $0 == "\t" })
            break
        }
        let token = remainder.prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." })
        return token.isEmpty ? nil : String(token)
    }

    private static func extractPythonImports(_ trimmed: String) -> [String] {
        if trimmed.hasPrefix("from ") {
            let afterFrom = trimmed.dropFirst("from ".count).drop(while: { $0 == " " || $0 == "\t" })
            let module = afterFrom.prefix(while: { $0 != " " && $0 != "\t" })
            guard !module.isEmpty, afterFrom.dropFirst(module.count).contains("import") else { return [] }
            return [String(module)]
        }
        if trimmed.hasPrefix("import ") {
            let afterImport = trimmed.dropFirst("import ".count)
            return afterImport.split(separator: ",").compactMap { segment in
                let clean = segment.trimmingCharacters(in: .whitespacesAndNewlines)
                let name = clean.prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." })
                return name.isEmpty ? nil : String(name)
            }
        }
        return []
    }

    private static func extractJSImport(_ trimmed: String) -> String? {
        if trimmed.hasPrefix("import ") || trimmed.hasPrefix("import\"") || trimmed.hasPrefix("import'") {
            if let fromRange = trimmed.range(of: " from ") {
                return firstQuotedString(in: String(trimmed[fromRange.upperBound...]))
            }
            return firstQuotedString(in: trimmed)
        }
        if trimmed.hasPrefix("export "), let fromRange = trimmed.range(of: " from ") {
            return firstQuotedString(in: String(trimmed[fromRange.upperBound...]))
        }
        if let reqRange = trimmed.range(of: "require(") {
            return firstQuotedString(in: String(trimmed[reqRange.upperBound...]))
        }
        return nil
    }

    private static func extractRustImport(_ trimmed: String) -> String? {
        var remainder = trimmed[...]
        if remainder.hasPrefix("pub(") {
            if let close = remainder.firstIndex(of: ")") {
                remainder = remainder[remainder.index(after: close)...].drop(while: { $0 == " " || $0 == "\t" })
            }
        } else if remainder.hasPrefix("pub ") {
            remainder = remainder.dropFirst(4).drop(while: { $0 == " " || $0 == "\t" })
        }
        if remainder.hasPrefix("use ") {
            let body = remainder.dropFirst(4).trimmingCharacters(in: .whitespacesAndNewlines)
            let clean = body.hasSuffix(";") ? String(body.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) : body
            return clean.isEmpty ? nil : clean
        }
        if remainder.hasPrefix("extern crate ") {
            let body = remainder.dropFirst("extern crate ".count).trimmingCharacters(in: .whitespacesAndNewlines)
            let token = body.prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" })
            return token.isEmpty ? nil : String(token)
        }
        return nil
    }

    private static func extractCInclude(_ trimmed: String) -> String? {
        guard trimmed.hasPrefix("#") else { return nil }
        let afterHash = trimmed.dropFirst().drop(while: { $0 == " " || $0 == "\t" })
        guard afterHash.hasPrefix("include") || afterHash.hasPrefix("import") else { return nil }
        let rest = afterHash.dropFirst(afterHash.hasPrefix("include") ? 7 : 6).drop(while: { $0 == " " || $0 == "\t" })
        if rest.hasPrefix("<"), let end = rest.dropFirst().firstIndex(of: ">") {
            let header = String(rest[rest.index(after: rest.startIndex)..<end])
            return header.isEmpty ? nil : header
        }
        return firstQuotedString(in: String(rest))
    }

    private static func firstQuotedString(in text: String) -> String? {
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            let quote = chars[i]
            if quote == "\"" || quote == "'" {
                var j = i + 1
                var value = ""
                while j < chars.count {
                    if chars[j] == "\\" && j + 1 < chars.count {
                        value.append(chars[j + 1])
                        j += 2
                        continue
                    }
                    if chars[j] == quote {
                        return value.isEmpty ? nil : value
                    }
                    value.append(chars[j])
                    j += 1
                }
                return nil
            }
            i += 1
        }
        return nil
    }
}
