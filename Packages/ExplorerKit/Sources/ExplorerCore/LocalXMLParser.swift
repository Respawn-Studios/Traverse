import Foundation

/// Creates an in-memory parser for a checked Unicode draft. Callers choose
/// which XML declarations and namespaces they admit before parsing.
public enum LocalXMLParser {
    private static let declarationEncoding = try? NSRegularExpression(
        pattern: #"\bencoding[\t\n\r ]*=[\t\n\r ]*(["'])([A-Za-z][A-Za-z0-9._-]*)\1"#)

    public static func makeUTF8Parser(for text: String) -> XMLParser? {
        makeParser(for: text, encoding: .utf8)
    }

    public static func draftBytes(for text: String, encoding: String.Encoding) -> Data? {
        guard !text.utf8.contains(0) else { return nil }
        let declaration: String
        let marker: [UInt8]
        switch encoding {
        case .utf8:
            declaration = "UTF-8"
            marker = []
        case .utf16LittleEndian:
            declaration = "UTF-16"
            marker = [0xff, 0xfe]
        case .utf16BigEndian:
            declaration = "UTF-16"
            marker = [0xfe, 0xff]
        case .utf32LittleEndian:
            declaration = "UTF-32"
            marker = [0xff, 0xfe, 0, 0]
        case .utf32BigEndian:
            declaration = "UTF-32"
            marker = [0, 0, 0xfe, 0xff]
        default: return nil
        }
        if let range = declaredEncodingRange(in: text),
           (text as NSString).substring(with: range).caseInsensitiveCompare(declaration) != .orderedSame { return nil }
        if encoding == .utf8 { return Data(text.utf8) }
        guard let body = text.data(using: encoding) else { return nil }
        return Data(marker) + body
    }

    public static func makeParser(for text: String, encoding: String.Encoding) -> XMLParser? {
        let bytes = encoding == .utf32BigEndian || encoding == .utf32LittleEndian
            ? utf32ParserInput(text) : draftBytes(for: text, encoding: encoding)
        guard let data = bytes else { return nil }
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.allowedExternalEntityURLs = []
        return parser
    }

    private static func utf32ParserInput(_ text: String) -> Data? {
        guard !text.utf8.contains(0) else { return nil }
        guard let range = declaredEncodingRange(in: text) else { return Data(text.utf8) }
        let source = text as NSString, quote = NSMaxRange(range), following = quote + 1
        guard source.substring(with: range).caseInsensitiveCompare("UTF-32") == .orderedSame,
              following < source.length,
              [9, 10, 13, 32].contains(source.character(at: following))
                || source.range(of: "?>", options: [.literal, .anchored],
                                range: .init(location: following, length: source.length - following)).location == following
        else { return nil }
        // Foundation's XMLParser rejects UTF-32. Keep a position-preserving
        // parser copy, including the original quote and declaration layout.
        let originalQuote = source.substring(with: .init(location: quote, length: 1))
        let equivalent = source.replacingCharacters(in: .init(location: range.location, length: range.length + 1),
            with: "UTF-8" + originalQuote + " ")
        return Data(equivalent.utf8)
    }

    private static func declaredEncodingRange(in text: String) -> NSRange? {
        let source = text as NSString
        let start = source.length > 0 && source.character(at: 0) == 0xFEFF ? 1 : 0
        guard source.length > start + 5, source.substring(with: .init(location: start, length: 5)) == "<?xml",
              [9, 10, 13, 32].contains(source.character(at: start + 5)), let declarationEncoding else { return nil }
        let candidate = NSRange(location: start, length: source.length - start)
        let end = source.range(of: "?>", options: .literal, range: candidate).location
        guard end != NSNotFound,
              let match = declarationEncoding.firstMatch(in: text, range: .init(location: start, length: end - start)) else { return nil }
        return match.range(at: 2)
    }
}
