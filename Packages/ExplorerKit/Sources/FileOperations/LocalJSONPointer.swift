import Foundation

/// A bounded RFC 6901 pointer.
public struct LocalJSONPointer: Sendable {
    private static let maximumBytes = 16 << 10
    let members: [Data]

    public init?(_ text: String) {
        let bytes = text.utf8
        guard bytes.count <= Self.maximumBytes else { return nil }
        if bytes.isEmpty {
            members = []
            return
        }
        guard bytes.first == 47 else { return nil }
        let parts = bytes.dropFirst().split(separator: 47, maxSplits: 64, omittingEmptySubsequences: false)
        guard parts.count <= 64 else { return nil }
        var decoded: [Data] = []
        for part in parts {
            var name = Data()
            var remaining = part.makeIterator()
            while let byte = remaining.next() {
                if byte != 126 { name.append(byte); continue }
                switch remaining.next() {
                case 48: name.append(126)
                case 49: name.append(47)
                default: return nil
                }
            }
            decoded.append(name)
        }
        members = decoded.isEmpty ? [Data()] : decoded
    }

    public init?(uriFragment: String) {
        guard uriFragment.utf8.count <= Self.maximumBytes * 3 + 1,
              let text = Self.decodeURIFragment(uriFragment) else { return nil }
        self.init(text)
    }

    static func decodeURIFragment(_ text: String) -> String? {
        let bytes = text.utf8
        guard bytes.first == 35 else { return nil }
        return String(decoding: bytes.dropFirst(), as: UTF8.self).removingPercentEncoding
    }

    @_spi(ApplicationOwnership)
    public func matches(path: [Data]) -> Bool { members == path }

    public enum Lookup<Value: Equatable & Sendable>: Equatable, Sendable {
        case found(Value), missing, invalidDocument, limit
    }

    public struct References: Equatable, Sendable {
        public let ranges: [NSRange]
        public let hasMore: Bool
    }

    public func location(in text: String, allowsComments: Bool, allowsJSON5: Bool = false) throws -> Lookup<Int> {
        try Self.withDocument(text, allowsComments: allowsComments, allowsJSON5: allowsJSON5) { root, bytes in
            try location(in: root, bytes: bytes)
        }
    }

    /// Resolve a pointer within the one JSON Lines record containing the selection.
    public func location(inJSONRecord text: String, containing selection: NSRange) throws -> Lookup<Int> {
        try Self.withJSONRecord(in: text, containing: selection) { record, _, offset in
            switch try location(in: record, allowsComments: false) {
            case .found(let local): .found(offset + local)
            case .invalidDocument: .invalidDocument
            case .missing: .missing
            case .limit: .limit
            }
        }
    }

    /// Copy a path relative to this record's root.
    public static func containingInJSONRecord(_ selection: NSRange, in text: String) throws -> Lookup<String> {
        try withJSONRecord(in: text, containing: selection) { record, local, _ in
            try containing(local, in: record, allowsComments: false)
        }
    }

    /// Follow a literal `$ref` relative to the containing JSON Lines record.
    public static func referencedValue(inJSONRecord text: String, at selection: NSRange) throws -> Lookup<Int> {
        try withJSONRecord(in: text, containing: selection) { record, local, offset in
            let result = try referencedValue(at: local, in: record, allowsComments: false)
            if case .found(let location) = result { return .found(offset + location) }
            return result
        }
    }

    /// Find only fragment references inside this record, returning draft ranges.
    public static func references(inJSONRecord text: String, to selection: NSRange) throws -> Lookup<References> {
        try withJSONRecord(in: text, containing: selection) { record, local, offset in
            let result = try references(to: local, in: record, allowsComments: false)
            guard case .found(let found) = result else { return result }
            let ranges = found.ranges.map { NSRange(location: offset + $0.location, length: $0.length) }
            return .found(.init(ranges: ranges, hasMore: found.hasMore))
        }
    }

    private static func withJSONRecord<Value: Equatable & Sendable>(in text: String, containing selection: NSRange,
        using body: (String, NSRange, Int) throws -> Lookup<Value>) throws -> Lookup<Value> {
        guard text.utf8.count <= LocalJSONCheck.maximumBytes else { return .limit }
        let documentLength = text.utf16.count
        guard selection.location >= 0, selection.location <= documentLength, selection.length >= 0,
              selection.length <= documentLength - selection.location else { return .missing }
        var records = JSONLineRecords(Array(text.utf8))
        while let record = records.next() {
            if record.line.isMultiple(of: 64) { try Task.checkCancellation() }
            guard record.line <= 65_536 else { return .limit }
            guard record.utf16Offset <= selection.location else { break }
            let relative = selection.location - record.utf16Offset
            let content = String(decoding: record.bytes, as: UTF8.self), length = content.utf16.count
            guard relative <= length else { continue }
            guard selection.length <= length - relative else { return .missing }
            try Task.checkCancellation()
            guard !record.bytes.contains(13), record.bytes.contains(where: { $0 != 9 && $0 != 32 }) else { return .invalidDocument }
            return try body(content, .init(location: relative, length: selection.length), record.utf16Offset)
        }
        return .missing
    }

    /// Interprets the selected `$ref` value as a JSON Pointer into the captured
    /// document. JSON Schema resource and anchor resolution are a separate command.
    public static func referencedValue(at selection: NSRange, in text: String, allowsComments: Bool,
                                      allowsJSON5: Bool = false) throws -> Lookup<Int> {
        guard text.utf8.count <= LocalJSONCheck.maximumBytes else { return .limit }
        guard let selected = byteRange(of: selection, in: text) else { return .missing }
        return try withDocument(text, allowsComments: allowsComments, allowsJSON5: allowsJSON5) { root, bytes in
            guard let match = try containingValue(selected, in: root), match.members.last == Data("$ref".utf8),
                  let raw = match.value.string, let pointer = LocalJSONPointer(uriFragment: String(decoding: raw, as: UTF8.self))
            else { return .missing }
            return try pointer.location(in: root, bytes: bytes)
        }
    }

    /// Finds literal fragment pointers to the selected value, using the
    /// current draft as the pointer root.
    public static func references(to selection: NSRange, in text: String, allowsComments: Bool,
                                  allowsJSON5: Bool = false) throws -> Lookup<References> {
        guard text.utf8.count <= LocalJSONCheck.maximumBytes else { return .limit }
        guard let selected = byteRange(of: selection, in: text) else { return .missing }
        return try withDocument(text, allowsComments: allowsComments, allowsJSON5: allowsJSON5) { root, bytes in
            guard let target = try containingValue(selected, in: root) else { return .missing }
            guard spelling(of: target.members) != nil else { return .limit }
            let referenceKey = Data("$ref".utf8), maximumMatches = 128
            var matches: [Range<Int>] = []
            func walk(_ value: JSONCheckValue, property: Data?) throws {
                try Task.checkCancellation()
                if property == referenceKey, let fragment = value.string,
                   let pointer = LocalJSONPointer(uriFragment: String(decoding: fragment, as: UTF8.self)), pointer.members == target.members {
                    matches.append(value.range)
                    return
                }
                if let object = value.dictionary {
                    for (key, child) in object.sorted(by: { $0.value.offset < $1.value.offset }) {
                        try walk(child, property: key)
                        if matches.count > maximumMatches { break }
                    }
                } else if let elements = value.elements {
                    for child in elements {
                        try walk(child, property: nil)
                        if matches.count > maximumMatches { break }
                    }
                }
            }
            try walk(root, property: nil)
            var lastByte = 0, lastUTF16 = 0
            let ranges = matches.prefix(maximumMatches).map { match in
                let leading = String(decoding: bytes[lastByte..<match.lowerBound], as: UTF8.self).utf16.count
                let length = String(decoding: bytes[match], as: UTF8.self).utf16.count
                let location = lastUTF16 + leading
                lastByte = match.upperBound
                lastUTF16 = location + length
                return NSRange(location: location, length: length)
            }
            return .found(.init(ranges: ranges, hasMore: matches.count > maximumMatches))
        }
    }

    private func location(in root: JSONCheckValue, bytes: [UInt8]) throws -> Lookup<Int> {
        guard let value = try value(in: root) else { return .missing }
        return .found(String(decoding: bytes[..<value.offset], as: UTF8.self).utf16.count)
    }

    func value(in root: JSONCheckValue) throws -> JSONCheckValue? {
        var value = root
        for member in members {
            try Task.checkCancellation()
            if let property = value.dictionary?[member] {
                value = property
            } else if let elements = value.elements, let index = Self.arrayIndex(member), elements.indices.contains(index) {
                value = elements[index]
            } else { return nil }
        }
        return value
    }

    /// The deepest value covering the whole selection. Object property names
    /// belong to their value, and a selection across siblings names their parent.
    public static func containing(_ selection: NSRange, in text: String, allowsComments: Bool,
                                  allowsJSON5: Bool = false) throws -> Lookup<String> {
        guard text.utf8.count <= LocalJSONCheck.maximumBytes else { return .limit }
        guard let selected = byteRange(of: selection, in: text) else { return .missing }
        return try withDocument(text, allowsComments: allowsComments, allowsJSON5: allowsJSON5) { root, _ in
            guard let match = try containingValue(selected, in: root) else { return .missing }
            return spelling(of: match.members).map { .found($0) } ?? .limit
        }
    }

    static func spelling(of members: [Data]) -> String? {
        let pointer = members.map { name in
            "/" + String(decoding: name, as: UTF8.self)
                .replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1")
        }.joined()
        return pointer.utf8.count <= maximumBytes ? pointer : nil
    }

    static func fragment(of members: [Data]) -> String? {
        guard let pointer = spelling(of: members),
              let encoded = pointer.addingPercentEncoding(withAllowedCharacters:
                CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/"))
        else { return nil }
        return "#" + encoded
    }

    static func byteRange(of selection: NSRange, in text: String) -> Range<Int>? {
        let length = text.utf16.count
        guard selection.location >= 0, selection.location <= length,
              selection.length >= 0, selection.length <= length - selection.location,
              let selected = Range(selection, in: text) else { return nil }
        let low = text.utf8.distance(from: text.utf8.startIndex, to: selected.lowerBound)
        let high = text.utf8.distance(from: text.utf8.startIndex, to: selected.upperBound)
        return low..<high
    }

    static func containingValue(_ selection: Range<Int>, in root: JSONCheckValue) throws
        -> (value: JSONCheckValue, members: [Data], parentObject: [Data: JSONCheckValue]?)? {
        func contains(_ value: JSONCheckValue) -> Bool {
            value.leadingOffset <= selection.lowerBound && selection.upperBound <= value.range.upperBound
        }
        guard contains(root) else { return nil }
        var members: [Data] = []
        var value = root
        var parentObject: [Data: JSONCheckValue]?
        while true {
            if let object = value.dictionary, let member = try object.first(where: { entry in
                try Task.checkCancellation()
                return contains(entry.value)
            }) {
                members.append(member.key)
                value = member.value
                parentObject = object
            } else if let items = value.elements, let index = try items.indices.first(where: { index in
                try Task.checkCancellation()
                return contains(items[index])
            }) {
                members.append(Data(String(index).utf8))
                value = items[index]
                parentObject = nil
            } else {
                return (value, members, parentObject)
            }
        }
    }

    private static func withDocument<Value>(_ text: String, allowsComments: Bool, allowsJSON5: Bool,
        evaluate: (JSONCheckValue, [UInt8]) throws -> Lookup<Value>) throws -> Lookup<Value> {
        guard text.utf8.count <= LocalJSONCheck.maximumBytes else { return .limit }
        let bytes = Array(text.utf8)
        do {
            var reader = JSONCheckReader(bytes, allowsComments: allowsComments, forJSON5Navigation: allowsJSON5)
            return try evaluate(reader.read(), bytes)
        } catch is JSONCheckSyntax {
            return .invalidDocument
        } catch is JSONCheckLimit {
            return .limit
        }
    }

    static func arrayIndex(_ member: Data) -> Int? {
        guard member.count <= 19, let index = Int(String(decoding: member, as: UTF8.self)),
              index >= 0, member.elementsEqual(String(index).utf8) else { return nil }
        return index
    }
}
