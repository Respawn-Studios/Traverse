import Foundation

@_spi(ApplicationOwnership)
public struct S3ObjectTags: Equatable, Sendable, CustomReflectable {
    public struct Tag: Equatable, Sendable, CustomReflectable {
        public let key: String
        public let value: String
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
    }

    public let tags: [Tag]
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
    static let maximumBytes = 32 << 10

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= maximumBytes else { throw S3Failure.responseLimit }
        let projection = Parser()
        try S3Listing.parseXML(data, projecting: projection)
        guard projection.finished else { throw S3Failure.unexpectedReply }
        return .init(tags: projection.tags)
    }

    private final class Parser: NSObject, XMLParserDelegate {
        private enum Element: String {
            case root = "Tagging", set = "TagSet", tag = "Tag", key = "Key", value = "Value"
            var characterLimit: Int? { self == .key ? 128 : self == .value ? 256 : nil }
        }

        private var stack: [Element] = []
        private var encounteredSet = false
        private var key: String?
        private var value: String?
        private var text = ""
        private var keys = Set<Data>()
        private(set) var tags: [Tag] = []
        private(set) var finished = false

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String]) {
            guard !finished, namespaceURI == S3Listing.namespace, attributes.isEmpty,
                  let element = Element(rawValue: name) else { parser.abortParsing(); return }
            switch (stack.last, element) {
            case (nil, .root): break
            case (.root?, .set) where !encounteredSet: encounteredSet = true
            case (.set?, .tag) where tags.count < 10: key = nil; value = nil
            case (.tag?, .key) where key == nil: text = ""
            case (.tag?, .value) where value == nil: text = ""
            default: parser.abortParsing(); return
            }
            stack.append(element)
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard let limit = stack.last?.characterLimit else {
                if !string.allSatisfy(\.isWhitespace) { parser.abortParsing() }
                return
            }
            guard string.utf16.count <= limit - text.utf16.count,
                  string.unicodeScalars.allSatisfy({
                      !CharacterSet.controlCharacters.contains($0)
                          && ![.format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory)
                  }) else { parser.abortParsing(); return }
            text.append(string)
        }

        func parser(_ parser: XMLParser, foundCDATA data: Data) { parser.abortParsing() }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            guard let element = stack.popLast(), element.rawValue == name else { parser.abortParsing(); return }
            switch element {
            case .key: key = text
            case .value: value = text
            case .tag:
                guard let key, !key.isEmpty, let value, keys.insert(Data(key.utf8)).inserted
                else { parser.abortParsing(); return }
                tags.append(.init(key: key, value: value))
            case .root:
                guard encounteredSet else { parser.abortParsing(); return }
                finished = true
            case .set: break
            }
        }
    }
}
