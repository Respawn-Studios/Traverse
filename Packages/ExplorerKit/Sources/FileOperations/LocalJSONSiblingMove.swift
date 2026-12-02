import Foundation

public extension LocalJSONCheck {
    enum SiblingDirection: Equatable, Sendable { case earlier, later }

    struct SiblingMove: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let range: NSRange
        public let text: String
        public let selection: NSRange
        public var description: String { "<JSON item move>" }
        public var debugDescription: String { description }
    }

    enum SiblingMoveUnavailability: Equatable, Sendable { case noItem, edge, attachedComment, invalidDocument, limit }

    enum SiblingMoveResult: Equatable, Sendable {
        case move(SiblingMove)
        case unavailable(SiblingMoveUnavailability)
    }

    /// Exchange two neighboring members while leaving their separator and
    /// surrounding indentation where they are. Outer comments can have an
    /// ambiguous owner, so require their position to be resolved first.
    static func prepareSiblingMove(in text: String, selection: NSRange, direction: SiblingDirection,
                                   allowsComments: Bool) throws -> SiblingMoveResult {
        guard text.utf8.count <= maximumBytes else { return .unavailable(.limit) }
        let length = text.utf16.count
        guard selection.location >= 0, selection.location <= length, selection.length >= 0,
              selection.length <= length - selection.location, let selected = Range(selection, in: text) else {
            return .unavailable(.noItem)
        }
        let low = text.utf8.distance(from: text.utf8.startIndex, to: selected.lowerBound)
        let high = text.utf8.distance(from: text.utf8.startIndex, to: selected.upperBound)
        let bytes = Array(text.utf8)
        var reader = JSONCheckReader(bytes, allowsComments: allowsComments)
        let root: JSONCheckValue
        do { root = try reader.read() }
        catch is JSONCheckSyntax { return .unavailable(.invalidDocument) }
        catch is JSONCheckLimit { return .unavailable(.limit) }

        var value = root
        var target: (container: JSONCheckValue, siblings: [JSONCheckValue], index: Int)?
        while let children = value.elements ?? value.dictionary?.values.sorted(by: { $0.leadingOffset < $1.leadingOffset }) {
            try Task.checkCancellation()
            guard let index = children.firstIndex(where: { $0.leadingOffset <= low && high <= $0.range.upperBound }) else { break }
            target = (value, children, index)
            value = children[index]
        }
        guard let (container, siblings, index) = target else { return .unavailable(.noItem) }
        let neighbor = index + (direction == .earlier ? -1 : 1)
        guard siblings.indices.contains(neighbor) else { return .unavailable(.edge) }
        let first = min(index, neighbor), second = max(index, neighbor)
        let leading = siblings[first], trailing = siblings[second]
        let before = first > 0 ? siblings[first - 1].range.upperBound : container.offset + 1
        let after = second + 1 < siblings.count ? siblings[second + 1].leadingOffset : container.range.upperBound - 1
        let separator = leading.range.upperBound..<trailing.leadingOffset
        if allowsComments {
            for between in [before..<leading.leadingOffset, separator, trailing.range.upperBound..<after] {
                try Task.checkCancellation()
                guard !bytes[between].contains(47) else { return .unavailable(.attachedComment) }
            }
        }

        func decoded(_ range: Range<Int>) -> String { String(decoding: bytes[range], as: UTF8.self) }
        let firstBody = decoded(leading.leadingOffset..<leading.range.upperBound)
        let separation = decoded(separator)
        let secondBody = decoded(trailing.leadingOffset..<trailing.range.upperBound)
        let start = decoded(0..<leading.leadingOffset).utf16.count
        let oldSelectedStart = index == first ? start : start + firstBody.utf16.count + separation.utf16.count
        let newSelectedStart = index == first ? start + secondBody.utf16.count + separation.utf16.count : start
        return .move(.init(range: .init(location: start, length: firstBody.utf16.count + separation.utf16.count + secondBody.utf16.count),
            text: secondBody + separation + firstBody,
            selection: .init(location: newSelectedStart + selection.location - oldSelectedStart, length: selection.length)))
    }
}
