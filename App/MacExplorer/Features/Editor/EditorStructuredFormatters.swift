import Foundation

/// Zero-dependency pretty-printers for XML, TOML, and YAML used by Traverse Editor.
enum EditorStructuredFormatters {
    /// Formats well-formed XML using Foundation's `XMLDocument` pretty-print engine.
    static func formatXML(_ input: String) throws -> String {
        let doc = try XMLDocument(xmlString: input, options: [.nodePreserveAll])
        let data = doc.xmlData(options: [.nodePrettyPrint])
        guard var formatted = String(data: data, encoding: .utf8) else {
            return input
        }
        if !formatted.hasSuffix("\n") { formatted.append("\n") }
        return formatted
    }

    /// Normalizes TOML section spacing, trims trailing whitespace, and aligns `key = value` spacing.
    static func formatTOML(_ input: String) -> String {
        let rawLines = input.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var out: [String] = []
        var prevWasBlank = true
        for raw in rawLines {
            let trimmedRight = raw.replacingOccurrences(of: #"[ \t]+$"#, with: "", options: .regularExpression)
            let trimmed = trimmedRight.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                if !prevWasBlank {
                    out.append("")
                    prevWasBlank = true
                }
                continue
            }
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                if !out.isEmpty && !prevWasBlank {
                    out.append("")
                }
                out.append(trimmed)
                prevWasBlank = false
                continue
            }
            if !trimmed.hasPrefix("#"), let eqIndex = trimmed.firstIndex(of: "=") {
                let lhs = trimmed[..<eqIndex].trimmingCharacters(in: .whitespaces)
                let rhs = trimmed[trimmed.index(after: eqIndex)...].trimmingCharacters(in: .whitespaces)
                if !lhs.isEmpty && !lhs.contains("\"") && !lhs.contains("'") {
                    out.append("\(lhs) = \(rhs)")
                    prevWasBlank = false
                    continue
                }
            }
            out.append(trimmedRight)
            prevWasBlank = false
        }
        while out.last == "" { out.removeLast() }
        return out.joined(separator: "\n") + "\n"
    }

    /// Normalizes YAML indentation (tabs -> 2 spaces), trims trailing whitespace, and collapses extra blank lines.
    static func formatYAML(_ input: String) -> String {
        let rawLines = input.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var out: [String] = []
        var prevBlank = false
        for raw in rawLines {
            let expanded = raw.replacingOccurrences(of: "\t", with: "  ")
            let trimmedRight = expanded.replacingOccurrences(of: #"[ ]+$"#, with: "", options: .regularExpression)
            if trimmedRight.isEmpty {
                if !prevBlank && !out.isEmpty {
                    out.append("")
                    prevBlank = true
                }
                continue
            }
            out.append(trimmedRight)
            prevBlank = false
        }
        while out.last == "" { out.removeLast() }
        return out.joined(separator: "\n") + "\n"
    }
}
