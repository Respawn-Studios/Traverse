import Darwin
import ExplorerCore
import FileOperations
import Foundation

/// Checked settings from a deliberately selected local project folder.
@_spi(ApplicationOwnership)
public struct LocalEditorConfigIndentation: Equatable, Sendable {
    public enum Style: Equatable, Sendable { case spaces, tabs }
    public enum Failure: Error { case outsideFolder, unavailable, tooComplex, invalidConfiguration, noRules }

    public let style: Style?
    public let indentSize: Int?
    public let tabWidth: Int?

    public struct Whitespace: Equatable, Sendable {
        public let trimsTrailingWhitespace: Bool?
        public let insertsFinalNewline: Bool?
    }

    private enum Key: String {
        case style = "indent_style", size = "indent_size", width = "tab_width"
        case trim = "trim_trailing_whitespace", finalNewline = "insert_final_newline"
    }
    private struct ConfigObservation: Equatable {
        let entry: EntrySnapshot
        let size: Int64
        let flags: UInt32
    }
    private static let maximumBytes = 64 << 10

    /// Read only the ancestor chain inside the chosen folder. Use a synchronous
    /// worker because the no-materialization policy is local to its thread.
    public static func read(in project: URL, for document: URL) throws -> Self {
        try projected(readValues(in: project, for: document, accepting: [.style, .size, .width]))
    }

    public static func readWhitespace(in project: URL, for document: URL) throws -> Whitespace {
        let fields = try readValues(in: project, for: document, accepting: [.trim, .finalNewline])
        func flag(_ field: Key) -> Bool? {
            switch fields[field] {
            case "true": true
            case "false": false
            default: nil
            }
        }
        let result = Whitespace(trimsTrailingWhitespace: flag(.trim), insertsFinalNewline: flag(.finalNewline))
        guard result.trimsTrailingWhitespace != nil || result.insertsFinalNewline != nil else { throw Failure.noRules }
        return result
    }

    private static func readValues(in project: URL, for document: URL, accepting keys: Set<Key>) throws -> [Key: String] {
        let rootURL = project.standardizedFileURL, file = document.standardizedFileURL
        let rootPath = rootURL.pathComponents.map { Data($0.utf8) }
        let path = file.pathComponents
        guard project.isFileURL, file.isFileURL, path.count > rootPath.count,
              path.map({ Data($0.utf8) }).starts(with: rootPath) else { throw Failure.outsideFolder }
        guard path.count - rootPath.count <= 17, file.path.utf8.count <= 4_096 else { throw Failure.tooComplex }
        guard !KnownCloudLocation.contains(rootURL), !KnownCloudLocation.contains(file) else { throw Failure.unavailable }
        return try DatalessFilePolicy.withoutMaterialization {
            let granted = project.startAccessingSecurityScopedResource()
            defer { if granted { project.stopAccessingSecurityScopedResource() } }
            return try readAnchored(rootURL, documentPath: path, firstComponent: rootPath.count, accepting: keys)
        }
    }

    private static func readAnchored(_ rootURL: URL, documentPath: [String], firstComponent: Int, accepting keys: Set<Key>) throws -> [Key: String] {
        let root = try DirectoryAnchor(rootURL, resolve: false)
        guard root.isOnLocalVolume else { throw Failure.unavailable }
        var rootFacts = stat()
        guard fstat(root.fd, &rootFacts) == 0, rootFacts.st_flags & UInt32(SF_DATALESS | SF_FIRMLINK) == 0
        else { throw Failure.unavailable }
        var folders = [root]
        for component in documentPath.dropFirst(firstComponent).dropLast() {
            try Task.checkCancellation()
            guard let parent = folders.last else { throw Failure.unavailable }
            folders.append(try parent.openDescendant(parent.url.appendingPathComponent(component, isDirectory: true),
                requiringResident: true))
        }
        var collected: [Key: String] = [:]
        var observed: [(DirectoryAnchor, ConfigObservation?)] = []
        var remaining = maximumBytes, matchingWork = 2_000_000
        for (index, folder) in folders.enumerated().reversed() {
            try Task.checkCancellation()
            let resource = try folder.url.resourceValues(forKeys: [.isUbiquitousItemKey])
            try folder.validate()
            guard resource.isUbiquitousItem != true else { throw Failure.unavailable }
            let fact = try configuration(in: folder)
            observed.append((folder, fact))
            guard let fact else { continue }
            let config = folder.url.appendingPathComponent(".editorconfig")
            let flags = try config.resourceValues(forKeys: [.isAliasFileKey, .isUbiquitousItemKey])
            guard flags.isAliasFile != true, flags.isUbiquitousItem != true,
                  try configuration(in: folder) == fact else { throw Failure.unavailable }
            guard fact.size >= 0, fact.size <= remaining else { throw Failure.tooComplex }
            let bytes = try LocalTextComparisonRead.fileBytes(at: config, within: folder, maximumBytes: remaining,
                expecting: fact.entry, checkCancellation: { try Task.checkCancellation() })
            remaining -= bytes.count
            let document = try TextDocumentValue.original(bytes)
            guard document.format.encoding == .utf8 else { throw Failure.invalidConfiguration }
            let relative = Array(documentPath.dropFirst(firstComponent + index))
            let parsed = try rules(in: document.text, for: relative, accepting: keys, work: &matchingWork)
            collected.merge(parsed.values) { nearer, _ in nearer }
            if parsed.stopsAtFolder { break }
        }
        for (folder, fact) in observed {
            try folder.validate()
            guard try configuration(in: folder) == fact else { throw Failure.unavailable }
        }
        try root.validate()
        try Task.checkCancellation()
        return collected
    }

    private static func configuration(in folder: DirectoryAnchor) throws -> ConfigObservation? {
        var value = stat()
        if fstatat(folder.fd, ".editorconfig", &value, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return nil }
            throw Failure.unavailable
        }
        guard value.st_mode & S_IFMT == S_IFREG, value.st_dev == folder.device,
              value.st_flags & UInt32(SF_DATALESS | SF_FIRMLINK) == 0 else { throw Failure.unavailable }
        return .init(entry: .init(value), size: value.st_size, flags: value.st_flags)
    }

    private static func rules(in text: String, for path: [String], accepting keys: Set<Key>, work: inout Int)
        throws -> (values: [Key: String], stopsAtFolder: Bool) {
        var currentPattern: String?, applies: Bool?
        var values: [Key: String] = [:]
        var stops = false
        for line in text.split(whereSeparator: \.isNewline) {
            try Task.checkCancellation()
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let first = trimmed.first, first != "#", first != ";" else { continue }
            if first == "[", trimmed.last == "]" {
                currentPattern = String(trimmed.dropFirst().dropLast())
                applies = nil
                continue
            }
            guard let equals = trimmed.firstIndex(of: "=") else { throw Failure.invalidConfiguration }
            let key = trimmed[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            let value = trimmed[trimmed.index(after: equals)...].trimmingCharacters(in: .whitespaces).lowercased()
            guard !key.isEmpty else { throw Failure.invalidConfiguration }
            if let currentPattern, let setting = Key(rawValue: key), keys.contains(setting) {
                if applies == nil { applies = try EditorConfigPattern(currentPattern).matches(path, work: &work) }
                if applies == true { values[setting] = value }
            } else if currentPattern == nil, key == "root" { stops = value == "true" }
        }
        return (values, stops)
    }

    private static func projected(_ values: [Key: String]) throws -> Self {
        func width(_ key: Key) -> Int? {
            guard let raw = values[key], !raw.isEmpty, raw.utf8.allSatisfy({ (48...57).contains($0) }),
                  let columns = Int(raw), columns > 0 else { return nil }
            return columns
        }
        let style: Style? = switch values[.style] {
        case "tab": .tabs
        case "space": .spaces
        default: nil
        }
        let tabWidth = width(.width)
        let indentSize = values[.size] == "tab" ? tabWidth : width(.size)
        guard style != nil || indentSize != nil || tabWidth != nil else { throw Failure.noRules }
        return .init(style: style, indentSize: indentSize, tabWidth: tabWidth)
    }
}

/// Sequence matching over sets of path offsets. Stars and alternatives do not
/// backtrack over the chosen filename.
private struct EditorConfigPattern {
    private enum Part {
        case literal(UInt32), any, star(crossesDirectories: Bool), directories
        case characterSet(Set<UInt32>, excluding: Bool)
        case alternatives([[Part]]), number(ClosedRange<Int>)
    }

    private let parts: [Part]
    private let matchesPath: Bool

    init(_ pattern: String) throws {
        let scalars = pattern.unicodeScalars.map(\.value)
        guard scalars.count <= 1_024 else { throw LocalEditorConfigIndentation.Failure.tooComplex }
        var parser = Parser(scalars: scalars)
        if scalars.first == 47 {
            parser.position = 1
            parser.matchesPath = true
        }
        parts = try parser.readSequence(depth: 0)
        matchesPath = parser.matchesPath
    }

    func matches(_ path: [String], work: inout Int) throws -> Bool {
        let spelling = matchesPath ? path.joined(separator: "/") : (path.last ?? "")
        let input = spelling.unicodeScalars.map(\.value)
        var current = Array(repeating: false, count: input.count + 1)
        current[0] = true
        return try Self.advance(parts, from: current, in: input, work: &work)[input.count]
    }

    private static func advance(_ parts: [Part], from start: [Bool], in input: [UInt32], work: inout Int) throws -> [Bool] {
        var current = start
        for part in parts {
            try Task.checkCancellation()
            work -= current.count
            guard work >= 0 else { throw LocalEditorConfigIndentation.Failure.tooComplex }
            if !current.contains(true) { break }
            var next = Array(repeating: false, count: current.count)
            switch part {
            case .literal(let expected):
                for i in input.indices where current[i] && input[i] == expected { next[i + 1] = true }
            case .any:
                for i in input.indices where current[i] && input[i] != 47 { next[i + 1] = true }
            case .characterSet(let set, let excluding):
                for i in input.indices where current[i] && input[i] != 47 && set.contains(input[i]) != excluding {
                    next[i + 1] = true
                }
            case .star(let crossesDirectories):
                next[0] = current[0]
                for i in input.indices {
                    next[i + 1] = current[i + 1] || next[i] && (crossesDirectories || input[i] != 47)
                }
            case .directories:
                next = current
                var began = false
                for i in input.indices {
                    began = began || current[i]
                    if began, input[i] == 47 { next[i + 1] = true }
                }
            case .alternatives(let alternatives):
                for branch in alternatives {
                    let reached = try advance(branch, from: current, in: input, work: &work)
                    for i in next.indices where reached[i] { next[i] = true }
                }
            case .number(let range):
                for i in input.indices where current[i] {
                    let negative = input[i] == 45
                    let first = negative ? i + 1 : i
                    var value = 0
                    let limit = min(input.count, first + 18)
                    for digit in first..<limit {
                        guard (48...57).contains(input[digit]), digit == first || input[first] != 48 else { break }
                        work -= 1
                        guard work >= 0 else { throw LocalEditorConfigIndentation.Failure.tooComplex }
                        value = value * 10 + Int(input[digit] - 48)
                        if range.contains(negative ? -value : value) { next[digit + 1] = true }
                    }
                }
            }
            current = next
        }
        return current
    }

    private struct Parser {
        let scalars: [UInt32]
        var position = 0
        var matchesPath = false
        var next: UInt32? { position < scalars.count ? scalars[position] : nil }

        mutating func readSequence(depth: Int) throws -> [Part] {
            guard depth <= 8 else { throw LocalEditorConfigIndentation.Failure.tooComplex }
            var result: [Part] = []
            while let scalar = next {
                if depth > 0, scalar == 44 || scalar == 125 { break }
                position += 1
                switch scalar {
                case 47:
                    matchesPath = true
                    result.append(.literal(scalar))
                case 63: result.append(.any)
                case 42:
                    if next == 42 {
                        position += 1
                        if next == 47 {
                            position += 1
                            matchesPath = true
                            result.append(.directories)
                        } else { result.append(.star(crossesDirectories: true)) }
                    } else { result.append(.star(crossesDirectories: false)) }
                case 91:
                    let excluding = next == 33
                    if excluding { position += 1 }
                    var set = Set<UInt32>()
                    while let member = next, member != 93 {
                        position += 1
                        set.insert(member)
                    }
                    guard next == 93, !set.isEmpty else { throw LocalEditorConfigIndentation.Failure.invalidConfiguration }
                    position += 1
                    result.append(.characterSet(set, excluding: excluding))
                case 123:
                    result += try group(depth: depth + 1)
                case 92:
                    guard let escaped = next else { throw LocalEditorConfigIndentation.Failure.invalidConfiguration }
                    position += 1
                    if escaped == 47 { matchesPath = true }
                    result.append(.literal(escaped))
                default: result.append(.literal(scalar))
                }
            }
            return result
        }

        mutating func group(depth: Int) throws -> [Part] {
            let start = position
            var branches = [try readSequence(depth: depth)]
            while next == 44 {
                position += 1
                branches.append(try readSequence(depth: depth))
                guard branches.count <= 32 else { throw LocalEditorConfigIndentation.Failure.tooComplex }
            }
            guard next == 125 else { throw LocalEditorConfigIndentation.Failure.invalidConfiguration }
            let content = scalars[start..<position]
            position += 1
            if branches.count > 1 { return [.alternatives(branches)] }
            let raw = String(String.UnicodeScalarView(content.compactMap(Unicode.Scalar.init)))
            if raw.range(of: #"\A-?[0-9]+\.\.-?[0-9]+\z"#, options: .regularExpression) != nil {
                let ends = raw.components(separatedBy: "..")
                guard let first = Int(ends[0]), let last = Int(ends[1]), first < last,
                      first.magnitude < 1_000_000_000_000_000_000, last.magnitude < 1_000_000_000_000_000_000
                else { throw LocalEditorConfigIndentation.Failure.invalidConfiguration }
                return [.number(first...last)]
            }
            return [.literal(123)] + branches[0] + [.literal(125)]
        }
    }
}
