import Foundation

/// Source-linked translation rows from one captured Xcode catalog draft.
@_spi(ApplicationOwnership)
public enum LocalStringCatalogReview {
    public static let maximumBytes = LocalJSONStructure.maximumBytes
    public static let maximumRows = 512

    public struct Row: Equatable, Sendable, CustomStringConvertible {
        public enum Variant: Equatable, Sendable {
            case plural(String), device(String), substitution(String)
        }

        public enum Content: Equatable, Sendable {
            case unit(state: String?, value: String?)
            case variants, noStoredLocalizations, excluded, unrecognized
        }
        public enum FormatIssue: Equatable, Sendable {
            case arguments(missing: [Int], added: [Int], changed: [Int])
            case unavailable
        }
        public let key: String
        public let locale: String?
        public let variants: [Variant]
        public let content: Content
        public let formatIssue: FormatIssue?
        public let sourceOffset: Int
        public var description: String { "<string catalog row>" }
    }

    public enum Result: Sendable {
        case rows(sourceLocale: String, [Row], limited: Bool)
        case invalid(LocalJSONCheck.Issue), unsupported, limit
    }

    public static func read(_ text: String, cancelled: @escaping @Sendable () -> Bool = { Task.isCancelled }) throws -> Result {
        guard !cancelled() else { throw CancellationError() }
        guard text.utf8.count <= maximumBytes else { return .limit }
        let bytes = Array(text.utf8)
        var reader = JSONCheckReader(bytes, allowsComments: false, cancelled: cancelled)
        let root: JSONCheckValue
        do { root = try reader.read() }
        catch let issue as JSONCheckSyntax { return .invalid(LocalJSONCheck.location(issue, in: bytes)) }
        catch is JSONCheckLimit { return .limit }
        // Xcode 26 can add comment and symbol metadata in a 1.1 catalog.
        guard let fields = root.dictionary, let version = fields[Data("version".utf8)]?.string,
              version == Data("1.0".utf8) || version == Data("1.1".utf8),
              let sourceLocale = fields[Data("sourceLanguage".utf8)]?.string, !sourceLocale.isEmpty,
              let catalog = fields[Data("strings".utf8)]?.dictionary else { return .unsupported }

        let localizations = Data("localizations".utf8), shouldTranslate = Data("shouldTranslate".utf8)
        let unitKey = Data("stringUnit".utf8), stateKey = Data("state".utf8), valueKey = Data("value".utf8)
        let variations = Data("variations".utf8), substitutions = Data("substitutions".utf8)
        let locale = excerpt(sourceLocale)
        var rows: [Row] = []
        var lastByte = 0, utf16Offset = 0
        var limited = false

        func append(key: String, locale: String? = nil, variants: [Row.Variant] = [],
                    content: Row.Content, formatIssue: Row.FormatIssue? = nil, at value: JSONCheckValue) -> Bool {
            guard rows.count < maximumRows else { limited = true; return false }
            let byteOffset = value.leadingOffset
            utf16Offset += String(decoding: bytes[lastByte..<byteOffset], as: UTF8.self).utf16.count
            lastByte = byteOffset
            rows.append(.init(key: key, locale: locale, variants: variants, content: content,
                formatIssue: formatIssue, sourceOffset: utf16Offset))
            return true
        }

        func readLocalization(_ localization: JSONCheckValue, key: String, language: String,
                              path: [Row.Variant] = [], comparing base: FormatBaseline? = nil) throws -> Bool {
            if cancelled() { throw CancellationError() }
            let properties = localization.dictionary ?? [:]
            let unit = properties[unitKey]?.dictionary
            if let unit {
                let value = unit[valueKey]?.string
                let issue = properties[variations] == nil && properties[substitutions] == nil
                    ? base?.check(value) : nil
                let content = Row.Content.unit(state: unit[stateKey]?.string.map(excerpt), value: value.map(excerpt))
                guard append(key: key, locale: language, variants: path, content: content, formatIssue: issue, at: localization)
                else { return false }
            }

            // Use the JSON reader's bounded nesting and source order. Each
            // branch represents actual authored text, without resolving a
            // locale fallback or applying a format string.
            var branches: [(value: JSONCheckValue, component: Row.Variant?)] = []
            if let dimensions = properties[variations]?.dictionary {
                for (axis, options) in dimensions {
                    let label = String(decoding: axis, as: UTF8.self)
                    guard label == "plural" || label == "device", let choices = options.dictionary, !choices.isEmpty else {
                        branches.append((options, nil))
                        continue
                    }
                    for (choice, value) in choices {
                        let component: Row.Variant = label == "plural" ? .plural(excerpt(choice)) : .device(excerpt(choice))
                        branches.append((value, component))
                    }
                }
            } else if let unrecognized = properties[variations] { branches.append((unrecognized, nil)) }
            if let entries = properties[substitutions]?.dictionary {
                for (name, value) in entries { branches.append((value, .substitution(excerpt(name)))) }
            } else if let unrecognized = properties[substitutions] { branches.append((unrecognized, nil)) }

            if branches.isEmpty, unit == nil {
                return append(key: key, locale: language, variants: path, content: .unrecognized, at: localization)
            }
            for branch in branches.sorted(by: { $0.value.leadingOffset < $1.value.leadingOffset }) {
                if cancelled() { throw CancellationError() }
                if let component = branch.component {
                    guard try readLocalization(branch.value, key: key, language: language, path: path + [component]) else { return false }
                } else if !append(key: key, locale: language, variants: path, content: .variants, at: branch.value) {
                    return false
                }
            }
            return true
        }

        catalogEntries: for (keyBytes, entry) in catalog.sorted(by: { $0.value.leadingOffset < $1.value.leadingOffset }) {
            if cancelled() { throw CancellationError() }
            let key = excerpt(keyBytes)
            guard let entryFields = entry.dictionary else {
                if !append(key: key, content: .unrecognized, at: entry) { break }
                continue
            }
            if case .boolean(false)? = entryFields[shouldTranslate]?.kind {
                if !append(key: key, content: .excluded, at: entry) { break }
                continue
            }
            let languages = entryFields[localizations]?.dictionary
            guard let languages, !languages.isEmpty else {
                let content: Row.Content = entryFields[localizations] == nil || languages?.isEmpty == true
                    ? .noStoredLocalizations : .unrecognized
                if !append(key: key, content: content, at: entry) { break }
                continue
            }
            let base: FormatBaseline?
            if let properties = languages[sourceLocale]?.dictionary, properties[variations] == nil, properties[substitutions] == nil,
               let value = properties[unitKey]?.dictionary?[valueKey]?.string {
                base = .init(arguments: LocalFormatArguments.read(value))
            } else { base = nil }
            for (language, localization) in languages.sorted(by: { $0.value.leadingOffset < $1.value.leadingOffset }) {
                guard try readLocalization(localization, key: key, language: excerpt(language),
                    comparing: language == sourceLocale ? nil : base) else { break catalogEntries }
            }
        }
        if cancelled() { throw CancellationError() }
        return .rows(sourceLocale: locale, rows, limited: limited)
    }

    private struct FormatBaseline {
        let arguments: [Int: LocalFormatArguments.Kind]?

        func check(_ value: Data?) -> Row.FormatIssue? {
            guard let value else { return nil }
            let observed = LocalFormatArguments.read(value)
            guard let expected = arguments, let observed else {
                return arguments?.isEmpty == false || observed?.isEmpty == false ? .unavailable : nil
            }
            let missing = expected.keys.filter { observed[$0] == nil }.sorted()
            let added = observed.keys.filter { expected[$0] == nil }.sorted()
            let changed = expected.keys.filter { observed[$0] != nil && expected[$0] != observed[$0] }.sorted()
            guard !missing.isEmpty || !added.isEmpty || !changed.isEmpty else { return nil }
            return .arguments(missing: missing, added: added, changed: changed)
        }
    }

    private static func excerpt(_ data: Data) -> String {
        var end = min(180, data.count)
        if end < data.count {
            while data[end] & 0xC0 == 0x80 { end -= 1 }
        }
        let prefix = String(decoding: data.prefix(end), as: UTF8.self)
        let readable = prefix.components(separatedBy: .controlCharacters).joined(separator: " ")
        return readable + (end < data.count ? "…" : "")
    }
}
