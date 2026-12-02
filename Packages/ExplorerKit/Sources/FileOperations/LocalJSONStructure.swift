import Foundation

/// Read-only projection of a captured draft. Retains source order and scalar
/// spelling, without following schema references or loading any other file.
@_spi(ApplicationOwnership)
public enum LocalJSONStructure {
    public static let maximumBytes = 128 << 10
    public static let maximumRows = 1_024
    private static let maximumExcerpt = 192
    private static let maximumPropertyMatches = 128

    public struct Row: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public enum Value: Equatable, Sendable { case object(Int), array(Int), literal(String), recordProblem(String) }
        public let name: String?
        public let value: Value
        public let depth: Int
        public let sourceOffset: Int
        public let isProperty: Bool
        public var description: String { "<JSON structure row>" }
        public var debugDescription: String { description }
    }

    public enum Result: Sendable {
        case structure([Row], incomplete: Bool)
        case invalidDocument(LocalJSONCheck.Issue), limit
    }

    public enum ObjectArrayRanges: Sendable {
        case ranges([Range<Int>]), invalidDocument, limit
    }

    /// The complete UTF-16 ranges of objects in one named array at the root.
    /// Parse the draft before deriving offsets so escaped keys, strings and
    /// nested values cannot stand in for the requested array.
    public static func objectRanges(forArray key: String, in text: String, maximumCount: Int,
                                    cancelled: @escaping @Sendable () -> Bool) throws -> ObjectArrayRanges {
        guard text.utf8.count <= maximumBytes else { return .limit }
        let bytes = Array(text.utf8)
        var reader = JSONCheckReader(bytes, allowsComments: false, cancelled: cancelled)
        let root: JSONCheckValue
        do { root = try reader.read() }
        catch is JSONCheckSyntax { return .invalidDocument }
        catch is JSONCheckLimit { return .limit }
        guard let objects = root.dictionary?[Data(key.utf8)]?.elements else { return .invalidDocument }
        guard objects.count <= maximumCount else { return .limit }
        var position = 0, offset = 0
        var ranges: [Range<Int>] = []
        for value in objects {
            if cancelled() { throw CancellationError() }
            guard value.dictionary != nil, value.range.lowerBound >= position else { return .invalidDocument }
            offset += String(decoding: bytes[position..<value.range.lowerBound], as: UTF8.self).utf16.count
            let end = offset + String(decoding: bytes[value.range], as: UTF8.self).utf16.count
            ranges.append(offset..<end)
            position = value.range.upperBound
            offset = end
        }
        if cancelled() { throw CancellationError() }
        return .ranges(ranges)
    }

    public struct PropertyMatch: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let range: NSRange
        public let pointer: String?
        public let isSelectedProperty: Bool
        public var description: String { "<JSON property match>" }
        public var debugDescription: String { description }
    }

    public enum PropertySearch: Sendable {
        case matches([PropertyMatch], hasMore: Bool)
        case invalidDocument(LocalJSONCheck.Issue), noProperty, limit
    }

    public struct RenameTarget: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public struct Edit: Sendable, Equatable {
            public let range: NSRange
            public let text: String
            public let selection: NSRange
        }

        fileprivate struct References: Sendable {
            let original: String
            let depth: Int
            let tokens: [(range: NSRange, pointer: LocalJSONPointer)]
        }

        public let name: String
        public let range: NSRange
        fileprivate let existingNames: Set<Data>
        fileprivate let replacementBudget: Int
        fileprivate let references: References?
        public var referenceCount: Int { references?.tokens.count ?? 0 }
        public var description: String { "<JSON property rename target>" }
        public var debugDescription: String { description }

        public func validationMessage(_ proposed: String) -> String? {
            guard proposed.utf8.count <= replacementBudget - 2 else { return "This name is too long for the draft." }
            if proposed.utf8.elementsEqual(name.utf8) { return "Enter a different property name." }
            if existingNames.contains(Data(proposed.utf8)) { return "This object already has a property with that name." }
            return nil
        }

        public func replacement(for proposed: String) -> String? {
            guard validationMessage(proposed) == nil, let encoded = Self.quoted(proposed),
                  encoded.utf8.count <= replacementBudget else { return nil }
            return encoded
        }

        public func edit(for proposed: String, in draft: String, updatingReferences: Bool) throws -> Edit? {
            guard let key = replacement(for: proposed) else { return nil }
            let keyLength = key.utf16.count
            guard updatingReferences else {
                return .init(range: range, text: key, selection: .init(location: range.location, length: keyLength))
            }
            guard let references, !references.tokens.isEmpty, draft.utf8.elementsEqual(references.original.utf8) else {
                return nil
            }
            let source = draft as NSString
            var edits = [(range, key)]
            var byteCount = draft.utf8.count + key.utf8.count - source.substring(with: range).utf8.count
            for token in references.tokens {
                try Task.checkCancellation()
                var members = token.pointer.members
                members[references.depth - 1] = Data(proposed.utf8)
                guard let fragment = LocalJSONPointer.fragment(of: members), let value = Self.quoted(fragment) else { return nil }
                byteCount += value.utf8.count - source.substring(with: token.range).utf8.count
                edits.append((token.range, value))
            }
            guard byteCount <= LocalJSONStructure.maximumBytes else { return nil }
            edits.sort { $0.0.location < $1.0.location }
            let start = edits[0].0.location, end = NSMaxRange(edits[edits.count - 1].0)
            let affected = NSRange(location: start, length: end - start)
            let updated = NSMutableString(string: source.substring(with: affected))
            var position = range.location
            for (target, replacement) in edits.reversed() {
                updated.replaceCharacters(in: .init(location: target.location - start, length: target.length), with: replacement)
                if target.location < range.location { position += replacement.utf16.count - target.length }
            }
            return .init(range: affected, text: updated as String, selection: .init(location: position, length: keyLength))
        }

        private static func quoted(_ text: String) -> String? {
            guard let bytes = try? JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed, .withoutEscapingSlashes])
            else { return nil }
            return String(decoding: bytes, as: UTF8.self)
        }
    }

    /// The offset must be the exact source anchor of an object key. Resolve
    /// its names from the same parsed object, including JSON escape sequences.
    public static func renameTarget(in text: String, at sourceOffset: Int, allowsComments: Bool) throws -> RenameTarget? {
        let target = try renameTarget(in: text, selecting: .init(location: sourceOffset, length: 0),
                                      allowsComments: allowsComments)
        return target?.range.location == sourceOffset ? target : nil
    }

    /// A caret or selection wholly inside one property token in the source.
    public static func renameTarget(in text: String, selecting selection: NSRange, allowsComments: Bool) throws -> RenameTarget? {
        guard text.utf8.count <= maximumBytes,
              let selected = LocalJSONPointer.byteRange(of: selection, in: text) else { return nil }
        let bytes = Array(text.utf8)
        var reader = JSONCheckReader(bytes, allowsComments: allowsComments)
        do {
            let root = try reader.read()
            guard let property = try selectedProperty(selected, in: root, bytes: bytes,
                                                      allowsComments: allowsComments) else { return nil }
            let offset = String(decoding: bytes[..<property.token.lowerBound], as: UTF8.self).utf16.count
            let length = String(decoding: bytes[property.token], as: UTF8.self).utf16.count
            return .init(name: String(decoding: property.key, as: UTF8.self), range: .init(location: offset, length: length),
                existingNames: Set(property.object.keys), replacementBudget: maximumBytes - bytes.count + property.token.count,
                references: try renameReferences(in: root, to: property.members, draft: text, bytes: bytes))
        } catch is JSONCheckSyntax { return nil }
        catch is JSONCheckLimit { return nil }
    }

    private static func selectedProperty(_ selected: Range<Int>, in root: JSONCheckValue, bytes: [UInt8],
                                         allowsComments: Bool)
        throws -> (key: Data, token: Range<Int>, object: [Data: JSONCheckValue], members: [Data])? {
        guard let member = try LocalJSONPointer.containingValue(selected, in: root),
              let object = member.parentObject, let key = member.members.last,
              let token = try propertyToken(at: member.value.leadingOffset, in: bytes, allowsComments: allowsComments),
              token.contains(selected.lowerBound), selected.upperBound <= token.upperBound else { return nil }
        return (key, token, object, member.members)
    }

    private static func renameReferences(in root: JSONCheckValue, to members: [Data], draft: String,
                                         bytes: [UInt8]) throws -> RenameTarget.References? {
        let ref = Data("$ref".utf8), id = Data("$id".utf8), legacyID = Data("id".utf8)
        let legacySchema = root.dictionary?[Data("$schema".utf8)]?.string.map { String(decoding: $0, as: UTF8.self) }
        let usesLegacyID = legacySchema?.contains("draft-04") == true || legacySchema?.contains("draft-03") == true
        guard let key = members.last, key != ref, key != id, key != legacyID, members.count <= 64,
              LocalJSONPointer.spelling(of: members) != nil else { return nil }
        var raw: [(Range<Int>, LocalJSONPointer)] = []
        func visit(_ node: JSONCheckValue, documentRoot: Bool = false) throws -> Bool {
            try Task.checkCancellation()
            if let fields = node.dictionary {
                guard documentRoot || (fields[id] == nil && (!usesLegacyID || fields[legacyID] == nil)) else { return false }
                for (name, child) in fields {
                    if name == ref, let value = child.string,
                       let pointer = LocalJSONPointer(uriFragment: String(decoding: value, as: UTF8.self)),
                       pointer.members.starts(with: members), try pointer.value(in: root) != nil {
                        guard raw.count < maximumPropertyMatches else { return false }
                        raw.append((child.range, pointer))
                    } else if try !visit(child) { return false }
                }
            } else if let items = node.elements {
                for child in items where try !visit(child) { return false }
            }
            return true
        }
        guard try visit(root, documentRoot: true), !raw.isEmpty else { return nil }
        var byteOffset = 0, utf16Offset = 0
        let tokens = raw.sorted { $0.0.lowerBound < $1.0.lowerBound }.map { token, pointer in
            let location = utf16Offset + String(decoding: bytes[byteOffset..<token.lowerBound], as: UTF8.self).utf16.count
            let length = String(decoding: bytes[token], as: UTF8.self).utf16.count
            byteOffset = token.upperBound
            utf16Offset = location + length
            return (range: NSRange(location: location, length: length), pointer: pointer)
        }
        return .init(original: draft, depth: members.count, tokens: tokens)
    }

    private static func propertyToken(at start: Int, in bytes: [UInt8], allowsComments: Bool) throws -> Range<Int>? {
        guard bytes.indices.contains(start), bytes[start] == 34 else { return nil }
        var cursor = start
        return try JSONTextTokens.next(bytes, cursor: &cursor, allowsComments: allowsComments)?.range
    }

    /// Search the captured JSON tree for the decoded key at the selection.
    /// String values and property names in comments never enter the results.
    public static func matchingProperties(in text: String, selecting selection: NSRange,
                                          allowsComments: Bool) throws -> PropertySearch {
        guard text.utf8.count <= maximumBytes else { return .limit }
        guard let selected = LocalJSONPointer.byteRange(of: selection, in: text) else { return .noProperty }
        let bytes = Array(text.utf8)
        var reader = JSONCheckReader(bytes, allowsComments: allowsComments)
        do {
            let root = try reader.read()
            guard let property = try selectedProperty(selected, in: root, bytes: bytes,
                                                      allowsComments: allowsComments) else { return .noProperty }
            var path: [Data] = [], matches: [PropertyMatch] = []
            var previousByte = 0, utf16Offset = 0

            func visit(_ value: JSONCheckValue) throws -> Bool {
                try Task.checkCancellation()
                switch value.kind {
                case .object(let members):
                    for (key, child) in members.sorted(by: { $0.value.leadingOffset < $1.value.leadingOffset }) {
                        path.append(key)
                        defer { path.removeLast() }
                        if key == property.key {
                            guard matches.count < maximumPropertyMatches else { return false }
                            let start = child.leadingOffset
                            guard let token = try propertyToken(at: start, in: bytes, allowsComments: allowsComments) else {
                                throw JSONCheckLimit()
                            }
                            utf16Offset += String(decoding: bytes[previousByte..<start], as: UTF8.self).utf16.count
                            previousByte = start
                            let length = String(decoding: bytes[token], as: UTF8.self).utf16.count
                            let pointer = path.count <= 64 ? LocalJSONPointer.spelling(of: path) : nil
                            matches.append(.init(range: .init(location: utf16Offset, length: length), pointer: pointer,
                                                 isSelectedProperty: token == property.token))
                        }
                        if try !visit(child) { return false }
                    }
                case .array(let members):
                    for (index, child) in members.enumerated() {
                        path.append(Data(String(index).utf8))
                        defer { path.removeLast() }
                        if try !visit(child) { return false }
                    }
                default: break
                }
                return true
            }

            let complete = try visit(root)
            return .matches(matches, hasMore: !complete)
        } catch let syntax as JSONCheckSyntax {
            return .invalidDocument(LocalJSONCheck.location(syntax, in: bytes))
        } catch is JSONCheckLimit {
            return .limit
        }
    }

    public static func read(_ text: String, allowsComments: Bool,
                            cancelled: @escaping @Sendable () -> Bool = { Task.isCancelled }) throws -> Result {
        guard text.utf8.count <= maximumBytes else { return .limit }
        let bytes = Array(text.utf8)
        var reader = JSONCheckReader(bytes, allowsComments: allowsComments, cancelled: cancelled)
        let root: JSONCheckValue
        do { root = try reader.read() }
        catch let syntax as JSONCheckSyntax { return .invalidDocument(LocalJSONCheck.location(syntax, in: bytes)) }
        catch is JSONCheckLimit { return .limit }

        var rows: [Row] = []
        let complete = try append(root, named: nil, from: bytes, allowsComments: allowsComments, startingAt: 0,
                                  rows: &rows, cancelled: cancelled)
        if cancelled() { throw CancellationError() }
        return .structure(rows, incomplete: !complete)
    }

    public static func readLines(_ text: String, cancelled: @escaping @Sendable () -> Bool = { Task.isCancelled }) throws -> Result {
        guard text.utf8.count <= maximumBytes else { return .limit }
        var records = JSONLineRecords(Array(text.utf8))
        var rows: [Row] = []
        while let record = records.next() {
            if cancelled() { throw CancellationError() }
            guard rows.count < maximumRows else { return .structure(rows, incomplete: true) }
            let label = "Record \(record.line)"
            let root: JSONCheckValue
            do {
                var reader = try record.reader(cancelled: cancelled)
                root = try reader.read()
            } catch let syntax as JSONCheckSyntax {
                let finding = LocalJSONCheck.location(syntax, in: record.bytes)
                rows.append(.init(name: label, value: .recordProblem(finding.message), depth: 0,
                                  sourceOffset: record.utf16Offset + finding.offset, isProperty: false))
                continue
            } catch is JSONCheckLimit {
                rows.append(.init(name: label, value: .recordProblem("This record exceeds the structure preview limit."),
                                  depth: 0, sourceOffset: record.utf16Offset, isProperty: false))
                continue
            }
            if try !append(root, named: label, from: record.bytes, allowsComments: false, startingAt: record.utf16Offset,
                           rows: &rows, cancelled: cancelled) {
                return .structure(rows, incomplete: true)
            }
        }
        if cancelled() { throw CancellationError() }
        return .structure(rows, incomplete: false)
    }

    private static func append(_ root: JSONCheckValue, named rootName: String?, from bytes: [UInt8], allowsComments: Bool,
                               startingAt recordOffset: Int, rows: inout [Row],
                               cancelled: @escaping @Sendable () -> Bool) throws -> Bool {
        var previousByte = 0
        var sourceOffset = recordOffset
        func append(_ value: JSONCheckValue, name: String?, depth: Int, isProperty: Bool = false) throws -> Bool {
            if cancelled() { throw CancellationError() }
            guard rows.count < maximumRows else { return false }
            let offset = value.leadingOffset
            sourceOffset += String(decoding: bytes[previousByte..<offset], as: UTF8.self).utf16.count
            previousByte = offset
            let summary: Row.Value = switch value.kind {
            case .object(let members): .object(members.count)
            case .array(let members): .array(members.count)
            default: .literal(excerpt(value.range, from: bytes))
            }
            rows.append(.init(name: name, value: summary, depth: depth, sourceOffset: sourceOffset, isProperty: isProperty))

            switch value.kind {
            case .object(let members):
                for child in members.values.sorted(by: { $0.leadingOffset < $1.leadingOffset }) {
                    guard rows.count < maximumRows else { return false }
                    var start = child.leadingOffset
                    guard let token = try JSONTextTokens.next(bytes, cursor: &start, allowsComments: allowsComments,
                                                              cancelled: cancelled) else { throw JSONCheckLimit() }
                    if try !append(child, name: excerpt(token.range, from: bytes), depth: depth + 1, isProperty: true) { return false }
                }
            case .array(let members):
                for (index, child) in members.enumerated() {
                    if try !append(child, name: "[\(index)]", depth: depth + 1) { return false }
                }
            default: break
            }
            return true
        }

        return try append(root, name: rootName, depth: 0)
    }

    private static func excerpt(_ range: Range<Int>, from bytes: [UInt8]) -> String {
        var end = min(range.upperBound, range.lowerBound + maximumExcerpt)
        if end < range.upperBound {
            while bytes[end] & 0xC0 == 0x80 { end -= 1 }
        }
        let spelling = String(decoding: bytes[range.lowerBound..<end], as: UTF8.self)
        return spelling + (end < range.upperBound ? "…" : "")
    }
}
