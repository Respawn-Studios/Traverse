import ExplorerCore
import Foundation

/// Checks the captured buffer without editing it. A schema is an explicitly
/// supplied document and only in-document references can be resolved.
public enum LocalJSONCheck {
    public static let maximumBytes = 1 << 20
    public static let maximumSchemaBytes = 256 << 10

    public enum Delimiter: String, Equatable, Sendable {
        case colon = ":", comma = ",", closingBrace = "}", closingBracket = "]"
    }

    public struct DelimiterInsertion: Equatable, Sendable {
        public let offset: Int
        public let delimiter: Delimiter
    }

    public struct PunctuationRepair: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            case insert(Delimiter), removeTrailingComma
        }

        public let offset: Int
        public let kind: Kind
    }

    public struct SourceLocation: Equatable, Sendable {
        /// Zero-based UTF-16 offset and one-based line and column.
        public let offset: Int
        public let line: Int
        public let column: Int

        public init(offset: Int, line: Int, column: Int) {
            self.offset = offset
            self.line = line
            self.column = column
        }
    }

    public struct Issue: Equatable, Sendable {
        public let offset: Int
        public let line: Int
        public let column: Int
        public let message: String
        public let repairKind: PunctuationRepair.Kind?
        public let firstProperty: SourceLocation?

        public var punctuationRepair: PunctuationRepair? {
            repairKind.map { .init(offset: offset, kind: $0) }
        }

        public var missingDelimiter: Delimiter? {
            if case .insert(let delimiter) = repairKind { return delimiter }
            return nil
        }
    }

    public enum Result: Equatable, Sendable {
        case checked(issues: [Issue], moreIssues: Bool)
        case unavailable(String)
    }

    public enum SchemaRead: Sendable {
        case loaded(String)
        case unavailable(String)
    }

    public enum ReferencedSchemaRead: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case loaded(text: String, fileName: String)
        case unavailable(String)
        public var description: String { "<referenced local JSON schema result>" }
        public var debugDescription: String { description }
    }

    public struct PreparedSchema: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        let bytes: [UInt8]
        let root: JSONCheckValue
        fileprivate let references: [Int: JSONCheckValue]
        fileprivate let remainingSteps: Int
        public var description: String { "<prepared local JSON schema>" }
        public var debugDescription: String { description }
    }

    public enum SchemaPreparation: Sendable {
        case prepared(PreparedSchema)
        case unavailable(String)
    }

    public enum SchemaReferenceLocation: Equatable, Sendable {
        case found(Int)
        case noReference
        case unavailable(String)
    }

    /// Resolves the selected keyword within the supported local schema.
    /// The captured document is the only input, even for external references.
    public static func locateSchemaReference(at selection: NSRange, in text: String,
                                             allowsComments: Bool) throws -> SchemaReferenceLocation {
        guard text.utf8.count <= maximumSchemaBytes else { return .unavailable("Use a schema of 256 KiB or less.") }
        guard let selected = LocalJSONPointer.byteRange(of: selection, in: text) else { return .noReference }
        try Task.checkCancellation()
        let bytes = Array(text.utf8)
        do {
            var reader = JSONCheckReader(bytes, allowsComments: allowsComments)
            let root = try reader.read()
            guard let reference = try LocalJSONPointer.containingValue(selected, in: root),
                  reference.members.last == Data("$ref".utf8), reference.value.string != nil else { return .noReference }
            var evaluation = JSONSchemaEvaluation(root: root)
            try evaluation.verify()
            guard let target = evaluation.referenceTargets[reference.value.offset] else { return .noReference }
            try Task.checkCancellation()
            return .found(String(decoding: bytes[..<target.offset], as: UTF8.self).utf16.count)
        } catch is JSONCheckSyntax {
            return .unavailable("Check JSON for incomplete syntax or repeated keys before following a reference.")
        } catch let failure as JSONSchemaEvaluation.Unavailable {
            return .unavailable(failure.message)
        } catch is JSONCheckLimit {
            return .unavailable("This schema exceeds the local reference limit.")
        }
    }

    /// The formatter needs grammar only. Keep duplicate properties and
    /// original number spellings, including exponents beyond schema bounds.
    public static func checkGrammar(_ bytes: [UInt8], allowsComments: Bool) throws -> Result {
        guard bytes.count <= maximumBytes else { return .unavailable("Check a document of 1 MiB or less.") }
        var reader = JSONCheckReader(bytes, allowsComments: allowsComments)
        do {
            try reader.validateSyntax()
            return .checked(issues: [], moreIssues: false)
        } catch let syntax as JSONCheckSyntax {
            return .checked(issues: [location(syntax, in: bytes)], moreIssues: false)
        } catch is JSONCheckLimit {
            return .unavailable("This check exceeded the size or complexity it can review.")
        }
    }

    @_spi(ApplicationOwnership)
    public enum ContainerGrammar: Equatable, Sendable { case json, jsonc, json5 }

    /// Classify one complete, small object or array using the editor grammar.
    @_spi(ApplicationOwnership)
    public static func containerGrammar(_ sample: Substring, cancelled: @Sendable () -> Bool) -> ContainerGrammar? {
        guard !cancelled(), sample.utf8.count <= 32 << 10 else { return nil }
        let bytes = Array(sample.utf8)
        return withoutActuallyEscaping(cancelled) { mayStop in
            func accepts(comments: Bool, json5: Bool = false) -> Bool? {
                guard !mayStop() else { return nil }
                var reader = JSONCheckReader(bytes, allowsComments: comments, forJSON5Navigation: json5, cancelled: mayStop)
                do {
                    try reader.validateSyntax()
                    return mayStop() ? nil : true
                } catch is JSONCheckSyntax {
                    return false
                } catch { return nil }
            }
            var cursor = 0
            while let token = try? JSONTextTokens.next(bytes, cursor: &cursor, allowsComments: true,
                                                     allowsJSON5: true, cancelled: mayStop) {
                switch token.kind {
                case .lineComment, .blockComment: continue
                case .symbol(123), .symbol(91):
                    guard let strict = accepts(comments: false) else { return nil }
                    if strict { return .json }
                    guard let withComments = accepts(comments: true) else { return nil }
                    if withComments { return .jsonc }
                    // Preserve the bounded grammar check even before asking
                    // Foundation to verify the JSON5-only syntax.
                    guard accepts(comments: true, json5: true) == true,
                          case .checked(let issues, false)? = try? checkJSON5(String(sample), cancelled: mayStop),
                          issues.isEmpty else { return nil }
                    return .json5
                default: return nil
                }
            }
            return nil
        }
    }

    /// Conservative opening hint for an extensionless draft with multiple
    /// complete container records. Use the same physical rows and strict
    /// document checks as the JSON Lines editor tool.
    @_spi(ApplicationOwnership)
    public static func isJSONLineContainerSequence(_ sample: Substring, cancelled: @Sendable () -> Bool) -> Bool {
        guard !cancelled(), sample.utf8.count <= 32 << 10 else { return false }
        var records = JSONLineRecords(Array(sample.utf8))
        return withoutActuallyEscaping(cancelled) { mayStop in
            var count = 0
            while let record = records.next() {
                guard !mayStop(), record.line <= 128, record.bytes.count <= 4_096,
                      let first = record.bytes.first(where: { $0 != 9 && $0 != 32 }),
                      first == 123 || first == 91 else { return false }
                do {
                    var reader = try record.reader(cancelled: mayStop)
                    try reader.validateDocument()
                } catch { return false }
                count = record.line
            }
            return count >= 2 && !mayStop()
        }
    }

    public static func check(_ text: String, allowsComments: Bool, schemaFile: URL) throws -> Result {
        switch try readSchema(schemaFile) {
        case .loaded(let schema): return try check(text, allowsComments: allowsComments, schema: schema)
        case .unavailable(let message): return .unavailable(message)
        }
    }

    public static func readSchema(_ schemaFile: URL) throws -> SchemaRead {
        let granted = schemaFile.startAccessingSecurityScopedResource()
        defer { if granted { schemaFile.stopAccessingSecurityScopedResource() } }
        do {
            let schema = try withoutMaterialization {
                let bytes = try LocalTextComparisonRead.fileBytes(at: schemaFile, maximumBytes: maximumSchemaBytes) {
                    try Task.checkCancellation()
                }
                return try TextDocumentValue.original(bytes)
            }
            return .loaded(schema.text)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .unavailable("Choose a downloaded local UTF-8 JSON schema of 256 KiB or less that Traverse can read.")
        }
    }

    /// An explicit check can follow a simple root-level $schema path below the
    /// exact directory of an open local document. Resolve only literal path
    /// components and keep the document's original identity as the anchor.
    fileprivate static func readReferencedSchema(in text: String, allowsComments: Bool,
        document: LocalTextReadToken, cancellation: OperationCancellation,
        admit: (DirectoryAnchor, String, EntrySnapshot) throws -> Void) throws -> ReferencedSchemaRead {
        guard text.utf8.count <= maximumBytes else { return .unavailable("Check a document of 1 MiB or less.") }
        try cancellation.check()
        let components: [Substring]
        do {
            var reader = JSONCheckReader(Array(text.utf8), allowsComments: allowsComments, cancelled: { cancellation.isCancelled })
            let root = try reader.read()
            guard let raw = root.dictionary?[Data("$schema".utf8)]?.string else {
                return .unavailable("Add a schema path in this document’s top-level $schema field.")
            }
            guard (1...1024).contains(raw.count), let path = localSchemaPath(String(decoding: raw, as: UTF8.self)) else {
                return .unavailable("Use a relative .json schema path inside this document’s folder.")
            }
            components = path
        } catch is JSONCheckSyntax {
            return .unavailable("Fix JSON syntax or repeated keys before checking the referenced schema.")
        } catch is JSONCheckLimit {
            return .unavailable("This document exceeds the size or complexity of a schema check.")
        }

        do {
            return try withoutMaterialization {
                let folder = try DirectoryAnchor(document.url.deletingLastPathComponent(), resolve: false)
                func validateDocument() throws {
                    let entry = try EntrySnapshot(parent: folder.fd, name: document.url.lastPathComponent)
                    guard folder.isOnLocalVolume, document.matchesSavedIdentity(parent: folder.identity, entry: entry)
                    else { throw TextComparisonReadFailure.changed }
                    try folder.validate()
                }
                try validateDocument()
                let file = components.reduce(folder.url) { $0.appendingPathComponent(String($1)) }
                guard !AutomaticMetadataPolicy.excludesProjectText(file), file.path != document.url.path else {
                    throw TextComparisonReadFailure.changed
                }
                let container = try folder.openDescendant(file.deletingLastPathComponent())
                let entry = try EntrySnapshot(parent: container.fd, name: file.lastPathComponent)
                try admit(container, file.lastPathComponent, entry)
                let bytes = try LocalTextComparisonRead.fileBytes(at: file, within: container, maximumBytes: maximumSchemaBytes,
                    expecting: entry, checkCancellation: cancellation.check)
                let schema = try TextDocumentValue.original(bytes).text
                try validateDocument()
                try cancellation.check()
                return .loaded(text: schema, fileName: file.lastPathComponent)
            }
        } catch is CancellationError { throw CancellationError() }
        catch { return .unavailable("The referenced local schema could not be read. Refresh the document or choose a schema manually.") }
    }

    private static func localSchemaPath(_ value: String) -> [Substring]? {
        let path = value.hasPrefix("./") ? value.dropFirst(2) : value[...]
        guard !path.contains(where: { ":#?%\\".contains($0) }),
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !path.hasPrefix("~"), path.lowercased().hasSuffix(".json") else { return nil }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...8).contains(components.count), components.allSatisfy({
            !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255
        }) else { return nil }
        return components
    }

    public static func check(_ text: String, allowsComments: Bool, schema: String? = nil,
                             cancelled: @escaping () -> Bool = { Task.isCancelled }) throws -> Result {
        try check(text, allowsComments: allowsComments, cancelled: cancelled,
            preparing: schema.map { source in { try prepareSchema(source, cancelled: cancelled) } })
    }

    public static func check(_ text: String, allowsComments: Bool, preparedSchema: SchemaPreparation,
                             cancelled: @escaping () -> Bool = { Task.isCancelled }) throws -> Result {
        try check(text, allowsComments: allowsComments, cancelled: cancelled, preparing: { preparedSchema })
    }

    public static func prepareSchema(_ schema: String,
                                     cancelled: @escaping () -> Bool = { Task.isCancelled }) throws -> SchemaPreparation {
        guard schema.utf8.count <= maximumSchemaBytes else { return .unavailable("Choose a schema of 256 KiB or less.") }
        if cancelled() { throw CancellationError() }
        let bytes = Array(schema.utf8)
        do {
            var reader = JSONCheckReader(bytes, allowsComments: false, cancelled: cancelled)
            let root = try reader.read()
            var evaluation = JSONSchemaEvaluation(root: root, cancelled: cancelled)
            try evaluation.verify()
            if cancelled() { throw CancellationError() }
            return .prepared(.init(bytes: bytes, root: root, references: evaluation.referenceTargets,
                                   remainingSteps: evaluation.steps))
        } catch let failure as JSONCheckSyntax {
            let problem = location(failure, in: bytes)
            return .unavailable("The selected schema needs attention at line \(problem.line). \(problem.message)")
        } catch let failure as JSONSchemaEvaluation.Unavailable {
            return .unavailable(failure.message)
        } catch is JSONCheckLimit {
            return .unavailable("The selected schema exceeded the size or complexity it can review.")
        }
    }

    private static func check(_ text: String, allowsComments: Bool, cancelled: @escaping () -> Bool,
                              preparing: (() throws -> SchemaPreparation)?) throws -> Result {
        guard text.utf8.count <= maximumBytes else { return .unavailable("Check a document of 1 MiB or less.") }
        if cancelled() { throw CancellationError() }
        let bytes = Array(text.utf8)
        do {
            var reader = JSONCheckReader(bytes, allowsComments: allowsComments, cancelled: cancelled)
            guard let preparing else {
                try reader.validateDocument()
                return .checked(issues: [], moreIssues: false)
            }
            let value = try reader.read()
            let schema: PreparedSchema
            switch try preparing() {
            case .prepared(let prepared): schema = prepared
            case .unavailable(let message): return .unavailable(message)
            }
            var evaluation = JSONSchemaEvaluation(schema, cancelled: cancelled)
            try evaluation.apply(schema.root, to: value)
            return .checked(issues: evaluation.issues.map { location($0, in: bytes) }, moreIssues: evaluation.moreIssues)
        } catch let syntax as JSONCheckSyntax {
            return .checked(issues: [location(syntax, in: bytes)], moreIssues: false)
        } catch let mismatch as JSONSchemaEvaluation.Unavailable {
            return .unavailable(mismatch.message)
        } catch is JSONCheckLimit {
            return .unavailable("This check exceeded the size or complexity it can review.")
        }
    }

    public static func singleDelimiterRepair(in text: String, allowsComments: Bool) throws -> DelimiterInsertion? {
        guard let repair = try singlePunctuationRepair(in: text, allowsComments: allowsComments),
              case .insert(let delimiter) = repair.kind else { return nil }
        return .init(offset: repair.offset, delimiter: delimiter)
    }

    public static func singlePunctuationRepair(in text: String, allowsComments: Bool) throws -> PunctuationRepair? {
        guard text.utf8.count < maximumBytes else { return nil }
        var bytes = Array(text.utf8)
        var original = JSONCheckReader(bytes, allowsComments: allowsComments)
        do {
            try original.validateDocument()
            return nil
        } catch let syntax as JSONCheckSyntax {
            guard let repair = syntax.repair else { return nil }
            let offset = String(decoding: bytes[..<repair.offset], as: UTF8.self).utf16.count
            switch repair.kind {
            case .insert(let delimiter): bytes.insert(contentsOf: delimiter.rawValue.utf8, at: repair.offset)
            case .removeTrailingComma: bytes.remove(at: repair.offset)
            }
            var corrected = JSONCheckReader(bytes, allowsComments: allowsComments)
            do { try corrected.validateDocument() }
            catch is JSONCheckSyntax { return nil }
            catch is JSONCheckLimit { return nil }
            return .init(offset: offset, kind: repair.kind)
        } catch is JSONCheckLimit {
            return nil
        }
    }

    /// JSON Lines uses one value per physical line. A terminal LF or CRLF
    /// ends the preceding record. Interior blank lines remain visible errors.
    public static func checkJSON5(_ text: String, cancelled: () -> Bool = { false }) throws -> Result {
        guard text.utf8.count <= maximumBytes else { return .unavailable("Check a document of 1 MiB or less.") }
        func requireCurrent() throws {
            try Task.checkCancellation()
            if cancelled() { throw CancellationError() }
        }
        try requireCurrent()
        let data = Data(text.utf8)
        do {
            _ = try JSONSerialization.jsonObject(with: data, options: [.json5Allowed, .fragmentsAllowed])
        } catch {
            try requireCurrent()
            let message = "The macOS parser found invalid JSON5 syntax."
            // Foundation may provide a byte index. Use only the validated
            // number and keep parser descriptions out of diagnostics.
            let error = error as NSError
            guard error.domain == NSCocoaErrorDomain, let index = error.userInfo["NSJSONSerializationErrorIndex"] as? Int,
                  (0...data.count).contains(index) else { return .unavailable(message) }
            let bytes = [UInt8](data)
            var offset = index
            while offset > 0 && offset < bytes.count && bytes[offset] & 0xc0 == 0x80 { offset -= 1 }
            let location = sourceLocation(offset, in: bytes, json5: true)
            try requireCurrent()
            return .checked(issues: [.init(offset: location.offset, line: location.line, column: location.column,
                message: message, repairKind: nil, firstProperty: nil)], moreIssues: false)
        }
        try requireCurrent()
        return .checked(issues: [], moreIssues: false)
    }

    public static func checkJSONLines(_ text: String) throws -> Result {
        guard text.utf8.count <= maximumBytes else { return .unavailable("Check a document of 1 MiB or less.") }
        var records = JSONLineRecords(Array(text.utf8))
        var issues: [Issue] = []
        do {
            try Task.checkCancellation()
            while let record = records.next() {
                guard record.line <= 65_536 else { throw JSONCheckLimit() }
                if record.line.isMultiple(of: 64) { try Task.checkCancellation() }
                do {
                    var reader = try record.reader()
                    try reader.validateDocument()
                } catch let syntax as JSONCheckSyntax {
                    guard issues.count < 24 else { return .checked(issues: issues, moreIssues: true) }
                    let finding = location(syntax, in: record.bytes)
                    let firstProperty = finding.firstProperty.map {
                        SourceLocation(offset: record.utf16Offset + $0.offset, line: record.line, column: $0.column)
                    }
                    issues.append(.init(offset: record.utf16Offset + finding.offset, line: record.line, column: finding.column,
                                        message: finding.message, repairKind: finding.repairKind, firstProperty: firstProperty))
                }
            }
            try Task.checkCancellation()
            return .checked(issues: issues, moreIssues: false)
        } catch is JSONCheckLimit {
            return .unavailable("This check exceeded the size or complexity it can review.")
        }
    }

    static func location(_ finding: JSONCheckSyntax, in bytes: [UInt8]) -> Issue {
        let position = sourceLocation(finding.repair?.offset ?? finding.offset, in: bytes)
        let firstProperty = finding.firstPropertyOffset.map { sourceLocation($0, in: bytes) }
        return .init(offset: position.offset, line: position.line, column: position.column,
                     message: finding.message, repairKind: finding.repair?.kind, firstProperty: firstProperty)
    }

    private static func sourceLocation(_ position: Int, in bytes: [UInt8], json5: Bool = false) -> SourceLocation {
        var line = 1
        var start = 0
        for index in 0..<position {
            if bytes[index] == 13 || bytes[index] == 10 && (index == 0 || bytes[index - 1] != 13) { line += 1 }
            if bytes[index] == 13 || bytes[index] == 10 { start = index + 1 }
            if json5 && index + 2 < position && bytes[index] == 0xe2 && bytes[index + 1] == 0x80
                && (bytes[index + 2] == 0xa8 || bytes[index + 2] == 0xa9) {
                line += 1
                start = index + 3
            }
        }
        let offset = String(decoding: bytes[..<position], as: UTF8.self).utf16.count
        let column = String(decoding: bytes[start..<position], as: UTF8.self).utf16.count + 1
        return .init(offset: offset, line: line, column: column)
    }
}

public extension RecoverableFileOperations {
    func readReferencedLocalJSONSchema(in draft: String, allowsComments: Bool,
                                       document: LocalTextReadToken) async throws -> LocalJSONCheck.ReferencedSchemaRead {
        guard document.engine == continuationSession else { throw FileOperationFailure.invalidRequest }
        return try await worker { cancellation in
            try LocalJSONCheck.readReferencedSchema(in: draft, allowsComments: allowsComments, document: document,
                cancellation: cancellation) { parent, name, entry in
                    let protection = try HistoryProtection(self.directory, cancellation: cancellation,
                        protecting: self.protectedLocations)
                    try protection.requireEntry(parent: parent, name: name, snapshot: entry)
                }
        }
    }
}

struct JSONSchemaEvaluation {
    struct Unavailable: Error { let message: String }
    private struct Visit: Hashable { let schema: Int; let document: Int }

    let root: JSONCheckValue
    private let cancelled: () -> Bool
    private(set) var issues: [JSONCheckSyntax] = []
    private(set) var moreIssues = false
    fileprivate private(set) var referenceTargets: [Int: JSONCheckValue] = [:]
    private var active: Set<Visit> = []
    fileprivate private(set) var steps = 100_000
    private var issueLimit = 24

    init(root: JSONCheckValue, cancelled: @escaping () -> Bool = { Task.isCancelled }) {
        self.root = root
        self.cancelled = cancelled
    }

    init(_ schema: LocalJSONCheck.PreparedSchema, cancelled: @escaping () -> Bool = { Task.isCancelled }) {
        self.init(root: schema.root, cancelled: cancelled)
        referenceTargets = schema.references
        steps = schema.remainingSteps
    }

    private static let annotations: Set<String> = [
        "title", "description", "default", "examples", "readOnly", "writeOnly", "deprecated", "$comment"
    ]
    private static let types: Set<String> = ["object", "array", "string", "number", "integer", "boolean", "null"]
    private static let namedSubschemas: Set<String> = ["$defs", "properties", "dependentSchemas"]
    private static let indexedSubschemas: Set<String> = ["allOf", "anyOf", "oneOf", "prefixItems"]
    private static let singleSubschemas: Set<String> = [
        "additionalProperties", "propertyNames", "items", "contains", "not", "if", "then", "else"
    ]

    private mutating func advance(by work: Int = 1) throws {
        steps -= work
        guard steps >= 0 else { throw JSONCheckLimit() }
        if (work != 1 || steps & 63 == 0), cancelled() { throw CancellationError() }
    }

    mutating func verify() throws {
        var anchors: [Data: JSONCheckValue] = [:]
        var references: [(offset: Int, fragment: Data)] = []
        try verify(root, depth: 0, anchors: &anchors, references: &references)
        for (offset, fragment) in references {
            try advance(by: max(1, (fragment.count + 63) / 64))
            referenceTargets[offset] = try referenceTarget(fragment, anchors: anchors)
        }
    }

    private mutating func verify(_ schema: JSONCheckValue, depth: Int, anchors: inout [Data: JSONCheckValue],
                                 references: inout [(offset: Int, fragment: Data)]) throws {
        guard depth <= 64 else { throw JSONCheckLimit() }
        try advance()
        if case .boolean = schema.kind { return }
        guard let rules = schema.dictionary else { throw Unavailable(message: "A schema rule must be an object or a Boolean.") }
        for (key, rule) in rules.sorted(by: { $0.value.offset < $1.value.offset }) {
            let name = String(decoding: key, as: UTF8.self)
            switch name {
            case "$schema":
                let dialect = "https://json-schema.org/draft/2020-12/schema"
                guard schema.offset == root.offset, rule.string == data(dialect) || rule.string == data(dialect + "#") else {
                    throw Unavailable(message: "Choose a JSON Schema using draft 2020-12.")
                }
            case "$id" where schema.offset == root.offset && rule.string != nil:
                break
            case "$anchor":
                guard let anchor = rule.string, isAnchorName(anchor) else { throw malformed(name) }
                guard anchors.updateValue(schema, forKey: anchor) == nil else {
                    throw Unavailable(message: "Two rules use the same local schema anchor.")
                }
            case "$ref":
                guard let reference = rule.string else { throw malformed(name) }
                references.append((rule.offset, reference))
            case _ where Self.namedSubschemas.contains(name):
                guard let definitions = rule.dictionary else { throw malformed(name) }
                for definition in definitions.values.sorted(by: { $0.offset < $1.offset }) {
                    try verify(definition, depth: depth + 1, anchors: &anchors, references: &references)
                }
            case _ where Self.indexedSubschemas.contains(name):
                guard let subschemas = rule.elements, !subschemas.isEmpty else { throw malformed(name) }
                for subschema in subschemas {
                    try verify(subschema, depth: depth + 1, anchors: &anchors, references: &references)
                }
            case _ where Self.singleSubschemas.contains(name):
                try verify(rule, depth: depth + 1, anchors: &anchors, references: &references)
            case "required":
                guard hasUniqueNames(rule) else { throw malformed(name) }
            case "dependentRequired":
                guard let dependencies = rule.dictionary else { throw malformed(name) }
                try advance(by: dependencies.count)
                for dependency in dependencies.values {
                    try advance(by: dependency.elements?.count ?? 1)
                    guard hasUniqueNames(dependency) else { throw malformed(name) }
                }
            case "type":
                guard let options = typeNames(in: rule), !options.isEmpty, Set(options).count == options.count,
                      options.allSatisfy({ Self.types.contains($0) }) else { throw malformed(name) }
            case "enum":
                guard let values = rule.elements, !values.isEmpty else { throw malformed(name) }
            case "uniqueItems":
                guard case .boolean = rule.kind else { throw malformed(name) }
            case "const":
                break
            case "minLength", "maxLength", "minItems", "maxItems", "minProperties", "maxProperties", "minContains", "maxContains":
                guard size(rule) != nil else { throw malformed(name) }
            case "minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum":
                guard rule.number != nil else { throw malformed(name) }
            case "multipleOf":
                guard let divisor = rule.number, !divisor.negative, divisor.digits.first != 48 else { throw malformed(name) }
                guard divisor.positiveCoefficient != nil else {
                    throw Unavailable(message: "The schema’s multipleOf divisor must have 18 significant digits or fewer.")
                }
            case "format":
                guard rule.string != nil else { throw malformed(name) }
            default:
                guard Self.annotations.contains(name) else {
                    throw Unavailable(message: "This check does not support the schema keyword “\(name.prefix(60))”.")
                }
            }
        }
    }

    mutating func apply(_ schema: JSONCheckValue, to value: JSONCheckValue, depth: Int = 0) throws {
        try advance()
        guard depth <= 64 else { throw JSONCheckLimit() }
        if issues.count == issueLimit {
            moreIssues = true
            return
        }
        if case .boolean(let allowed) = schema.kind {
            if !allowed { add("This schema does not allow a value here.", at: value) }
            return
        }
        guard let rules = schema.dictionary else { return }
        let visit = Visit(schema: schema.offset, document: value.offset)
        guard active.insert(visit).inserted else {
            throw Unavailable(message: "A schema reference returns to the same rule and value.")
        }
        defer { active.remove(visit) }
        if let reference = rules[data("$ref")] {
            try apply(resolve(reference), to: value, depth: depth + 1)
        }
        try applyComposition(rules, to: value, depth: depth + 1)
        if moreIssues { return }
        if let type = rules[data("type")], let options = typeNames(in: type),
           !options.contains(where: { matches(value, type: $0) }) {
            add("Expected \(options.joined(separator: " or ")).", at: value)
        }
        if let choices = rules[data("enum")]?.elements {
            var found = false
            for choice in choices {
                if try equal(value, choice) { found = true; break }
            }
            if !found { add("Choose one of the values listed by this schema.", at: value) }
        }
        if let fixed = rules[data("const")], try !equal(value, fixed) {
            add("This value differs from the constant required by the schema.", at: value)
        }
        if let dictionary = value.dictionary {
            checkSize(dictionary.count, measure: "Properties", rules: rules, value: value)
            if rules[data("required")] != nil || rules[data("dependentRequired")] != nil {
                let required = try missingRequiredProperties(in: rules, present: Set(dictionary.keys))
                for name in required {
                    add("Add the required property “\(String(decoding: name, as: UTF8.self).prefix(60))”.", at: value)
                    if moreIssues { return }
                }
            }
            let properties = rules[data("properties")]?.dictionary ?? [:]
            let additional = rules[data("additionalProperties")]
            let propertyNames = rules[data("propertyNames")]
            if !properties.isEmpty || additional != nil || propertyNames != nil {
                for (key, child) in dictionary.sorted(by: { $0.value.offset < $1.value.offset }) {
                    if let propertyNames {
                        let name = JSONCheckValue(offset: child.leadingOffset, kind: .string(key))
                        try apply(propertyNames, to: name, depth: depth + 1)
                    }
                    if let rule = properties[key] ?? additional { try apply(rule, to: child, depth: depth + 1) }
                    if moreIssues { return }
                }
            }
            if let dependent = rules[data("dependentSchemas")]?.dictionary {
                try advance(by: dictionary.count)
                let applicable = Self.triggeredSchemas(in: dependent, present: dictionary.keys)
                for rule in applicable {
                    try apply(rule, to: value, depth: depth + 1)
                    if moreIssues { return }
                }
            }
        }
        if let elements = value.elements {
            checkSize(elements.count, measure: "Items", rules: rules, value: value)
            if case .boolean(true) = rules[data("uniqueItems")]?.kind {
                var seen = Set<JSONCheckValue>()
                for item in elements {
                    // Hashing compares full values. Charge nested spellings before
                    // each lookup so repeated rule applications share the work cap.
                    try advance(by: max(1, (item.range.count + 63) / 64))
                    if !seen.insert(item).inserted {
                        add("This item repeats an earlier value.", at: item)
                        if moreIssues { return }
                    }
                }
            }
            let prefix = rules[data("prefixItems")]?.elements ?? []
            for (child, rule) in zip(elements, prefix) {
                try apply(rule, to: child, depth: depth + 1)
                if moreIssues { return }
            }
            if let item = rules[data("items")] {
                for child in elements.dropFirst(prefix.count) {
                    try apply(item, to: child, depth: depth + 1)
                    if moreIssues { return }
                }
            }
            if let rule = rules[data("contains")] {
                try checkContains(rule, elements: elements, rules: rules, array: value, depth: depth + 1)
            }
        }
        if let string = value.string {
            checkSize(String(decoding: string, as: UTF8.self).unicodeScalars.count, measure: "Length", rules: rules, value: value)
        }
        if let number = value.number { try checkNumber(number, rules: rules, value: value) }
    }

    static func triggeredSchemas(in dependencies: [Data: JSONCheckValue], present: some Collection<Data>) -> [JSONCheckValue] {
        present.compactMap { dependencies[$0] }.sorted { $0.offset < $1.offset }
    }

    mutating func missingRequiredProperties(in rules: [Data: JSONCheckValue], present: Set<Data>) throws -> [Data] {
        var required = rules[data("required")].flatMap(names(in:)) ?? []
        try advance(by: required.count)
        if let dependent = rules[data("dependentRequired")]?.dictionary, !dependent.isEmpty {
            try advance(by: present.count)
            let active = Self.triggeredSchemas(in: dependent, present: present)
            for group in active {
                let names = names(in: group) ?? []
                try advance(by: names.count)
                required.append(contentsOf: names)
            }
        }
        var seen = Set<Data>()
        return required.filter { !present.contains($0) && seen.insert($0).inserted }
    }

    private mutating func checkContains(_ rule: JSONCheckValue, elements: [JSONCheckValue], rules: [Data: JSONCheckValue],
                                        array: JSONCheckValue, depth: Int) throws {
        let minimum = rules[data("minContains")].flatMap(size) ?? 1
        let maximum = rules[data("maxContains")].flatMap(size)
        if minimum == 0, maximum == nil { return }
        var count = 0
        for element in elements where try satisfies(rule, value: element, depth: depth) {
            count += 1
            if let maximum, count > maximum {
                add("Expected at most \(maximum) items to match the schema’s contains rule.", at: array)
                return
            }
            if maximum == nil, count >= minimum { return }
        }
        if count < minimum { add("Expected at least \(minimum) items to match the schema’s contains rule.", at: array) }
    }

    private mutating func applyComposition(_ rules: [Data: JSONCheckValue], to value: JSONCheckValue, depth: Int) throws {
        if let all = rules[data("allOf")]?.elements {
            for rule in all {
                try apply(rule, to: value, depth: depth)
                if moreIssues { return }
            }
        }
        if let choices = rules[data("anyOf")]?.elements,
           try !choices.contains(where: { try satisfies($0, value: value, depth: depth) }) {
            add("Match at least one of the schema’s alternatives.", at: value)
        }
        if let choices = rules[data("oneOf")]?.elements {
            var count = 0
            for rule in choices where try satisfies(rule, value: value, depth: depth) {
                count += 1
                if count > 1 { break }
            }
            if count == 0 { add("Match one of the schema’s alternatives.", at: value) }
            if count > 1 { add("This value matches more than one of the schema’s alternatives.", at: value) }
        }
        if let rule = rules[data("not")], try satisfies(rule, value: value, depth: depth) {
            add("This value matches a rule the schema excludes.", at: value)
        }
        if let condition = rules[data("if")] {
            let thenRule = rules[data("then")]
            let elseRule = rules[data("else")]
            if thenRule != nil || elseRule != nil {
                let applies = try satisfies(condition, value: value, depth: depth)
                if let rule = applies ? thenRule : elseRule { try apply(rule, to: value, depth: depth) }
            }
        }
    }

    mutating func satisfies(_ schema: JSONCheckValue, value: JSONCheckValue, depth: Int = 0) throws -> Bool {
        // Speculative alternatives share the cycle and work limits with the main
        // check. Their findings must stay out of its issue list.
        let saved = (issues, moreIssues, issueLimit)
        issues = []
        moreIssues = false
        issueLimit = 1
        defer { (issues, moreIssues, issueLimit) = saved }
        try apply(schema, to: value, depth: depth)
        return issues.isEmpty
    }

    private mutating func equal(_ first: JSONCheckValue, _ second: JSONCheckValue) throws -> Bool {
        try advance()
        if let lhs = first.dictionary, let rhs = second.dictionary {
            guard lhs.count == rhs.count else { return false }
            for (key, value) in lhs {
                guard let other = rhs[key], try equal(value, other) else { return false }
            }
            return true
        }
        if let lhs = first.elements, let rhs = second.elements {
            guard lhs.count == rhs.count else { return false }
            for (value, other) in zip(lhs, rhs) {
                if try !equal(value, other) { return false }
            }
            return true
        }
        return first == second
    }

    private mutating func checkSize(_ count: Int, measure: String, rules: [Data: JSONCheckValue], value: JSONCheckValue) {
        if let minimum = rules[data("min" + measure)].flatMap(size), count < minimum {
            add("Expected at least \(minimum) \(unit(for: measure)).", at: value)
        }
        if let maximum = rules[data("max" + measure)].flatMap(size), count > maximum {
            add("Expected at most \(maximum) \(unit(for: measure)).", at: value)
        }
    }

    private mutating func checkNumber(_ number: JSONCheckNumber, rules: [Data: JSONCheckValue], value: JSONCheckValue) throws {
        if let divisor = rules[data("multipleOf")]?.number {
            guard let coefficient = divisor.positiveCoefficient else { throw malformed("multipleOf") }
            try advance(by: max(1, (number.digits.count + 63) / 64))
            let cancelled = self.cancelled
            if try !number.isMultiple(of: coefficient, divisorExponent: divisor.exponent, check: {
                if cancelled() { throw CancellationError() }
            }) { add("This number must be a multiple of the value in the schema.", at: value) }
        }
        if let minimum = rules[data("minimum")]?.number, number < minimum {
            add("This number is below the schema’s minimum.", at: value)
        }
        if let maximum = rules[data("maximum")]?.number, number > maximum {
            add("This number is above the schema’s maximum.", at: value)
        }
        if let minimum = rules[data("exclusiveMinimum")]?.number, number <= minimum {
            add("This number must be greater than the schema’s lower bound.", at: value)
        }
        if let maximum = rules[data("exclusiveMaximum")]?.number, number >= maximum {
            add("This number must be less than the schema’s upper bound.", at: value)
        }
    }

    private func unit(for measure: String) -> String { measure == "Length" ? "Unicode characters" : measure.lowercased() }

    private mutating func add(_ message: String, at value: JSONCheckValue) {
        guard issues.count < issueLimit else { moreIssues = true; return }
        issues.append(.init(offset: value.offset, message: message))
    }

    private func data(_ name: String) -> Data { Data(name.utf8) }
    private func malformed(_ name: String) -> Unavailable { .init(message: "Check the schema’s “\(name)” rule.") }

    private func names(in value: JSONCheckValue) -> [Data]? {
        guard let elements = value.elements else { return nil }
        let names = elements.compactMap(\.string)
        return names.count == elements.count ? names : nil
    }

    private func hasUniqueNames(_ value: JSONCheckValue) -> Bool {
        guard let names = names(in: value) else { return false }
        return Set(names).count == names.count
    }

    private func typeNames(in value: JSONCheckValue) -> [String]? {
        if let name = value.string { return [String(decoding: name, as: UTF8.self)] }
        return names(in: value)?.map { String(decoding: $0, as: UTF8.self) }
    }

    private func matches(_ value: JSONCheckValue, type: String) -> Bool {
        switch (type, value.kind) {
        case ("object", .object), ("array", .array), ("string", .string),
             ("number", .number), ("boolean", .boolean), ("null", .null):
            return true
        case ("integer", .number(let number)):
            return number.isInteger
        default:
            return false
        }
    }

    private func size(_ rule: JSONCheckValue) -> Int? {
        guard case .number(let number) = rule.kind, number.isInteger, !number.negative,
              number.digits.count + number.exponent <= 10 else { return nil }
        var result = number.digits.reduce(0) { $0 * 10 + Int($1 - 48) }
        for _ in 0..<number.exponent { result *= 10 }
        return result
    }

    func resolve(_ reference: JSONCheckValue) throws -> JSONCheckValue {
        guard let target = referenceTargets[reference.offset] else { throw malformed("$ref") }
        return target
    }

    private func isAnchorName(_ bytes: Data) -> Bool {
        func isStart(_ byte: UInt8) -> Bool { (65...90).contains(byte) || (97...122).contains(byte) || byte == 95 }
        guard let first = bytes.first, isStart(first) else { return false }
        return bytes.dropFirst().allSatisfy { isStart($0) || (48...57).contains($0) || $0 == 45 || $0 == 46 }
    }

    private func referenceTarget(_ raw: Data, anchors: [Data: JSONCheckValue]) throws -> JSONCheckValue {
        guard let path = LocalJSONPointer.decodeURIFragment(String(decoding: raw, as: UTF8.self)) else {
            throw Unavailable(message: "This check can only follow references inside the selected schema.")
        }
        if !path.isEmpty, path.utf8.first != 47 {
            guard let found = anchors[data(path)] else {
                throw Unavailable(message: "A local reference did not identify a schema anchor.")
            }
            return found
        }
        guard let pointer = LocalJSONPointer(path) else {
            throw Unavailable(message: "A schema reference has an invalid JSON pointer.")
        }
        var found = root
        var segments = pointer.members.makeIterator()
        let missing = Unavailable(message: "A local reference did not identify a schema rule.")
        while let next = segments.next() {
            let name = String(decoding: next, as: UTF8.self)
            guard let child = found.dictionary?[next] else { throw missing }
            switch name {
            case _ where Self.singleSubschemas.contains(name):
                found = child
            case _ where Self.namedSubschemas.contains(name):
                guard let member = segments.next(), let property = child.dictionary?[member] else { throw missing }
                found = property
            case _ where Self.indexedSubschemas.contains(name):
                guard let member = segments.next(), let index = LocalJSONPointer.arrayIndex(member),
                      let children = child.elements, children.indices.contains(index) else { throw missing }
                found = children[index]
            default:
                throw missing
            }
        }
        return found
    }
}
