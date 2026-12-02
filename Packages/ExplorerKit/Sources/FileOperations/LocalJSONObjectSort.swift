import Foundation

public extension LocalJSONCheck {
    struct ObjectPropertySort: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let range: NSRange
        public let text: String
        public let selection: NSRange
        public var description: String { "<JSON object property sort>" }
        public var debugDescription: String { description }
    }

    enum ObjectSortUnavailability: Equatable, Sendable { case noObject, alreadyOrdered, attachedComment, invalidDocument, limit }

    enum ObjectSortResult: Equatable, Sendable {
        case sorted(ObjectPropertySort)
        case unavailable(ObjectSortUnavailability)
    }

    /// Reorder only the closest enclosing object's properties. Property text
    /// travels intact, and the existing separators stay in their slots.
    static func prepareObjectPropertySort(in text: String, selection: NSRange, allowsComments: Bool) throws -> ObjectSortResult {
        guard text.utf8.count <= maximumBytes else { return .unavailable(.limit) }
        guard let selected = LocalJSONPointer.byteRange(of: selection, in: text) else { return .unavailable(.noObject) }
        let bytes = Array(text.utf8)
        var reader = JSONCheckReader(bytes, allowsComments: allowsComments)
        let root: JSONCheckValue
        do { root = try reader.read() }
        catch is JSONCheckSyntax { return .unavailable(.invalidDocument) }
        catch is JSONCheckLimit { return .unavailable(.limit) }

        var value = root
        var closest: JSONCheckValue?
        while value.range.contains(selected.lowerBound), selected.upperBound <= value.range.upperBound {
            try Task.checkCancellation()
            if value.dictionary != nil { closest = value }
            let children = value.elements ?? value.dictionary.map { Array($0.values) } ?? []
            guard let child = children.first(where: { $0.range.contains(selected.lowerBound)
                && selected.upperBound <= $0.range.upperBound }) else { break }
            value = child
        }
        guard let object = closest, let properties = object.dictionary else { return .unavailable(.noObject) }
        let slots = properties.sorted { $0.value.leadingOffset < $1.value.leadingOffset }
        let ordered = try properties.sorted {
            try Task.checkCancellation()
            return $0.key.lexicographicallyPrecedes($1.key)
        }
        guard let first = slots.first?.value, let last = slots.last?.value,
              !zip(slots, ordered).allSatisfy({ $0.0.key == $0.1.key }) else { return .unavailable(.alreadyOrdered) }

        let region = first.leadingOffset..<last.range.upperBound
        if allowsComments {
            guard !bytes[(object.offset + 1)..<region.lowerBound].contains(47),
                  !bytes[region.upperBound..<(object.range.upperBound - 1)].contains(47) else {
                return .unavailable(.attachedComment)
            }
        }
        func utf16Count(_ range: Range<Int>) -> Int { String(decoding: bytes[range], as: UTF8.self).utf16.count }
        let start = utf16Count(0..<region.lowerBound)
        let keepsSelection = selected.upperBound <= region.lowerBound || selected.lowerBound >= region.upperBound
            || (selected.lowerBound <= region.lowerBound && selected.upperBound >= region.upperBound)
        var target = keepsSelection ? selection : NSRange(location: start, length: 0)
        var position = start
        var replacement = [UInt8]()
        replacement.reserveCapacity(region.count)
        for (slot, property) in ordered.enumerated() {
            try Task.checkCancellation()
            if slot > 0 {
                let separator = slots[slot - 1].value.range.upperBound..<slots[slot].value.leadingOffset
                if allowsComments && bytes[separator].contains(47) { return .unavailable(.attachedComment) }
                replacement.append(contentsOf: bytes[separator])
                position += utf16Count(separator)
            }
            let body = property.value.leadingOffset..<property.value.range.upperBound
            if body.contains(selected.lowerBound), selected.upperBound <= body.upperBound {
                let offset = utf16Count(body.lowerBound..<selected.lowerBound)
                target = .init(location: position + offset, length: selection.length)
            }
            replacement.append(contentsOf: bytes[body])
            position += utf16Count(body)
        }
        return .sorted(.init(range: .init(location: start, length: position - start),
                            text: String(decoding: replacement, as: UTF8.self), selection: target))
    }
}
