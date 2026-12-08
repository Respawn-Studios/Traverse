import Foundation

/// Display/formatting data only, never a file observation or mutation token.
public struct BatchRenameName: Sendable {
    public let name: String
    public let isDirectory: Bool
    public let modifiedAt: Date?
    public let createdAt: Date?
    public let parentName: String?

    public init(name: String, isDirectory: Bool, modifiedAt: Date? = nil, createdAt: Date? = nil, parentName: String? = nil) {
        self.name = name
        self.isDirectory = isDirectory
        self.modifiedAt = modifiedAt
        self.createdAt = createdAt
        self.parentName = parentName
    }
}

public enum BatchRenameValidation: Error, Equatable, Sendable {
    case invalidRule, unsafeName, duplicateTarget, dependentNames, tooManyItems
    public var message: String {
        switch self {
        case .invalidRule: "Enter valid text, regex, template, or numbering options."
        case .unsafeName: "A resulting name is empty, too long, or contains a character that filenames cannot use."
        case .duplicateTarget: "Two resulting names would collide. Choose distinct names before renaming."
        case .dependentNames: "A result uses another selected item's current name. Swaps and rename chains are not supported yet."
        case .tooManyItems: "Choose up to 512 items in one folder."
        }
    }
}

/// Bounded naming transforms for single-rule and multi-step power-user batch renames.
public enum BatchRenameRule: Sendable, Equatable {
    public enum CaseStyle: String, CaseIterable, Sendable, Equatable {
        case lowercase = "lowercase"
        case uppercase = "UPPERCASE"
        case titleCase = "Title Case"
        case sentenceCase = "Sentence case"
        case snakeCase = "snake_case"
        case kebabCase = "kebab-case"
        case camelCase = "camelCase"
    }

    public enum ExtensionMode: Sendable, Equatable {
        case keep
        case lowercase
        case uppercase
        case replace(String)
    }

    case addText(prefix: String, suffix: String, preserveExtension: Bool)
    case replace(find: String, with: String, preserveExtension: Bool)
    case numbered(base: String, separator: String, start: Int, digits: Int, preserveExtension: Bool)
    case regexReplace(pattern: String, with: String, caseSensitive: Bool, preserveExtension: Bool)
    case changeCase(style: CaseStyle, preserveExtension: Bool)
    case template(pattern: String, start: Int, step: Int, digits: Int, preserveExtension: Bool)
    case extensionChange(ExtensionMode)
    case chain([BatchRenameRule])

    public func names(for input: [BatchRenameName], referenceDate: Date = Date()) throws -> [String] {
        guard !input.isEmpty, input.count <= 512 else { throw BatchRenameValidation.tooManyItems }
        let originals = input.map { Self.key($0.name) }
        let originalKeys = Set(originals)
        guard originalKeys.count == originals.count else { throw BatchRenameValidation.duplicateTarget }
        var targets = Set<String>(), results: [String] = []
        for (index, item) in input.enumerated() {
            try Self.check(item.name)
            let result = try transformed(item, index: index, referenceDate: referenceDate)
            try Self.check(result)
            let key = Self.key(result)
            guard targets.insert(key).inserted else { throw BatchRenameValidation.duplicateTarget }
            if key != originals[index], originalKeys.contains(key) { throw BatchRenameValidation.dependentNames }
            results.append(result)
        }
        return results
    }

    private func transformed(_ item: BatchRenameName, index: Int, referenceDate: Date) throws -> String {
        switch self {
        case .chain(let rules):
            guard !rules.isEmpty, rules.count <= 16 else { throw BatchRenameValidation.invalidRule }
            var current = item
            for rule in rules {
                let nextName = try rule.transformed(current, index: index, referenceDate: referenceDate)
                current = BatchRenameName(name: nextName, isDirectory: item.isDirectory,
                                          modifiedAt: item.modifiedAt, createdAt: item.createdAt, parentName: item.parentName)
            }
            return current.name

        case .addText(let prefix, let suffix, let preserve):
            guard prefix.utf8.count <= 255, suffix.utf8.count <= 255 else { throw BatchRenameValidation.invalidRule }
            let (stem, ext) = Self.components(item.name, split: preserve && !item.isDirectory)
            return prefix + stem + suffix + ext

        case .replace(let find, let replacement, let preserve):
            guard !find.isEmpty, find.utf8.count <= 255, replacement.utf8.count <= 255 else { throw BatchRenameValidation.invalidRule }
            let (stem, ext) = Self.components(item.name, split: preserve && !item.isDirectory)
            return stem.replacingOccurrences(of: find, with: replacement, options: .literal) + ext

        case .numbered(let base, let separator, let start, let digits, let preserve):
            guard !base.isEmpty, base.utf8.count <= 255, separator.utf8.count <= 16,
                  (0...999_999_999).contains(start), (1...9).contains(digits) else { throw BatchRenameValidation.invalidRule }
            let (number, overflow) = start.addingReportingOverflow(index)
            guard !overflow, number <= 999_999_999 else { throw BatchRenameValidation.invalidRule }
            let text = String(number)
            let (_, ext) = Self.components(item.name, split: preserve && !item.isDirectory)
            return base + separator + String(repeating: "0", count: max(0, digits - text.count)) + text + ext

        case .regexReplace(let pattern, let replacement, let caseSensitive, let preserve):
            guard !pattern.isEmpty, pattern.utf8.count <= 255, replacement.utf8.count <= 255 else {
                throw BatchRenameValidation.invalidRule
            }
            let options: NSRegularExpression.Options = caseSensitive ? [] : [.caseInsensitive]
            guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else {
                throw BatchRenameValidation.invalidRule
            }
            let (stem, ext) = Self.components(item.name, split: preserve && !item.isDirectory)
            let range = NSRange(stem.startIndex..., in: stem)
            let replaced = regex.stringByReplacingMatches(in: stem, options: [], range: range, withTemplate: replacement)
            return replaced + ext

        case .changeCase(let style, let preserve):
            let (stem, ext) = Self.components(item.name, split: preserve && !item.isDirectory)
            return Self.applyCase(style, to: stem) + ext

        case .template(let pattern, let start, let step, let digits, let preserve):
            guard !pattern.isEmpty, pattern.utf8.count <= 255,
                  (0...999_999_999).contains(start), (1...10_000).contains(step), (1...9).contains(digits) else {
                throw BatchRenameValidation.invalidRule
            }
            let (offset, mulOverflow) = index.multipliedReportingOverflow(by: step)
            let (number, addOverflow) = start.addingReportingOverflow(offset)
            guard !mulOverflow, !addOverflow, number <= 999_999_999 else { throw BatchRenameValidation.invalidRule }
            let (stem, ext) = Self.components(item.name, split: preserve && !item.isDirectory)
            let rendered = Self.renderTemplate(pattern, stem: stem, item: item, number: number, defaultDigits: digits, now: referenceDate)
            return rendered + ext

        case .extensionChange(let mode):
            guard !item.isDirectory else { return item.name }
            let (stem, ext) = Self.components(item.name, split: true)
            switch mode {
            case .keep:
                return item.name
            case .lowercase:
                return stem + ext.lowercased()
            case .uppercase:
                return stem + ext.uppercased()
            case .replace(let newExt):
                let trimmed = newExt.trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "."))
                guard !trimmed.isEmpty, trimmed.utf8.count <= 64,
                      !trimmed.contains("/"), !trimmed.contains("\\") else {
                    throw BatchRenameValidation.invalidRule
                }
                return stem + "." + trimmed
            }
        }
    }

    private static func applyCase(_ style: CaseStyle, to text: String) -> String {
        switch style {
        case .lowercase:
            return text.lowercased()
        case .uppercase:
            return text.uppercased()
        case .titleCase:
            return text.localizedCapitalized
        case .sentenceCase:
            guard let first = text.first else { return text }
            return String(first).uppercased() + text.dropFirst().lowercased()
        case .snakeCase:
            return splitWords(text).map { $0.lowercased() }.joined(separator: "_")
        case .kebabCase:
            return splitWords(text).map { $0.lowercased() }.joined(separator: "-")
        case .camelCase:
            let words = splitWords(text)
            guard let first = words.first else { return text }
            return first.lowercased() + words.dropFirst().map { $0.prefix(1).uppercased() + $0.dropFirst().lowercased() }.joined()
        }
    }

    private static func splitWords(_ text: String) -> [String] {
        var words: [String] = []
        var current = ""
        let chars = Array(text)
        for (i, ch) in chars.enumerated() {
            if ch.isWhitespace || ch == "_" || ch == "-" || ch == "." {
                if !current.isEmpty { words.append(current); current = "" }
            } else if ch.isUppercase, !current.isEmpty,
                      let prev = chars[safe: i - 1], prev.isLowercase || prev.isNumber {
                words.append(current)
                current = String(ch)
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { words.append(current) }
        return words.isEmpty ? [text] : words
    }

    private static func renderTemplate(_ pattern: String, stem: String, item: BatchRenameName, number: Int, defaultDigits: Int, now: Date) -> String {
        let modified = item.modifiedAt ?? item.createdAt ?? now
        let created = item.createdAt ?? item.modifiedAt ?? now
        let parent = item.parentName ?? ""

        func formatDate(_ date: Date, format: String) -> String {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = format
            return formatter.string(from: date)
        }

        func padded(_ n: Int, width: Int) -> String {
            let text = String(n)
            return String(repeating: "0", count: max(0, width - text.count)) + text
        }

        var output = ""
        var i = pattern.startIndex
        while i < pattern.endIndex {
            if pattern[i] == "{", let close = pattern[i...].firstIndex(of: "}") {
                let token = String(pattern[pattern.index(after: i)..<close])
                let parts = token.split(separator: ":", maxSplits: 1).map(String.init)
                let key = parts[0].lowercased()
                let arg = parts.count > 1 ? parts[1] : nil
                switch key {
                case "name":
                    output += stem
                case "parent":
                    output += parent
                case "counter":
                    let width = arg.map { max(1, min(9, $0.count)) } ?? defaultDigits
                    output += padded(number, width: width)
                case "date":
                    output += formatDate(now, format: arg ?? "yyyy-MM-dd")
                case "modified":
                    output += formatDate(modified, format: arg ?? "yyyy-MM-dd")
                case "created":
                    output += formatDate(created, format: arg ?? "yyyy-MM-dd")
                default:
                    output += "{\(token)}"
                }
                i = pattern.index(after: close)
            } else {
                output.append(pattern[i])
                i = pattern.index(after: i)
            }
        }
        return output
    }

    private static func components(_ name: String, split: Bool) -> (String, String) {
        guard split, let dot = name.lastIndex(of: "."), dot != name.startIndex,
              name.index(after: dot) != name.endIndex else { return (name, "") }
        return (String(name[..<dot]), String(name[dot...]))
    }
    private static func check(_ name: String) throws {
        do { try validateName(name) } catch { throw BatchRenameValidation.unsafeName }
    }
    internal static func key(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
